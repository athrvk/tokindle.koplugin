local T = _G.T

local function read(path)
    local f = assert(io.open(path, "rb"))
    local s = f:read("*a")
    f:close()
    return s
end

T.describe("version", function()
    T.it("_meta.lua and main.lua agree", function()
        local meta = read("tokindle.koplugin/_meta.lua"):match('\n%s*version = "([^"]+)"')
        local main = read("tokindle.koplugin/main.lua"):match('\nlocal VERSION = "([^"]+)"')
        T.eq(type(meta), "string", "_meta.lua version")
        T.eq(main, meta)
    end)
end)
