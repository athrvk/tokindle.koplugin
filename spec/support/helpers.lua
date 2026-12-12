-- Shared helpers for the specs.

local json = require("support/json")

local H = {}

function H.tmpdir()
    local p = io.popen("mktemp -d /tmp/tokindle-spec.XXXXXX")
    local dir = p:read("*l")
    p:close()
    assert(dir and dir ~= "", "mktemp failed")
    return dir
end

function H.rmdir(dir)
    if dir and dir:match("^/tmp/tokindle%-spec%.") then
        os.execute("rm -rf '" .. dir .. "'")
    end
end

function H.write(path, data)
    local f = assert(io.open(path, "wb"))
    f:write(data)
    f:close()
end

function H.read(path)
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local d = f:read("*a")
    f:close()
    return d
end

function H.exists(path)
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    return false
end

--- A stand-in for sha256 in tests: 64 hex chars derived from the content
-- (FNV-1a over the bytes, repeated with different seeds). Not cryptographic.
function H.fakehash(s)
    local out = {}
    for seed = 1, 8 do
        local h = 2166136261 + seed * 16777619
        for i = 1, #s do
            h = bit.bxor(h, s:byte(i))
            h = (h * 16777619) % 4294967296
        end
        out[#out + 1] = string.format("%08x", h % 4294967296)
    end
    return table.concat(out)
end

function H.fake_hasher()
    local buf = {}
    return {
        update = function(chunk) buf[#buf + 1] = chunk end,
        hex = function() return H.fakehash(table.concat(buf)) end,
    }
end

--- In-memory LuaSettings stand-in.
function H.fake_store(initial)
    local data = {}
    for k, v in pairs(initial or {}) do
        data[k] = v
    end
    local s = { data = data, flushed = 0 }
    function s:readSetting(k) return self.data[k] end
    function s:saveSetting(k, v) self.data[k] = v end
    function s:delSetting(k) self.data[k] = nil end
    function s:flush() self.flushed = self.flushed + 1 end
    return s
end

--- Part store kept in memory.
function H.mem_parts()
    local map = {}
    return {
        map = function() return map end,
        load = function()
            local c = {}
            for k, v in pairs(map) do c[k] = { path = v.path } end
            return c
        end,
        save = function(m)
            map = {}
            for k, v in pairs(m) do map[k] = { path = v.path } end
        end,
    }
end

H.json = json

local function q(p)
    return "'" .. (p:gsub("'", "'\\''")) .. "'"
end
H.q = q

function H.sh(cmd)
    local r = os.execute(cmd)
    return r == 0 or r == true
end

--- LuaFileSystem stand-in on the real disk (through stat, ls and mkdir),
-- for the parts the plugin uses: attributes/symlinkattributes "mode",
-- dir and mkdir.
function H.shell_lfs()
    local function mode(p, follow)
        local h = io.popen("stat " .. (follow and "-L " or "") .. "-c %F " .. q(p) .. " 2>/dev/null")
        local s = h:read("*l")
        h:close()
        if not s then return nil end
        if s == "directory" then return "directory" end
        if s == "symbolic link" then return "link" end
        if s:find("regular", 1, true) then return "file" end
        return "other"
    end
    return {
        attributes = function(p, what)
            if what == nil or what == "mode" then return mode(p, true) end
            return nil
        end,
        symlinkattributes = function(p, what)
            if what == nil or what == "mode" then return mode(p, false) end
            return nil
        end,
        dir = function(p)
            local names = {}
            local h = io.popen("ls -A " .. q(p) .. " 2>/dev/null")
            for l in h:lines() do names[#names + 1] = l end
            h:close()
            local i = 0
            return function()
                i = i + 1
                return names[i]
            end
        end,
        mkdir = function(p)
            if H.sh("mkdir " .. q(p) .. " 2>/dev/null") then return true end
            return nil, "mkdir failed"
        end,
    }
end

--- A stand-in for KOReader's ffi/archiver Reader. Its "zip" is a file
-- holding "PK\3\4" and a JSON list of { path, mode, data }; see H.fake_zip.
function H.fake_archiver()
    local Reader = {}
    Reader.__index = Reader
    function Reader:new() return setmetatable({}, Reader) end
    function Reader:open(path)
        local text = H.read(path)
        if not text or text:sub(1, 4) ~= "PK\3\4" then
            self.err = "Unrecognized archive format"
            return nil
        end
        self.list = json.decode(text:sub(5))
        return true
    end
    function Reader:iterate()
        local i = 0
        return function()
            i = i + 1
            local e = self.list[i]
            if not e then return nil end
            return { path = e.path, mode = e.mode or "file", size = e.size or #(e.data or ""), index = i }
        end, self
    end
    function Reader:extractToMemory(path)
        for _, e in ipairs(self.list) do
            if e.path == path and (e.mode or "file") == "file" then return e.data end
        end
        self.err = "no such entry"
        return nil
    end
    function Reader:close() self.closed = true end
    return { Reader = Reader }
end

function H.fake_zip(entries)
    return "PK\3\4" .. json.encode(entries)
end

--- KOReader's ffi/sha2 stand-in (FNV based, see fakehash).
H.fake_sha2 = {
    sha256 = function()
        local buf = {}
        return function(chunk)
            if chunk == nil then return H.fakehash(table.concat(buf)) end
            buf[#buf + 1] = chunk
        end
    end,
}

return H
