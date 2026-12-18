-- Smoke test of the KOReader glue (main.lua) against stubbed KOReader modules.
-- It checks that the menu, events, pairing and a pull run end to end without
-- raising, and that the UI process never runs network code itself.

local T = _G.T
local H = require("support/helpers")

local env

local function reset_env()
    env = {
        shown = {},          -- widgets passed to UIManager:show
        scheduled = {},
        dirs = {},
        pipes = {},
        child_fns = {},
        done = {},
        settings_dir = H.tmpdir(),
        home = H.tmpdir(),
        reader_settings = {},
        online = true,
        disk = {},           -- the settings file: { main, old, mtime }
        log = {},            -- every logger line
        actions = {},        -- Dispatcher actions the plugin registered
    }
    env.dirs[env.home] = true
    env.dirs[env.settings_dir] = true
end

local function class(base)
    base = base or {}
    base.__index = base
    function base:extend(o)
        o = o or {}
        o.__index = o
        return setmetatable(o, self)
    end
    function base:new(o)
        o = o or {}
        setmetatable(o, self)
        if o.init then o:init() end
        return o
    end
    return base
end

local function deep_copy(v)
    if type(v) ~= "table" then return v end
    local c = {}
    for k, x in pairs(v) do c[k] = deep_copy(x) end
    return c
end

local function install_stubs()
    local preload = package.preload
    for _, name in ipairs({ "datastorage", "device", "ui/widget/infomessage", "luasettings", "ui/uimanager",
        "ui/widget/container/widgetcontainer", "ffi/util", "libs/libkoreader-lfs", "logger", "rapidjson",
        "gettext", "ui/network/manager", "ui/widget/buttondialog", "ui/widget/notification", "ui/widget/confirmbox", "ui/downloadmgr",
        "ui/widget/qrmessage", "apps/filemanager/filemanager", "readcollection", "main", "pluginshare", "dispatcher", "features/sui_quickactions", "infra/sui_store" }) do
        package.loaded[name] = nil
    end
    for k in pairs(package.loaded) do
        if k:match("^tokindle/") then package.loaded[k] = nil end
    end

    preload["dispatcher"] = function()
        return { registerAction = function(_, name, value) env.actions[name] = value end }
    end
    preload["datastorage"] = function()
        return {
            getSettingsDir = function() return env.settings_dir end,
            getDataDir = function() return env.settings_dir end,
        }
    end
    preload["device"] = function()
        return {
            model = "Kindle PaperWhite 5",
            home_dir = env.home,
            screen = { getWidth = function() return 1236 end, getHeight = function() return 1648 end },
            isKobo = function() return false end,
            isKindle = function() return true end,
            -- nil: a Device without the method
            canStandby = env.can_standby ~= nil and function() return env.can_standby end or nil,
            getPowerDevice = function()
                return { getCapacity = function() return env.capacity or 80 end,
                         isCharging = function() return false end,
                         resetT1Timeout = function() env.t1 = (env.t1 or 0) + 1 end }
            end,
        }
    end
    preload["ui/widget/infomessage"] = function()
        local W = class({})
        return W
    end
    preload["ui/widget/buttondialog"] = function() return class({}) end
    preload["ui/widget/notification"] = function() return class({ is_notification = true }) end
    preload["ui/widget/confirmbox"] = function() return class({}) end
    preload["ui/widget/qrmessage"] = function() return class({}) end
    preload["ui/downloadmgr"] = function()
        local D = class({})
        function D:chooseDir() env.chose_dir = true end
        return D
    end
    preload["apps/filemanager/filemanager"] = function() return { instance = nil } end
    preload["luasettings"] = function()
        return {
            open = function(_, path)
                env.settings_path = path
                -- as KOReader's LuaSettings: flush() moves a file older than
                -- 60 s to .old, writes in place and reports no error; open()
                -- falls back to .old when the file is unreadable
                local store = H.fake_store(deep_copy(env.disk.main or env.disk.old))
                function store:flush()
                    local disk = env.disk
                    if disk.main and disk.mtime < os.time() - 60 then
                        disk.old, disk.main = disk.main, nil
                    end
                    disk.main = not env.disk_full and deep_copy(self.data) or nil
                    disk.mtime = os.time()
                end
                return store
            end,
        }
    end
    preload["ui/uimanager"] = function()
        return {
            show = function(_, w) env.shown[#env.shown + 1] = w end,
            close = function(_, w) env.closed = w; env.closed_all = env.closed_all or {}; env.closed_all[w] = true end,
            preventStandby = function() env.prevent = (env.prevent or 0) + 1 end,
            allowStandby = function() env.prevent = env.prevent - 1 end,
            scheduleIn = function(_, s, f) env.scheduled[#env.scheduled + 1] = { s = s, f = f } end,
            askForRestart = function(_, msg) env.restart = msg end,
            unschedule = function(_, f)
                for i = #env.scheduled, 1, -1 do
                    if env.scheduled[i].f == f then table.remove(env.scheduled, i) end
                end
            end,
        }
    end
    preload["ui/widget/container/widgetcontainer"] = function() return class({}) end
    env.plugin_share = {}
    preload["pluginshare"] = function() return env.plugin_share end
    preload["ffi/util"] = function()
        return {
            template = function(s, ...)
                local args = { ... }
                return (s:gsub("%%(%d)", function(n) return tostring(args[tonumber(n)]) end))
            end,
            realpath = function(p) return p end,
            fsyncOpenedFile = function() return true end,
            runInSubProcess = function(fn)
                env.nfd = (env.nfd or 0) + 1
                local fd = env.nfd
                env.pipes[fd] = ""
                env.child_fns[fd] = fn
                return 5000 + fd, fd
            end,
            writeToFD = function(fd, data) env.pipes[fd] = env.pipes[fd] .. data return true end,
            isSubProcessDone = function(pid) return env.done[pid - 5000] == true end,
            getNonBlockingReadSize = function(fd) return #(env.pipes[fd] or "") end,
            readAllFromFD = function(fd) local d = env.pipes[fd]; env.pipes[fd] = nil; return d end,
            terminateSubProcess = function(pid) env.done[pid - 5000] = true end,
        }
    end
    preload["libs/libkoreader-lfs"] = function()
        -- under env.plugin_root (a real plugins folder in a temp dir) the
        -- real disk answers, so the update glue runs on real folders
        local real = H.shell_lfs()
        local function on_disk(p)
            local root = env.plugin_root
            return root and type(p) == "string" and p:sub(1, #root) == root
        end
        local stub = {
            attributes = function(path, what)
                if what == "mode" then
                    return env.dirs[path] and "directory" or (H.exists(path) and "file" or nil)
                end
                return nil
            end,
            symlinkattributes = function(path, what)
                if what == "mode" then
                    return env.dirs[path] and "directory" or (H.exists(path) and "file" or nil)
                end
                return nil
            end,
            dir = function() return function() return nil end end,
            mkdir = function(p) env.dirs[p] = true return true end,
        }
        return setmetatable({}, { __index = function(_, k)
            return function(p, ...)
                if on_disk(p) then return real[k](p, ...) end
                return stub[k](p, ...)
            end
        end })
    end
    preload["logger"] = function()
        local l = {}
        local function line(...)
            local t = {}
            for i = 1, select("#", ...) do t[i] = tostring((select(i, ...))) end
            env.log[#env.log + 1] = table.concat(t, " ")
            return env.log[#env.log]
        end
        l.warn = function(...) env.warned = line(...) end
        l.info = line
        l.dbg = line
        return l
    end
    preload["rapidjson"] = function()
        local j = H.json
        return { null = j.null, array = j.array, object = j.object, decode = j.decode, encode = j.encode }
    end
    preload["gettext"] = function()
        return setmetatable({ ngettext = function(s, p, n) return n == 1 and s or p end },
            { __call = function(_, s) return s end })
    end
    preload["ui/network/manager"] = function()
        return {
            runWhenOnline = function(_, cb) if env.online then cb() end end,
            isWifiOn = function() return not env.wifi_off end,
            isConnected = function() return true end,
            isOnline = function() return true end,
        }
    end
    _G.G_reader_settings = {
        readSetting = function(_, k) return env.reader_settings[k] end,
    }
end

--- Runs the poll timers.
local function run_polls()
    for _ = 1, 5 do
        local idx
        for i, s in ipairs(env.scheduled) do
            if s.s <= 2 then idx = i break end
        end
        if not idx then break end
        local s = table.remove(env.scheduled, idx)
        s.f()
    end
end

--- Delivers a child result for job fd and runs the poll timers.
local function finish_child(fd, result)
    env.pipes[fd] = H.json.encode(result)
    env.done[fd] = true
    run_polls()
end

local function texts()
    local out = {}
    for _, w in ipairs(env.shown) do
        out[#out + 1] = w.text or w.title or ""
    end
    return table.concat(out, "\n")
end

local function find_item(items, text)
    for _, it in ipairs(items) do
        local t = it.text or (it.text_func and it.text_func())
        if t and t:find(text, 1, true) then return it end
    end
end

--- opts.plugin_root: a temp plugins folder (real disk) holding the live
-- plugin folder; opts.before(env): runs before the plugin starts.
local function load_plugin(opts)
    opts = opts or {}
    reset_env()
    env.plugin_root = opts.plugin_root
    install_stubs()
    if opts.before then opts.before(env) end
    local Plugin = dofile("tokindle.koplugin/main.lua")
    local registered
    local path = opts.plugin_root and (opts.plugin_root .. "/tokindle.koplugin") or "tokindle.koplugin"
    local p = Plugin:new{ path = path, ui = { menu = { registerToMainMenu = function(_, x) registered = x end } } }
    T.eq(registered, p)
    local menu = {}
    p:addToMainMenu(menu)
    return p, menu
end

--- Pairs through the menu (children 1 and 2). Returns the inbox items.
local function pair(menu)
    local items = menu.tokindle.sub_item_table_func()
    find_item(items, "Pair this device").callback()
    local n = #env.child_fns
    finish_child(n, { kind = "ok", device_code = "dc", user_code = "123456",
        verify_url = "https://tokindle.in/connect?code=123456", interval = 5, expires_in = 600 })
    for i, s in ipairs(env.scheduled) do if s.s == 5 then table.remove(env.scheduled, i).f() break end end
    finish_child(#env.child_fns, { kind = "ok", state = "approved", token = "tok" })
    return menu.tokindle.sub_item_table_func()
end

--- What KOReader does when a book is opened (document set) or closed back to
-- the file browser (nil): a new plugin instance for the new view.
local function open_view(p, document)
    return getmetatable(p):new{ path = "tokindle.koplugin", ui = { document = document,
        menu = { registerToMainMenu = function() end } } }
end

--- The widget that says books arrived: it opens with a line of quotes.lua.
local function announced()
    local quotes = require("tokindle/quotes")
    for _, w in ipairs(env.shown) do
        for _, list in ipairs({ quotes.ONE, quotes.MANY }) do
            for _, q in ipairs(list) do
                if type(w.text) == "string" and w.text:find("“" .. q[1] .. "”", 1, true) == 1 then
                    return w
                end
            end
        end
    end
end

local function settings_of(items)
    return find_item(items, "Settings").sub_item_table_func()
end

local function take(seconds)
    for i, s in ipairs(env.scheduled) do
        if s.s == seconds then return table.remove(env.scheduled, i) end
    end
end

local function with_clock(offset, fn)
    local real = os.time
    os.time = function(t) if t then return real(t) end return real() + offset end
    local ok, err = pcall(fn)
    os.time = real
    assert(ok, err)
end

T.describe("main.lua (stubbed KOReader)", function()
    T.it("the menu entry sits right below Calibre, once, in both views", function()
        local names = { "ui/elements/filemanager_menu_order", "ui/elements/reader_menu_order" }
        for _, n in ipairs(names) do
            package.loaded[n] = { tools = { "read_timer", "calibre", "exporter", "more_tools" } }
        end
        local mine = {}
        package.loaded["ui/menusorter"] = { readMSSettings = function(_, view) return mine[view] or {} end }
        local p, menu = load_plugin()
        p:addToMainMenu(menu)
        for _, n in ipairs(names) do
            T.eq(table.concat(package.loaded[n].tools, " "), "read_timer calibre tokindle exporter more_tools", n)
        end
        -- a place the user (or KOReader) gave it already is kept
        package.loaded[names[1]] = { tools = { "calibre", "more_tools" }, more_tools = { "tokindle" } }
        -- no Calibre in the list, or another shape: the sorting_hint decides
        package.loaded[names[2]] = { tools = { "read_timer" } }
        p:addToMainMenu(menu)
        T.eq(table.concat(package.loaded[names[1]].tools, " "), "calibre more_tools")
        T.eq(table.concat(package.loaded[names[2]].tools, " "), "read_timer")
        mine.reader = { more_tools = { "tokindle" } }
        package.loaded[names[2]] = { tools = { "calibre" } }
        p:addToMainMenu(menu)
        T.eq(table.concat(package.loaded[names[2]].tools, " "), "calibre", "the user's own order file")
        package.loaded[names[1]], package.loaded[names[2]] = true, {}
        p:addToMainMenu(menu)
        T.eq(menu.tokindle.sorting_hint, "tools")
        for _, n in ipairs({ names[1], names[2], "ui/menusorter" }) do package.loaded[n] = nil end
    end)

    T.it("registers Tools > toKindle with the five entries", function()
        local _, menu = load_plugin()
        T.eq(menu.tokindle.sorting_hint, "tools")
        T.eq(menu.tokindle.text, "toKindle")
        -- flattened (decision 2026-12-12): the items sit directly under
        -- toKindle, with no single "Inbox" child level
        T.eq(menu.tokindle.sub_item_table, nil)
        local items = menu.tokindle.sub_item_table_func()
        for _, it in ipairs(items) do
            T.ok(it.text ~= "Inbox", "no Inbox level")
        end
        for _, name in ipairs({ "Inbox:", "Check now", "Pair this device", "Settings" }) do
            T.ok(find_item(items, name), name)
        end
        T.ok(env.settings_path:find("tokindle.lua$"))
    end)

    T.it("Status works before pairing", function()
        local _, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        find_item(items, "Inbox:").callback()
        T.ok(texts():find("Paired: no", 1, true))
        T.ok(texts():find("Automatic: " .. env.home, 1, true))
    end)

    T.it("Settings entries render", function()
        local _, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        local s = find_item(items, "Settings").sub_item_table_func()
        T.ok(find_item(s, "Delivery folder"))
        local interval = find_item(s, "Check interval")
        T.eq(#interval.sub_item_table_func(), 3)
        find_item(s, "Delivery folder").callback()
        T.ok(env.chose_dir)
    end)

    T.it("no periodic timer while unpaired", function()
        load_plugin()
        for _, s in ipairs(env.scheduled) do
            T.ok(s.s < 60, "only the short journal check")
        end
    end)

    T.it("a wake check retries at +25 s and +45 s while Wi-Fi is down (I2)", function()
        local p, menu = load_plugin()
        pair(menu)
        local children = #env.child_fns
        env.wifi_off = true
        p:onResume()
        local first = take(10)
        T.ok(first, "first try at +10 s")
        first.f()
        T.eq(#env.child_fns, children, "no fork while Wi-Fi is down")
        local second = take(15)
        T.ok(second, "retry 15 s later (+25 s)")
        second.f()
        T.eq(#env.child_fns, children)
        local third = take(20)
        T.ok(third, "retry 20 s later (+45 s)")
        env.wifi_off = false
        third.f()
        T.eq(#env.child_fns, children + 1, "the check runs once Wi-Fi is up")
        T.eq(take(15), nil)
        T.eq(take(20), nil)
    end)

    T.it("wake retries stop after three tries and on suspend", function()
        local p, menu = load_plugin()
        pair(menu)
        local children = #env.child_fns
        env.wifi_off = true
        p:onResume()
        take(10).f()
        take(15).f()
        take(20).f()
        T.eq(take(15), nil)
        T.eq(take(20), nil)
        T.eq(#env.child_fns, children)
        p:onResume()
        take(10).f()
        p:onSuspend()
        T.eq(take(15), nil, "cancelled on suspend")
    end)

    T.it("the UI process never touches metadata.calibre; Status shows holds and unreadable items (I3, I1, I7)", function()
        local _, menu = load_plugin()
        env.reader_settings.inbox_dir = env.home
        local items = pair(menu)
        find_item(items, "Check now").callback()
        local n = #env.child_fns
        local book = env.home .. "/A - B.epub"
        H.write(book, "x")
        finish_child(n, { status = "ok", list_kind = "ok", waiting = 1, reacked = 0, invalid = 2, held = 0,
            errors = { { id = "bad", sha256 = string.rep("c", 64), kind = "hash_mismatch", error = "x" } },
            delivered = { { id = "i1", path = book, uuid = "u1", title = "B", authors = { "A" }, size = 1, acked = true } },
            meta_mtime = 5 })
        T.ok(announced(), "a line from a book")
        T.no(H.exists(env.home .. "/.metadata.calibre"), "written by the child only")
        T.no(H.exists(env.home .. "/metadata.calibre"))
        find_item(items, "Inbox:").callback()
        T.ok(texts():find("1 book held back after a failed check", 1, true))
        T.ok(texts():find("2 books could not be read (update the plugin)", 1, true))
        T.ok(env.warned and env.warned:find("could not be read", 1, true), tostring(env.warned))
    end)

    T.it("Unpair resets the server address and revokes the token in a child (I4, contract)", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        find_item(items, "Inbox:").callback()
        T.ok(texts():find("Server: https://api.tokindle.in", 1, true))
        local before = #env.child_fns
        find_item(items, "Unpair").callback()
        env.shown[#env.shown].ok_callback()
        T.ok(texts():find("no longer paired", 1, true))
        T.eq(#env.child_fns, before + 1, "POST /v1/token/revoke runs in a child")
        -- a confirmed revoke shows nothing more
        local shown = #env.shown
        finish_child(#env.child_fns, { kind = "ok" })
        T.eq(#env.shown, shown)
    end)

    T.it("keeps the device awake once a book downloads, and lets go when the check ends (I1)", function()
        local p, menu = load_plugin()
        -- the live AutoSuspend instance, as FileManager registers it
        local pokes = 0
        p.ui.autosuspend = { auto_suspend_timeout_seconds = 480,
                             onInputEvent = function() pokes = pokes + 1 end }
        local items = pair(menu)
        find_item(items, "Check now").callback()
        local n = #env.child_fns
        local poll = take(2)
        poll.f()
        T.eq(env.prevent or 0, 0, "no hold before bytes flow")
        H.write(env.settings_dir .. "/tokindle_downloading", "1")
        take(2).f()
        T.eq(env.prevent, 1, "preventStandby")
        T.eq(env.plugin_share.pause_auto_suspend, nil, "never the pause flag on a Kindle (review C1)")
        T.eq(pokes, 1, "AutoSuspend told the user is active")
        T.ok((env.t1 or 0) >= 1, "Kindle t1 timer reset")
        finish_child(n, { status = "ok", list_kind = "empty" })
        T.eq(env.prevent, 0, "released when the check ends")
        T.no(H.exists(env.settings_dir .. "/tokindle_downloading"), "flag cleared")
    end)

    T.it("a suspend (power button or cover) releases the hold at once (I1)", function()
        local p, menu = load_plugin()
        local items = pair(menu)
        find_item(items, "Check now").callback()
        H.write(env.settings_dir .. "/tokindle_downloading", "1")
        take(2).f()
        T.eq(env.prevent, 1)
        p:onSuspend()
        T.eq(env.prevent, 0)
    end)

    T.it("a suspend releases the hold first, even when a later step fails (review I-2)", function()
        local p, menu = load_plugin()
        local items = pair(menu)
        find_item(items, "Check now").callback()
        H.write(env.settings_dir .. "/tokindle_downloading", "1")
        take(2).f()
        T.eq(env.prevent, 1)
        package.loaded["ui/uimanager"].unschedule = function() error("boom") end
        p:onSuspend()
        T.eq(env.prevent, 0, "released although the rest of onSuspend failed")
        T.no(H.exists(env.settings_dir .. "/tokindle_downloading"))
    end)

    T.it("no keep-awake on a battery below 30 % (I1)", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        env.capacity = 25
        find_item(items, "Check now").callback()
        H.write(env.settings_dir .. "/tokindle_downloading", "1")
        take(2).f()
        T.eq(env.prevent or 0, 0)
        T.eq(env.plugin_share.pause_auto_suspend, nil)
    end)

    T.it("Status shows books saved so far while a check runs (M3)", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        find_item(items, "Check now").callback()
        H.write(env.settings_dir .. "/tokindle_journal.json",
            '[{"id":"j1","path":"' .. env.home .. '/X.epub","uuid":"u","title":"X","authors":["A"],"size":1,"acked":true}]')
        find_item(items, "Inbox:").callback()
        T.ok(texts():find("A check is running now: 1 book saved so far.", 1, true))
    end)

    T.it("the confirm texts say waiting books are removed (R2)", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        find_item(items, "Unpair").callback()
        T.ok(env.shown[#env.shown].text:find("Books still waiting on the server for this device are removed", 1, true))
        find_item(settings_of(items), "Pair again").callback()
        T.ok(env.shown[#env.shown].text:find("Books still waiting on the server for this device are removed", 1, true))
    end)

    T.it("Unpair with Wi-Fi off does not try to revoke, and says to remove it on the website", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        local before = #env.child_fns
        env.wifi_off = true
        find_item(items, "Unpair").callback()
        env.shown[#env.shown].ok_callback()
        T.eq(#env.child_fns, before)
        T.ok(texts():find("Remove this device at tokindle.in too", 1, true))
    end)

    T.it("Unpair: a failed revoke says to remove it on the website; a done one says nothing more", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        find_item(items, "Unpair").callback()
        env.shown[#env.shown].ok_callback()
        finish_child(#env.child_fns, { kind = "transient", error = "x" })
        T.ok(texts():find("Remove this device at tokindle.in too", 1, true))
        local _2, menu2 = load_plugin()
        local items2 = pair(menu2)
        find_item(items2, "Unpair").callback()
        env.shown[#env.shown].ok_callback()
        finish_child(#env.child_fns, { kind = "ok" })
        T.no(texts():find("Remove this device at tokindle.in too", 1, true))
    end)

    T.it("Pair it again revokes the old token first, then pairs (I5)", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        local before = #env.child_fns
        find_item(settings_of(items), "Pair again").callback()
        T.ok(texts():find("Pair it again?", 1, true))
        env.shown[#env.shown].ok_callback()
        T.eq(#env.child_fns, before + 1, "the revoke runs first, alone")
        finish_child(before + 1, { kind = "ok" })
        T.eq(#env.child_fns, before + 2, "pair/start follows the revoke")
        find_item(items, "Inbox:").callback()
        T.ok(texts():find("Paired: no", 1, true), "the revoked pairing is forgotten")
        finish_child(before + 2, { kind = "ok", device_code = "dc2", user_code = "654321",
            verify_url = "https://tokindle.in/connect?code=654321", interval = 5, expires_in = 600 })
        T.ok(texts():find("654 321", 1, true), "the new code is shown")
    end)

    T.it("Pair it again still pairs when the revoke fails, and keeps the old pairing meanwhile", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        local before = #env.child_fns
        find_item(settings_of(items), "Pair again").callback()
        env.shown[#env.shown].ok_callback()
        finish_child(before + 1, { kind = "transient", error = "x" })
        T.eq(#env.child_fns, before + 2, "pair/start runs anyway")
        find_item(items, "Inbox:").callback()
        T.ok(texts():find("Paired: yes", 1, true))
    end)

    T.it("suspend stops an open pairing; it can be started again (m8)", function()
        local p, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        find_item(items, "Pair this device").callback()
        finish_child(1, { kind = "ok", device_code = "dc", user_code = "123456",
            verify_url = "https://tokindle.in/connect?code=123456", interval = 5, expires_in = 600 })
        p:onSuspend()
        T.eq(take(5), nil, "no pair poll left scheduled")
        T.eq(#env.child_fns, 1)
        p:onResume()
        find_item(items, "Pair this device").callback()
        T.eq(#env.child_fns, 2, "a new pair/start")
    end)

    T.it("a token issued while the pairing was stopped is still kept", function()
        local p, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        find_item(items, "Pair this device").callback()
        finish_child(1, { kind = "ok", device_code = "dc", user_code = "123456",
            verify_url = "https://tokindle.in/connect?code=123456", interval = 5, expires_in = 600 })
        take(5).f()
        T.eq(#env.child_fns, 2, "a poll is in flight")
        p:onSuspend()
        finish_child(2, { kind = "ok", state = "approved", token = "tok" })
        find_item(items, "Inbox:").callback()
        T.ok(texts():find("Paired: yes", 1, true))
    end)

    T.it("a pairing refused after approval shows the device-limit message", function()
        local _, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        find_item(items, "Pair this device").callback()
        finish_child(1, { kind = "ok", device_code = "dc", user_code = "123456",
            verify_url = "https://tokindle.in/connect?code=123456", interval = 5, expires_in = 600 })
        take(5).f()
        finish_child(2, { kind = "ok", state = "denied" })
        T.ok(texts():find("Pairing refused: device limit reached or denied on the website", 1, true))
    end)

    T.it("slow_down uses the server's interval", function()
        local _, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        find_item(items, "Pair this device").callback()
        finish_child(1, { kind = "ok", device_code = "dc", user_code = "123456",
            verify_url = "https://tokindle.in/connect?code=123456", interval = 5, expires_in = 600 })
        take(5).f()
        finish_child(2, { kind = "ok", state = "slow_down", interval = 12 })
        T.ok(take(12), "next poll after the server's 12 s")
    end)

    T.it("books saved by a stopped pull are still recorded and announced", function()
        local _, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        find_item(items, "Pair this device").callback()
        finish_child(1, { kind = "ok", device_code = "dc", user_code = "123456",
            verify_url = "https://tokindle.in/connect?code=123456", interval = 5, expires_in = 600 })
        for i, s in ipairs(env.scheduled) do if s.s == 5 then table.remove(env.scheduled, i).f() break end end
        finish_child(2, { kind = "ok", state = "approved", token = "tok" })
        items = menu.tokindle.sub_item_table_func()
        find_item(items, "Check now").callback()
        -- the child saved a book and journaled it, then was stopped
        H.write(env.settings_dir .. "/tokindle_journal.json",
            '[{"id":"j1","path":"' .. env.home .. '/X.epub","uuid":"u","title":"X","authors":["A"],"size":1,"acked":true}]')
        finish_child(3, { status = "aborted", error = "stopped" })
        T.ok(announced(), "a line from a book")
        T.no(H.exists(env.settings_dir .. "/tokindle_journal.json"), "journal cleared")
    end)

    T.it("new books at home: the line, its source, then up to three titles", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        find_item(items, "Check now").callback()
        local delivered = {}
        for i = 1, 5 do
            delivered[i] = { id = "i" .. i, path = env.home .. "/" .. i .. ".epub", uuid = "u" .. i,
                title = i ~= 2 and ("Book " .. i) or nil, authors = { "A" }, size = 1, acked = true }
        end
        finish_child(#env.child_fns, { status = "ok", list_kind = "ok", waiting = 0, reacked = 0, errors = {},
            delivered = delivered })
        local box = announced()
        T.ok(box and not box.is_notification)
        T.ok(box.text:find("”\nfrom [^\n]+\n\nNew: Book 1, 2.epub, Book 3, and 2 more$"), box.text)
        T.eq(box.timeout, nil, "it stays until it is tapped")
    end)

    T.it("books that arrive while the message still waits join it", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        local function arrive(title)
            find_item(items, "Check now").callback()
            finish_child(#env.child_fns, { status = "ok", list_kind = "ok", waiting = 0, reacked = 0, errors = {},
                delivered = { { id = title, path = env.home .. "/" .. title .. ".epub", uuid = title, title = title,
                    authors = { "A" }, size = 1, acked = true } } })
            local box
            for _, w in ipairs(env.shown) do
                if type(w.text) == "string" and w.text:find("\n\nNew: ", 1, true) then box = w end
            end
            return box
        end
        local first = arrive("One")
        T.ok(first.text:find("New: One$"), first.text)
        local second = arrive("Two")
        T.ok(env.closed_all and env.closed_all[first], "the first box is gone")
        T.ok(second.text:find("New: One, Two$"), second.text)
        second.dismiss_callback() -- tapped
        local third = arrive("Three")
        T.ok(third.text:find("New: Three$"), third.text)
        T.no(env.closed_all[second], "a tapped box is not closed again")
    end)

    T.it("a new book while reading is a small notification, not a box", function()
        local p, menu = load_plugin()
        local items = pair(menu)
        open_view(p, { file = "/book.epub" })
        find_item(items, "Check now").callback()
        local book = env.home .. "/A - B.epub"
        H.write(book, "x")
        finish_child(#env.child_fns, { status = "ok", list_kind = "ok", waiting = 0, reacked = 0, errors = {},
            delivered = { { id = "i1", path = book, uuid = "u1", title = "B", authors = { "A" }, size = 1, acked = true } } })
        local toast = announced()
        T.ok(toast and toast.is_notification)
        T.no(toast.text:find("\n", 1, true), "one row over the page")
    end)

    T.it("pairs, then pulls a book and shows the toast", function()
        local p, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        find_item(items, "Pair this device").callback()
        T.eq(#env.child_fns, 1, "pair/start runs in a child")
        finish_child(1, { kind = "ok", device_code = "dc", user_code = "123456",
            verify_url = "https://tokindle.in/connect?code=123456", interval = 5, expires_in = 600 })
        T.ok(texts():find("123 456", 1, true), "code shown, grouped")
        T.ok(texts():find("https://tokindle.in/connect", 1, true))
        -- the poll timer fires: a pair/poll child starts
        local poll
        for i, s in ipairs(env.scheduled) do if s.s == 5 then poll = table.remove(env.scheduled, i) break end end
        T.ok(poll, "poll scheduled at the server's interval")
        poll.f()
        T.eq(#env.child_fns, 2)
        finish_child(2, { kind = "ok", state = "approved", token = "secret-token" })
        T.ok(texts():find("This device is paired", 1, true))

        -- Check now: a pull runs in a child; the UI applies the result
        items = menu.tokindle.sub_item_table_func()
        find_item(items, "Check now").callback()
        T.eq(#env.child_fns, 3, "pull runs in a child")
        local book = env.home .. "/A - B.epub"
        H.write(book, "x")
        finish_child(3, { status = "ok", list_kind = "ok", waiting = 0, reacked = 0, errors = {},
            delivered = { { id = "i1", path = book, uuid = "u1", title = "B", authors = { "A" }, size = 1, acked = true } } })
        T.ok(announced(), "a line from a book")
        -- a timer is armed now that the device is paired
        local timer = false
        for _, s in ipairs(env.scheduled) do if s.s >= 60 then timer = true end end
        T.ok(timer, "periodic timer armed")

        -- opening the reader (a new plugin instance) keeps the armed timer
        local before = #env.scheduled
        p.new(getmetatable(p), { path = "tokindle.koplugin", ui = { menu = { registerToMainMenu = function() end } } })
        T.eq(#env.scheduled, before, "no second timer")

        -- events never raise and suspend stops the timer
        p:onSuspend()
        T.eq(#env.scheduled, 0)
        p:onResume()
        p:onNetworkConnected()
        T.ok(#env.scheduled >= 2)
        H.rmdir(env.home)
        H.rmdir(env.settings_dir)
    end)

    T.it("a revoked token unpairs with a message; an outage does not", function()
        local _, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        find_item(items, "Pair this device").callback()
        finish_child(1, { kind = "ok", device_code = "dc", user_code = "123456",
            verify_url = "https://tokindle.in/connect?code=123456", interval = 5, expires_in = 600 })
        for i, s in ipairs(env.scheduled) do if s.s == 5 then table.remove(env.scheduled, i).f() break end end
        finish_child(2, { kind = "ok", state = "approved", token = "tok" })

        items = menu.tokindle.sub_item_table_func()
        find_item(items, "Check now").callback()
        finish_child(3, { status = "transient", list_kind = "transient", error = "http_502" })
        find_item(items, "Inbox:").callback()
        T.ok(texts():find("Paired: yes", 1, true), "still paired after an outage")

        env.scheduled = {}
        items = menu.tokindle.sub_item_table_func()
        find_item(items, "Check now").callback()
        finish_child(4, { status = "revoked", list_kind = "revoked" })
        T.ok(texts():find("This device was unpaired", 1, true))
        find_item(items, "Inbox:").callback()
        T.ok(texts():find("Paired: no", 1, true))
    end)

    T.it("a broken child result never raises in the UI", function()
        local _, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        find_item(items, "Pair this device").callback()
        env.pipes[1] = "garbage"
        env.done[1] = true
        for i, s in ipairs(env.scheduled) do
            if s.s == 1 then table.remove(env.scheduled, i).f() break end
        end
        T.ok(texts():find("Could not reach toKindle", 1, true))
    end)
end)

T.describe("menu polish (E1-E3, P1-P8)", function()
    local function fake_menu()
        local m = { updates = 0 }
        function m:updateItems() self.updates = self.updates + 1 end
        return m
    end
    local function labels(items)
        local out = {}
        for i, it in ipairs(items) do out[i] = it.text or it.text_func() end
        return out
    end

    T.it("rows are Status line, Check now, Pair/Unpair, Settings (P1, P2)", function()
        local _, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        local l = labels(items)
        T.eq(#l, 4)
        T.eq(l[1], "Inbox: not paired")
        T.ok(items[1].separator and items[1].keep_menu_open)
        T.eq(l[2], "Check now")
        T.eq(l[3], "Pair this device")
        T.ok(l[4]:find("^Settings"))
    end)

    T.it("labels follow the state on each render (P3, P4, P8)", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        local l = labels(items)
        T.ok(l[1]:find("^Inbox: paired"))
        T.eq(l[3], "Unpair")
        T.ok(l[4]:find("^Settings: every %d+ min"))
        T.ok(items[2].enabled_func())
    end)

    T.it("Unpair uses the verb on its confirm button (P3)", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        items[3].callback()
        T.eq(env.shown[#env.shown].ok_text, "Unpair")
    end)

    T.it("an open menu is refreshed when pairing succeeds and when unpairing (E3, P4)", function()
        local _, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        local m = fake_menu()
        items[3].callback(m)
        finish_child(1, { kind = "ok", device_code = "dc", user_code = "123456",
            verify_url = "https://tokindle.in/connect?code=123456", interval = 5, expires_in = 600 })
        take(5).f()
        finish_child(2, { kind = "ok", state = "approved", token = "tok" })
        T.eq(m.updates, 1)
        items[3].callback(m)
        env.shown[#env.shown].ok_callback()
        T.eq(m.updates, 2)
    end)

    T.it("a refused pairing also refreshes, and a closed menu is skipped", function()
        local _, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        local m = fake_menu()
        items[3].callback(m)
        finish_child(1, { kind = "ok", device_code = "dc", user_code = "123456",
            verify_url = "https://tokindle.in/connect?code=123456", interval = 5, expires_in = 600 })
        take(5).f()
        finish_child(2, { kind = "ok", state = "denied" })
        T.eq(m.updates, 1)
        T.eq(package.loaded["ui/uimanager"].isWidgetShown, nil)
        -- closed menu: its container is not in the window stack
        package.loaded["ui/uimanager"].isWidgetShown = function() return false end
        local closed = fake_menu()
        closed.show_parent = {}
        items[3].callback(closed)
        finish_child(3, { kind = "ok", device_code = "dc", user_code = "123456",
            verify_url = "https://tokindle.in/connect?code=123456", interval = 5, expires_in = 600 })
        take(5).f()
        finish_child(4, { kind = "ok", state = "denied" })
        T.eq(closed.updates, 0)
    end)

    T.it("declining Pair again keeps no menu reference (P4)", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        local m = fake_menu()
        local before = #env.child_fns
        find_item(settings_of(items), "Pair again").callback(m)
        -- confirm dismissed without OK: no job started, no menu kept or refreshed
        T.eq(#env.child_fns, before)
        T.eq(m.updates, 0)
        items[3].callback() -- Unpair confirm; a later end must not touch m
        T.eq(m.updates, 0)
    end)

    T.it("Check now refreshes the menu when the check ends (P4)", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        local m = fake_menu()
        items[2].callback(m)
        finish_child(#env.child_fns, { status = "ok", list_kind = "ok", waiting = 0, reacked = 0,
            invalid = 0, held = 0, errors = {}, delivered = {} })
        T.eq(m.updates, 1)
    end)

    T.it("Check now and Pair still go through runWhenOnline, which offers Wi-Fi (spec 11)", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        local n = #env.child_fns
        env.online = false
        items[2].callback()
        T.eq(#env.child_fns, n, "waits for the Wi-Fi offer")
        T.no(texts():find("Connect to Wi-Fi first", 1, true))
        env.online = true
        items[2].callback()
        T.eq(#env.child_fns, n + 1)
    end)

    T.it("the QR is full screen, SimpleUI-safe, and closes with the pairing (E1, E2, P7)", function()
        local _, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        items[3].callback()
        finish_child(1, { kind = "ok", device_code = "dc", user_code = "123456",
            verify_url = "https://tokindle.in/connect?code=123456", interval = 5, expires_in = 600 })
        local dialog = env.shown[#env.shown]
        dialog.buttons[1][1].callback()
        local qr = env.shown[#env.shown]
        T.eq(qr.width, 1236)
        T.eq(qr.height, 1648)
        T.eq(qr._sui_keep_homescreen, true)
        dialog.buttons[1][1].callback()
        T.eq(env.shown[#env.shown], qr, "no second QR while one is open")
        dialog.buttons[1][2].callback() -- Cancel
        T.eq(env.closed, dialog)
        T.ok(env.closed_all[qr], "the QR closed with the pairing")
    end)

    T.it("the QR can be opened again after the user tapped it away (I1)", function()
        local _, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        items[3].callback()
        finish_child(1, { kind = "ok", device_code = "dc", user_code = "123456",
            verify_url = "https://tokindle.in/connect?code=123456", interval = 5, expires_in = 600 })
        local dialog = env.shown[#env.shown]
        dialog.buttons[1][1].callback()
        local qr = env.shown[#env.shown]
        qr.dismiss_callback() -- QRMessage closing itself on a tap
        dialog.buttons[1][1].callback()
        local qr2 = env.shown[#env.shown]
        T.ok(qr2 ~= qr, "a new QR")
        T.eq(qr2.width, 1236)
    end)

    T.it("a pair_start failure refreshes the menu and lets go of it (I2)", function()
        local _, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        local m = fake_menu()
        items[3].callback(m)
        finish_child(1, { kind = "transient", error = "x" })
        T.eq(m.updates, 1)
        -- a later unrelated pairing end must not touch it again
        items[3].callback()
        finish_child(2, { kind = "transient", error = "x" })
        T.eq(m.updates, 1)
    end)

    T.it("Pair again: the menu refreshes once the old pairing is revoked, even if pairing then fails (I2)", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        local m = fake_menu()
        local before = #env.child_fns
        find_item(settings_of(items), "Pair again").callback(m)
        env.shown[#env.shown].ok_callback()
        finish_child(before + 1, { kind = "ok" })      -- revoke done
        T.ok(m.updates >= 1, "refreshed after the unpair")
        finish_child(before + 2, { kind = "transient", error = "x" }) -- pair_start fails
        T.eq(find_item(items, "Pair this device") ~= nil, true)
    end)

    T.it("a token that arrives after Cancel still refreshes the menu (M1)", function()
        local _, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        local m = fake_menu()
        items[3].callback(m)
        finish_child(1, { kind = "ok", device_code = "dc", user_code = "123456",
            verify_url = "https://tokindle.in/connect?code=123456", interval = 5, expires_in = 600 })
        take(5).f()
        env.shown[#env.shown].buttons[1][2].callback() -- Cancel, poll in flight
        local after_cancel = m.updates
        finish_child(2, { kind = "ok", state = "approved", token = "tok" })
        T.eq(m.updates, after_cancel + 1)
        T.eq(items[3].text_func(), "Unpair")
    end)

    T.it("status line: neutral wording after a book error (M3)", function()
        local _, menu = load_plugin()
        env.reader_settings.inbox_dir = env.home
        local items = pair(menu)
        items[2].callback()
        finish_child(#env.child_fns, { status = "ok", list_kind = "ok", waiting = 1, reacked = 0, invalid = 0, held = 0,
            errors = { { id = "bad", sha256 = string.rep("c", 64), kind = "hash_mismatch", error = "x" } },
            delivered = {} })
        local label = items[1].text_func()
        T.ok(label:find("^Inbox: paired"))
        T.no(label:find("failed", 1, true))
    end)

    T.it("Check now: nothing is kept when the Wi-Fi prompt is declined (M4)", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        local m = fake_menu()
        env.online = false
        items[2].callback(m)
        env.online = true
        items[2].callback()
        finish_child(#env.child_fns, { status = "ok", list_kind = "ok", waiting = 0, reacked = 0,
            invalid = 0, held = 0, errors = {}, delivered = {} })
        T.eq(m.updates, 0, "the declined menu is not touched")
    end)

    T.it("the Pair again confirm button says Pair again (M7)", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        find_item(settings_of(items), "Pair again").callback()
        T.eq(env.shown[#env.shown].ok_text, "Pair again")
    end)

    T.it("help text on the non-obvious rows (P5)", function()
        local _, menu = load_plugin()
        local items = menu.tokindle.sub_item_table_func()
        for i = 1, 4 do
            T.ok(items[i].help_text or items[i].help_text_func, "row " .. i)
        end
    end)
end)

T.describe("main.lua updates (stubbed KOReader)", function()
    local SHA = string.rep("ab", 32)
    local function release(v)
        v = v or "0.2.0"
        return { version = v, tag = "v" .. v, size = 1000, sha256 = SHA,
            url = "https://github.com/athrvk/tokindle.koplugin/releases/download/v" .. v
                .. "/tokindle.koplugin-" .. v .. ".zip" }
    end
    local function last() return env.shown[#env.shown] end
    --- A successful check for books; returns the update check it scheduled.
    local function good_pull(items)
        find_item(items, "Check now").callback()
        finish_child(#env.child_fns, { status = "ok", list_kind = "empty" })
        return take(4)
    end
    --- Runs the automatic update check and answers it with `res`.
    local function auto_check(items, res)
        local check = good_pull(items)
        T.ok(check, "an update check follows the pull")
        check.f()
        finish_child(#env.child_fns, res)
    end
    T.it("checks after a successful pull, once a day, and offers a newer version", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        local check = good_pull(items)
        T.ok(check)
        local before = #env.child_fns
        check.f()
        T.eq(#env.child_fns, before + 1, "the check runs in a child")
        finish_child(#env.child_fns, { status = "ok", release = release() })
        local box = last()
        T.eq(box.text, "toKindle 0.2.0 is available (you have 0.1.14). Update now?")
        T.eq(box.ok_text, "Update")
        T.eq(box.cancel_text, "Not now")
        T.ok(find_item(menu.tokindle.sub_item_table_func(), "Update to 0.2.0"))
        T.eq(good_pull(items), nil, "not again the same day")
        with_clock(25 * 3600, function()
            T.ok(good_pull(items), "again the next day")
        end)
    end)

    T.it("Not now stays quiet for 7 days for that version; a manual check still offers it", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        auto_check(items, { status = "ok", release = release() })
        last().cancel_callback()
        with_clock(2 * 86400, function()
            local check = good_pull(items)
            check.f()
            local shown = #env.shown
            finish_child(#env.child_fns, { status = "ok", release = release() })
            T.eq(#env.shown, shown, "snoozed: no box")
        end)
        with_clock(4 * 86400, function()
            good_pull(items).f()
            finish_child(#env.child_fns, { status = "ok", release = release("0.2.1") })
            T.eq(last().ok_text, "Update", "a newer version is offered at once")
            last().cancel_callback()
        end)
        find_item(settings_of(items), "Check for updates").callback()
        finish_child(#env.child_fns, { status = "ok", release = release("0.2.1") })
        T.eq(last().ok_text, "Update", "a manual check offers it anyway")
    end)

    T.it("while reading: a small notification, then the box once the book is closed", function()
        local p, menu = load_plugin()
        local items = pair(menu)
        open_view(p, { file = "/book.epub" })
        auto_check(items, { status = "ok", release = release() })
        T.ok(last().is_notification, "no box over the page")
        T.eq(last().text, "toKindle 0.2.0 is available")
        T.eq(last().timeout, 5)
        T.eq(take(2), nil, "nothing more while the book is open")
        open_view(p, { file = "/next.epub" })
        T.eq(take(2), nil, "another book is still reading")
        open_view(p, nil)
        local offer = take(2)
        T.ok(offer, "back on the home screen")
        offer.f()
        T.eq(last().text, "toKindle 0.2.0 is available (you have 0.1.14). Update now?")
        T.eq(last().ok_text, "Update")
        open_view(p, nil)
        T.eq(take(2), nil, "asked once")
    end)

    T.it("the box after a book waits if a new book opened, and respects Not now", function()
        local p, menu = load_plugin()
        local items = pair(menu)
        open_view(p, { file = "/book.epub" })
        auto_check(items, { status = "ok", release = release() })
        open_view(p, nil)
        local offer = take(2)
        open_view(p, { file = "/next.epub" })
        local shown = #env.shown
        offer.f()
        T.eq(#env.shown, shown, "the next book opened first: no box over it")
        open_view(p, nil)
        offer = take(2)
        find_item(settings_of(items), "Check for updates").callback()
        finish_child(#env.child_fns, { status = "ok", release = release() })
        last().cancel_callback()
        shown = #env.shown
        offer.f()
        T.eq(#env.shown, shown, "Not now in between: no second box")
    end)

    T.it("the box after a book: asked after sleep too, and waits while a job runs", function()
        local p, menu = load_plugin()
        local items = pair(menu)
        open_view(p, { file = "/book.epub" })
        auto_check(items, { status = "ok", release = release() })
        open_view(p, nil)
        p:onSuspend()
        local shown = #env.shown
        local offer = take(2)
        if offer then offer.f() end
        T.eq(#env.shown, shown, "nothing while asleep")
        p:onResume()
        offer = take(2)
        T.ok(offer, "asks after the wake-up")
        find_item(items, "Check now").callback()
        shown = #env.shown
        offer.f()
        T.eq(#env.shown, shown, "not while a check runs")
        finish_child(#env.child_fns, { status = "ok", list_kind = "empty" })
        take(30).f()
        T.eq(last().ok_text, "Update")
    end)

    T.it("updating from the menu while reading cancels the box after the book", function()
        local p, menu = load_plugin()
        local items = pair(menu)
        open_view(p, { file = "/book.epub" })
        auto_check(items, { status = "ok", release = release() })
        find_item(menu.tokindle.sub_item_table_func(), "Update to 0.2.0").callback()
        for i = #env.scheduled, 1, -1 do if env.scheduled[i].s == 2 then table.remove(env.scheduled, i) end end
        open_view(p, nil)
        T.eq(take(2), nil)
    end)

    T.it("while reading: a check by hand still opens the box", function()
        local p, menu = load_plugin()
        local items = pair(menu)
        open_view(p, { file = "/book.epub" })
        find_item(settings_of(items), "Check for updates").callback()
        finish_child(#env.child_fns, { status = "ok", release = release() })
        T.eq(last().ok_text, "Update")
    end)

    T.it("no automatic check when it is off, after a failed pull, or across a suspend", function()
        local p, menu = load_plugin()
        local items = pair(menu)
        local auto = find_item(settings_of(items), "Check for updates automatically")
        T.eq(auto.checked_func(), true, "on by default")
        auto.callback()
        T.eq(good_pull(items), nil)
        auto.callback()
        find_item(items, "Check now").callback()
        finish_child(#env.child_fns, { status = "transient", error = "x" })
        T.eq(take(4), nil)
        find_item(items, "Check now").callback()
        finish_child(#env.child_fns, { status = "ok", list_kind = "empty" })
        p:onSuspend()
        T.eq(take(4), nil)
    end)

    T.it("a manual check says when it is up to date, or that it failed", function()
        local _, menu = load_plugin()
        local s = settings_of(menu.tokindle.sub_item_table_func())
        find_item(s, "Check for updates").callback()
        finish_child(#env.child_fns, { status = "ok" })
        T.ok(texts():find("toKindle is up to date (version 0.1.14).", 1, true))
        find_item(s, "Check for updates").callback()
        finish_child(#env.child_fns, { status = "transient", error = "x" })
        T.ok(texts():find("Could not check for updates", 1, true))
    end)

    T.it("no update while a check for books runs", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        auto_check(items, { status = "ok", release = release() })
        find_item(items, "Check now").callback()
        local before = #env.child_fns
        find_item(menu.tokindle.sub_item_table_func(), "Update to 0.2.0").callback()
        T.eq(#env.child_fns, before)
        T.ok(texts():find("Try the update again when it ends", 1, true))
    end)

    T.it("Update installs in a child, then asks to restart", function()
        local _, menu = load_plugin()
        local items = pair(menu)
        auto_check(items, { status = "ok", release = release() })
        local before = #env.child_fns
        last().ok_callback()
        T.eq(#env.child_fns, before + 1, "the install runs in a child")
        finish_child(#env.child_fns, { status = "ok", version = "0.2.0" })
        T.eq(env.restart, "toKindle 0.2.0 is installed. Restart KOReader now?")
        local top = menu.tokindle.sub_item_table_func()
        T.ok(find_item(top, "Restart to finish the update to 0.2.0"))
        T.no(find_item(top, "Update to"))
        before = #env.child_fns
        find_item(settings_of(top), "Check for updates").callback()
        T.eq(#env.child_fns, before, "no new check before the restart")
    end)

    --- A real plugins folder in a temp dir; returns its path.
    local function plugins_dir(trees)
        local root = H.tmpdir() .. "/plugins"
        assert(H.sh("mkdir -p " .. H.q(root)))
        for name, version in pairs(trees) do
            local dir = root .. "/" .. name
            assert(H.sh("mkdir -p " .. H.q(dir)))
            H.write(dir .. "/main.lua", "-- " .. version)
            H.write(dir .. "/_meta.lua", 'return { version = "' .. version .. '" }')
        end
        return root
    end
    local LIVE, NEW, OLD = "tokindle.koplugin", "tokindle.koplugin.update-new", "tokindle.koplugin.update-old"
    local function exists(p) return H.sh("test -e " .. H.q(p)) end
    --- Pairs, gets an offer, taps Update: the install child is the last one.
    local function start_install(opts)
        local p, menu = load_plugin(opts)
        local items = pair(menu)
        auto_check(items, { status = "ok", release = release() })
        last().ok_callback()
        return p, menu
    end

    T.it("a failed install shows one message, and the update can be tried again", function()
        local root = plugins_dir({ [LIVE] = "0.1.14" })
        local _, menu = start_install({ plugin_root = root })
        local shown = #env.shown
        finish_child(#env.child_fns, { status = "failed", kind = "digest", error = "file check failed" })
        T.eq(#env.shown, shown + 1, "one message")
        T.eq(last().text, "The update file did not pass its checks, so it was not installed. toKindle 0.1.14 keeps working.")
        T.eq(env.restart, nil)
        T.ok(find_item(menu.tokindle.sub_item_table_func(), "Update to 0.2.0"))
    end)

    T.it("an install holds the device awake, lets go on suspend, holds again after the wake", function()
        local root = plugins_dir({ [LIVE] = "0.1.14" })
        local p = start_install({ plugin_root = root })
        local poll = take(1)
        T.ok(poll, "the install is polled")
        poll.f()
        T.eq(env.prevent, 1, "held while installing")
        p:onSuspend()
        T.eq(env.prevent, 0, "released on suspend")
        take(1).f()
        p:onResume()
        take(1).f()
        T.eq(env.prevent, 1, "held again after the wake")
        finish_child(#env.child_fns, { status = "ok", version = "0.2.0" })
        T.eq(env.prevent, 0, "released at the end")
    end)

    T.it("child killed between the renames: the old version is put back, and the message says so", function()
        local root = plugins_dir({ [LIVE] = "0.1.14" })
        start_install({ plugin_root = root })
        -- what the child left when it was killed
        assert(H.sh("mv " .. H.q(root .. "/" .. LIVE) .. " " .. H.q(root .. "/" .. OLD)))
        assert(H.sh("mkdir " .. H.q(root .. "/" .. NEW)))
        H.write(root .. "/" .. NEW .. "/_meta.lua", 'return { version = "0.2.0" }')
        H.write(env.settings_dir .. "/tokindle_update.lock", tostring(os.time()))
        finish_child(#env.child_fns, { status = "transient", error = "timed out" })
        T.eq(H.read(root .. "/" .. LIVE .. "/main.lua"), "-- 0.1.14")
        T.no(exists(root .. "/" .. OLD))
        T.no(exists(root .. "/" .. NEW))
        T.no(H.exists(env.settings_dir .. "/tokindle_update.lock"), "lock removed")
        T.eq(last().text, "The update was not installed. toKindle 0.1.14 keeps working. Try again later.")
        T.eq(env.restart, nil)
    end)

    T.it("child killed after the swap: the update counts as installed", function()
        local root = plugins_dir({ [LIVE] = "0.2.0", [OLD] = "0.1.14" })
        start_install({ plugin_root = root })
        finish_child(#env.child_fns, { status = "transient", error = "timed out" })
        T.eq(env.restart, "toKindle 0.2.0 is installed. Restart KOReader now?")
        T.no(exists(root .. "/" .. OLD))
    end)

    T.it("no plugin folder left: says to install by hand (review M6)", function()
        local root = plugins_dir({ [LIVE] = "0.1.14" })
        start_install({ plugin_root = root })
        assert(H.sh("rm -rf " .. H.q(root .. "/" .. LIVE)))
        finish_child(#env.child_fns, { status = "failed", kind = "broken", error = "x" })
        T.eq(last().text,
            "The update failed and toKindle could not put itself back. Install it again from the release zip.")
    end)

    T.it("a release withdrawn since the check is forgotten (review I2)", function()
        local root = plugins_dir({ [LIVE] = "0.1.14" })
        local _, menu = start_install({ plugin_root = root })
        finish_child(#env.child_fns, { status = "failed", kind = "withdrawn", error = "no longer the latest release" })
        T.eq(last().text, "That update is no longer offered. toKindle 0.1.14 keeps working.")
        T.no(find_item(menu.tokindle.sub_item_table_func(), "Update to"))
    end)

    T.it("an automatic check that ends during a suspend shows no box (review I4)", function()
        local p, menu = load_plugin()
        local items = pair(menu)
        local check = good_pull(items)
        check.f()
        local n = #env.child_fns
        p:onSuspend()
        local shown = #env.shown
        finish_child(n, { status = "ok", release = release() })
        T.eq(#env.shown, shown, "no box over the sleep screen")
        T.ok(find_item(menu.tokindle.sub_item_table_func(), "Update to 0.2.0"), "the menu offers it")
    end)

    T.it("the offer box drops taps made before it showed (review I4)", function()
        local _, menu = load_plugin()
        auto_check(pair(menu), { status = "ok", release = release() })
        T.eq(last().flush_events_on_show, true)
    end)

    T.it("start-up clean-up waits for a running install, and cleans a stale one (review I3)", function()
        local root = plugins_dir({ [LIVE] = "0.1.14", [NEW] = "0.2.0" })
        load_plugin({ plugin_root = root, before = function(e)
            H.write(e.settings_dir .. "/tokindle_update.lock", tostring(os.time() - 60))
        end })
        T.ok(exists(root .. "/" .. NEW), "a fresh lock: left alone")
        T.ok(H.exists(env.settings_dir .. "/tokindle_update.lock"))
        load_plugin({ plugin_root = root, before = function(e)
            H.write(e.settings_dir .. "/tokindle_update.lock", tostring(os.time() - 3600))
        end })
        T.no(exists(root .. "/" .. NEW), "a stale lock: cleaned up")
        T.no(H.exists(env.settings_dir .. "/tokindle_update.lock"))
        -- a user's own backup folder is never touched (review M5)
        local root2 = plugins_dir({ [LIVE] = "0.1.14", ["tokindle.koplugin.old"] = "0.0.9" })
        load_plugin({ plugin_root = root2 })
        T.ok(exists(root2 .. "/tokindle.koplugin.old/main.lua"))
    end)

    T.it("Update waits while another install still holds the lock", function()
        local root = plugins_dir({ [LIVE] = "0.1.14" })
        local _, menu = load_plugin({ plugin_root = root })
        local items = pair(menu)
        auto_check(items, { status = "ok", release = release() })
        H.write(env.settings_dir .. "/tokindle_update.lock", tostring(os.time()))
        local before = #env.child_fns
        last().ok_callback()
        T.eq(#env.child_fns, before)
        T.eq(last().text, "An update is still being installed. Try again in a few minutes.")
    end)
end)

-- The children really run here (main.lua's child side, api.lua, pull.lua),
-- against a stand-in for the server that follows the rotation contract.
T.describe("main.lua token rotation (stubbed KOReader and server)", function()
    local DAY = 86400

    local function new_server()
        local s = { current = "tok-0", previous = {}, issued = 0, due = true, seen = {} }
        -- fail[path] = function(token, answer) -> code, body | nil, err
        s.fail = {}
        local function refuse(token)
            if s.revoked then return 401, { error = "token_revoked" } end
            if token == s.current then return nil end
            if token == s.next then
                s.previous[s.current] = os.time()
                s.current, s.next, s.due = s.next, nil, false
                return nil
            end
            local replaced = s.previous[token]
            if not replaced then return 401, { error = "invalid_token" } end
            if os.time() - replaced > DAY then
                s.revoked = true
                return 401, { error = "token_revoked" }
            end
            return nil
        end
        local function answer(path, token)
            local code, body = refuse(token)
            if code then return code, body end
            if path == "/v1/token/rotate" then
                if token ~= s.current then return 409, { error = "stale_token" } end
                if not s.due then return 200, { rotated = false } end
                s.issued = s.issued + 1
                s.next = "tok-" .. s.issued
                return 200, { rotated = true, token = s.next }
            elseif path == "/v1/token/revoke" then
                s.revoked = true
            end
            return 204
        end
        function s.transport(req)
            local path = req.url:gsub("^https://[^/]+", "")
            local token = (req.headers.authorization or ""):match("^Bearer (.+)$")
            s.seen[#s.seen + 1] = path .. " " .. tostring(token)
            local code, body
            if s.fail[path] then
                code, body = s.fail[path](token, answer)
                if not code then return nil, body end
            else
                code, body = answer(path, token)
            end
            local headers = {}
            if s.due and code >= 200 and code < 300 then
                headers["x-tokindle-rotate"] = "1"
            end
            if body then
                req.sink_for(code, headers)(type(body) == "string" and body or H.json.encode(body))
            end
            return code, headers
        end
        function s.last() return s.seen[#s.seen] end
        function s.asks()
            local n = 0
            for _, l in ipairs(s.seen) do if l:find("/v1/token/rotate", 1, true) then n = n + 1 end end
            return n
        end
        return s
    end

    --- Starts the plugin; with `old` (an env), on its files and its server.
    local function start(old, disk)
        local p, menu = load_plugin({ before = function(e)
            if old then
                for _, k in ipairs({ "disk", "settings_dir", "home", "dirs", "server", "log" }) do
                    e[k] = old[k]
                end
            else
                e.server = new_server()
                e.disk = { main = disk, mtime = os.time() - 3600 }
            end
            package.loaded["tokindle/transport"] = { new = function() return e.server.transport end }
            for _, name in ipairs({ "socket.http", "ssl.https", "ssl", "socket", "socket.url", "ltn12", "util" }) do
                package.loaded[name] = {}
            end
            package.loaded["socketutil"] = { set_timeout = function() end }
            package.loaded["ffi/sha2"] = H.fake_sha2
        end })
        return p, menu.tokindle.sub_item_table_func()
    end
    local function restart() return start(env) end
    --- A paired device (more settings in `disk`) and its server.
    local function paired(disk)
        disk = disk or {}
        disk.token = "tok-0"
        return start(nil, disk)
    end

    --- Runs the newest child to its end and delivers its result.
    local function run_child()
        local fd = #env.child_fns
        env.child_fns[fd](nil, fd)
        env.done[fd] = true
        run_polls()
    end
    --- A whole Check now. A rotation job that it starts is left running.
    local function check(items)
        find_item(items, "Check now").callback()
        run_child()
    end
    local function saved() return env.disk.main or env.disk.old or {} end
    --- Both token slots as a restart would find them.
    local function slots() return tostring(saved().token) .. " " .. tostring(saved().token_next) end
    --- Nothing on the screen but the usual words of Check now.
    local function quiet()
        for _, w in ipairs(env.shown) do
            T.ok(w.text == "No new books." or w.text == "Checking toKindle Inbox…", "shown: " .. tostring(w.text))
        end
    end
    --- No token in the log, on the screen or in another file.
    local function no_leak()
        for _, l in ipairs(env.log) do T.no(l:find("tok-", 1, true), l) end
        T.no(texts():find("tok-", 1, true))
        T.ok(H.sh("! grep -rq tok- " .. H.q(env.settings_dir)), "no token in the other files")
    end
    local function journal_a_book()
        H.write(env.settings_dir .. "/tokindle_journal.json",
            '[{"id":"j1","path":"' .. env.home .. '/X.epub","uuid":"u","title":"X","authors":["A"],"size":1}]')
    end

    T.it("the hint leads to one ask; the first use of the new token makes it the token", function()
        local _, items = paired()
        check(items)
        T.eq(env.server.last(), "/v1/inbox tok-0")
        run_child()
        T.eq(env.server.last(), "/v1/token/rotate tok-0")
        T.eq(slots(), "tok-0 tok-1", "the old token stays until the new one worked")
        check(items)
        T.eq(env.server.last(), "/v1/inbox tok-1")
        T.eq(slots(), "tok-1 nil")
        check(items)
        T.eq(env.server.last(), "/v1/inbox tok-1")
        T.eq(env.server.asks(), 1)
        T.eq(#env.child_fns, 4)
        quiet()
        no_leak()
    end)

    T.it("no ask without the hint, or after a check that failed or was stopped", function()
        local p, items = paired()
        env.server.due = false
        check(items)
        T.eq(#env.child_fns, 1)
        env.server.due = true
        env.server.fail["/v1/inbox"] = function() return 503, { error = "busy" } end
        check(items)
        T.eq(#env.child_fns, 2)
        -- the list answered (with the hint), but a book did not come through
        env.server.fail["/v1/inbox"] = function()
            return 200, { items = { { id = "i1", title = "B", format = "epub", size = 3,
                sha256 = string.rep("a", 64) } } }
        end
        env.server.fail["/v1/inbox/i1/file"] = function() return 503, { error = "busy" } end
        check(items)
        T.eq(env.server.last(), "/v1/inbox/i1/file tok-0")
        T.eq(#env.child_fns, 3)
        env.server.fail = {}
        find_item(items, "Check now").callback()
        env.child_fns[4](nil, 4)
        p:onSuspend()
        run_polls()
        T.eq(#env.child_fns, 4)
        T.eq(saved().rotate_asked, nil)
    end)

    T.it("no ask while a new token still waits for its first use", function()
        local _, items = paired({ token_next = "tok-1" })
        env.disk_full = true
        env.disk.mtime = os.time()
        env.disk.old = { token = "tok-0" }
        check(items)
        T.eq(env.server.last(), "/v1/inbox tok-0")
        T.eq(#env.child_fns, 1)
    end)

    T.it("a restart between every two steps never loses the pairing", function()
        local _, items = paired()
        check(items) -- the ask has started
        _, items = restart() -- and nobody hears the answer
        T.eq(slots(), "tok-0 nil")
        check(items)
        T.eq(#env.child_fns, 1, "one ask a day, also after a restart")
        with_clock(DAY + 60, function()
            check(items)
            run_child()
            T.eq(slots(), "tok-0 tok-1")
            _, items = restart() -- stored, not used yet
            find_item(items, "Check now").callback()
            env.child_fns[1](nil, 1) -- used, and nobody hears the answer
            T.eq(env.server.current, "tok-1")
            _, items = restart()
            T.eq(slots(), "tok-0 tok-1")
            check(items)
            T.eq(env.server.last(), "/v1/inbox tok-1")
            T.eq(slots(), "tok-1 nil")
            _, items = restart()
        end)
        with_clock(3 * DAY, function()
            check(items)
            T.eq(env.server.last(), "/v1/inbox tok-1")
        end)
        T.no(env.server.revoked)
        no_leak()
    end)

    T.it("a lost reply: the old token goes on, and the next day's ask gets another one", function()
        local _, items = paired()
        env.server.fail["/v1/token/rotate"] = function(token, answer)
            answer("/v1/token/rotate", token)
            return nil, "timeout"
        end
        check(items)
        run_child()
        T.eq(slots(), "tok-0 nil")
        env.server.fail = {}
        check(items)
        T.eq(env.server.last(), "/v1/inbox tok-0")
        T.eq(#env.child_fns, 3, "not asked again the same day")
        with_clock(DAY + 60, function()
            check(items)
            run_child()
            T.eq(slots(), "tok-0 tok-2")
            check(items)
            T.eq(slots(), "tok-2 nil")
        end)
        quiet()
    end)

    T.it("an old server (404) and any other answer without a token: silent, once a day", function()
        for _, a in ipairs({ { 404, { error = "not_found" } }, { 429, { error = "rate_limited" } },
            { 503, "<html>" }, { 200, "<html>" }, { 409, { error = "stale_token" } },
            { 401, { error = "token_revoked" } }, { 200, { rotated = false } }, { 200, { rotated = true } },
            { 200, { rotated = true, token = "tok-x\r\nx-evil: 1" } } }) do
            local _, items = paired()
            env.server.fail["/v1/token/rotate"] = function() return a[1], a[2] end
            check(items)
            run_child()
            check(items)
            T.eq(env.server.last(), "/v1/inbox tok-0")
            T.eq(slots(), "tok-0 nil", a[1])
            T.eq(env.server.asks(), 1)
            T.eq(saved().last_error, nil)
            quiet()
            no_leak()
        end
    end)

    T.it("a clock that jumped back does not block the ask", function()
        local _, items = paired({ rotate_asked = os.time() + 400 * DAY })
        check(items)
        run_child()
        T.eq(slots(), "tok-0 tok-1")
    end)

    T.it("a new token that did not reach the disk is dropped, never used", function()
        local _, items = paired()
        check(items)
        env.disk_full = true
        run_child()
        T.eq(slots(), "tok-0 nil")
        env.disk_full = false
        check(items)
        T.eq(env.server.last(), "/v1/inbox tok-0")
        T.eq(env.server.current, "tok-0")
        T.eq(slots(), "tok-0 nil")
        quiet()
        no_leak()
    end)

    T.it("a disk that fills up right before the first use: the old token is sent", function()
        local _, items = paired()
        check(items)
        run_child()
        T.eq(slots(), "tok-0 tok-1")
        env.disk_full = true
        check(items)
        T.eq(slots(), "tok-0 nil", "what a restart would find now")
        T.eq(env.server.last(), "/v1/inbox tok-0")
        T.eq(env.server.current, "tok-0")
        env.disk_full = false
        check(items)
        T.eq(env.server.last(), "/v1/inbox tok-1", "back on the disk: used")
        T.eq(slots(), "tok-1 nil")
    end)

    T.it("first use refused (invalid_token), Check now: the old token answers, nothing is shown", function()
        local _, items = paired({ token_next = "tok-gone" })
        env.server.due = false
        local m = { updates = 0 }
        function m:updateItems() self.updates = self.updates + 1 end
        find_item(items, "Check now").callback(m)
        run_child()
        T.eq(env.server.last(), "/v1/inbox tok-gone")
        T.eq(slots(), "tok-0 nil")
        T.eq(saved().auth_fail, 0)
        T.eq(saved().last_error, nil)
        T.eq(m.updates, 0)
        T.eq(#env.child_fns, 2, "checked again at once")
        run_child()
        T.eq(env.server.last(), "/v1/inbox tok-0")
        T.eq(m.updates, 1, "the menu follows the real end")
        T.eq(#env.shown, 2, "Checking, then No new books")
        quiet()
        no_leak()
    end)

    T.it("first use refused, automatic check: tried again after the debounce", function()
        local p = paired({ token_next = "tok-gone", interval_min = 60 })
        p:onNetworkConnected()
        take(5).f()
        run_child()
        T.eq(slots(), "tok-0 nil")
        T.eq(#env.child_fns, 1)
        local retry = take(60)
        T.ok(retry, "soon, not after the 1 h interval")
        with_clock(61, function()
            retry.f()
            run_child()
        end)
        T.eq(env.server.seen[2], "/v1/inbox tok-0")
        T.eq(saved().auth_fail, 0)
        T.eq(#env.shown, 0)
    end)

    T.it("first use refused with the hourly budget used up: the retry waits for room", function()
        local recent = {}
        -- one slot left: the refused call takes it
        local room = require("tokindle/schedule").AUTO_PER_HOUR - 1
        for i = 1, room do recent[i] = os.time() - 600 end
        local p = paired({ token_next = "tok-gone", sched = { recent = recent } })
        p:onNetworkConnected()
        take(5).f()
        run_child()
        T.eq(slots(), "tok-0 nil")
        T.eq(take(60), nil)
        local timer
        for _, s in ipairs(env.scheduled) do if s.s > 2900 and s.s <= 3000 then timer = s end end
        T.ok(timer, "when the oldest check leaves the hour")
    end)

    T.it("token_revoked on the new token: the old one is asked too, then this unpairs", function()
        local _, items = paired({ token_next = "tok-1" })
        env.server.revoked = true
        check(items)
        T.eq(slots(), "tok-0 nil")
        T.no(texts():find("This device was unpaired", 1, true))
        run_child()
        T.eq(table.concat(env.server.seen, ","), "/v1/inbox tok-1,/v1/inbox tok-0")
        T.ok(texts():find("This device was unpaired", 1, true))
        T.eq(slots(), "nil nil")
    end)

    T.it("a token_next left over from an older, revoked pairing does not unpair this one", function()
        local _, items = paired({ token_next = "tok-old" })
        env.server.fail["/v1/inbox"] = function() return 401, { error = "token_revoked" } end
        check(items)
        env.server.fail = {}
        run_child()
        T.eq(env.server.last(), "/v1/inbox tok-0")
        T.eq(slots(), "tok-0 nil")
        T.no(texts():find("This device was unpaired", 1, true))
    end)

    T.it("offline, 429, 5xx and proxy pages on the new token change nothing", function()
        local _, items = paired({ token_next = "tok-1" })
        env.server.next = "tok-1"
        for _, a in ipairs({ { nil, "host not found" }, { nil, "timeout" }, { 429, { error = "rate_limited" } },
            { 502, "<html>" }, { 401, "<html>" }, { 403, { error = "device_paused" } }, { 200, "<html>" } }) do
            env.server.fail["/v1/inbox"] = function() return a[1], a[2] end
            check(items)
            T.eq(env.server.last(), "/v1/inbox tok-1")
            T.eq(slots(), "tok-0 tok-1", a[2])
        end
        env.server.fail = {}
        check(items)
        T.eq(slots(), "tok-1 nil")
    end)

    T.it("a stopped check: no answer changes nothing, a saved book is an answer", function()
        local p, items = paired({ token_next = "tok-1" })
        find_item(items, "Check now").callback()
        p:onSuspend()
        run_polls()
        T.eq(slots(), "tok-0 tok-1")
        p:onResume()
        find_item(items, "Check now").callback()
        journal_a_book()
        p:onSuspend()
        run_polls()
        T.eq(slots(), "tok-1 nil")
        -- KOReader itself ended in the middle of the check
        paired({ token_next = "tok-1" })
        journal_a_book()
        restart()
        take(3).f()
        T.eq(slots(), "tok-1 nil")
        T.no(H.exists(env.settings_dir .. "/tokindle_journal.json"))
    end)

    T.it("suspend during the ask stops it; it asks again the next day", function()
        local p, items = paired()
        check(items)
        T.eq(#env.child_fns, 2)
        env.child_fns[2](nil, 2) -- the answer is in the pipe, not read yet
        p:onSuspend()
        T.eq(env.done[2], true, "the child is stopped")
        run_polls()
        T.eq(slots(), "tok-0 nil")
        p:onResume()
        check(items)
        T.eq(env.server.last(), "/v1/inbox tok-0")
        T.eq(#env.child_fns, 3)
        with_clock(DAY + 60, function()
            check(items)
            run_child()
            T.eq(slots(), "tok-0 tok-2")
        end)
    end)

    T.it("Unpair revokes the token in use and clears both slots", function()
        local _, items = paired({ token_next = "tok-1" })
        env.server.next = "tok-1"
        find_item(items, "Unpair").callback()
        env.shown[#env.shown].ok_callback()
        T.eq(slots(), "nil nil")
        run_child()
        T.eq(env.server.last(), "/v1/token/revoke tok-1")
        T.ok(env.server.revoked)
        T.eq(#env.child_fns, 1)
        T.no(texts():find("could not be reached", 1, true))
    end)

    T.it("Unpair when the server does not know the new token: the old one is revoked", function()
        local _, items = paired({ token_next = "tok-gone" })
        find_item(items, "Unpair").callback()
        env.shown[#env.shown].ok_callback()
        run_child()
        run_child()
        T.eq(env.server.last(), "/v1/token/revoke tok-0")
        T.ok(env.server.revoked)
        T.no(texts():find("could not be reached", 1, true))
        no_leak()
    end)

    --- The server's answer to a revoke: `tok-old` is from an older pairing
    -- that is already cancelled, and so is every token passed in.
    local function cancelled(...)
        local gone = { ["tok-old"] = true }
        for _, t in ipairs({ ... }) do gone[t] = true end
        env.server.fail["/v1/token/revoke"] = function(token, answer)
            if gone[token] then return 401, { error = "token_revoked", message = "m" } end
            return answer("/v1/token/revoke", token)
        end
    end

    T.it("Unpair with a token_next left over from an older, revoked pairing: the token in use is revoked", function()
        local _, items = paired({ token_next = "tok-old" })
        cancelled()
        find_item(items, "Unpair").callback()
        env.shown[#env.shown].ok_callback()
        run_child()
        T.no(env.server.revoked)
        run_child()
        T.eq(env.server.last(), "/v1/token/revoke tok-0")
        T.ok(env.server.revoked)
        T.no(texts():find("could not be reached", 1, true))
        no_leak()
    end)

    T.it("Unpair with a stale token_next: says so when the token in use could not be revoked", function()
        local _, items = paired({ token_next = "tok-old" })
        env.server.fail["/v1/token/revoke"] = function(token)
            if token == "tok-old" then return 401, { error = "token_revoked", message = "m" } end
            return nil, "timeout"
        end
        find_item(items, "Unpair").callback()
        env.shown[#env.shown].ok_callback()
        run_child()
        run_child()
        T.eq(env.server.last(), "/v1/token/revoke tok-0")
        T.ok(texts():find("could not be reached", 1, true))
    end)

    T.it("Unpair when both tokens are already cancelled: done, nothing more is shown", function()
        local _, items = paired({ token_next = "tok-old" })
        cancelled("tok-0")
        find_item(items, "Unpair").callback()
        env.shown[#env.shown].ok_callback()
        run_child()
        run_child()
        T.eq(#env.child_fns, 2)
        T.no(texts():find("could not be reached", 1, true))
    end)

    T.it("Pair again with a stale token_next: the token in use is revoked before pairing", function()
        local _, items = paired({ token_next = "tok-old" })
        cancelled()
        find_item(settings_of(items), "Pair again").callback()
        env.shown[#env.shown].ok_callback()
        run_child()
        run_child()
        T.eq(env.server.last(), "/v1/token/revoke tok-0")
        T.ok(env.server.revoked)
        T.eq(slots(), "nil nil")
    end)

    T.it("Unpair during the ask: the answer is not kept", function()
        local _, items = paired()
        check(items)
        env.child_fns[2](nil, 2)
        find_item(items, "Unpair").callback()
        env.shown[#env.shown].ok_callback()
        run_polls()
        T.eq(slots(), "nil nil")
        T.eq(#env.child_fns, 3, "the revoke follows")
        run_child()
        T.eq(env.server.last(), "/v1/token/revoke tok-0")
    end)

    T.it("Pair again clears both slots, also when the old pairing could not be revoked", function()
        for _, revoke_works in ipairs({ true, false }) do
            local _, items = paired({ token_next = "tok-1" })
            env.server.next = "tok-1"
            find_item(settings_of(items), "Pair again").callback()
            env.shown[#env.shown].ok_callback()
            if not revoke_works then
                env.server.fail["/v1/token/revoke"] = function() return nil, "timeout" end
            end
            run_child()
            T.eq(env.server.last(), "/v1/token/revoke tok-1")
            T.eq(slots(), revoke_works and "nil nil" or "tok-0 tok-1")
            finish_child(#env.child_fns, { kind = "ok", device_code = "dc", user_code = "123456",
                verify_url = "https://tokindle.in/connect?code=123456", interval = 5, expires_in = 600 })
            take(5).f()
            finish_child(#env.child_fns, { kind = "ok", state = "approved", token = "tok-new" })
            T.eq(slots(), "tok-new nil")
        end
    end)
end)

-- later spec files load the real ones
for _, name in ipairs({ "tokindle/transport", "socketutil", "socket.http", "ssl.https", "ssl", "socket",
    "socket.url", "ltn12", "util", "ffi/sha2" }) do
    package.loaded[name] = nil
end

T.describe("main.lua: the 90 second interval", function()
    --- A paired device that starts with `interval` chosen. opts: standby
    -- (what Device:canStandby() says; nil: no such method), wifi_off, sched.
    local function started(interval, opts)
        opts = opts or {}
        return load_plugin({ before = function(e)
            e.disk.main = { token = "tok", interval_min = interval, sched = opts.sched }
            e.disk.mtime = os.time()
            e.can_standby = opts.standby
            e.wifi_off = opts.wifi_off
        end })
    end

    --- The periodic timer: the only thing scheduled a minute or more ahead.
    local function timers()
        local out = {}
        for _, s in ipairs(env.scheduled) do
            if s.s >= 60 then out[#out + 1] = s end
        end
        return out
    end

    local function timer_secs()
        local t = timers()
        T.eq(#t, 1, "one periodic timer")
        return t[1].s
    end

    --- Every text that shows the interval, as one menu renders it.
    local function shown_texts(menu)
        env.shown = {}
        local items = menu.tokindle.sub_item_table_func()
        find_item(items, "Inbox:").callback()
        return {
            status = texts():match("Automatic checks: [^\n]*"),
            settings = find_item(items, "Settings").text_func(),
            row = find_item(settings_of(items), "Check interval").text_func(),
            help = find_item(items, "Check now").help_text_func(),
        }
    end

    local function help_text(every)
        return "Asks the server for new books now. Automatic checks also run " .. every
            .. " while the device is awake."
    end

    T.it("offers three named choices, and every other text says the time", function()
        local _, menu = started(15)
        local interval = find_item(settings_of(menu.tokindle.sub_item_table_func()), "Check interval")
        local choices = interval.sub_item_table_func()
        T.eq(#choices, 3)
        for i, c in ipairs({
            { label = "Fast: every 90 seconds (uses more battery)", min = 1.5, secs = 90,
                name = "Fast", every = "every 90 seconds", help = "every 90 seconds" },
            { label = "Normal: every 15 minutes", min = 15, secs = 900,
                name = "Normal", every = "every 15 min", help = "every 15 minutes" },
            { label = "Battery saver: every hour", min = 60, secs = 3600,
                name = "Battery saver", every = "every hour", help = "every hour" },
        }) do
            T.eq(choices[i].text, c.label)
            choices[i].callback()
            T.ok(choices[i].checked_func())
            T.eq(env.disk.main.interval_min, c.min)
            T.eq(timer_secs(), c.secs)
            local got = shown_texts(menu)
            T.eq(got.status, "Automatic checks: " .. c.every)
            T.eq(got.settings, "Settings: " .. c.every)
            T.eq(got.row, "Check interval: " .. c.name)
            T.eq(got.help, help_text(c.help))
        end
    end)

    T.it("a removed choice that was stored shows as the one it moved to", function()
        for _, c in ipairs({ { 30, "Normal", "every 15 min" }, { 180, "Battery saver", "every hour" } }) do
            local _, menu = started(c[1])
            local got = shown_texts(menu)
            T.eq(got.row, "Check interval: " .. c[2])
            T.eq(got.settings, "Settings: " .. c[3])
        end
    end)

    T.it("without standby the timer stays at 90 s while Wi-Fi is down", function()
        for _, standby in ipairs({ "no method", false }) do
            if standby == "no method" then standby = nil end
            started(1.5, { wifi_off = true, standby = standby })
            T.eq(timer_secs(), 90)
        end
    end)

    T.it("refused checks cost nothing and leave the timer armed", function()
        started(1.5, { wifi_off = true })
        for _ = 1, 100 do
            take(90).f()
            T.eq(timer_secs(), 90)
        end
        T.eq(#env.child_fns, 0, "no fork")
        env.wifi_off = false
        take(90).f()
        T.eq(#env.child_fns, 1, "the check runs")
        T.eq(#env.disk.main.sched.recent, 1, "only the real check is recorded")
        T.eq(timer_secs(), 90)
    end)

    T.it("a device that can standby waits 15 minutes while Wi-Fi is down", function()
        started(1.5, { standby = true, wifi_off = true })
        T.eq(timer_secs(), 900)
        take(900).f()
        T.eq(#env.child_fns, 0)
        T.eq(timer_secs(), 900, "still armed after the refused check")
    end)

    T.it("a device that can standby uses 90 s while Wi-Fi is up", function()
        started(1.5, { standby = true })
        T.eq(timer_secs(), 90)
        env.wifi_off = true
        take(90).f()
        T.eq(timer_secs(), 900, "Wi-Fi went down")
    end)

    T.it("back to 90 s when Wi-Fi connects and the check runs", function()
        local p = started(1.5, { standby = true, wifi_off = true })
        env.wifi_off = false
        p:onNetworkConnected()
        take(5).f()
        T.eq(#env.child_fns, 1)
        T.eq(timer_secs(), 90)
    end)

    T.it("back to 90 s when Wi-Fi connects and the check is refused", function()
        local now = os.time()
        local p = started(1.5, { standby = true, wifi_off = true,
            sched = { last_attempt = now, failures = 0, not_before = 0, recent = { now } } })
        env.wifi_off = false
        p:onNetworkConnected()
        take(5).f()
        T.eq(#env.child_fns, 0, "refused: checked less than a minute ago")
        T.eq(timer_secs(), 90)
    end)

    T.it("a network connection does not push away a timer that was not slowed", function()
        for _, c in ipairs({ { 1.5, false }, { 60, true } }) do
            local now = os.time()
            local p = started(c[1], { standby = c[2],
                sched = { last_attempt = now, failures = 0, not_before = 0, recent = { now } } })
            local before = timers()[1]
            p:onNetworkConnected()
            take(5).f()
            T.eq(timers()[1], before, "the same timer")
        end
    end)

    T.it("longer intervals are the same with Wi-Fi down", function()
        started(60, { standby = true, wifi_off = true })
        T.eq(timer_secs(), 3600)
    end)
end)

T.describe("shortcuts (gestures and SimpleUI)", function()
    --- SimpleUI's store of the user's own quick actions, which outlives restarts.
    local function simpleui(e)
        e.sui = e.sui or { list = {}, cfg = {}, settings = {} }
        local sui = e.sui
        -- its settings store: the swipe-down panel keeps its buttons there
        package.loaded["infra/sui_store"] = {
            readSetting = function(_, k) return sui.settings[k] end,
            saveSetting = function(_, k, v) sui.settings[k] = v end,
        }
        package.loaded["features/sui_quickactions"] = {
            getCustomQAList = function() return sui.list end,
            saveCustomQAList = function(l) sui.list = l end,
            getCustomQAConfig = function(id) return sui.cfg[id] or {} end,
            nextCustomQAId = function() return "custom_qa_" .. (#sui.list + 1) end,
            saveCustomQAConfig = function(id, label, path, collection, icon, key, method, action)
                sui.cfg[id] = { label = label, path = path, collection = collection, icon = icon,
                    plugin_key = key, plugin_method = method, dispatcher_action = action }
            end,
        }
    end

    T.it("registers a KOReader action that gestures and quick menus can use", function()
        load_plugin()
        local a = env.actions.tokindle_check_inbox
        T.ok(a, "action registered")
        T.eq(a.event, "ToKindleCheckInbox")
        T.eq(a.category, "none")
        T.ok(a.general, "listed under General")
        T.ok(a.title:find("toKindle", 1, true))
    end)

    T.it("the action checks the inbox, as Check now does", function()
        local p, menu = load_plugin()
        pair(menu)
        local before = #env.child_fns
        T.ok(p:onToKindleCheckInbox(), "the event is consumed")
        T.eq(#env.child_fns, before + 1)
        T.ok(texts():find("Checking toKindle Inbox", 1, true))
    end)

    T.it("an unpaired device is told to pair, without asking for Wi-Fi", function()
        local p = load_plugin()
        env.online = false
        p:onToKindleCheckInbox()
        T.ok(texts():find("Pair this device first", 1, true))
        T.eq(#env.child_fns, 0)
    end)

    T.it("offline, the check waits for the network like the menu does", function()
        local p, menu = load_plugin()
        pair(menu)
        env.online = false
        local before = #env.child_fns
        p:onToKindleCheckInbox()
        T.eq(#env.child_fns, before)
    end)

    local SLOTS = "simpleui_qs_bar_slots"

    T.it("adds a SimpleUI quick action with the toKindle icon", function()
        local p = load_plugin({ before = simpleui })
        T.eq(#env.sui.list, 1)
        local q = env.sui.cfg[env.sui.list[1]]
        T.eq(q.label, "Sync") -- longer ones are cut off in the panel
        -- called on the plugin itself: an event would not reach it from
        -- SimpleUI's home screen
        T.eq(q.plugin_key, "tokindle")
        -- KOReader turns every on...() of a plugin into a callable table,
        -- which SimpleUI does not accept as a method
        T.no(q.plugin_method:match("^on"), "not an event handler name")
        T.eq(type(p[q.plugin_method]), "function")
        T.eq(q.dispatcher_action, nil)
        T.eq(q.icon, p.path .. "/icons/tokindle.png")
        T.ok(H.exists(q.icon), "the icon file ships with the plugin")
    end)

    T.it("puts it in the panel that swipes down, after the user's buttons", function()
        load_plugin({ before = function(e)
            simpleui(e)
            e.sui.settings[SLOTS] = { "wifi_toggle", "night_mode" }
        end })
        local slots = env.sui.settings[SLOTS]
        T.eq(#slots, 3)
        T.eq(slots[1], "wifi_toggle")
        T.eq(slots[3], env.sui.list[1])
    end)

    T.it("leaves a full panel as it is", function()
        load_plugin({ before = function(e)
            simpleui(e)
            e.sui.settings[SLOTS] = { "a", "b", "c", "d", "e", "f" }
        end })
        T.eq(#env.sui.settings[SLOTS], 6)
        T.eq(#env.sui.list, 1, "still there to be added by hand")
    end)

    T.it("adds it once only, so a removed button stays removed", function()
        local p = load_plugin({ before = simpleui })
        local Plugin = getmetatable(p)
        local function again()
            Plugin:new{ path = p.path, ui = { menu = { registerToMainMenu = function() end } } }
        end
        again()
        T.eq(#env.sui.list, 1, "not doubled by the next book or start")
        T.eq(#env.sui.settings[SLOTS], 1)
        env.sui.list, env.sui.settings[SLOTS] = {}, {}
        again()
        T.eq(#env.sui.list, 0, "not brought back")
        T.eq(#env.sui.settings[SLOTS], 0)
    end)

    --- A button as 0.1.9 saved it, under `label`, with its "added" mark.
    local function from_019(label, mark)
        return function(e)
            simpleui(e)
            e.sui.list = { "custom_qa_1" }
            e.sui.cfg.custom_qa_1 = { label = label, icon = "i.png",
                plugin_key = "tokindle", plugin_method = "checkInbox" }
            e.disk = { main = { sui_button = mark }, mtime = os.time() }
        end
    end

    T.it("renames the Inbox button that 0.1.9 made", function()
        load_plugin({ before = from_019("Inbox", true) })
        local q = env.sui.cfg.custom_qa_1
        T.eq(q.label, "Sync")
        T.eq(q.icon, "i.png")
        T.eq(q.plugin_key, "tokindle")
        T.eq(q.plugin_method, "checkInbox")
        T.eq(#env.sui.list, 1, "no second button")
        T.eq(env.disk.main.sui_button, 2, "remembered")
    end)

    T.it("keeps a name the user gave that button", function()
        load_plugin({ before = from_019("Mine", true) })
        T.eq(env.sui.cfg.custom_qa_1.label, "Mine")
    end)

    T.it("renames once only", function()
        load_plugin({ before = from_019("Inbox", 2) })
        T.eq(env.sui.cfg.custom_qa_1.label, "Inbox")
    end)

    T.it("does not add a second one next to a button the user made", function()
        load_plugin({ before = function(e)
            simpleui(e)
            e.sui.list = { "custom_qa_1" }
            e.sui.cfg.custom_qa_1 = { label = "Mine", dispatcher_action = "tokindle_check_inbox" }
        end })
        T.eq(#env.sui.list, 1)
    end)

    T.it("starts without SimpleUI", function()
        load_plugin()
        for _, line in ipairs(env.log) do
            T.no(line:find("shortcut", 1, true), line)
        end
    end)
end)

T.describe("main.lua: sharing reading outcomes", function()
    local function saved() return env.disk.main or env.disk.old or {} end
    local function share_box()
        for i = #env.shown, 1, -1 do
            local w = env.shown[i]
            if w.text and w.text:find("Share what you read with toKindle?", 1, true) then return w end
        end
    end
    local function run_delay(s)
        for i, e in ipairs(env.scheduled) do
            if e.s == s then
                table.remove(env.scheduled, i).f()
                return true
            end
        end
        return false
    end
    local function good_check(menu, extra)
        find_item(menu.tokindle.sub_item_table_func(), "Check now").callback()
        local res = { status = "ok", list_kind = "ok", waiting = 0, errors = {}, delivered = {} }
        for k, v in pairs(extra or {}) do res[k] = v end
        finish_child(#env.child_fns, res)
    end

    T.it("asks right after pairing; Share turns it on, and the menu shows it", function()
        local _, menu = load_plugin()
        pair(menu)
        local box = share_box()
        T.ok(box, "asked after pairing")
        T.ok(box.text:find("This device is paired", 1, true), "with the pairing notice")
        T.eq(box.ok_text, "Share")
        T.eq(saved().share_outcomes, nil, "nothing decided before the answer")
        box.ok_callback()
        T.eq(saved().share_outcomes, true)
        local item = find_item(settings_of(menu.tokindle.sub_item_table_func()), "Share what I read with toKindle")
        T.ok(item.checked_func())
        item.callback()
        T.eq(saved().share_outcomes, false, "the menu turns it off")
        T.no(item.checked_func())
    end)

    T.it("Don't share, or tapping the box away, is a no and is not asked again", function()
        local _, menu = load_plugin()
        pair(menu)
        share_box().cancel_callback()
        T.eq(saved().share_outcomes, false)
        local first = share_box()
        good_check(menu)
        T.no(run_delay(7), "no second question")
        T.eq(share_box(), first, "only the first box")
    end)

    T.it("a device paired before is asked once, after a good check", function()
        local _, menu = load_plugin({ before = function(e)
            e.disk.main = { token = "tok" }
            e.disk.mtime = os.time()
        end })
        good_check(menu)
        T.ok(run_delay(7), "offer queued")
        local box = share_box()
        T.ok(box, "asked")
        T.no(box.text:find("This device is paired", 1, true))
        box.ok_callback()
        T.eq(saved().share_outcomes, true)
        good_check(menu)
        T.no(run_delay(7), "asked once")
    end)

    T.it("keeps what the check sent: today's day and each book's outcome", function()
        local _, menu = load_plugin({ before = function(e)
            e.disk.main = { token = "tok", share_outcomes = true,
                delivered = { { id = "i1", path = "/x.epub", delivered_at = os.time() - 100 } } }
            e.disk.mtime = os.time()
        end })
        good_check(menu, { outcomes = { kind = "ok", day = "2026-12-18",
            sent = { { id = "i1", outcome = "read", day = "2026-12-18" } }, md5s = { i1 = "abc" } } })
        T.eq(saved().outcomes_day, "2026-12-18")
        T.eq(saved().delivered[1].sent_outcome, "read")
        T.eq(saved().delivered[1].md5, "abc")
        T.eq(saved().outcomes_retry_at, nil)
    end)

    T.it("a failed send waits an hour before the next try", function()
        local _, menu = load_plugin({ before = function(e)
            e.disk.main = { token = "tok", share_outcomes = true }
            e.disk.mtime = os.time()
        end })
        good_check(menu, { outcomes = { kind = "transient", day = "2026-12-18" } })
        T.eq(saved().outcomes_day, nil)
        T.ok(saved().outcomes_retry_at >= os.time() + 3500)
    end)

    -- KOReader's ReadCollection, as far as the plugin uses it
    local function fake_collections()
        local rc = { coll = {}, writes = 0, reads = 0 }
        function rc:_read() self.reads = self.reads + 1 end
        function rc:addCollection(name) self.coll[name] = {} end
        function rc:isFileInCollection(file, name) return self.coll[name] ~= nil and self.coll[name][file] ~= nil end
        function rc:addItem(file, name) self.coll[name][file] = { file = file } end
        function rc:removeItem(file, name, no_write)
            self.coll[name][file] = nil
            if not no_write then self.writes = self.writes + 1 end
        end
        function rc:write() self.writes = self.writes + 1 end
        package.loaded["readcollection"] = rc
        return rc
    end
    local UNREAD = "toKindle: Unread"
    local function unread_check(menu, outcome)
        good_check(menu, { outcomes = { kind = "ok", day = "2026-12-18",
            sent = { { id = "a1", outcome = outcome, day = "2026-12-18" } } } })
    end
    local function reminders()
        local n = 0
        for _, w in ipairs(env.shown) do
            if w.text and w.text:find("still unread", 1, true) then n = n + 1 end
        end
        return n
    end

    T.it("an article nobody opened goes in the Unread collection, with one reminder", function()
        local dir = H.tmpdir()
        local file = dir .. "/a.epub"
        H.write(file, "x")
        local _, menu = load_plugin({ before = function(e)
            e.disk.main = { token = "tok", share_outcomes = true,
                delivered = { { id = "a1", path = file, delivered_at = os.time() - 8 * 86400 } } }
            e.disk.mtime = os.time()
        end })
        local rc = fake_collections()
        unread_check(menu, "untouched")
        T.ok(rc.coll[UNREAD] and rc.coll[UNREAD][file], "in the collection")
        T.eq(rc.writes, 1)
        T.eq(saved().delivered[1].in_unread, true)
        T.eq(saved().delivered[1].reminded, true)
        T.eq(reminders(), 1)
        local text
        for _, w in ipairs(env.shown) do
            if w.text and w.text:find("still unread", 1, true) then text = w.text end
        end
        T.eq(text, '1 article toKindle sent is still unread. It\'s in the "toKindle: Unread" collection.')
        -- opened later: out of the collection, and no new reminder
        unread_check(menu, "read")
        T.eq(rc.coll[UNREAD][file], nil, "out again")
        T.eq(saved().delivered[1].in_unread, nil)
        T.eq(reminders(), 1, "reminded once")
        H.rmdir(dir)
    end)

    T.it("a Calibre book never goes in; turning it off keeps articles out too", function()
        local dir = H.tmpdir()
        local file = dir .. "/b.epub"
        H.write(file, "x")
        local _, menu = load_plugin({ before = function(e)
            e.disk.main = { token = "tok", share_outcomes = true,
                delivered = { { id = "a1", path = file, uuid = "u-1", delivered_at = os.time() - 22 * 86400 } } }
            e.disk.mtime = os.time()
        end })
        local rc = fake_collections()
        unread_check(menu, "untouched")
        T.eq(rc.coll[UNREAD], nil, "a Calibre book stays where Calibre put it")
        T.eq(reminders(), 0)

        local _, menu2 = load_plugin({ before = function(e)
            e.disk.main = { token = "tok", share_outcomes = true,
                delivered = { { id = "a1", path = file, delivered_at = os.time() - 8 * 86400 } } }
            e.disk.mtime = os.time()
        end })
        local rc2 = fake_collections()
        local item = find_item(settings_of(menu2.tokindle.sub_item_table_func()), "Keep unread articles handy")
        T.ok(item.checked_func(), "on by default")
        item.callback()
        T.eq(saved().bring_back, false)
        T.no(item.checked_func())
        unread_check(menu2, "untouched")
        T.eq(rc2.coll[UNREAD], nil)
        T.eq(reminders(), 0)
        H.rmdir(dir)
    end)

    T.it("a broken collection file does not stop the check", function()
        local _, menu = load_plugin({ before = function(e)
            e.disk.main = { token = "tok", share_outcomes = true,
                delivered = { { id = "a1", path = "/nowhere/a.epub", delivered_at = os.time() - 8 * 86400 } } }
            e.disk.mtime = os.time()
        end })
        package.loaded["readcollection"] = { _read = function() error("bad file") end }
        unread_check(menu, "untouched")
        T.eq(saved().outcomes_day, "2026-12-18", "the send is still kept")
        T.eq(saved().delivered[1].sent_outcome, "untouched")
        T.eq(saved().delivered[1].in_unread, nil)
        T.eq(saved().delivered[1].reminded, nil, "no reminder about a collection it could not fill")
    end)

    T.it("unpairing forgets the answer, so a new pairing asks again", function()
        local _, menu = load_plugin()
        pair(menu)
        share_box().ok_callback()
        T.eq(saved().share_outcomes, true)
        find_item(menu.tokindle.sub_item_table_func(), "Unpair").callback()
        env.shown[#env.shown].ok_callback()
        T.eq(saved().share_outcomes, nil)
    end)
end)
