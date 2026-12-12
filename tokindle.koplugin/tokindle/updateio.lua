-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
KOReader adapters for update.lua: the file system (on LuaFileSystem), the
zip reader (on KOReader's ffi/archiver, libarchive), the compile check and
the dependencies of the install child. The libraries are passed in, so
the specs run this code with stand-ins (spec/updateio_spec.lua).
]]

local M = {}

--- update.lua's fs on LuaFileSystem (KOReader's libs/libkoreader-lfs).
-- opts = { fsync(luafile) (optional), sync() (optional) }
function M.fs(lfs, opts)
    opts = opts or {}
    local fs = {}
    function fs.kind(p)
        local m = lfs.symlinkattributes(p, "mode")
        if m == "directory" or m == "link" then
            return m
        end
        return m and "file" or nil
    end
    function fs.is_dir(p)
        return lfs.attributes(p, "mode") == "directory"
    end
    function fs.exists(p)
        return lfs.symlinkattributes(p, "mode") ~= nil
    end
    function fs.list(dir)
        local out = {}
        pcall(function()
            for name in lfs.dir(dir) do
                if name ~= "." and name ~= ".." then
                    out[#out + 1] = name
                end
            end
        end)
        return out
    end
    function fs.mkdir(p)
        return lfs.mkdir(p)
    end
    --- Every step is checked: a full disk often shows only at flush or close.
    function fs.write(path, data)
        local f, err = io.open(path, "wb")
        if not f then
            return nil, err
        end
        local ok, werr = f:write(data)
        if not ok then
            f:close()
            return nil, werr
        end
        local fok, ferr = f:flush()
        if not fok then
            f:close()
            return nil, ferr
        end
        if opts.fsync then
            pcall(opts.fsync, f)
        end
        local cok, cerr = f:close()
        if not cok then
            return nil, cerr
        end
        return true
    end
    function fs.read(path)
        local f, err = io.open(path, "rb")
        if not f then
            return nil, err
        end
        local data = f:read("*a")
        f:close()
        return data
    end
    function fs.rename(a, b)
        return os.rename(a, b)
    end
    function fs.remove(p)
        return os.remove(p)
    end
    fs.sync = opts.sync
    return fs
end

--- sync(2) through the FFI, so renames reach storage. nil if unavailable.
function M.sync_fn(ffi)
    if not ffi then
        return nil
    end
    pcall(ffi.cdef, "void sync(void);")
    local ok, fn = pcall(function() return ffi.C.sync end)
    if not ok or not fn then
        return nil
    end
    return function()
        fn()
    end
end

--- update.lua's archive on ffi/archiver. Files are read into memory and
-- written by update.lua itself, so libarchive never writes to disk (its
-- extractToPath only guards against "..", and would also set owners,
-- modes and times on the device's storage).
function M.archive(Archiver)
    return {
        open = function(path)
            local r = Archiver.Reader:new()
            if not r:open(path) then
                return nil, r.err or "cannot open"
            end
            return {
                entries = function()
                    local out = {}
                    for e in r:iterate() do
                        -- size is an int64 cdata in KOReader
                        out[#out + 1] = { path = e.path, mode = e.mode, size = tonumber(e.size) }
                    end
                    if r.err then
                        return nil, r.err
                    end
                    return out
                end,
                read = function(p)
                    local data = r:extractToMemory(p)
                    if not data then
                        return nil, r.err or "cannot extract"
                    end
                    return data
                end,
                close = function() r:close() end,
            }
        end,
    }
end

--- Compiles a Lua file without running it.
function M.compile(path)
    local fn, err = loadfile(path)
    if not fn then
        return nil, err
    end
    return true
end

--- The deps of update.run_child. o = {
--   transport, json, current, sha2 (KOReader's ffi/sha2),
--   require_archiver() -> Archiver (may raise), lfs, fsync, ffi,
--   alive(), heartbeat(), now() (optional) }
function M.child_deps(o)
    local ok_a, Archiver = pcall(o.require_archiver)
    return {
        transport = o.transport,
        json = o.json,
        current = o.current,
        archive = ok_a and Archiver and M.archive(Archiver) or nil,
        archive_err = (not ok_a) and tostring(Archiver) or nil,
        new_hasher = function()
            local feed = o.sha2.sha256()
            return {
                update = function(chunk) feed(chunk) end,
                hex = function() return feed() end,
            }
        end,
        fs = M.fs(o.lfs, { fsync = o.fsync, sync = M.sync_fn(o.ffi) }),
        open = function(path, mode) return io.open(path, mode) end,
        compile = M.compile,
        alive = o.alive,
        heartbeat = o.heartbeat,
        now = o.now or os.time,
    }
end

return M
