-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
One-tap update of this plugin from its GitHub releases (design
koreader-update-design.md). Pure Lua: the network, the file system, the
hasher and the zip reader are injected, so the specs run with fakes. The
KOReader adapters for them live in updateio.lua.

- Check: GET the latest release of athrvk/tokindle.koplugin (no token, no
  device name). Drafts, pre-releases and tags that are not vX.Y.Z are never
  offered. The asset must be "tokindle.koplugin-X.Y.Z.zip" at the pinned
  GitHub download address, with a sha256 digest.
- Install (run_child, in the background subprocess): ask GitHub again and
  go on only if the same release is still the latest (a pulled release is
  never installed); download (GitHub answers with a redirect to its asset
  host; only https GitHub hosts are followed); check the size, the sha256
  of the stream and of the file on disk, and the zip signature; check
  every zip entry and the zip's _meta.lua version; unpack into
  "<live>.update-new"; read every file back and compile each .lua; sync;
  swap: live -> .update-old, .update-new -> live, sync, delete .update-old.
  If the second rename fails, .update-old is moved back. The parent is
  checked before the unpack and before the swap. Any failure leaves the
  running version in place.
- A crash between the two renames leaves no live folder, and KOReader then
  loads no toKindle code at all, so nothing can restore it at the next
  start: the plugin must be installed again by hand. The window is two
  renames and a sync. Within the same session the parent repairs it
  (after_failure).

fs = {
  kind(path)        -> "directory" | "file" | "link" | nil (does not follow links)
  is_dir(path)      -> bool
  exists(path)      -> bool
  list(dir)         -> names (no "." or "..")
  mkdir(path)       -> true | nil, err
  write(path, data) -> true | nil, err   (flushed, synced and closed)
  read(path)        -> data | nil, err
  rename(a, b)      -> true | nil, err
  remove(path)      -> true | nil, err   (a file, a link or an empty folder)
  sync()            -> flushes everything to storage (optional)
}
archive = { open(path) -> reader | nil, err }
reader  = { entries() -> { {path, mode, size} } | nil, err;
            read(path) -> data | nil, err;  close() }
]]

local api = require("tokindle/api")

local M = {}

M.API_URL = "https://api.github.com/repos/athrvk/tokindle.koplugin/releases/latest"
M.DOWNLOAD_PREFIX = "https://github.com/athrvk/tokindle.koplugin/releases/download/"
M.ROOT = "tokindle.koplugin"
-- Names only this plugin creates (a user's own ".old" backup is left alone).
M.NEW_SUFFIX = ".update-new"
M.OLD_SUFFIX = ".update-old"

M.CHECK_EVERY = 24 * 3600     -- automatic checks: at most once a day
M.SNOOZE = 7 * 24 * 3600      -- "Not now": quiet for 7 days for that version
M.MAX_JSON = 512 * 1024       -- the release answer (notes included)
M.MAX_ZIP = 5 * 1024 * 1024   -- the release zip is about 160 KB
M.MAX_ENTRIES = 200
M.MAX_UNPACKED = 8 * 1024 * 1024
M.MAX_REDIRECTS = 3
M.LOCK_FRESH = 15 * 60        -- an install lock younger than this is live
M.ZIP_MAGIC = "PK\3\4"
M.READ_CHUNK = 64 * 1024

local function nn(v, null)
    if v == nil or (null ~= nil and v == null) then
        return nil
    end
    return v
end

---------------------------------------------------------------- versions

--- "vX.Y.Z" or "X.Y.Z" -> { X, Y, Z } (numbers); anything else -> nil.
function M.parse_version(s)
    if type(s) ~= "string" then
        return nil
    end
    local a, b, c = s:match("^v?(%d+)%.(%d+)%.(%d+)$")
    if not a or #a > 9 or #b > 9 or #c > 9 then
        return nil
    end
    return { tonumber(a), tonumber(b), tonumber(c) }
end

--- True when version `a` is newer than version `b` (both strings).
function M.is_newer(a, b)
    local va, vb = M.parse_version(a), M.parse_version(b)
    if not va or not vb then
        return false
    end
    for i = 1, 3 do
        if va[i] ~= vb[i] then
            return va[i] > vb[i]
        end
    end
    return false
end

function M.asset_name(version)
    return M.ROOT .. "-" .. version .. ".zip"
end

---------------------------------------------------------------- addresses

--- The asset address must sit under the pinned GitHub download prefix.
function M.url_allowed(url)
    if type(url) ~= "string" or url:sub(1, #M.DOWNLOAD_PREFIX) ~= M.DOWNLOAD_PREFIX then
        return false
    end
    local rest = url:sub(#M.DOWNLOAD_PREFIX + 1)
    return rest:match("^[%w%._%-/]+$") ~= nil and not rest:find("..", 1, true)
        and not rest:find("//", 1, true)
end

--- Where GitHub may redirect the download: https, default port, no user
-- info, and a host that is exactly github.com or ends in
-- .githubusercontent.com (letters, digits, dots and hyphens only). The
-- file is checked against the release digest afterwards anyway.
function M.redirect_allowed(url)
    if type(url) ~= "string" then
        return false
    end
    local host = url:match("^https://([^/?#]+)")
    if not host or not host:match("^[%w%.%-]+$") then
        return false
    end
    host = host:lower()
    local suffix = ".githubusercontent.com"
    return host == "github.com"
        or (#host > #suffix and host:sub(-#suffix) == suffix and host:sub(1, 1) ~= ".")
end

---------------------------------------------------------------- release answer

local function is_size(n)
    return type(n) == "number" and n > 0 and n == math.floor(n) and n <= M.MAX_ZIP
end

--- Checks a release record (from parse_release or the settings file).
function M.valid_release(rel)
    if type(rel) ~= "table" or type(rel.version) ~= "string" or not M.parse_version(rel.version)
        or rel.version:sub(1, 1) == "v" or rel.tag ~= "v" .. rel.version then
        return false
    end
    if rel.url ~= M.DOWNLOAD_PREFIX .. rel.tag .. "/" .. M.asset_name(rel.version)
        or not M.url_allowed(rel.url) then
        return false
    end
    return is_size(rel.size) and type(rel.sha256) == "string" and rel.sha256:match("^[0-9a-f]+$") ~= nil
        and #rel.sha256 == 64
end

--- GitHub's releases/latest answer -> { version, tag, url, size, sha256 },
-- or nil and a reason. `null` is the JSON codec's null sentinel.
function M.parse_release(data, null)
    if type(data) ~= "table" then
        return nil, "not an object"
    end
    if nn(data.draft, null) == true or nn(data.prerelease, null) == true then
        return nil, "draft or pre-release"
    end
    local tag = nn(data.tag_name, null)
    if type(tag) ~= "string" or not tag:match("^v%d+%.%d+%.%d+$") or not M.parse_version(tag) then
        return nil, "tag is not vX.Y.Z"
    end
    local version = tag:sub(2)
    local assets = nn(data.assets, null)
    if type(assets) ~= "table" then
        return nil, "no assets"
    end
    local name = M.asset_name(version)
    local asset
    for _, a in ipairs(assets) do
        if type(a) == "table" and nn(a.name, null) == name then
            asset = a
            break
        end
    end
    if not asset then
        return nil, "no " .. name
    end
    local digest = nn(asset.digest, null)
    local hex = type(digest) == "string" and digest:match("^sha256:(%x+)$")
    if not hex or #hex ~= 64 then
        return nil, "no sha256 digest"
    end
    local rel = {
        version = version,
        tag = tag,
        url = nn(asset.browser_download_url, null),
        size = nn(asset.size, null),
        sha256 = hex:lower(),
    }
    if not M.valid_release(rel) then
        return nil, "asset address or size not accepted"
    end
    return rel
end

---------------------------------------------------------------- state

-- Settings keys (settings.lua): update_auto, update_checked,
-- update_available (a release record), update_snooze = { version, till }.

function M.due(st, now)
    local t = tonumber(st.update_checked)
    return not t or now < t or now - t >= M.CHECK_EVERY
end

--- Stores the result of a check. `rel` may be nil (nothing newer).
function M.record_check(st, rel, current, now)
    st.update_checked = now
    if M.valid_release(rel) and M.is_newer(rel.version, current) then
        st.update_available = {
            version = rel.version, tag = rel.tag, url = rel.url, size = rel.size, sha256 = rel.sha256,
        }
    else
        st.update_available = nil
    end
end

--- The stored release, if it is still valid and newer than `current`.
function M.available(st, current)
    local rel = st.update_available
    if M.valid_release(rel) and M.is_newer(rel.version, current) then
        return rel
    end
    return nil
end

function M.should_offer(st, version, now)
    local s = st.update_snooze
    if type(s) == "table" and s.version == version and tonumber(s.till) and now < tonumber(s.till) then
        return false
    end
    return true
end

function M.snooze(st, version, now)
    st.update_snooze = { version = version, till = now + M.SNOOZE }
end

---------------------------------------------------------------- zip checks

--- Checks every entry before anything is written. Returns the list of
-- files { path, rel, size } (rel: the path inside the plugin folder), or
-- nil and a reason. Names are allow-listed: letters, digits, ".", "_",
-- "-" and "/" only, and no part may end in a dot.
function M.check_entries(entries, root)
    root = root or M.ROOT
    if type(entries) ~= "table" then
        return nil, "no entries"
    end
    if #entries > M.MAX_ENTRIES then
        return nil, "too many entries"
    end
    local prefix = root .. "/"
    local files, seen, total = {}, {}, 0
    local has_meta, has_main = false, false
    for _, e in ipairs(entries) do
        local p, mode = e.path, e.mode
        if type(p) ~= "string" or #p == 0 or #p > 255 then
            return nil, "bad entry name"
        end
        if not p:match("^[%w%._%-/]+$") then
            return nil, "bad entry name: " .. p:gsub("[^%w%._%-/]", "?")
        end
        if p:sub(1, 1) == "/" then
            return nil, "absolute path: " .. p
        end
        if mode ~= "file" and mode ~= "directory" then
            return nil, "not a file or folder: " .. p
        end
        if not (p == prefix and mode == "directory") then
            if p:sub(1, #prefix) ~= prefix then
                return nil, "outside " .. prefix .. ": " .. p
            end
            local rel = p:sub(#prefix + 1)
            if mode == "directory" then
                rel = rel:gsub("/$", "")
            end
            if rel == "" then
                return nil, "bad entry name: " .. p
            end
            for comp in (rel .. "/"):gmatch("([^/]*)/") do
                if comp == "" or comp:sub(-1) == "." then
                    return nil, "bad path: " .. p
                end
            end
            local key = rel:lower()
            if seen[key] then
                return nil, "duplicate entry: " .. p
            end
            seen[key] = true
            if mode == "file" then
                local size = tonumber(e.size)
                if not size or size < 0 or size ~= math.floor(size) then
                    return nil, "bad size: " .. p
                end
                if size == 0 then
                    -- no release file is empty; a 0 can also mean "size
                    -- unknown" (a zip written as a stream)
                    return nil, "empty file: " .. p
                end
                total = total + size
                if total > M.MAX_UNPACKED then
                    return nil, "zip too large when unpacked"
                end
                files[#files + 1] = { path = p, rel = rel, size = size }
                if rel == "_meta.lua" then has_meta = true end
                if rel == "main.lua" then has_main = true end
            end
        end
    end
    if not has_meta or not has_main then
        return nil, "not a plugin zip (no _meta.lua or main.lua)"
    end
    return files
end

--- The version in a _meta.lua text, read as text (never run).
function M.meta_version(text)
    if type(text) ~= "string" then
        return nil
    end
    return ("\n" .. text):match('[\n{,]%s*version%s*=%s*"([^"\n]+)"')
end

local function ensure_dirs(fs, dest, rel)
    local path = dest
    local comps = {}
    for comp in rel:gmatch("[^/]+") do
        comps[#comps + 1] = comp
    end
    for i = 1, #comps - 1 do
        path = path .. "/" .. comps[i]
        if not fs.is_dir(path) then
            local ok, err = fs.mkdir(path)
            if not ok then
                return nil, "cannot create a folder: " .. tostring(err)
            end
        end
    end
    return true
end

local function unpack_with(ctx, reader, dest, want_version)
    local fs = ctx.fs
    local entries, lerr = reader.entries()
    if not entries then
        return nil, "cannot list the zip: " .. tostring(lerr)
    end
    local files, why = M.check_entries(entries)
    if not files then
        return nil, why
    end
    local meta_path = M.ROOT .. "/_meta.lua"
    local meta, merr = reader.read(meta_path)
    if not meta then
        return nil, "cannot read _meta.lua: " .. tostring(merr)
    end
    local got = M.meta_version(meta)
    if got ~= want_version then
        return nil, "zip version " .. tostring(got) .. " is not " .. tostring(want_version)
    end
    local ok, err = fs.mkdir(dest)
    if not ok then
        return nil, "cannot create " .. dest .. ": " .. tostring(err)
    end
    local written = {}
    for _, f in ipairs(files) do
        if ctx.heartbeat then
            ctx.heartbeat()
        end
        local data, rerr
        if f.path == meta_path then
            data = meta
        else
            data, rerr = reader.read(f.path)
        end
        if not data then
            return nil, "cannot read " .. f.path .. ": " .. tostring(rerr)
        end
        if #data ~= f.size then
            return nil, "size mismatch: " .. f.path
        end
        ok, err = ensure_dirs(fs, dest, f.rel)
        if not ok then
            return nil, err
        end
        ok, err = fs.write(dest .. "/" .. f.rel, data)
        if not ok then
            return nil, "cannot write " .. f.rel .. ": " .. tostring(err)
        end
        written[#written + 1] = { rel = f.rel, data = data }
    end
    return true, written
end

--- Unpacks the plugin folder of the zip into `dest` (which must not exist).
-- Everything is checked before the first write. Returns true, written
-- ({ {rel, data} }) or nil, err.
function M.unpack(ctx, zip_path, dest, want_version)
    if ctx.fs.exists(dest) then
        return nil, "destination exists"
    end
    local reader, err = ctx.archive.open(zip_path)
    if not reader then
        return nil, "cannot open the zip: " .. tostring(err)
    end
    local ok, a, b = pcall(unpack_with, ctx, reader, dest, want_version)
    pcall(reader.close)
    if not ok then
        return nil, tostring(a)
    end
    return a, b
end

local function count_files(fs, dir)
    local n = 0
    for _, name in ipairs(fs.list(dir) or {}) do
        local p = dir .. "/" .. name
        local kind = fs.kind(p)
        if kind == "directory" then
            n = n + count_files(fs, p)
        else
            n = n + 1
        end
    end
    return n
end

--- Right before the swap: the folder holds exactly the written files,
-- each reads back byte for byte, and each .lua compiles (ctx.compile,
-- which never runs the code). Catches a short write on a full disk and a
-- folder changed under us.
function M.verify(ctx, dest, written)
    local fs = ctx.fs
    if count_files(fs, dest) ~= #written then
        return nil, "unexpected files in " .. dest
    end
    for _, w in ipairs(written) do
        local path = dest .. "/" .. w.rel
        local data = fs.read(path)
        if data ~= w.data then
            return nil, "file did not read back: " .. w.rel
        end
        if ctx.compile and w.rel:match("%.lua$") then
            local ok, err = ctx.compile(path)
            if not ok then
                return nil, "does not compile: " .. w.rel .. ": " .. tostring(err)
            end
        end
    end
    return true
end

---------------------------------------------------------------- folders

--- { live, new, old } for the live plugin folder (relative paths and "//"
-- from KOReader's plugin loader are fine).
function M.paths(live)
    if type(live) ~= "string" then
        return nil
    end
    live = live:gsub("/+", "/"):gsub("/$", "")
    if live == "" or live == "." then
        return nil
    end
    return { live = live, new = live .. M.NEW_SUFFIX, old = live .. M.OLD_SUFFIX }
end

--- Deletes a file or a folder tree. A link is removed, never followed.
function M.remove_tree(fs, path)
    local kind = fs.kind(path)
    if not kind then
        return true
    end
    if kind == "directory" then
        for _, name in ipairs(fs.list(path) or {}) do
            local ok, err = M.remove_tree(fs, path .. "/" .. name)
            if not ok then
                return nil, err
            end
        end
    end
    return fs.remove(path)
end

local function sync(fs)
    if fs.sync then
        pcall(fs.sync)
    end
end

--- live -> old, new -> live, sync, delete old. Returns true, or nil, err,
-- broken (true when even moving old back failed).
function M.swap(fs, live)
    local p = M.paths(live)
    if not p then
        return nil, "bad plugin path"
    end
    if not fs.is_dir(p.new) then
        return nil, "nothing to install"
    end
    if not fs.is_dir(p.live) then
        return nil, "plugin folder not found"
    end
    if fs.exists(p.old) then
        local ok, err = M.remove_tree(fs, p.old)
        if not ok then
            return nil, "cannot clear " .. p.old .. ": " .. tostring(err)
        end
    end
    local ok, err = fs.rename(p.live, p.old)
    if not ok then
        return nil, "cannot move the running version aside: " .. tostring(err)
    end
    ok, err = fs.rename(p.new, p.live)
    if not ok then
        local back, berr = fs.rename(p.old, p.live)
        if not back then
            return nil, "cannot restore the running version: " .. tostring(berr), true
        end
        return nil, "cannot put the new version in place: " .. tostring(err)
    end
    -- both renames on storage before the old version goes
    sync(fs)
    -- a leftover old folder is cleaned up at the next start
    M.remove_tree(fs, p.old)
    return true
end

--- Puts old back if the live folder is missing, then deletes leftover
-- new and old folders.
function M.recover(fs, live)
    local r = {}
    local p = M.paths(live)
    if not p then
        return r
    end
    if not fs.is_dir(p.live) and fs.is_dir(p.old) then
        if fs.rename(p.old, p.live) then
            r.restored = true
        end
    end
    if fs.is_dir(p.live) then
        if fs.exists(p.new) then
            r.removed_new = M.remove_tree(fs, p.new) and true or false
        end
        if fs.exists(p.old) then
            r.removed_old = M.remove_tree(fs, p.old) and true or false
        end
    end
    return r
end

--- An install lock (the time it was taken, as text) that is still live.
function M.lock_fresh(text, now)
    local t = tonumber(text)
    return t ~= nil and t <= now + 60 and now - t < M.LOCK_FRESH
end

--- At program start: leftovers of a crashed install, unless an install
-- child (from before a KOReader restart) may still be working.
function M.startup_cleanup(fs, live, lock_text, now)
    if M.lock_fresh(lock_text, now) then
        return { skipped = true }
    end
    return M.recover(fs, live)
end

--- In the UI process after an install that did not report success (it
-- failed, or its child was killed): repair the folders, then say what is
-- really on disk. Returns "installed" (the live folder holds `want`, so
-- the swap went through), "kept" (the running version is in place) or
-- "missing" (no live plugin folder: install again by hand).
function M.after_failure(fs, live, want, current)
    local r = M.recover(fs, live)
    local p = M.paths(live)
    if not p or not fs.is_dir(p.live) then
        return "missing", r
    end
    local got = M.meta_version(fs.read(p.live .. "/_meta.lua"))
    if got and got == want and got ~= current then
        return "installed", r
    end
    return "kept", r
end

---------------------------------------------------------------- network

--- GET the latest release. ctx = { transport, json, current }.
-- Returns { status = "ok", release = rel or nil } or { status = kind, error }.
function M.fetch_release(ctx)
    local buf = {}
    local code, headers = ctx.transport({
        url = M.API_URL,
        method = "GET",
        headers = { accept = "application/vnd.github+json" },
        sink_for = function()
            return api.capped_sink(buf, M.MAX_JSON)
        end,
    })
    if type(code) ~= "number" then
        return { status = api.transport_error_kind(headers), error = tostring(headers) }
    end
    if code == 404 then
        return { status = "ok" } -- no release yet
    end
    if code == 403 or code == 429 then
        return { status = "rate_limited", error = "http_" .. code }
    end
    if code ~= 200 then
        return { status = "transient", error = "http_" .. code }
    end
    local ok, data = pcall(ctx.json.decode, table.concat(buf))
    if not ok or type(data) ~= "table" then
        return { status = "transient", error = "bad_reply" }
    end
    local rel, why = M.parse_release(data, ctx.json.null)
    if not rel then
        return { status = "ok", note = why }
    end
    if not M.is_newer(rel.version, ctx.current) then
        return { status = "ok" }
    end
    return { status = "ok", release = rel }
end

--- sha256 of a file on disk, and its first bytes. Returns hex, head.
local function hash_file(ctx, path)
    local f = ctx.open(path, "rb")
    if not f then
        return nil
    end
    local hasher = ctx.new_hasher()
    local head
    while true do
        local chunk = f:read(M.READ_CHUNK)
        if not chunk then
            break
        end
        head = head or chunk:sub(1, #M.ZIP_MAGIC)
        hasher.update(chunk)
    end
    f:close()
    return hasher.hex(), head
end

local REDIRECT = { [301] = true, [302] = true, [303] = true, [307] = true, [308] = true }

--- Downloads the release zip to `path` and checks its size, the sha256 of
-- the bytes received and of the file on disk, and the zip signature.
-- ctx = { transport, new_hasher(), open(path, mode) -> file, remove(path),
--         alive() (optional), heartbeat() (optional) }
-- Returns true, or nil, kind, err.
function M.download(ctx, rel, path)
    if not M.valid_release(rel) then
        return nil, "url", "release address not accepted"
    end
    local url = rel.url
    for hop = 0, M.MAX_REDIRECTS do
        local hasher = ctx.new_hasher()
        local fh, written, sink_err, sink_kind = nil, 0, nil, nil
        local function stop(kind, msg)
            sink_kind, sink_err = kind, msg
            return nil, msg
        end
        local code, headers = ctx.transport({
            url = url,
            method = "GET",
            headers = { accept = "application/octet-stream" },
            sink_for = function(c)
                if c ~= 200 then
                    return api.capped_sink({}, 64 * 1024)
                end
                fh = ctx.open(path, "wb")
                if not fh then
                    stop("write", "cannot write the download")
                    return function() return nil, sink_err end
                end
                return function(chunk)
                    if chunk == nil then
                        return 1
                    end
                    if ctx.alive and not ctx.alive() then
                        return stop("aborted", "stopped")
                    end
                    written = written + #chunk
                    if written > rel.size then
                        return stop("size", "download larger than the release says")
                    end
                    local ok, werr = fh:write(chunk)
                    if not ok then
                        return stop("write", "write failed: " .. tostring(werr))
                    end
                    hasher.update(chunk)
                    if ctx.heartbeat then
                        ctx.heartbeat()
                    end
                    return 1
                end
            end,
        })
        if fh then
            local cok, cres, cerr = pcall(fh.close, fh)
            if not sink_err and (not cok or not cres) then
                stop("write", "write failed: " .. tostring(cok and cerr or cres))
            end
        end
        if sink_err then
            ctx.remove(path)
            return nil, sink_kind, sink_err
        end
        if type(code) ~= "number" then
            ctx.remove(path)
            return nil, api.transport_error_kind(headers), tostring(headers)
        end
        if code == 200 then
            if written ~= rel.size then
                ctx.remove(path)
                return nil, "size", "incomplete download"
            end
            if hasher.hex() ~= rel.sha256 then
                ctx.remove(path)
                return nil, "digest", "file check failed"
            end
            -- the bytes on disk are what gets unpacked: check those too
            local disk, head = hash_file(ctx, path)
            if disk ~= rel.sha256 then
                ctx.remove(path)
                return nil, "digest", "file check failed on disk"
            end
            if head ~= M.ZIP_MAGIC then
                ctx.remove(path)
                return nil, "zip", "not a zip file"
            end
            return true
        elseif REDIRECT[code] then
            local loc = type(headers) == "table" and headers.location or nil
            if hop == M.MAX_REDIRECTS or not M.redirect_allowed(loc) then
                return nil, "redirect", "redirect not followed"
            end
            url = loc
        else
            return nil, "http", "http_" .. code
        end
    end
    return nil, "redirect", "too many redirects"
end

---------------------------------------------------------------- install

--- The whole install, in the background subprocess.
-- ctx = download ctx + { fs, archive, live, zip_path, remove_zip(path),
--   compile(path) (optional), download (optional, defaults to M.download) }
-- Returns { status = "ok", version } or { status = "failed", kind, error }.
-- kind "broken": the live folder could not be put back (see after_failure).
function M.install(ctx, rel)
    local fs = ctx.fs
    local function failed(kind, err)
        return { status = "failed", kind = kind, error = tostring(err or kind) }
    end
    local function parent_gone()
        return ctx.alive and not ctx.alive()
    end
    if not M.valid_release(rel) then
        return failed("url", "release not accepted")
    end
    local p = M.paths(ctx.live)
    if not p or not fs.is_dir(p.live) then
        return failed("path", "plugin folder not found")
    end
    M.recover(fs, ctx.live) -- leftovers of an earlier crash
    local dl = ctx.download or M.download
    local ok, kind, err = dl(ctx, rel, ctx.zip_path)
    if not ok then
        ctx.remove_zip(ctx.zip_path)
        return failed(kind or "download", err)
    end
    if parent_gone() then
        ctx.remove_zip(ctx.zip_path)
        return failed("aborted", "KOReader stopped")
    end
    local written
    ok, written = M.unpack(ctx, ctx.zip_path, p.new, rel.version)
    ctx.remove_zip(ctx.zip_path)
    if not ok then
        M.remove_tree(fs, p.new)
        return failed("zip", written)
    end
    ok, err = M.verify(ctx, p.new, written)
    if not ok then
        M.remove_tree(fs, p.new)
        return failed("verify", err)
    end
    sync(fs)
    if parent_gone() then
        M.remove_tree(fs, p.new)
        return failed("aborted", "KOReader stopped")
    end
    local broken
    ok, err, broken = M.swap(fs, ctx.live)
    if not ok then
        if not broken then
            M.remove_tree(fs, p.new)
        end
        return failed(broken and "broken" or "swap", err)
    end
    return { status = "ok", version = rel.version }
end

--- The background task. snap = { what = "check" | "install", release,
-- live, zip_path, lock_path }. deps = { transport, json, current, fs,
-- archive (nil when KOReader has no ffi/archiver), archive_err, new_hasher,
-- open, alive, heartbeat, compile, now() }.
function M.run_child(snap, deps)
    local check = { transport = deps.transport, json = deps.json, current = deps.current }
    if snap.what == "check" then
        return M.fetch_release(check)
    end
    if not deps.archive then
        return { status = "failed", kind = "unzip", error = "no zip support: " .. tostring(deps.archive_err) }
    end
    -- is this release still the latest? (a pulled release is never installed)
    local latest = M.fetch_release(check)
    if latest.status ~= "ok" then
        return { status = "failed", kind = latest.status, error = latest.error }
    end
    local want, got = snap.release, latest.release
    if type(want) ~= "table" or type(got) ~= "table" or got.tag ~= want.tag or got.sha256 ~= want.sha256 then
        return { status = "failed", kind = "withdrawn", error = "no longer the latest release" }
    end
    local fs = deps.fs
    local now = deps.now or os.time
    if snap.lock_path then
        fs.write(snap.lock_path, tostring(now()))
    end
    local ctx = {}
    for k, v in pairs(deps) do
        ctx[k] = v
    end
    ctx.live = snap.live
    ctx.zip_path = snap.zip_path
    ctx.remove = function(path) fs.remove(path) end
    ctx.remove_zip = ctx.remove
    local ok, res = pcall(M.install, ctx, got)
    if snap.lock_path then
        fs.remove(snap.lock_path)
    end
    if not ok then
        return { status = "failed", kind = "error", error = tostring(res) }
    end
    return res
end

return M
