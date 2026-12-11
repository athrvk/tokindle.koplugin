-- Headless run of the toKindle plugin's network code inside KOReader's own
-- runtime (LuaSec TLS, rapidjson, ffi/sha2). Mirrors main.lua childDeps /
-- childPull. Run from the KOReader dir:
--   ./luajit <this> pair <work>            -> writes <work>/emu_token (needs env TOKINDLE_E2E_BASE, default https://e2e.tokindle.test:3443)
--   ./luajit <this> pull <work> <folder> [stop_after_bytes]
require("setupkoenv")
local mode, work, folder, stop_after = arg[1], arg[2], arg[3], tonumber(arg[4] or "")
local PLUG = "plugins/tokindle.koplugin"
package.path = PLUG .. "/?.lua;" .. package.path

local rapidjson = require("rapidjson")
local codec = {
    null = rapidjson.null, array = rapidjson.array, object = rapidjson.object,
    decode = function(s) return rapidjson.decode(s) end,
    encode = function(v, o) return rapidjson.encode(v, o) end,
}
local fsio = require("tokindle/fsio")
local ffiutil = require("ffi/util")
fsio.fsync = function(f) return ffiutil.fsyncOpenedFile(f) end

local http = require("socket.http")
local https = require("ssl.https")
local api = require("tokindle/api")
local transport = require("tokindle/transport")
local tfn = transport.new({
    http = http, socket = require("socket"), url = require("socket.url"),
    ltn12 = require("ltn12"), tls = require("tokindle/tls"), ssl = require("ssl"),
    cafile = PLUG .. "/cacert.pem",
    timeout = function() return https.TIMEOUT end,
    user_agent = "toKindle-Inbox/e2e " .. tostring(http.USERAGENT),
})
local BASE = os.getenv("TOKINDLE_E2E_BASE") or "https://e2e.tokindle.test:3443"
local function readf(p) local f = io.open(p) if not f then return nil end local s = f:read("*a") f:close() return s end
local function dump(t) local ok, s = pcall(codec.encode, t) return ok and s or tostring(t) end

if mode == "pair" then
    local c = api.new({ transport = tfn, json = codec, base = BASE, plugin_version = "e2e" })
    local s = c:pair_start("emulator", "emulator")
    print("START " .. dump(s)); io.stdout:flush()
    local dc = s.device_code or (s.body and s.body.device_code)
    local interval = tonumber(s.interval) or 5
    for _ = 1, 30 do
        os.execute("sleep " .. interval)
        local p = c:pair_poll(dc)
        print("POLL " .. tostring(p.kind) .. " " .. tostring(p.state or p.error or "")); io.stdout:flush()
        if p.token then
            local f = io.open(work .. "/emu_token", "w") f:write(p.token) f:close()
            print("PAIRED api_base=" .. tostring(p.api_base))
            return
        end
        if p.interval then interval = tonumber(p.interval) or interval end
    end
    print("PAIR TIMEOUT")
    return
end

-- pull
local token = assert(readf(work .. "/emu_token"), "no token")
local function makeApi(base)
    return api.new({ transport = tfn, json = codec, base = base, token = token, plugin_version = "e2e" })
end
local sha2 = require("ffi/sha2")
local journal = require("tokindle/journal")
local partsPath = work .. "/emu_parts.json"
local got = 0
local alive = function()
    return not stop_after or got < stop_after
end
local dl_ctx = {
    fs = fsio,
    new_hasher = function()
        local feed = sha2.sha256()
        return { update = function(chunk) got = got + #chunk feed(chunk) end, hex = function() return feed() end }
    end,
    free_bytes = function() return 50 * 1024 * 1024 * 1024 end,
    alive = alive,
    heartbeat = function() end,
    parts = {
        load = function()
            local t = readf(partsPath)
            if t then local ok, v = pcall(codec.decode, t) if ok and type(v) == "table" then return v end end
            return {}
        end,
        save = function(map)
            local copy = codec.object({})
            for k, v in pairs(map) do copy[k] = v end
            fsio.write_atomic(partsPath, codec.encode(copy))
        end,
    },
    owned_uuid = function() return nil end,
    downloading = function() end,
    log = function(line) print("LOG " .. tostring(line)) end,
}
local t0 = os.time()
local res = require("tokindle/pull").run({
    api = makeApi(BASE), make_api = makeApi, candidate = nil,
    online = function() return true end,
    folder = folder, delivered = {},
    download = require("tokindle/download"), dl_ctx = dl_ctx,
    journal = journal.new(fsio, codec, work .. "/emu_journal.json"),
    skip = {}, max_pages = 5, alive = alive,
})
print("RESULT " .. dump(res))
print(string.format("hashed %d bytes in %d s", got, os.time() - t0))
