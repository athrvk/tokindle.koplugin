-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
Small file helpers built on the standard io/os libraries only, so they run
the same on the device and under plain luajit in the tests.

`M.fsync` may be set by the plugin to a function(luafile) that flushes the
file to storage (KOReader's ffi/util.fsyncOpenedFile). It is optional.
]]

local M = {}

M.fsync = nil

function M.exists(path)
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    return false
end

--- File size in bytes, or nil if the file cannot be opened.
function M.size(path)
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local n = f:seek("end")
    f:close()
    return n
end

function M.read(path, max_bytes)
    local f = io.open(path, "rb")
    if not f then
        return nil, "cannot open"
    end
    local data
    if max_bytes then
        local n = f:seek("end")
        if n and n > max_bytes then
            f:close()
            return nil, "file too large"
        end
        f:seek("set", 0)
    end
    data = f:read("*a")
    f:close()
    return data
end

function M.remove(path)
    return os.remove(path)
end

function M.rename(from, to)
    return os.rename(from, to)
end

--- Writes data to path through a temp file in the same folder and a rename,
-- so a reader never sees a half-written file.
function M.write_atomic(path, data)
    local tmp = path .. ".tokindle-tmp"
    local f, err = io.open(tmp, "wb")
    if not f then
        return nil, err
    end
    local ok, werr = f:write(data)
    if not ok then
        f:close()
        os.remove(tmp)
        return nil, werr
    end
    f:flush()
    if M.fsync then
        pcall(M.fsync, f)
    end
    f:close()
    local rok, rerr = os.rename(tmp, path)
    if not rok then
        os.remove(tmp)
        return nil, rerr
    end
    return true
end

function M.dirname(path)
    return path:match("^(.*)/[^/]*$") or "."
end

function M.basename(path)
    return path:match("([^/]+)$") or path
end

return M
