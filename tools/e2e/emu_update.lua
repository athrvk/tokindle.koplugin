-- SPDX-License-Identifier: AGPL-3.0-or-later
-- Headless run of the self-update against the real GitHub release, inside
-- KOReader's own runtime (LuaSec TLS, rapidjson, ffi/sha2, ffi/archiver,
-- lfs). Mirrors main.lua childUpdate. It pretends the running version is
-- 0.0.9 and installs the latest release into a fake plugins folder under
-- <work>; it never touches a real KOReader install. Run from the KOReader
-- dir (see emu_update.sh):
--   ./luajit <this> <repo> <work>
require("setupkoenv")
local REPO, WORK = arg[1], arg[2]
assert(REPO and WORK, "usage: emu_update.lua <repo> <work>")
package.path = REPO .. "/tokindle.koplugin/?.lua;" .. package.path

local rapidjson = require("rapidjson")
local codec = { null = rapidjson.null, decode = function(s) return rapidjson.decode(s) end }
local http = require("socket.http")
local https = require("ssl.https")
https.TIMEOUT = 15
local update = require("tokindle/update")
local updateio = require("tokindle/updateio")
local lfs = require("libs/libkoreader-lfs")
local ffiutil = require("ffi/util")

local real = require("tokindle/transport").new({
    http = http, socket = require("socket"), url = require("socket.url"),
    ltn12 = require("ltn12"), tls = require("tokindle/tls"), ssl = require("ssl"),
    cafile = REPO .. "/tokindle.koplugin/cacert.pem",
    timeout = function() return https.TIMEOUT end,
    user_agent = "toKindle-Inbox/0.0.9 " .. tostring(http.USERAGENT),
})
-- log each request (host and path only; signed query strings are dropped)
local function transport(req)
    local code, headers = real(req)
    local loc = type(headers) == "table" and headers.location or nil
    print(("  GET %s -> %s%s"):format(req.url:gsub("%?.*$", "?..."), tostring(code),
        loc and (" (to " .. loc:match("^https://[^/]+") .. ")") or ""))
    return code, headers
end

local plugins = WORK .. "/plugins"
local live = plugins .. "/tokindle.koplugin"
local settings = WORK .. "/settings"
os.execute("rm -rf '" .. WORK .. "' && mkdir -p '" .. live .. "' '" .. settings .. "'")
local function put(path, text)
    local f = assert(io.open(path, "wb"))
    f:write(text)
    f:close()
end
put(live .. "/_meta.lua", 'return {\n    version = "0.0.9",\n}\n')
put(live .. "/main.lua", "return {}\n")

local beats = 0
local function deps(current)
    return updateio.child_deps({
        transport = transport, json = codec, current = current,
        sha2 = require("ffi/sha2"),
        require_archiver = function() return require("ffi/archiver") end,
        lfs = lfs, fsync = ffiutil.fsyncOpenedFile, ffi = require("ffi"),
        alive = function() return true end,
        heartbeat = function() beats = beats + 1 end,
    })
end
local function snap(what, rel)
    return { what = what, release = rel, live = live,
        zip_path = settings .. "/tokindle_update.zip", lock_path = settings .. "/tokindle_update.lock" }
end
local function exists(p) return lfs.symlinkattributes(p, "mode") ~= nil end

print("check (current 0.0.9):")
local c = update.run_child(snap("check"), deps("0.0.9"))
assert(c.status == "ok" and c.release, "no release offered: " .. tostring(c.status) .. " " .. tostring(c.error))
print(("  offered %s, %d bytes, sha256 %s"):format(c.release.version, c.release.size, c.release.sha256))

print("install with a wrong digest (must fail, nothing changed):")
local bad = {}
for k, v in pairs(c.release) do bad[k] = v end
bad.sha256 = string.rep("0", 64)
local d = deps("0.0.9")
d.live, d.zip_path, d.remove_zip = live, settings .. "/tokindle_update.zip", os.remove
d.remove = os.remove
local r = update.install(d, bad)
print("  " .. r.status .. " " .. tostring(r.kind) .. ": " .. tostring(r.error))
assert(r.status == "failed" and r.kind == "digest")
assert(update.meta_version(d.fs.read(live .. "/_meta.lua")) == "0.0.9")
assert(not exists(live .. ".update-new") and not exists(settings .. "/tokindle_update.zip"))

print("install (re-check, download through GitHub's redirect, unpack, verify, swap):")
r = update.run_child(snap("install", c.release), deps("0.0.9"))
print("  " .. r.status .. " " .. tostring(r.version or r.kind) .. (r.error and (": " .. r.error) or ""))
assert(r.status == "ok", "install failed")
local got = update.meta_version(d.fs.read(live .. "/_meta.lua"))
print("  live _meta.lua version: " .. tostring(got))
assert(got == c.release.version)
assert(not exists(live .. ".update-new"), "new left")
assert(not exists(live .. ".update-old"), "old left")
assert(not exists(settings .. "/tokindle_update.zip"), "zip left")
assert(not exists(settings .. "/tokindle_update.lock"), "lock left")
local h = io.popen("cd '" .. live .. "' && find . -type f | sort | xargs sha256sum")
local listing = h:read("*a")
h:close()
put(WORK .. "/installed.sha256", listing)
local n = select(2, listing:gsub("\n", ""))
print(("  %d files installed (list in %s), %d heartbeats"):format(n, WORK .. "/installed.sha256", beats))
print("OK")
