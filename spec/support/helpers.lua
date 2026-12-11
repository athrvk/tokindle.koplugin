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

return H
