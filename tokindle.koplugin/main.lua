-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
toKindle Inbox for KOReader (spec section 11; D17, D18, D19).

Menu: Tools > toKindle.

This file is the KOReader glue only. The logic lives in pure-Lua modules
under tokindle/ (unit-tested with plain luajit, see spec/).

Ground rules, so that the plugin never gets in the reader's way:
- every network call runs in a forked subprocess (tokindle/bg.lua);
- every event handler, timer and menu callback runs under pcall;
- automatic checks never turn Wi-Fi on, never run while suspended, and are
  skipped on a low battery unless the device is charging;
- one timer and one job for the whole program (module level), however many
  times the file browser and the reader are opened.

@module koplugin.tokindle
]]

local DataStorage = require("datastorage")
local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local LuaSettings = require("luasettings")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local rapidjson = require("rapidjson")
local _ = require("gettext")
local N_ = _.ngettext
local T = ffiutil.template

local apibase = require("tokindle/apibase")
local awake = require("tokindle/awake")
local bg = require("tokindle/bg")
local calibremeta = require("tokindle/calibremeta")
local devicename = require("tokindle/devicename")
local fsio = require("tokindle/fsio")
local itemfail = require("tokindle/itemfail")
local journal = require("tokindle/journal")
local outcome = require("tokindle/outcome")
local quotes = require("tokindle/quotes")
local reading_outcomes = require("tokindle/reading")
local rotate = require("tokindle/rotate")
local schedule = require("tokindle/schedule")
local settings = require("tokindle/settings")
local update = require("tokindle/update")
local updateio = require("tokindle/updateio")
-- The child-side modules are loaded here too, not first in the child: the
-- child is a fork and inherits them. After an update has swapped the plugin
-- folder, checks before the restart then still run this version's code
-- instead of mixing in files of the new one.
local api = require("tokindle/api")
local download = require("tokindle/download")
local pull = require("tokindle/pull")
local tls = require("tokindle/tls")
local transport = require("tokindle/transport")

local VERSION = "0.1.14"

-- JSON codec backed by KOReader's rapidjson binding.
local codec = {
    null = rapidjson.null,
    array = rapidjson.array,
    object = rapidjson.object,
    decode = function(s) return rapidjson.decode(s) end,
    encode = function(v, opts) return rapidjson.encode(v, opts) end,
}

fsio.fsync = function(f)
    return ffiutil.fsyncOpenedFile(f)
end

local function safe(where, fn)
    return function(...)
        local ok, err = pcall(fn, ...)
        if not ok then
            logger.warn("tokindle:", where, "failed:", err)
        end
    end
end

local function isDir(path)
    return type(path) == "string" and lfs.attributes(path, "mode") == "directory"
end

local function realpath(path)
    local ok, r = pcall(ffiutil.realpath, path)
    if ok and type(r) == "string" and r ~= "" then
        return r
    end
    return path
end

---------------------------------------------------------------- shared state

local Shared = {
    store = nil,       -- LuaSettings
    st = nil,          -- settings table (settings.lua)
    plugin_path = nil,
    suspended = false,
    pairing = nil,     -- { dialog, qr, device_code, interval, expires_at, done }
    menu = nil,        -- touch menu that started the pairing, refreshed when it ends
    pull_menu = nil,   -- touch menu that started Check now, refreshed when it ends
    meta_seen = nil,   -- mtime of the Calibre metadata file after the last pass
    resume_tries = 0,  -- wake checks that found Wi-Fi still down
    last_quote = nil,  -- quotes.lua: not the same line twice in a row
    arrived = nil,     -- { box, titles }: the books message nobody tapped away yet
}

local function settingsDir()
    return DataStorage:getSettingsDir()
end

local function openStore()
    return LuaSettings:open(settingsDir() .. "/" .. settings.FILE)
end

local function getState()
    if Shared.st then
        return Shared.st
    end
    Shared.store = openStore()
    Shared.st = settings.load(Shared.store)
    Shared.st.sched = Shared.st.sched or schedule.new()
    return Shared.st
end

local function save()
    if Shared.store and Shared.st then
        local ok, err = pcall(settings.save, Shared.store, Shared.st)
        if not ok then
            logger.warn("tokindle: saving settings failed:", err)
        end
    end
end

--- Whether the new token of a rotation is in the settings file.
local function nextTokenSaved()
    return settings.on_disk(openStore, "token_next", getState().token_next)
end

local function notify(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout })
end

--- True while a book is open (the current view is ReaderUI).
local function reading()
    return Shared.ui ~= nil and Shared.ui.document ~= nil
end

--- KOReader's one-line notification at the top of the screen. It closes by
-- itself and lets the tap that closes it through to the page.
local function notifyQuietly(text)
    local Notification = require("ui/widget/notification")
    UIManager:show(Notification:new{ text = text, timeout = 5 })
end

--- Says that books arrived with a line from a famous book (quotes.lua).
-- Over a page only the line, for a few seconds; otherwise also its source and
-- the new titles, until it is tapped away, so there is time to read it. Books
-- that arrive while it still waits join it: there is never a second box.
local function announceBooks(delivered)
    local titles = {}
    if not reading() and Shared.arrived then
        titles = Shared.arrived.titles
        UIManager:close(Shared.arrived.box)
    end
    for _, book in ipairs(delivered) do
        titles[#titles + 1] = book.title or (book.path or ""):match("[^/]*$")
    end
    local n = #titles
    -- KOReader never seeds math.random at start, and seeding it is not this
    -- plugin's business: the clock's microseconds are random enough
    local line, source, text = quotes.pick(n, Shared.last_quote, function(m)
        return (os.time() + math.floor(os.clock() * 1e6)) % m + 1
    end)
    Shared.last_quote = text
    if reading() then
        notifyQuietly(line)
        return
    end
    local named = table.concat(titles, ", ", 1, math.min(n, 3))
    if n > 3 then
        named = named .. ", " .. T(_("and %1 more"), n - 3)
    end
    local arrived = { titles = titles }
    arrived.box = InfoMessage:new{
        text = line .. "\n" .. T(_("from %1"), source) .. "\n\n" .. T(_("New: %1"), named),
        dismiss_callback = function()
            if Shared.arrived == arrived then
                Shared.arrived = nil
            end
        end,
    }
    Shared.arrived = arrived
    UIManager:show(arrived.box)
end

local function caFile()
    local path = (Shared.plugin_path or ".") .. "/cacert.pem"
    if fsio.exists(path) then
        return path
    end
    -- KOReader ships its own bundle in data/ (used if ours is missing)
    local ko = DataStorage:getDataDir() .. "/data/ca-bundle.crt"
    if fsio.exists(ko) then
        return ko
    end
    return path
end

--- The delivery folder (D17, O27). Returns a real path, or nil and a message.
local function resolveFolder(create)
    local st = getState()
    if st.folder then
        if isDir(st.folder) then
            return realpath(st.folder)
        end
        return nil, T(_("Delivery folder not found: %1"), st.folder)
    end
    local inbox = G_reader_settings:readSetting("inbox_dir")
    if isDir(inbox) then
        return realpath(inbox)
    end
    if Device:isKobo() then
        local kobo = "/mnt/onboard/Inbox"
        if not isDir(kobo) and create then
            lfs.mkdir(kobo)
        end
        if isDir(kobo) then
            return realpath(kobo)
        end
    end
    local home = G_reader_settings:readSetting("home_dir") or Device.home_dir
    if isDir(home) then
        return realpath(home)
    end
    return nil, _("No delivery folder. Choose one in toKindle Inbox settings.")
end

local function folderLabel()
    local st = getState()
    local f = resolveFolder(false)
    if st.folder then
        return f or st.folder
    end
    return T(_("Automatic: %1"), f or _("none"))
end

---------------------------------------------------------------- child side

-- Everything below in this section runs in the forked subprocess.

--- The verified HTTPS transport (tls.lua, transport.lua) with the plugin's
-- user agent. Returns socketutil, transport_fn.
local function childTransport(snap)
    local socketutil = require("socketutil")
    local http = require("socket.http")
    local https = require("ssl.https")
    local ssl = require("ssl")
    local socket = require("socket")
    local url = require("socket.url")
    local ltn12 = require("ltn12")

    local transport_fn = transport.new({
        http = http, socket = socket, url = url, ltn12 = ltn12, tls = tls, ssl = ssl,
        cafile = snap.cafile,
        timeout = function() return https.TIMEOUT end,
        user_agent = "toKindle-Inbox/" .. VERSION .. " " .. tostring(http.USERAGENT),
    })
    return socketutil, transport_fn
end

local function childDeps(snap)
    local socketutil, transport_fn = childTransport(snap)
    local function makeApi(base)
        return api.new({ transport = transport_fn, json = codec, base = base, token = snap.token,
            plugin_version = VERSION })
    end
    return socketutil, makeApi
end

local function parentWatch()
    local ffi = require("ffi")
    pcall(ffi.cdef, "int getppid(void);")
    local ok, ppid0 = pcall(function() return ffi.C.getppid() end)
    if not ok then
        return function() return true end
    end
    local last_check, alive = 0, true
    return function()
        local now = os.time()
        if alive and now ~= last_check then
            last_check = now
            local ok2, p = pcall(function() return ffi.C.getppid() end)
            alive = (not ok2) or p == ppid0
        end
        return alive
    end
end

local function heartbeatWriter(path)
    local last = 0
    return function(force)
        local now = os.time()
        if force or now - last >= 5 then
            last = now
            local f = io.open(path, "w")
            if f then
                f:write(tostring(now))
                f:close()
            end
        end
    end
end

local function partStore(path)
    return {
        load = function()
            local text = fsio.read(path, 1024 * 1024)
            if text then
                local ok, v = pcall(codec.decode, text)
                if ok and type(v) == "table" then
                    return v
                end
            end
            return {}
        end,
        save = function(map)
            local copy = codec.object({})
            for k, v in pairs(map) do
                copy[k] = v
            end
            local ok, text = pcall(codec.encode, copy)
            if ok and text then
                fsio.write_atomic(path, text)
            end
        end,
    }
end

--- Reading outcomes (reading.lua): the facts of one delivered book, read in
-- the child from what KOReader keeps (the fork inherits BookList's cache and
-- ReadHistory as the UI process has them). Returns facts_for(record).
local function outcomeFacts()
    local util = require("util")
    local ok_bl, BookList = pcall(require, "ui/widget/booklist")
    if not (ok_bl and type(BookList) == "table" and BookList.getBookInfo) then
        BookList = nil
    end
    local ok_ds, DocSettings = pcall(require, "docsettings")
    if not ok_ds then DocSettings = nil end
    -- when each file was last opened (ReadHistory keeps deleted files too)
    local last_open = {}
    local ok_rh, ReadHistory = pcall(require, "readhistory")
    if ok_rh and type(ReadHistory) == "table" and type(ReadHistory.hist) == "table" then
        for _, h in ipairs(ReadHistory.hist) do
            local t = tonumber(h.time)
            if type(h.file) == "string" and t and t > (last_open[h.file] or 0) then
                last_open[h.file] = t
            end
        end
    end
    -- KOReader's reading statistics, matched by partial md5; only while on
    local stats
    local cfg = G_reader_settings:readSetting("statistics")
    local disabled = G_reader_settings:readSetting("plugins_disabled")
    local stats_on = not (type(cfg) == "table" and cfg.is_enabled == false)
        and not (type(disabled) == "table" and disabled.statistics)
    local db = DataStorage:getSettingsDir() .. "/statistics.sqlite3"
    if stats_on and lfs.attributes(db, "mode") == "file" then
        local ok_sq, SQ3 = pcall(require, "lua-ljsqlite3/init")
        local ok_open, conn = false, nil
        if ok_sq and SQ3 then
            ok_open, conn = pcall(SQ3.open, db, "ro")
        end
        if ok_open and conn then
            local ok_st, stmt = pcall(conn.prepare, conn,
                "SELECT pages, total_read_pages, total_read_time, last_open FROM book"
                .. " WHERE md5 = ? ORDER BY last_open DESC LIMIT 1;")
            if ok_st and stmt then
                stats = {
                    row = function(md5)
                        local ok_row, row = pcall(function()
                            return stmt:reset():bind(md5):step()
                        end)
                        return ok_row and row or nil
                    end,
                    close = function()
                        pcall(stmt.close, stmt)
                        pcall(conn.close, conn)
                    end,
                }
            else
                pcall(conn.close, conn)
            end
        end
    end

    local function bookInfo(path)
        if BookList then
            return BookList.getBookInfo(path)
        end
        if DocSettings and DocSettings:hasSidecarFile(path) then
            local ds = DocSettings:open(path)
            local summary = ds:readSetting("summary")
            return { been_opened = true, status = type(summary) == "table" and summary.status or "reading",
                percent_finished = ds:readSetting("percent_finished") }
        end
        return { been_opened = false }
    end

    local function facts_for(rec)
        local path = rec.path
        local f = { exists = type(path) == "string" and lfs.attributes(path, "mode") == "file" }
        local md5 = rec.md5
        if f.exists then
            local ok_md5, now_md5 = pcall(util.partialMD5, path)
            now_md5 = ok_md5 and now_md5 or nil
            if md5 and now_md5 and now_md5 ~= md5 then
                f.changed = true -- another file sits at this path now
                return f
            end
            md5 = md5 or now_md5
            f.md5 = md5
            local info = bookInfo(path)
            if type(info) == "table" and info.been_opened then
                f.opened = true
                f.status = info.status
                f.percent = tonumber(info.percent_finished)
            end
        end
        if type(path) == "string" then
            local t = last_open[realpath(path)] or last_open[path]
            if t then
                f.opened = true
                f.last_open = t
            end
        end
        if md5 and stats then
            local row = stats.row(md5)
            if type(row) == "table" then
                f.pages = tonumber(row[1])
                f.read_pages = tonumber(row[2])
                f.read_time = tonumber(row[3])
                local t = tonumber(row[4])
                if t and t > 0 and (f.read_pages or 0) > 0 then
                    f.opened = true
                    f.last_open = math.max(f.last_open or 0, t)
                end
            end
        end
        return f
    end
    return facts_for, function() if stats then stats.close() end end
end

--- Today's batch of reading outcomes, built and sent in the child.
local function childOutcomes(snap, client)
    local now = os.time()
    local day = reading_outcomes.day(os.date, now)
    local facts_for, done = outcomeFacts()
    local ok, list, md5s = pcall(reading_outcomes.batch, snap.outcomes.records, now, facts_for, os.date)
    done()
    if not ok then
        logger.warn("tokindle: reading outcomes not built:", list)
        return { kind = "failed", day = day }
    end
    if #list == 0 then
        return { kind = "none", day = day, sent = {}, md5s = md5s }
    end
    local r = client:outcomes(list)
    return { kind = r.kind, day = day, sent = list, md5s = md5s, retry_after = r.retry_after,
        accepted = r.data and tonumber(r.data.accepted) }
end

local function childPull(snap)
    local socketutil, makeApi = childDeps(snap)
    -- 15 s per blocking socket wait and no total limit: a large book on slow
    -- Wi-Fi must be allowed to finish (spec section 11).
    socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT or 15, -1)
    local sha2 = require("ffi/sha2")
    local util = require("util")
    local NetworkMgr = require("ui/network/manager")

    local heartbeat = heartbeatWriter(snap.hb_path)
    heartbeat(true)
    local alive = parentWatch()
    local dl_ctx = {
        fs = fsio,
        new_hasher = function()
            local feed = sha2.sha256()
            return {
                update = function(chunk) feed(chunk) end,
                hex = function() return feed() end,
            }
        end,
        free_bytes = function(folder)
            local ok, u = pcall(util.diskUsage, folder)
            return ok and type(u) == "table" and u.available or nil
        end,
        alive = alive,
        heartbeat = heartbeat,
        parts = partStore(snap.parts_path),
        owned_uuid = function(path) return snap.owned[path] end,
        -- tells the UI process that bytes are flowing (keep-awake, I1)
        downloading = function()
            if not snap.dl_flag_written then
                snap.dl_flag_written = true
                local f = io.open(snap.dl_flag, "w")
                if f then
                    f:write("1")
                    f:close()
                end
            end
        end,
        log = function(line) logger.info("tokindle:", line) end,
    }
    local res = pull.run({
        api = makeApi(snap.base),
        make_api = makeApi,
        candidate = snap.candidate,
        online = function()
            heartbeat(true)
            local ok, on = pcall(NetworkMgr.isOnline, NetworkMgr)
            return not ok or on
        end,
        folder = snap.folder,
        delivered = snap.delivered,
        download = download,
        dl_ctx = dl_ctx,
        journal = journal.new(fsio, codec, snap.journal_path),
        skip = snap.skip,
        max_pages = snap.max_pages,
        alive = alive,
    })
    -- the reading outcomes (reading.lua) need each saved book's partial md5,
    -- the key of KOReader's statistics (util.partialMD5, as readerui sets it)
    for _, d in ipairs(res.delivered or {}) do
        if type(d.path) == "string" and not d.md5 then
            local ok_md5, m = pcall(util.partialMD5, d.path)
            if ok_md5 and type(m) == "string" then
                d.md5 = m
            end
        end
    end
    -- D17: the Calibre metadata step runs here, not in the UI process
    if snap.calibre and (res.status == "ok" or #res.delivered > 0) and alive() then
        heartbeat(true)
        local c = snap.calibre
        local ok, r = pcall(calibremeta.pass, {
            fs = fsio, json = codec, inbox_dir = c.inbox_dir,
            delivered = res.delivered, earlier = c.earlier, seen = c.seen,
            mtime = function(path) return lfs.attributes(path, "modification") end,
            now = os.time(),
        })
        if ok then
            res.meta_mtime = r.mtime
            res.meta_skipped = r.skipped
        else
            res.meta_skipped = tostring(r)
        end
    end
    -- once a day, after a good check, and only if the reader said yes
    if snap.outcomes and res.status == "ok" and alive() then
        heartbeat(true)
        local ok, r = pcall(childOutcomes, snap, makeApi(snap.base))
        if ok then
            res.outcomes = r
        else
            logger.warn("tokindle: reading outcomes failed:", r)
            res.outcomes = { kind = "failed" }
        end
    end
    return res
end

local function childCall(snap, what)
    local socketutil, makeApi = childDeps(snap)
    socketutil:set_timeout(10, 30)
    local client = makeApi(snap.base)
    if what == "pair_start" then
        return client:pair_start(snap.name, snap.model)
    elseif what == "revoke" then
        return client:revoke()
    elseif what == "rotate" then
        return client:rotate()
    end
    return client:pair_poll(snap.device_code)
end

--- update.lua's file system on KOReader's lfs (also used in the UI
-- process to repair the folders after a stopped install).
local function updateFs()
    return updateio.fs(lfs, { fsync = fsio.fsync, sync = updateio.sync_fn(require("ffi")) })
end

--- Update check ("check") or install ("install"), in the child. The logic
-- is update.run_child; the adapters are in updateio.lua (both specced).
local function childUpdate(snap)
    local socketutil, transport_fn = childTransport(snap)
    if snap.what == "check" then
        socketutil:set_timeout(10, 30)
    else
        socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT or 15, -1)
    end
    local heartbeat = heartbeatWriter(snap.hb_path)
    heartbeat(true)
    return update.run_child(snap, updateio.child_deps({
        transport = transport_fn,
        json = codec,
        current = VERSION,
        sha2 = require("ffi/sha2"),
        require_archiver = function() return require("ffi/archiver") end,
        lfs = lfs,
        fsync = fsio.fsync,
        ffi = require("ffi"),
        alive = parentWatch(),
        heartbeat = heartbeat,
    }))
end

---------------------------------------------------------------- parent side

local Plugin -- forward

local function hbPath()
    return settingsDir() .. "/tokindle_heartbeat"
end

local function dlFlagPath()
    return settingsDir() .. "/tokindle_downloading"
end

--- Keep-awake while books download (load review I1). One hold per pull.
local function keepAwake()
    if not Shared.awake then
        local ok_ps, PluginShare = pcall(require, "pluginshare")
        Shared.awake = awake.new({
            UIManager = UIManager,
            PluginShare = ok_ps and type(PluginShare) == "table" and PluginShare or {},
            powerd = function() return Device:getPowerDevice() end,
            -- the live AutoSuspend instance of the current FileManager or
            -- ReaderUI (both register plugins as ui[name]); looked up on
            -- every tick, because opening a book replaces the UI
            autosuspend = function()
                local ui = Shared.ui
                return type(ui) == "table" and ui.autosuspend or nil
            end,
            is_kindle = (function()
                local ok, k = pcall(function() return Device:isKindle() end)
                return ok and k == true
            end)(),
            logger = logger,
        })
    end
    return Shared.awake
end

local function releaseAwake()
    if Shared.awake then
        local ok, err = pcall(Shared.awake.release)
        if not ok then
            logger.warn("tokindle: keep-awake release failed:", err)
        end
    end
    fsio.remove(dlFlagPath())
end

local function journalPath()
    return settingsDir() .. "/tokindle_journal.json"
end

local function unscheduleAll()
    UIManager:unschedule(Shared.onTimer)
    Shared.timer_due = nil
    UIManager:unschedule(Shared.onResumeCheck)
    UIManager:unschedule(Shared.onNetworkCheck)
    UIManager:unschedule(Shared.recoverJournal)
    UIManager:unschedule(Shared.onUpdateCheck)
    UIManager:unschedule(Shared.offerAfterBook)
end

local function wifiLooksUp()
    -- Cheap checks only; the real "online" test (a DNS lookup) runs in the child.
    local NetworkMgr = require("ui/network/manager")
    local ok, on = pcall(function()
        return NetworkMgr:isWifiOn() and NetworkMgr:isConnected()
    end)
    if not ok then
        return true
    end
    return on and true or false
end

--- (Re)arms the one periodic timer. With keep = true, an armed timer is
-- left alone (opening a book must not push the next check further away).
-- With soon = true, the check runs as soon as the limits allow.
function Shared.reschedule(keep, soon)
    local st = getState()
    local now = os.time()
    if keep and Shared.timer_due and Shared.timer_due > now then
        return
    end
    UIManager:unschedule(Shared.onTimer)
    Shared.timer_due = nil
    if not st.token or not st.auto_check or Shared.suspended then
        return
    end
    local minutes = st.interval_min
    -- Every 90 s is too often for a device that can standby while it has no
    -- Wi-Fi to check with. A Kindle keeps 90 s: Wi-Fi takes a while to return
    -- after a wake, and a refused check costs nothing.
    Shared.timer_slow = minutes == settings.FAST_INTERVAL
        and Device.canStandby and Device:canStandby() and not wifiLooksUp()
    if Shared.timer_slow then
        minutes = 15
    end
    local delay = schedule.next_delay(st.sched, now, soon and 0 or minutes * 60)
    Shared.timer_due = now + delay
    UIManager:scheduleIn(delay, Shared.onTimer)
end

local function batteryLow()
    local ok, low = pcall(function()
        local powerd = Device:getPowerDevice()
        if not powerd then
            return false
        end
        local cap = powerd:getCapacity()
        local charging = powerd:isCharging()
        return type(cap) == "number" and cap > 0 and cap < 15 and not charging
    end)
    return ok and low
end

local function refreshFileBrowser(folder)
    local ok, FileManager = pcall(require, "apps/filemanager/filemanager")
    if not ok or not FileManager then
        return
    end
    local fc = FileManager.instance and FileManager.instance.file_chooser
    if fc and fc.path and folder and realpath(fc.path) == folder then
        fc:refreshPath()
    end
end

local function calibreWirelessBusy()
    local w = package.loaded["wireless"]
    return type(w) == "table" and w.calibre_socket ~= nil
end

--- D17 snapshot for the child: where the Calibre metadata file lives and
-- which earlier books to re-add. nil when the step must not run now.
local function calibreSnap(st)
    local inbox = G_reader_settings:readSetting("inbox_dir")
    if not isDir(inbox) then
        return nil
    end
    if calibreWirelessBusy() then
        return nil -- its next save would drop our entries; retry after the next pull
    end
    return { inbox_dir = realpath(inbox), earlier = st.delivered or {}, seen = Shared.meta_seen }
end

-- Redraw an open touch menu so "Check now" / "Unpair" follow the new
-- paired state. Harmless if the menu was closed meanwhile.
local function refreshMenu(menu)
    if not (menu and menu.updateItems) then
        return
    end
    -- Only a menu that is still on screen (KOReader's TouchMenu has no
    -- "closed" flag; its container leaves the window stack when closed).
    local parent = menu.show_parent
    if parent and parent ~= menu and UIManager.isWidgetShown
            and not UIManager:isWidgetShown(parent) then
        return
    end
    pcall(menu.updateItems, menu)
end

--- Puts articles nobody opened into the "toKindle: Unread" collection and
-- takes them out once they get another outcome (reading.lua decides which).
-- Collections live in the UI process, so this runs in the parent. Returns
-- maps record -> true of what was added and removed.
local function updateUnreadCollection(ch)
    local added, removed = {}, {}
    if #ch.add == 0 and #ch.remove == 0 then
        return added, removed
    end
    local ok, err = pcall(function()
        local rc = require("readcollection")
        rc:_read()
        local name = reading_outcomes.UNREAD_COLLECTION
        local changed = false
        for _, rec in ipairs(ch.add) do
            if lfs.attributes(rec.path, "mode") == "file" then
                if not rc.coll[name] then
                    rc:addCollection(name)
                end
                if not rc:isFileInCollection(rec.path, name) then
                    rc:addItem(rec.path, name)
                    changed = true
                end
                added[rec] = true
            end
        end
        for _, rec in ipairs(ch.remove) do
            if rc.coll[name] and rc:isFileInCollection(rec.path, name) then
                rc:removeItem(rec.path, name, true)
                changed = true
            end
            removed[rec] = true
        end
        if changed then
            rc:write({ [name] = true })
        end
    end)
    if not ok then
        logger.warn("tokindle: Unread collection not updated:", err)
    end
    return added, removed
end

--- The one reminder about articles nobody opened (reading.lua: once each).
local function remindUnread(n)
    if n <= 0 then
        return
    end
    local text = T(N_("1 article toKindle sent is still unread. It's in the \"%2\" collection.",
        "%1 articles toKindle sent are still unread. They're in the \"%2\" collection.", n),
        n, reading_outcomes.UNREAD_COLLECTION)
    if reading() then
        notifyQuietly(text)
    else
        notify(text)
    end
end

--- `token` is the one this check sent.
local function onPullDone(res, manual, token)
    releaseAwake()
    local st = getState()
    local prev_kind = st.last_error_kind
    -- books the child saved but could not report (it was stopped first)
    local jr = journal.new(fsio, codec, journalPath())
    local ok_j, entries = pcall(jr.load)
    local recovered = 0
    if ok_j and #entries > 0 then
        res, recovered = journal.merge(res, entries)
    end
    rotate.settle(st, res, token)
    local actions = outcome.apply(st, res, os.time())
    local unread = { add = {}, remove = {}, remind = {} }
    if res.outcomes then
        reading_outcomes.after_send(st, res.outcomes, os.time())
        unread = reading_outcomes.unread_changes(st, res.outcomes)
        local added, removed = updateUnreadCollection(unread)
        reading_outcomes.mark_unread(unread, added, removed)
        if res.outcomes.kind == "ok" then
            logger.info("tokindle: outcomes sent:", #(res.outcomes.sent or {}), "accepted:", res.outcomes.accepted)
        elseif res.outcomes.kind ~= "none" then
            logger.info("tokindle: reading outcomes not sent:", res.outcomes.kind)
        end
    end
    save()
    pcall(jr.clear)

    if recovered > 0 then
        Shared.meta_seen = nil -- the child stopped before its Calibre step; redo it next time
    elseif tonumber(res.meta_mtime) then
        Shared.meta_seen = tonumber(res.meta_mtime)
    end
    if res.meta_skipped then
        logger.info("tokindle: Calibre metadata not updated:", res.meta_skipped)
    end
    if (tonumber(res.invalid) or 0) > 0 then
        logger.warn("tokindle:", res.invalid, "inbox items could not be read (plugin too old?)")
    end

    if actions.new_books > 0 then
        local folder = resolveFolder(false)
        pcall(refreshFileBrowser, folder)
        announceBooks(actions.delivered)
    end
    remindUnread(unread.reminded or 0)

    if actions.unpaired then
        notify(_("This device was unpaired"))
    elseif actions.paused then
        if manual or prev_kind ~= "paused" then
            notify(_("Paused: your plan allows one device. Choose it at tokindle.in."))
        end
    elseif actions.message then
        -- Automatic checks stay quiet about passing network trouble (it shows
        -- in Status); they speak up once for problems the user can fix.
        local loud = actions.message_kind == "tls" or actions.message_kind == "no_space"
            or actions.message_kind == "write_failed" or actions.message_kind == "repair"
        if manual or (loud and actions.message_kind ~= prev_kind) then
            notify(_(actions.message))
        end
    elseif manual and actions.new_books == 0 and res.status ~= "next_refused" then
        if res.status == "offline" then
            notify(_("No internet connection."), 3)
        else
            notify(_("No new books."), 3)
        end
    end
    Shared.reschedule(false, res.status == "next_refused")
    if res.status == "next_refused" and manual and not Shared.suspended then
        -- Check now gets its answer with the old token, at once
        Shared.startPull(true, true)
        if bg.name() == "pull" then
            return
        end
    end
    -- devices paired before 0.1.13 are asked once about sharing outcomes
    if res.status == "ok" and st.token and st.share_outcomes == nil then
        Shared.queueShareOffer(7)
    end
    -- the daily update check rides on a successful inbox check (Wi-Fi is up)
    if res.status == "ok" and st.update_auto and update.due(st, os.time()) and not Shared.update_installed then
        UIManager:unschedule(Shared.onUpdateCheck)
        UIManager:scheduleIn(4, Shared.onUpdateCheck)
    end
    local menu = Shared.pull_menu
    Shared.pull_menu = nil
    refreshMenu(menu)
    if res.status == "ok" and res.rotate == true then
        Shared.rotateToken()
    end
end

--- Starts a pull. manual = true for Check now. again = true: the same Check
-- now goes on, without a second notice.
function Shared.startPull(manual, again)
    local st = getState()
    if not st.token then
        if manual then
            notify(_("Pair this device first."))
        end
        return
    end
    if bg.busy() then
        if manual then
            notify(_("A check is already running."), 3)
        end
        return
    end
    local now = os.time()
    if not manual then
        if Shared.suspended or not st.auto_check then return end
        if not schedule.can_auto(st.sched, now) then return end
        if batteryLow() then return end
        if not wifiLooksUp() then return end
    end
    local folder, ferr = resolveFolder(true)
    if not folder then
        if manual then
            notify(ferr)
        end
        return
    end
    schedule.started(st.sched, now)
    save()

    local token = rotate.token(st)
    if token ~= st.token and not nextTokenSaved() then
        token = st.token -- a restart would not know the new one: do not use it up
    end
    local snap = {
        token = token,
        base = apibase.current(st),
        candidate = st.api_base_candidate,
        folder = folder,
        delivered = outcome.delivered_ids(st),
        owned = outcome.owned_paths(st),
        cafile = caFile(),
        hb_path = hbPath(),
        parts_path = settingsDir() .. "/tokindle_parts.json",
        journal_path = journalPath(),
        dl_flag = dlFlagPath(),
        skip = itemfail.skip_map(st.item_fail or {}, now),
        max_pages = schedule.pages_allowed(st.sched, now, manual),
        calibre = calibreSnap(st),
        -- reading outcomes (reading.lua): today's send, if the reader said yes
        outcomes = reading_outcomes.due(st, now, os.date) and { records = st.delivered or {} } or nil,
    }
    fsio.remove(snap.dl_flag)
    local hold_tried = false
    local ok, err = bg.start({
        name = "pull",
        task = function() return childPull(snap) end,
        on_done = function(res) onPullDone(res, manual, token) end,
        -- once the child starts receiving a book: hold the device awake
        -- (once per pull; released when the pull ends or after the cap)
        on_poll = function()
            if Shared.suspended then
                -- never keep a hold across a suspend (review I-2)
                if Shared.awake and Shared.awake.held then
                    releaseAwake()
                end
                return
            end
            if not hold_tried and fsio.exists(snap.dl_flag) then
                hold_tried = true
                if not keepAwake().hold() then
                    logger.info("tokindle: battery low; not keeping the device awake")
                end
            end
        end,
        hb_path = snap.hb_path,
        idle_timeout = 300,
        hard_timeout = 3 * 3600,
        poll = 2,
    })
    if not ok then
        logger.warn("tokindle: could not start a check:", err)
        if manual then
            notify(_("Could not start a check."))
        end
        return
    end
    if manual and not again then
        notify(_("Checking toKindle Inbox…"), 2)
    end
end

--- After a crash or exit mid-pull: apply what the journal holds.
Shared.recoverJournal = safe("journal", function()
    if bg.busy() then
        return
    end
    local ok, entries = pcall(journal.new(fsio, codec, journalPath()).load)
    if ok and #entries > 0 then
        -- a rotation starts only after the journal was cleared, so these
        -- books came with the token that is in use now
        onPullDone({ status = "aborted" }, false, rotate.token(getState()))
    end
end)

Shared.onTimer = safe("timer", function()
    Shared.timer_due = nil
    Shared.startPull(false)
    Shared.reschedule()
end)

-- Wake checks: the first at +10 s (onResume); if Wi-Fi is not back yet,
-- again at +25 s and +45 s. Cheap checks only until Wi-Fi is up.
local RESUME_RETRY = { 15, 20 }

Shared.onResumeCheck = safe("resume", function()
    local st = getState()
    if not st.token or not st.auto_check or Shared.suspended then
        return
    end
    local tries = Shared.resume_tries or 0
    if not wifiLooksUp() and tries < #RESUME_RETRY then
        Shared.resume_tries = tries + 1
        UIManager:scheduleIn(RESUME_RETRY[tries + 1], Shared.onResumeCheck)
        return
    end
    Shared.startPull(false)
end)

Shared.onNetworkCheck = safe("network", function()
    Shared.startPull(false)
    -- Wi-Fi is back: a slowed timer returns to 90 s, also after a refused check
    if Shared.timer_slow then
        Shared.reschedule()
    end
end)

---------------------------------------------------------------- updates

local function updateZipPath()
    return settingsDir() .. "/tokindle_update.zip"
end

local function restartText(version)
    return T(_("toKindle %1 is installed. Restart KOReader now?"), version)
end

local function startUpdateJob(what, extra, on_done)
    local snap = { what = what, cafile = caFile(), hb_path = hbPath() }
    for k, v in pairs(extra or {}) do
        snap[k] = v
    end
    local install = what == "install"
    return bg.start({
        name = "update_" .. what,
        task = function() return childUpdate(snap) end,
        on_done = on_done,
        -- an install holds the device awake while not suspended (the swap
        -- should not be cut by a sleep); never across a suspend
        on_poll = install and function()
            if Shared.suspended then
                if Shared.awake and Shared.awake.held then
                    releaseAwake()
                end
                snap.hold_tried = false -- hold again after the wake
                return
            end
            if not (Shared.awake and Shared.awake.held) and not snap.hold_tried then
                snap.hold_tried = true
                keepAwake().hold()
            end
        end or nil,
        hb_path = snap.hb_path,
        idle_timeout = install and 120 or 60,
        hard_timeout = install and 900 or 90,
        poll = 1,
    })
end

local function updateLockPath()
    return settingsDir() .. "/tokindle_update.lock"
end

--- An install child (maybe from before a KOReader restart) is working.
local function installRunning()
    return update.lock_fresh(fsio.read(updateLockPath(), 64), os.time())
end

-- What the owner is told when an install did not finish (review M6).
local function failedText(res)
    local kind = res.kind or res.status
    if kind == "digest" or kind == "zip" or kind == "verify" or kind == "size" then
        return T(_("The update file did not pass its checks, so it was not installed. toKindle %1 keeps working."),
            VERSION)
    elseif kind == "tls" then
        return _(outcome.MESSAGES.tls)
    elseif kind == "unzip" then
        return T(_("This KOReader cannot unpack the update. toKindle %1 keeps working. Install it from the release zip."),
            VERSION)
    end
    return T(_("The update was not installed. toKindle %1 keeps working. Try again later."), VERSION)
end

local function onUpdateInstalled(res, rel)
    releaseAwake()
    fsio.remove(updateZipPath())
    -- the child has ended (or was stopped): its lock is no longer true
    fsio.remove(updateLockPath())
    local menu = Shared.update_menu
    Shared.update_menu = nil
    local st = getState()
    local version = res.status == "ok" and res.version or nil
    if not version then
        logger.warn("tokindle: update not installed:", res.kind or res.status, res.error)
        if res.kind == "withdrawn" then
            -- pulled or replaced on GitHub since the check: forget it
            st.update_available = nil
            save()
            refreshMenu(menu)
            notify(T(_("That update is no longer offered. toKindle %1 keeps working."), VERSION))
            return
        end
        -- a stopped child may have left the folders half swapped: put the
        -- running version back, or keep the new one if the swap went through
        local ok, state = pcall(update.after_failure, updateFs(), Shared.plugin_path, rel.version, VERSION)
        if not ok then
            logger.warn("tokindle: update clean-up failed:", state)
            state = "kept"
        end
        if state == "installed" then
            version = rel.version
        elseif state == "missing" then
            refreshMenu(menu)
            notify(_("The update failed and toKindle could not put itself back. Install it again from the release zip."))
            return
        else
            refreshMenu(menu)
            notify(failedText(res))
            return
        end
    end
    Shared.update_installed = version
    st.update_available = nil
    st.update_snooze = nil
    save()
    refreshMenu(menu)
    UIManager:askForRestart(restartText(version))
end

--- Downloads and installs the stored newer release (one tap).
function Shared.installUpdate()
    if Shared.update_installed then
        UIManager:askForRestart(restartText(Shared.update_installed))
        return
    end
    local rel = update.available(getState(), VERSION)
    if not rel then
        notify(_("No update to install."), 3)
        return
    end
    -- no update while a book is downloading (or any other job runs)
    local function busy()
        if bg.busy() then
            notify(bg.name() == "pull" and _("A check for books is running. Try the update again when it ends.")
                or _("Busy, try again in a moment."), 3)
            return true
        end
    end
    if busy() then
        return
    end
    if installRunning() then
        notify(_("An update is still being installed. Try again in a few minutes."), 3)
        return
    end
    local NetworkMgr = require("ui/network/manager")
    NetworkMgr:runWhenOnline(safe("update online", function()
        if busy() then
            return
        end
        local ok = startUpdateJob("install",
            { release = rel, live = Shared.plugin_path, zip_path = updateZipPath(), lock_path = updateLockPath() },
            safe("update result", function(res) onUpdateInstalled(res, rel) end))
        if ok then
            getState().update_ask = nil -- answered from the menu
            save()
            notify(_("Downloading the update…"), 2)
        else
            notify(_("Busy, try again in a moment."), 3)
        end
    end))
end

local function offerUpdate(rel)
    getState().update_ask = nil
    save()
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = T(_("toKindle %1 is available (you have %2). Update now?"), rel.version, VERSION),
        ok_text = _("Update"),
        cancel_text = _("Not now"),
        -- a tap meant for the page must not answer the box (review I4)
        flush_events_on_show = true,
        ok_callback = safe("update now", function()
            Shared.installUpdate()
        end),
        -- also runs when the box is tapped away
        cancel_callback = safe("update not now", function()
            update.snooze(getState(), rel.version, os.time())
            save()
        end),
    })
end

--- The box that a notification stood in for while a book was open
-- (st.update_ask). Runs shortly after the file browser is back.
Shared.offerAfterBook = safe("offer after book", function()
    -- another book, or sleep, came first: the next return here asks
    if not getState().update_ask or reading() or Shared.suspended then return end
    if bg.busy() then
        -- "Update" could only answer "Busy" now
        Shared.queueOffer(30)
        return
    end
    local st = getState()
    local rel = update.available(st, VERSION)
    if rel and not Shared.update_installed and update.should_offer(st, rel.version, os.time()) then
        offerUpdate(rel)
    else
        st.update_ask = nil
        save()
    end
end)

function Shared.queueOffer(seconds)
    UIManager:unschedule(Shared.offerAfterBook)
    if getState().update_ask and not reading() then
        UIManager:scheduleIn(seconds, Shared.offerAfterBook)
    end
end

local function onUpdateChecked(res, manual)
    local menu = Shared.update_menu
    Shared.update_menu = nil
    if res.status ~= "ok" then
        logger.info("tokindle: update check failed:", res.status, res.error)
        if manual then
            notify(res.status == "tls" and _(outcome.MESSAGES.tls)
                or _("Could not check for updates. Try again later."))
        end
        refreshMenu(menu)
        return
    end
    if res.note then
        logger.info("tokindle: latest release not offered:", res.note)
    end
    local st = getState()
    local now = os.time()
    update.record_check(st, res.release, VERSION, now)
    save()
    refreshMenu(menu)
    local rel = update.available(st, VERSION)
    if rel then
        -- an automatic check that ends while the device is going to sleep
        -- records the release; the menu shows it, and the box waits
        if manual then
            offerUpdate(rel)
        elseif not Shared.suspended and update.should_offer(st, rel.version, now) then
            if reading() then
                -- no box over the page: say it, and ask once the book is closed
                st.update_ask = true
                save()
                notifyQuietly(T(_("toKindle %1 is available"), rel.version))
            else
                offerUpdate(rel)
            end
        end
    elseif manual then
        notify(T(_("toKindle is up to date (version %1)."), VERSION), 3)
    end
end

--- Asks GitHub for the latest release. manual = true from the menu.
function Shared.checkUpdates(manual)
    if Shared.update_installed then
        if manual then
            UIManager:askForRestart(restartText(Shared.update_installed))
        end
        return
    end
    local st = getState()
    local now = os.time()
    if not manual then
        if Shared.suspended or not st.update_auto or not update.due(st, now) then return end
        if not wifiLooksUp() then return end
    end
    if bg.busy() then
        if manual then
            notify(_("Busy, try again in a moment."), 3)
        end
        return
    end
    -- counted at the start, so a failing check is not retried all day
    st.update_checked = now
    save()
    local ok = startUpdateJob("check", nil, safe("update check result", function(res)
        onUpdateChecked(res, manual)
    end))
    if manual then
        if ok then
            notify(_("Checking for updates…"), 2)
        else
            notify(_("Busy, try again in a moment."), 3)
        end
    end
end

Shared.onUpdateCheck = safe("update check", function()
    Shared.checkUpdates(false)
end)

--- Once per program start: leftovers of an install that crashed.
local function recoverUpdate()
    if Shared.update_recovered or bg.busy() then
        return
    end
    Shared.update_recovered = true
    -- an install child from before a KOReader restart may still be working
    -- (review I3): leave its files alone while its lock is fresh
    local lock = fsio.read(updateLockPath(), 64)
    local r = update.startup_cleanup(updateFs(), Shared.plugin_path, lock, os.time())
    if r.skipped then
        logger.info("tokindle: an update is still being installed; no clean-up now")
        return
    end
    fsio.remove(updateLockPath())
    fsio.remove(updateZipPath())
    if r.restored or r.removed_new or r.removed_old then
        logger.info("tokindle: cleaned up after an earlier update:", r.restored and "restored" or "",
            r.removed_new and "removed the new copy" or "", r.removed_old and "removed the old copy" or "")
    end
end

---------------------------------------------------------------- pairing

-- Close the QR popup of a pairing, if one is open, and forget it.
local function closeQR(p)
    if p and p.qr then
        local qr = p.qr
        p.qr = nil
        UIManager:close(qr)
    end
end

local function stopPairing()
    local p = Shared.pairing
    local menu = Shared.menu
    Shared.pairing = nil
    Shared.menu = nil
    UIManager:unschedule(Shared.pairPoll)
    closeQR(p)
    if p and p.dialog then
        p.done = true
        UIManager:close(p.dialog)
    end
    -- success, failure, expiry or cancel: the open menu follows the new state
    refreshMenu(menu)
end

local function startCall(what, snap_extra, on_done)
    local st = getState()
    local snap = {
        base = apibase.current(st),
        cafile = caFile(),
        hb_path = hbPath(),
    }
    for k, v in pairs(snap_extra or {}) do
        snap[k] = v
    end
    return bg.start({
        name = what,
        task = function() return childCall(snap, what) end,
        on_done = on_done,
        hb_path = snap.hb_path,
        idle_timeout = 60,
        hard_timeout = 90,
        poll = 1,
    })
end

--- After a check whose answer said that the token is due: asks for a new one
-- (rotate.lua). Nothing is shown; whatever fails is tried again another day.
function Shared.rotateToken()
    local st = getState()
    local now = os.time()
    if not st.token or st.token_next or Shared.suspended or not rotate.due(st, now) then
        return
    end
    -- counted at the start, so a failing ask is not repeated all day
    st.rotate_asked = now
    save()
    local asked = rotate.token(st)
    startCall("rotate", { token = asked }, safe("token rotation", function(res)
        local cur = getState()
        if not rotate.store(cur, res, asked) then
            logger.info("tokindle: no new token:", res.kind or res.status)
            return
        end
        save()
        if not nextTokenSaved() then
            logger.warn("tokindle: the new token could not be saved; the old one stays")
            cur.token_next = nil
            save()
        end
    end))
end

--- Stops a check or a token rotation (before sleep, Unpair or Pair again).
local function stopTokenJobs()
    if bg.name() == "pull" or bg.name() == "rotate" then
        bg.cancel("aborted")
    end
end

---------------------------------------------------------------- sharing

local SHARE_TEXT = _("Share what you read with toKindle?\n\nIf you say yes, once a day this e-reader works out what happened to each book toKindle sent it (read, skimmed, stopped, not opened or removed) and sends just that and the day. Your pages, highlights, notes and reading times stay here.\n\nYou'll see it next to each book on tokindle.in. Change it any time in Tools > toKindle > Settings.")

--- Asks once whether to share reading outcomes (reading.lua). `lead` is a
-- line shown above the question (the pairing notice).
local function askShare(lead)
    Shared.share_offered = true
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = (lead and (lead .. "\n\n") or "") .. SHARE_TEXT,
        ok_text = _("Share"),
        cancel_text = _("Don't share"),
        flush_events_on_show = true,
        ok_callback = safe("share yes", function()
            local st = getState()
            st.share_outcomes = true
            st.outcomes_day = nil
            st.outcomes_retry_at = nil
            save()
        end),
        -- also runs when the box is tapped away: asked once, the answer is no
        cancel_callback = safe("share no", function()
            local st = getState()
            if st.share_outcomes == nil then
                st.share_outcomes = false
                save()
            end
        end),
    })
end

Shared.offerShare = safe("offer share", function()
    local st = getState()
    if not st.token or st.share_outcomes ~= nil or Shared.share_offered then return end
    if reading() or Shared.suspended or Shared.pairing then
        return -- the next good check outside a book asks
    end
    if Shared.arrived or bg.busy() then
        -- the new-books box is still up, or a check runs: ask a bit later
        Shared.queueShareOffer(30)
        return
    end
    askShare(nil)
end)

function Shared.queueShareOffer(seconds)
    if Shared.share_offered then return end
    UIManager:unschedule(Shared.offerShare)
    UIManager:scheduleIn(seconds, Shared.offerShare)
end

local function pairingFailed(res)
    if res.kind == "tls" then
        return _(outcome.MESSAGES.tls)
    elseif res.kind == "offline" then
        return _("No internet connection.")
    elseif res.kind == "rate_limited" then
        return _("Too many pairing attempts. Try again later.")
    end
    return _("Could not reach toKindle. Try again later.")
end

Shared.pairPoll = safe("pair poll", function()
    local p = Shared.pairing
    if not p or p.done then
        return
    end
    if os.time() > p.expires_at then
        stopPairing()
        notify(_("The pairing code expired. Start again."))
        return
    end
    if bg.busy() then
        UIManager:scheduleIn(p.interval, Shared.pairPoll)
        return
    end
    local ok = startCall("pair_poll", { device_code = p.device_code }, safe("pair poll result", function(res)
        local approved = res.kind == "ok" and res.state == "approved"
        if Shared.pairing ~= p or p.done then
            -- Stopped meanwhile (Cancel, suspend). A token that was already
            -- issued is still kept, unless a newer pairing runs: the server
            -- hands it out only once, and dropping it leaves a device on
            -- the account that holds a seat.
            if not (approved and Shared.pairing == nil) then
                return
            end
        end
        if approved then
            local st = getState()
            st.token = res.token
            st.token_next = nil
            st.api_base_candidate = res.api_base and apibase.consider(st, res.api_base) or nil
            st.last_error, st.last_error_kind = nil, nil
            st.auth_fail = 0
            st.sched = schedule.new()
            save()
            local late = p.done
            stopPairing()
            if late then
                refreshMenu(p.menu) -- stopPairing found no menu: Cancel cleared it
            end
            if st.share_outcomes == nil then
                askShare(_("This device is paired. New books will arrive in the delivery folder."))
            else
                notify(_("This device is paired. New books will arrive in the delivery folder."))
            end
            Shared.reschedule()
            UIManager:unschedule(Shared.onResumeCheck)
            UIManager:scheduleIn(5, Shared.onResumeCheck)
            return
        end
        if res.kind == "ok" and (res.state == "denied" or res.state == "expired") then
            stopPairing()
            notify(res.state == "denied"
                and _("Pairing refused: device limit reached or denied on the website.")
                or _("The pairing code expired. Start again."))
            return
        end
        if res.kind == "tls" then
            stopPairing()
            notify(pairingFailed(res))
            return
        end
        if res.kind == "ok" and res.state == "slow_down" then
            p.interval = math.max(p.interval + 5, tonumber(res.interval) or 0)
        end
        -- authorization_pending, slow_down, or a passing network error: keep polling
        UIManager:scheduleIn(p.interval, Shared.pairPoll)
    end))
    if not ok then
        UIManager:scheduleIn(p.interval, Shared.pairPoll)
    end
end)

local function showPairingDialog(res)
    local ButtonDialog = require("ui/widget/buttondialog")
    local code = res.user_code:sub(1, 3) .. " " .. res.user_code:sub(4, 6)
    local shown_url = res.verify_url:gsub("%?.*$", "")
    local p = {
        device_code = res.device_code,
        interval = math.max(res.interval, 3),
        expires_at = os.time() + math.min(res.expires_in, 900),
        url = res.verify_url,
        menu = Shared.menu, -- kept for a token that arrives after Cancel
    }
    local dialog
    dialog = ButtonDialog:new{
        title = T(_("On your phone or computer, open\n%1\nand enter this code:\n\n%2\n\nOnly approve if this exact code is shown here."),
            shown_url, code),
        title_align = "center",
        buttons = {
            {
                {
                    text = _("Show QR code"),
                    callback = safe("qr", function()
                        local QRMessage = require("ui/widget/qrmessage")
                        if p.qr or Shared.pairing ~= p then
                            return
                        end
                        p.qr = QRMessage:new{
                            text = p.url,
                            width = Device.screen:getWidth(),
                            height = Device.screen:getHeight(),
                            _sui_keep_homescreen = true, -- SimpleUI: no Home flash
                            -- tapping the QR closes it: let it be shown again
                            dismiss_callback = function() p.qr = nil end,
                        }
                        UIManager:show(p.qr)
                    end),
                },
                {
                    text = _("Cancel"),
                    callback = safe("cancel pairing", function()
                        stopPairing()
                    end),
                },
            },
        },
        tap_close_callback = function()
            if Shared.pairing == p then
                p.done = true
                Shared.pairing = nil
                local menu = Shared.menu
                Shared.menu = nil
                closeQR(p)
                refreshMenu(menu)
                UIManager:unschedule(Shared.pairPoll)
            end
        end,
    }
    p.dialog = dialog
    Shared.pairing = p
    UIManager:show(dialog)
    UIManager:scheduleIn(p.interval, Shared.pairPoll)
end

-- Pairing ended without a dialog: redraw the menu that started it and let go.
local function dropMenu()
    local menu = Shared.menu
    Shared.menu = nil
    refreshMenu(menu)
end

local function startPairing()
    if Shared.pairing then
        return
    end
    if bg.busy() then
        notify(_("Busy, try again in a moment."), 3)
        dropMenu()
        return
    end
    local who = devicename.identify(Device)
    local ok = startCall("pair_start", { name = who.name, model = who.model }, safe("pair start result", function(res)
        if res.kind ~= "ok" then
            notify(pairingFailed(res))
            dropMenu()
            return
        end
        showPairingDialog(res)
    end))
    if ok then
        notify(_("Connecting…"), 2)
    else
        notify(_("Busy, try again in a moment."), 3)
        dropMenu()
    end
end

--- Unpair: POST /v1/token/revoke with the old token, in the background.
-- `tokens` (rotate.tokens): the second is tried if the server does not know
-- the first, or cancelled it earlier (a token_next left over from an older
-- pairing): the device is retired only by the token of this pairing.
-- Best effort: only when Wi-Fi is already up (never turns it on), a few
-- tries while another job finishes, and nothing is shown to the user.
-- `after(res)`, if given, runs once at the end whatever happened: res is
-- the child's result, or { kind = "not_run" } when no call was made.
function Shared.revokeToken(tokens, base, tries, after)
    local function finish(res)
        if after then
            after(res or { kind = "not_run" })
        end
    end
    if not wifiLooksUp() then
        finish()
        return
    end
    local ok = startCall("revoke", { token = tokens[1], base = base }, safe("revoke result", function(res)
        if tokens[2] and (res.already or res.error == "invalid_token") then
            Shared.revokeToken({ tokens[2] }, base, 0, after)
            return
        end
        if res.kind ~= "ok" then
            logger.info("tokindle: token revoke did not go through:", res.kind)
        end
        finish(res)
    end))
    if not ok then
        if tries < 5 then
            UIManager:scheduleIn(2, function()
                safe("revoke retry", Shared.revokeToken)(tokens, base, tries + 1, after)
            end)
        else
            finish()
        end
    end
end

--- "Pair it again": revoke the current token first (best effort), so its
-- seat is free for the new pairing (a free plan has one), then start.
-- The local pairing is forgotten only when the server confirmed the
-- revoke; after a failed call the old pairing keeps working.
local function repair()
    local st = getState()
    if not st.token then
        startPairing()
        return
    end
    if Shared.pairing then
        return
    end
    stopTokenJobs()
    local token, base = rotate.token(st), apibase.current(st)
    Shared.revokeToken(rotate.tokens(st), base, 0, safe("re-pair revoked", function(res)
        local cur = getState()
        if res.kind == "ok" and rotate.token(cur) == token then
            settings.unpair(cur)
            save()
            Shared.reschedule()
            refreshMenu(Shared.menu) -- unpaired now, even if pairing fails next
        end
        startPairing()
    end))
end

---------------------------------------------------------------- menu

local function statusText()
    local st = getState()
    local function when(t)
        return t and os.date("%Y-%m-%d %H:%M", t) or _("never")
    end
    local lines = {
        st.token and _("Paired: yes") or _("Paired: no"),
        T(_("Server: %1"), apibase.current(st)),
        T(_("Last check: %1"), when(st.last_check)),
        T(_("Last success: %1"), when(st.last_ok)),
        T(_("Waiting on the server: %1"), tostring(st.waiting or 0) .. (st.waiting_more and "+" or "")),
        T(_("Delivery folder: %1"), folderLabel()),
        T(_("Automatic checks: %1"), not st.auto_check and _("off")
            or st.interval_min == settings.FAST_INTERVAL and _("every 90 seconds")
            or st.interval_min == 60 and _("every hour")
            or T(_("every %1 min"), st.interval_min)),
    }
    local held, next_try = itemfail.held(st.item_fail or {}, os.time())
    if held > 0 then
        lines[#lines + 1] = T(N_("1 book held back after a failed check; next try %2",
            "%1 books held back after a failed check; next try %2", held), held, when(next_try))
    end
    if (st.invalid or 0) > 0 then
        lines[#lines + 1] = T(N_("1 book could not be read (update the plugin)",
            "%1 books could not be read (update the plugin)", st.invalid), st.invalid)
    end
    if bg.busy() then
        -- books saved so far in this check (from the journal; load review M3)
        local ok_j, entries = pcall(journal.new(fsio, codec, journalPath()).load)
        local n = ok_j and #entries or 0
        if bg.name() == "pull" and n > 0 then
            lines[#lines + 1] = T(N_("A check is running now: 1 book saved so far.",
                "A check is running now: %1 books saved so far.", n), n)
        else
            lines[#lines + 1] = _("A check is running now.")
        end
    end
    if st.last_error then
        lines[#lines + 1] = T(_("Last error: %1"), _(st.last_error))
    end
    return table.concat(lines, "\n")
end

local function intervalItems()
    local labels = {
        [settings.FAST_INTERVAL] = _("Fast: every 90 seconds (uses more battery)"),
        [15] = _("Normal: every 15 minutes"),
        [60] = _("Battery saver: every hour"),
    }
    local items = {}
    for _i, m in ipairs(settings.INTERVALS) do
        items[#items + 1] = {
            text = labels[m],
            checked_func = function() return getState().interval_min == m end,
            radio = true,
            callback = safe("interval", function()
                getState().interval_min = m
                save()
                Shared.reschedule()
            end),
        }
    end
    return items
end

--- Starts pairing from a menu row. Remembers the menu only while it is
-- open; stopPairing() (end, cancel, tap-away) refreshes and forgets it.
local function pairFromMenu(touchmenu_instance, fn)
    Shared.menu = touchmenu_instance
    local NetworkMgr = require("ui/network/manager")
    NetworkMgr:runWhenOnline(safe("pair online", fn))
end

local function settingsItems()
    return {
        {
            text = _("Pair again"),
            keep_menu_open = true,
            enabled_func = function() return getState().token ~= nil end,
            callback = safe("pair again", function(touchmenu_instance)
                local ConfirmBox = require("ui/widget/confirmbox")
                UIManager:show(ConfirmBox:new{
                    text = _("This device is already paired. Pair it again?\n\nThe current pairing is removed first, so the new one can take its place on your plan. Books still waiting on the server for this device are removed; send them again after pairing."),
                    ok_text = _("Pair again"),
                    ok_callback = safe("re-pair", function()
                        pairFromMenu(touchmenu_instance, repair)
                    end),
                })
            end),
            help_text = _("Replaces this device's pairing with a new one. Use it if the pairing stopped working. The old pairing is removed first, so waiting books are removed too."),
        },
        {
            text_func = function()
                return T(_("Delivery folder: %1"), folderLabel())
            end,
            keep_menu_open = true,
            callback = safe("choose folder", function(touchmenu_instance)
                require("ui/downloadmgr"):new{
                    onConfirm = function(path)
                        getState().folder = path
                        save()
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end,
                }:chooseDir(resolveFolder(false))
            end),
        },
        {
            text = _("Use the automatic folder"),
            enabled_func = function() return getState().folder ~= nil end,
            keep_menu_open = true,
            callback = safe("auto folder", function(touchmenu_instance)
                getState().folder = nil
                save()
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end),
            help_text = _("KOReader's Calibre inbox folder if it is set; otherwise /mnt/onboard/Inbox on Kobo and the home folder elsewhere."),
        },
        {
            text = _("Check automatically"),
            checked_func = function() return getState().auto_check end,
            callback = safe("auto check", function()
                local st = getState()
                st.auto_check = not st.auto_check
                save()
                Shared.reschedule()
            end),
            help_text = _("Checks only while the device is awake and already online. It never turns Wi-Fi on by itself, and it pauses on a low battery unless charging."),
        },
        {
            text_func = function()
                local minutes = getState().interval_min
                if minutes == settings.FAST_INTERVAL then
                    return _("Check interval: Fast")
                elseif minutes == 60 then
                    return _("Check interval: Battery saver")
                end
                return _("Check interval: Normal")
            end,
            sub_item_table_func = intervalItems,
        },
        {
            text = _("Share what I read with toKindle"),
            checked_func = function() return getState().share_outcomes == true end,
            callback = safe("share outcomes", function()
                local st = getState()
                st.share_outcomes = st.share_outcomes ~= true
                st.outcomes_day = nil
                st.outcomes_retry_at = nil
                save()
            end),
            help_text = _("Once a day this e-reader works out what happened to each book toKindle sent it (read, skimmed, stopped, not opened or removed) and sends just that and the day, shown next to the book on tokindle.in. Pages, highlights, notes and reading times stay on the device."),
        },
        {
            text = _("Keep unread articles handy"),
            enabled_func = function() return getState().share_outcomes == true end,
            checked_func = function()
                local st = getState()
                return st.share_outcomes == true and st.bring_back ~= false
            end,
            callback = safe("bring back", function()
                local st = getState()
                st.bring_back = st.bring_back == false
                save()
            end),
            help_text = T(_("Articles you haven't opened a week after they arrived go in the \"%1\" collection, and you get one reminder about them. Once you finish one, or leave it half read for a week, it comes out again. Works while \"Share what I read with toKindle\" is on."), reading_outcomes.UNREAD_COLLECTION),
            separator = true,
        },
        {
            text = _("Check for updates"),
            keep_menu_open = true,
            callback = safe("check updates", function(touchmenu_instance)
                local NetworkMgr = require("ui/network/manager")
                NetworkMgr:runWhenOnline(safe("check updates online", function()
                    Shared.update_menu = touchmenu_instance
                    Shared.checkUpdates(true)
                    if bg.name() ~= "update_check" then
                        Shared.update_menu = nil
                    end
                end))
            end),
            help_text = T(_("Looks for a newer toKindle on GitHub now. This is version %1. Nothing is installed without your tap."), VERSION),
        },
        {
            text = _("Check for updates automatically"),
            checked_func = function() return getState().update_auto end,
            callback = safe("auto update check", function()
                local st = getState()
                st.update_auto = not st.update_auto
                save()
            end),
            help_text = _("At most once a day, right after a successful check for books. A new version is offered, never installed without your tap."),
        },
    }
end

--- The "Update to X.Y.Z" row while a newer version is known; after an
-- install, a row to restart.
local function updateItem()
    if Shared.update_installed then
        return {
            text = T(_("Restart to finish the update to %1"), Shared.update_installed),
            keep_menu_open = true,
            callback = safe("restart for update", function()
                UIManager:askForRestart(restartText(Shared.update_installed))
            end),
            help_text = _("The new version is in place. It runs after KOReader restarts."),
        }
    end
    local rel = update.available(getState(), VERSION)
    if not rel then
        return nil
    end
    return {
        text = T(_("Update to %1"), rel.version),
        keep_menu_open = true,
        callback = safe("update menu", function(touchmenu_instance)
            Shared.update_menu = touchmenu_instance
            Shared.installUpdate()
            if bg.name() ~= "update_install" then
                Shared.update_menu = nil
            end
        end),
        help_text = T(_("Downloads toKindle %1 from GitHub, checks it and installs it. This is version %2. If anything fails, this version keeps working."), rel.version, VERSION),
    }
end

local function statusLine()
    local st = getState()
    if not st.token then
        return _("Inbox: not paired")
    end
    if st.last_error then
        return _("Inbox: paired, see details")
    end
    if st.last_check then
        local fmt = os.date("%Y-%m-%d", st.last_check) == os.date("%Y-%m-%d")
            and "%H:%M" or "%Y-%m-%d %H:%M"
        return T(_("Inbox: paired, last check %1"), os.date(fmt, st.last_check))
    end
    return _("Inbox: paired, no check yet")
end

local function unpairDevice(touchmenu_instance)
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = _("Unpair this device? Books already delivered stay on the device. Books still waiting on the server for this device are removed. If this device is offline, also remove it at tokindle.in."),
        ok_text = _("Unpair"),
        ok_callback = safe("unpair ok", function()
            stopTokenJobs()
            local st = getState()
            -- retire the token on the server too (best effort, background)
            if st.token then
                Shared.revokeToken(rotate.tokens(st), apibase.current(st), 0, safe("unpair revoke", function(res)
                    if res.kind ~= "ok" then
                        -- offline or the call failed: the server still
                        -- holds the device, its seat and its books
                        notify(_("toKindle could not be reached. Remove this device at tokindle.in too, so its seat is freed and its waiting books are removed."))
                    end
                end))
            end
            settings.unpair(st)
            save()
            Shared.reschedule()
            refreshMenu(touchmenu_instance)
            notify(_("This device is no longer paired."), 3)
        end),
    })
end

--- "Check now": from the menu (which is redrawn afterwards), a gesture or a
-- SimpleUI button.
function Shared.checkNow(touchmenu_instance)
    if not getState().token then
        Shared.startPull(true) -- says to pair first; no Wi-Fi prompt for that
        return
    end
    local NetworkMgr = require("ui/network/manager")
    -- the only path that may ask to turn Wi-Fi on (spec section 11)
    NetworkMgr:runWhenOnline(safe("check now online", function()
        -- set only once the check really runs, so a declined
        -- Wi-Fi prompt leaves nothing behind
        Shared.pull_menu = touchmenu_instance
        Shared.startPull(true)
        if bg.name() ~= "pull" then
            -- nothing started (error shown): no completion will come
            local menu = Shared.pull_menu
            Shared.pull_menu = nil
            refreshMenu(menu)
        end
    end))
end

local function inboxItems()
    local items = {
        {
            text_func = statusLine,
            keep_menu_open = true,
            separator = true,
            callback = safe("status", function()
                notify(statusText())
            end),
            help_text = _("Shows when this device last checked for books. Tap for the full details: server, books waiting, delivery folder and the last error."),
        },
        {
            text = _("Check now"),
            keep_menu_open = true,
            enabled_func = function() return getState().token ~= nil end,
            callback = safe("check now", function(touchmenu_instance)
                Shared.checkNow(touchmenu_instance)
            end),
            help_text_func = function()
                local st = getState()
                if st.auto_check then
                    if st.interval_min == settings.FAST_INTERVAL then
                        return _("Asks the server for new books now. Automatic checks also run every 90 seconds while the device is awake.")
                    elseif st.interval_min == 60 then
                        return _("Asks the server for new books now. Automatic checks also run every hour while the device is awake.")
                    end
                    return T(_("Asks the server for new books now. Automatic checks also run every %1 minutes while the device is awake."), st.interval_min)
                end
                return _("Asks the server for new books now. Automatic checks are off, so this is the way to get them.")
            end,
        },
        {
            text_func = function()
                return getState().token and _("Unpair") or _("Pair this device")
            end,
            keep_menu_open = true,
            callback = safe("pair or unpair", function(touchmenu_instance)
                if getState().token then
                    unpairDevice(touchmenu_instance)
                else
                    pairFromMenu(touchmenu_instance, startPairing)
                end
            end),
            help_text_func = function()
                if getState().token then
                    return _("Stops this device receiving books. Use it before selling or giving the device away. Books already delivered stay; books still waiting on the server for it are removed.")
                end
                return _("Links this device to your toKindle account with a short code you approve on your phone or computer. Do this once, before the first check.")
            end,
        },
        {
            text_func = function()
                local st = getState()
                if st.auto_check then
                    if st.interval_min == settings.FAST_INTERVAL then
                        return _("Settings: every 90 seconds")
                    elseif st.interval_min == 60 then
                        return _("Settings: every hour")
                    end
                    return T(_("Settings: every %1 min"), st.interval_min)
                end
                return _("Settings: automatic checks off")
            end,
            sub_item_table_func = settingsItems,
            help_text = _("Delivery folder, automatic checks, how often they run, and updates."),
        },
    }
    local upd = updateItem()
    if upd then
        table.insert(items, 2, upd)
    end
    return items
end

---------------------------------------------------------------- plugin

Plugin = WidgetContainer:extend{
    name = "tokindle",
    is_doc_only = false,
}

local SHORTCUT = "tokindle_check_inbox"

--- SimpleUI's panel that swipes down from the top: its button ids, at most 6.
local function addToSimpleUIPanel(id)
    local store = package.loaded["infra/sui_store"]
    if not (store and store.saveSetting) then return end
    local slots = store:readSetting("simpleui_qs_bar_slots")
    slots = type(slots) == "table" and slots or {}
    if #slots >= 6 then return end -- full: the user picks what goes there
    slots[#slots + 1] = id
    store:saveSetting("simpleui_qs_bar_slots", slots)
end

--- 0.1.9 called the button "Inbox" and marked it added with `true`. Renames it
-- once, unless the user has given it another name.
local function renameSimpleUIButton(QA, st)
    for _i, id in ipairs(QA.getCustomQAList()) do
        local c = QA.getCustomQAConfig(id)
        if c.plugin_key == "tokindle" and c.label == _("Inbox") then
            QA.saveCustomQAConfig(id, _("Sync"), c.path, c.collection, c.icon, c.plugin_key,
                c.plugin_method, c.dispatcher_action, c.qa_folder)
        end
    end
    st.sui_button = 2
    save()
end

--- A "Sync" button with our icon in SimpleUI, when it is installed:
-- saved like one the user made (SimpleUI forgets, at every start, buttons that
-- another plugin only registers at run time) and put in the swipe-down panel.
-- It calls the plugin directly, as an event would not reach it from SimpleUI's
-- home screen. Added once; removing it there is final.
local function addSimpleUIButton(path)
    local QA = package.loaded["features/sui_quickactions"]
    local st = getState()
    if type(QA) ~= "table" or not QA.saveCustomQAConfig then return end
    if st.sui_button == true then return renameSimpleUIButton(QA, st) end
    if st.sui_button then return end
    local list = QA.getCustomQAList()
    local mine = false
    for _, id in ipairs(list) do
        local cfg = QA.getCustomQAConfig(id)
        mine = mine or cfg.plugin_key == "tokindle" or cfg.dispatcher_action == SHORTCUT
    end
    if not mine then
        local id = QA.nextCustomQAId()
        QA.saveCustomQAConfig(id, _("Sync"), nil, nil, path .. "/icons/tokindle.png",
            "tokindle", "checkInbox")
        list[#list + 1] = id
        QA.saveCustomQAList(list)
        addToSimpleUIPanel(id)
    end
    st.sui_button = 2
    save()
end

--- Makes "check inbox" something a gesture or a button can point at.
local function registerShortcuts(path)
    require("dispatcher"):registerAction(SHORTCUT, { category = "none",
        event = "ToKindleCheckInbox", title = _("toKindle: check inbox"), general = true })
    addSimpleUIButton(path)
end

--- For buttons that call the plugin directly (a name without "on": KOReader
-- wraps those, and SimpleUI then sees no function).
function Plugin:checkInbox()
    safe("check inbox", Shared.checkNow)()
end

function Plugin:onToKindleCheckInbox()
    self:checkInbox()
    return true
end

function Plugin:init()
    local ok, err = pcall(function()
        Shared.plugin_path = self.path or Shared.plugin_path
        -- the current FileManager or ReaderUI (keep-awake finds AutoSuspend there)
        Shared.ui = self.ui
        bg.init({ ffiutil = ffiutil, UIManager = UIManager, lfs = lfs, json = codec, logger = logger })
        getState()
        self.ui.menu:registerToMainMenu(self)
        safe("shortcuts", registerShortcuts)(Shared.plugin_path or "")
        Shared.reschedule(true)
        UIManager:unschedule(Shared.recoverJournal)
        UIManager:scheduleIn(3, Shared.recoverJournal)
        Shared.queueOffer(2) -- let the file browser draw first
    end)
    if not ok then
        logger.warn("tokindle: init failed:", err)
    end
    safe("update clean-up", recoverUpdate)()
end

local function listed(order)
    for _, ids in pairs(type(order) == "table" and order or {}) do
        for _, id in ipairs(type(ids) == "table" and ids or {}) do
            if id == "tokindle" then return true end
        end
    end
    return false
end

--- Puts the entry right below Calibre in the Tools menu. KOReader shows an
-- entry it does not list after everything else, below More tools; sorting_hint
-- still does that if Calibre is not in the list. A place the user gave it in
-- their own <view>_menu_order.lua is kept.
local function placeBelowCalibre(view)
    local order = require("ui/elements/" .. view .. "_menu_order")
    if listed(order) or listed(require("ui/menusorter"):readMSSettings(view)) then
        return
    end
    for i, id in ipairs(order.tools) do
        if id == "calibre" then
            table.insert(order.tools, i + 1, "tokindle")
            return
        end
    end
end

function Plugin:addToMainMenu(menu_items)
    safe("menu place", placeBelowCalibre)("filemanager")
    safe("menu place", placeBelowCalibre)("reader")
    menu_items.tokindle = {
        text = _("toKindle"),
        sorting_hint = "tools",
        sub_item_table_func = inboxItems,
    }
end

-- Event handlers return nothing, so the events keep propagating.

function Plugin:onResume()
    safe("onResume", function()
        Shared.suspended = false
        UIManager:unschedule(Shared.onResumeCheck)
        -- give Wi-Fi a moment to come back (spec: about 10 s; retried, see above)
        Shared.resume_tries = 0
        UIManager:scheduleIn(10, Shared.onResumeCheck)
        UIManager:unschedule(Shared.recoverJournal)
        UIManager:scheduleIn(3, Shared.recoverJournal)
        Shared.queueOffer(2)
        Shared.reschedule()
    end)()
end

function Plugin:onSuspend()
    -- never hold a device that is going to sleep: first, and on its own, so
    -- an error in the steps below cannot keep the hold alive after wake-up
    Shared.suspended = true
    safe("onSuspend release", releaseAwake)()
    safe("onSuspend", function()
        unscheduleAll()
        -- an open pairing would keep forking a poll child until real
        -- suspend or code expiry; stop it (start again after wake-up)
        stopPairing()
        -- Wi-Fi goes down with the device; stop now and resume the .part later
        stopTokenJobs()
    end)()
end

function Plugin:onNetworkConnected()
    safe("onNetworkConnected", function()
        UIManager:unschedule(Shared.onNetworkCheck)
        UIManager:scheduleIn(5, Shared.onNetworkCheck)
    end)()
end

return Plugin
