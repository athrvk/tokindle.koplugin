local T = _G.T
local H = require("support/helpers")
local api = require("tokindle/api")
local json = H.json

local SHA = string.rep("ab", 32)

--- Fake transport: answers from a table keyed by "METHOD path".
local function fake(routes, log)
    return function(req)
        local path = req.url:gsub("^https://[^/]+", "")
        local key = req.method .. " " .. path
        if log then log[#log + 1] = { key = key, req = req } end
        local r = routes[key]
        if type(r) == "function" then r = r(req) end
        if not r then return 404, {} end
        if r.err then return nil, r.err end
        local headers = r.headers or {}
        if r.body then
            local sink = req.sink_for(r.code, headers)
            local data = type(r.body) == "string" and r.body or json.encode(r.body)
            local ok, err = sink(data)
            if not ok then return nil, err end
            sink(nil)
        end
        return r.code, headers
    end
end

local function client(routes, log, token)
    return api.new({ transport = fake(routes, log), json = json, base = "https://api.tokindle.in", token = (token ~= false) and (token or "tok") or nil })
end

T.describe("classify", function()
    T.it("204 is empty", function()
        T.eq(api.classify(204, {}, "", json).kind, "empty")
    end)
    T.it("200 JSON is ok", function()
        T.eq(api.classify(200, {}, '{"a":1}', json).kind, "ok")
    end)
    T.it("200 non-JSON (captive portal) is transient", function()
        T.eq(api.classify(200, {}, "<html>", json).kind, "transient")
    end)
    T.it("401 token_revoked unpairs", function()
        T.eq(api.classify(401, {}, '{"error":"token_revoked"}', json).kind, "revoked")
    end)
    T.it("any other JSON 401 is unauthorized (never unpairs); a non-JSON 401 is transient", function()
        T.eq(api.classify(401, {}, '{"error":"bad_token"}', json).kind, "unauthorized")
        T.eq(api.classify(401, {}, "<html>Cloudflare</html>", json).kind, "transient")
        T.eq(api.classify(401, {}, "", json).kind, "transient")
    end)
    T.it("403 device_paused", function()
        T.eq(api.classify(403, {}, '{"error":"device_paused"}', json).kind, "paused")
        T.eq(api.classify(403, {}, '{"error":"other"}', json).kind, "transient")
    end)
    T.it("5xx and Cloudflare pages are transient", function()
        T.eq(api.classify(502, {}, "<html>bad gateway</html>", json).kind, "transient")
        T.eq(api.classify(503, { ["retry-after"] = "120" }, '{"error":"busy"}', json).retry_after, 120)
    end)
    T.it("429 carries Retry-After", function()
        local r = api.classify(429, { ["retry-after"] = "30" }, "", json)
        T.eq(r.kind, "rate_limited")
        T.eq(r.retry_after, 30)
    end)
    T.it("404, 410, 416", function()
        T.eq(api.classify(404, {}, "", json).kind, "not_found")
        T.eq(api.classify(410, {}, "", json).kind, "gone")
        T.eq(api.classify(416, {}, "", json).kind, "range")
    end)
    T.it("transport errors", function()
        T.eq(api.classify(nil, "certificate verify failed", nil, json).kind, "tls")
        T.eq(api.classify(nil, "hostname does not match certificate", nil, json).kind, "tls")
        T.eq(api.classify(nil, "timeout", nil, json).kind, "transient")
        T.eq(api.classify(nil, "wantread", nil, json).kind, "transient")
        T.eq(api.classify(nil, "host not found", nil, json).kind, "offline")
        T.eq(api.classify(nil, "closed", nil, json).kind, "transient")
    end)
end)

T.describe("normalize_item", function()
    local base = { id = "abc123", title = "T", authors = { "A" }, format = "epub", size = 10, sha256 = SHA, calibreUuid = "u-1" }
    local function with(k, v)
        local c = {}
        for kk, vv in pairs(base) do c[kk] = vv end
        c[k] = v
        return c
    end
    T.it("accepts a good item", function()
        local it = api.normalize_item(base, json.null)
        T.eq(it.id, "abc123")
        T.eq(it.calibreUuid, "u-1")
        T.eq(it.authors[1], "A")
    end)
    T.it("lower-cases the hash", function()
        T.eq(api.normalize_item(with("sha256", SHA:upper()), json.null).sha256, SHA)
    end)
    T.it("rejects ids that could change the URL path", function()
        T.eq(api.normalize_item(with("id", "../x"), json.null), nil)
        T.eq(api.normalize_item(with("id", "a/b"), json.null), nil)
        T.eq(api.normalize_item(with("id", "a?b"), json.null), nil)
        T.eq(api.normalize_item(with("id", ""), json.null), nil)
    end)
    T.it("rejects bad sizes and hashes", function()
        T.eq(api.normalize_item(with("size", -1), json.null), nil)
        T.eq(api.normalize_item(with("size", 1.5), json.null), nil)
        T.eq(api.normalize_item(with("size", 500 * 1024 * 1024), json.null), nil)
        T.eq(api.normalize_item(with("sha256", "xyz"), json.null), nil)
    end)
    T.it("null fields become nil or defaults", function()
        local it = api.normalize_item(with("calibreUuid", json.null), json.null)
        T.eq(it.calibreUuid, nil)
        it = api.normalize_item(with("title", json.null), json.null)
        T.eq(it.title, "")
        it = api.normalize_item(with("authors", "Solo"), json.null)
        T.eq(it.authors[1], "Solo")
    end)
end)

T.describe("client", function()
    T.it("sends the bearer token and JSON body on pair_start", function()
        local log = {}
        local c = client({ ["POST /v1/pair/start"] = { code = 200, body = {
            device_code = "dc", user_code = "123456", verify_url = "https://tokindle.in/connect?code=123456",
            interval = 5, expires_in = 600 } } }, log, false)
        local r = c:pair_start("Kindle", "PW5")
        T.eq(r.kind, "ok")
        T.eq(r.user_code, "123456")
        T.eq(r.device_code, "dc")
        T.eq(log[1].req.headers.authorization, nil, "no token before pairing")
        local sent = json.decode(log[1].req.body)
        T.eq(sent.purpose, "device")
        T.eq(sent.name, "Kindle")
    end)
    T.it("pair_start rejects a bad code", function()
        local c = client({ ["POST /v1/pair/start"] = { code = 200, body = { device_code = "dc", user_code = "12ab" } } })
        T.eq(c:pair_start("a", "b").kind, "transient")
    end)
    T.it("pair_start falls back to the default verify URL if it is not https", function()
        local c = client({ ["POST /v1/pair/start"] = { code = 200, body = {
            device_code = "dc", user_code = 654321, verify_url = "http://evil" } } })
        local r = c:pair_start("a", "b")
        T.eq(r.verify_url, "https://tokindle.in/connect?code=654321")
    end)
    T.it("pair_poll states, in any HTTP status", function()
        for _, s in ipairs({ "authorization_pending", "slow_down", "denied", "expired" }) do
            local c = client({ ["POST /v1/pair/poll"] = { code = 400, body = { error = s } } })
            local r = c:pair_poll("dc")
            T.eq(r.kind, "ok", s)
            T.eq(r.state, s)
        end
        local c = client({ ["POST /v1/pair/poll"] = { code = 200, body = { status = "authorization_pending" } } })
        T.eq(c:pair_poll("dc").state, "authorization_pending")
    end)
    T.it("pair_poll: the server's 400 replies (routes/v1/pair.mjs) and RFC 8628 spellings", function()
        local cases = {
            { 400, { error = "authorization_pending", message = "m" }, "authorization_pending" },
            { 400, { error = "slow_down", message = "m", interval = 10 }, "slow_down" },
            { 400, { error = "denied", message = "the device limit of your plan is reached" }, "denied" },
            { 400, { error = "expired", message = "m" }, "expired" },
            { 400, { error = "access_denied" }, "denied" },
            { 400, { error = "expired_token" }, "expired" },
        }
        for _, c in ipairs(cases) do
            local r = client({ ["POST /v1/pair/poll"] = { code = c[1], body = c[2] } }):pair_poll("dc")
            T.eq(r.kind, "ok", c[3])
            T.eq(r.state, c[3])
        end
        local r = client({ ["POST /v1/pair/poll"] = { code = 400, body = { error = "slow_down", interval = 10 } } }):pair_poll("dc")
        T.eq(r.interval, 10)
    end)
    T.it("pair_poll: a 429 from the IP ceiling keeps polling (not a state)", function()
        local r = client({ ["POST /v1/pair/poll"] = { code = 429, headers = { ["retry-after"] = "600" },
            body = { error = "rate_limited" } } }):pair_poll("dc")
        T.eq(r.kind, "rate_limited")
    end)
    T.it("pair_poll approved: the server's 200 shape", function()
        local r = client({ ["POST /v1/pair/poll"] = { code = 200, body = { token = "tkd_x", api_base = "https://api.tokindle.in",
            device = { id = "d1", name = "Kindle", isDefault = true } } } }):pair_poll("dc")
        T.eq(r.state, "approved")
        T.eq(r.token, "tkd_x")
    end)
    T.it("pair_start sends purpose, name, model and the plugin version", function()
        local log = {}
        local c = api.new({ transport = fake({ ["POST /v1/pair/start"] = { code = 200, body = {
            device_code = "dc", user_code = "123456", verify_url = "https://tokindle.in/connect?code=123456",
            interval = 5, expires_in = 600 } } }, log), json = json, base = "https://api.tokindle.in", plugin_version = "0.1.0" })
        T.eq(c:pair_start("Kindle", "PW5").kind, "ok")
        local body = json.decode(log[1].req.body)
        T.eq(body.purpose, "device")
        T.eq(body.version, "0.1.0")
        T.eq(log[1].req.headers["x-plugin-version"], "0.1.0")
    end)
    T.it("pair_poll approved", function()
        local c = client({ ["POST /v1/pair/poll"] = { code = 200, body = { token = "T0K", api_base = "https://api.tokindle.in" } } })
        local r = c:pair_poll("dc")
        T.eq(r.state, "approved")
        T.eq(r.token, "T0K")
    end)
    T.it("pair_poll ignores a token in an error reply", function()
        local c = client({ ["POST /v1/pair/poll"] = { code = 500, body = { token = "T0K" } } })
        T.eq(c:pair_poll("dc").kind, "transient")
    end)
    T.it("list: 204", function()
        local c = client({ ["GET /v1/inbox"] = { code = 204 } })
        T.eq(c:list().kind, "empty")
    end)
    T.it("list: items, invalid ones skipped, api_base passed on", function()
        local log = {}
        local c = client({ ["GET /v1/inbox"] = { code = 200, body = {
            items = {
                { id = "a1", title = "X", authors = { "Y" }, format = "epub", size = 3, sha256 = SHA },
                { id = "../bad", size = 3, sha256 = SHA },
            },
            api_base = "https://api2.tokindle.in" } } }, log)
        local r = c:list()
        T.eq(r.kind, "ok")
        T.eq(#r.items, 1)
        T.eq(r.invalid, 1)
        T.eq(r.count, 2)
        T.eq(r.api_base, "https://api2.tokindle.in")
        T.eq(log[1].req.headers.authorization, "Bearer tok")
    end)
    T.it("list: after=<id> asks for the items after a given one; a bad id is not sent", function()
        local log = {}
        local routes = { ["GET /v1/inbox?after=6758a1b2c3d4e5f601234567"] = { code = 204 }, ["GET /v1/inbox"] = { code = 204 } }
        client(routes, log):list("6758a1b2c3d4e5f601234567")
        T.ok(log[1].req.url:find("/v1/inbox?after=6758a1b2c3d4e5f601234567", 1, true))
        client(routes, log):list("../x")
        T.eq(log[2].req.url, "https://api.tokindle.in/v1/inbox")
    end)
    T.it("list: last_id is the last listed id, readable or not (m2)", function()
        local body = { items = {
            { id = "ok1", title = "T", authors = { "A" }, format = "epub", size = 3, sha256 = string.rep("a", 64) },
            { id = "bad2", format = "exe" },
            { id = "../x" },
        } }
        local r = client({ ["GET /v1/inbox"] = { code = 200, body = body } }):list()
        T.eq(#r.items, 1)
        T.eq(r.invalid, 2)
        T.eq(r.last_id, "bad2", "an id that cannot be a cursor is skipped")
    end)
    T.it("list: the more flag (true, false, or absent)", function()
        local function more(v)
            return client({ ["GET /v1/inbox"] = { code = 200, body = { items = {}, more = v } } }):list().more
        end
        T.eq(more(true), true)
        T.eq(more(false), false)
        T.eq(more(nil), nil)
        T.eq(more("yes"), nil)
    end)
    T.it("list: the server's item shape (calibreUuid null, title empty)", function()
        local r = client({ ["GET /v1/inbox"] = { code = 200, body = { items = {
            { id = "6758a1b2c3d4e5f601234567", title = "", authors = {}, format = "fb2.zip", size = 10,
              sha256 = SHA, calibreUuid = json.null } } } } }):list()
        T.eq(#r.items, 1)
        T.eq(r.items[1].calibreUuid, nil)
        T.eq(r.items[1].format, "fb2.zip")
    end)
    T.it("list: 403 device_paused and 429 with Retry-After", function()
        T.eq(client({ ["GET /v1/inbox"] = { code = 403, body = { error = "device_paused", message = "m" } } }):list().kind, "paused")
        local r = client({ ["GET /v1/inbox"] = { code = 429, headers = { ["retry-after"] = "300" },
            body = { error = "rate_limited", retryAfterSeconds = 300 } } }):list()
        T.eq(r.kind, "rate_limited")
        T.eq(r.retry_after, 300)
    end)
    T.it("list: 401 invalid_token and 401 unauthorized never unpair; only token_revoked does", function()
        T.eq(client({ ["GET /v1/inbox"] = { code = 401, body = { error = "invalid_token", message = "m" } } }):list().kind, "unauthorized")
        T.eq(client({ ["GET /v1/inbox"] = { code = 401, body = { error = "unauthorized", message = "sign in first" } } }):list().kind, "unauthorized")
        T.eq(client({ ["GET /v1/inbox"] = { code = 401, body = { error = "token_revoked", message = "m" } } }):list().kind, "revoked")
    end)
    T.it("file: the server's 416 and 410 bodies", function()
        local c = client({ ["GET /v1/inbox/a1/file"] = { code = 416, headers = { ["content-range"] = "bytes */36" },
            body = { error = "range_not_satisfiable", message = "m", size = 36 } } })
        local r = c:file("a1", 36, function() error("no sink for a 416") end)
        T.eq(r.kind, "range")
        T.eq(r.headers["content-range"], "bytes */36")
        T.eq(r.data.size, 36)
        local g = client({ ["GET /v1/inbox/a1/file"] = { code = 410, body = { error = "gone", message = "m" } } })
        T.eq(g:file("a1", 0, function() error("no sink for a 410") end).kind, "gone")
        local b = client({ ["GET /v1/inbox/a1/file"] = { code = 503, body = { error = "busy", message = "m" } } })
        T.eq(b:file("a1", 0, function() error("no sink") end).kind, "transient")
    end)
    T.it("list: revoked", function()
        local c = client({ ["GET /v1/inbox"] = { code = 401, body = { error = "token_revoked" } } })
        T.eq(c:list().kind, "revoked")
    end)
    T.it("list: a huge reply is cut off, not loaded", function()
        local c = client({ ["GET /v1/inbox"] = { code = 200, body = string.rep("x", api.MAX_JSON_BYTES + 10) } })
        local r = c:list()
        T.eq(r.kind, "transient")
    end)
    T.it("outcomes: posts the list as JSON with the device token", function()
        local log = {}
        local r = client({ ["POST /v1/inbox/outcomes"] = { code = 200, body = { accepted = 1, skipped = 0 } } }, log)
            :outcomes({ { id = "a1", outcome = "read", day = "2026-12-18" } })
        T.eq(r.kind, "ok")
        T.eq(r.data.accepted, 1)
        local req = log[1].req
        T.eq(req.headers["content-type"], "application/json")
        T.ok(req.headers.authorization == "Bearer tok" or req.headers.Authorization == "Bearer tok")
        local body = json.decode(req.body)
        T.eq(body.outcomes[1].id, "a1")
        T.eq(body.outcomes[1].outcome, "read")
        T.eq(body.outcomes[1].day, "2026-12-18")
        local limited = client({ ["POST /v1/inbox/outcomes"] = { code = 429, headers = { ["retry-after"] = "600" },
            body = { error = "rate_limited" } } }):outcomes({ { id = "a1", outcome = "read", day = "2026-12-18" } })
        T.eq(limited.kind, "rate_limited")
    end)

    T.it("ack: 200, 204, 404 and 410 are done; 500 is not", function()
        T.eq(client({ ["POST /v1/inbox/a1/ack"] = { code = 200, body = { ok = true, state = "delivered" } } }):ack("a1").kind, "ok")
        T.eq(client({ ["POST /v1/inbox/a1/ack"] = { code = 410, body = { error = "gone" } } }):ack("a1").kind, "ok")
        T.eq(client({ ["POST /v1/inbox/a1/ack"] = { code = 204 } }):ack("a1").kind, "ok")
        T.eq(client({ ["POST /v1/inbox/a1/ack"] = { code = 404 } }):ack("a1").kind, "ok")
        T.eq(client({ ["POST /v1/inbox/a1/ack"] = { code = 500, body = "x" } }):ack("a1").kind, "transient")
    end)
    T.it("revoke: 204, or 401 token_revoked on a repeat call, is done; others are reported", function()
        local log = {}
        T.eq(client({ ["POST /v1/token/revoke"] = { code = 204 } }, log):revoke().kind, "ok")
        T.eq(log[1].req.headers.authorization, "Bearer tok")
        T.eq(log[1].req.body, "")
        T.eq(client({ ["POST /v1/token/revoke"] = { code = 401, body = { error = "token_revoked" } } }):revoke().kind, "ok")
        T.eq(client({ ["POST /v1/token/revoke"] = { code = 401, body = { error = "invalid_token" } } }):revoke().kind, "unauthorized")
        -- a 2xx with a body is not the expected 204, but still a success
        T.eq(client({ ["POST /v1/token/revoke"] = { code = 200, body = { ok = true } } }):revoke().kind, "ok")
        T.eq(client({ ["POST /v1/token/revoke"] = { code = 404, body = { error = "not_found" } } }):revoke().kind, "not_found")
    end)
    T.it("the rotation hint is read from a 200 and a 204 list, and only as \"1\"", function()
        local function hint(code, body, value)
            return client({ ["GET /v1/inbox"] = { code = code, body = body,
                headers = { ["x-tokindle-rotate"] = value } } }):list().rotate
        end
        T.eq(hint(200, { items = json.array({}) }, "1"), true)
        T.eq(hint(204, nil, "1"), true)
        T.no(hint(200, { items = json.array({}) }, nil))
        T.no(hint(204, nil, "0"))
        T.no(hint(200, "<html>", "1"), "not the server's answer")
        T.no(hint(503, { error = "busy" }, "1"))
    end)
    T.it("rotate: the new token, or not due, or the kind of failure", function()
        local log = {}
        local r = client({ ["POST /v1/token/rotate"] = { code = 200,
            body = { rotated = true, token = "tkd_New-1" } } }, log):rotate()
        T.eq(r.kind, "ok")
        T.eq(r.token, "tkd_New-1")
        T.eq(log[1].req.headers.authorization, "Bearer tok")
        T.eq(log[1].req.body, "")
        local function answer(code, body)
            return client({ ["POST /v1/token/rotate"] = { code = code, body = body } }):rotate()
        end
        r = answer(200, { rotated = false })
        T.eq(r.kind, "ok")
        T.eq(r.token, nil)
        for _, bad in ipairs({ "", "a b", "a\r\nb: c", 5, string.rep("x", 600) }) do
            r = answer(200, { rotated = true, token = bad })
            T.eq(r.kind, "transient")
            T.eq(r.token, nil)
        end
        T.eq(answer(404, nil).kind, "not_found")
        T.eq(answer(409, { error = "stale_token" }).kind, "client_error")
        T.eq(answer(401, { error = "invalid_token" }).kind, "unauthorized")
        r = answer(503, { rotated = true, token = "tkd_x" })
        T.eq(r.kind, "transient")
        T.eq(r.data, nil, "nothing but the kind of a failure is passed on")
    end)
    T.it("ack sends an empty POST body", function()
        local log = {}
        client({ ["POST /v1/inbox/a1/ack"] = { code = 204 } }, log):ack("a1")
        T.eq(log[1].req.body, "")
    end)
    T.it("file: Range header and sink only for 200/206", function()
        local log = {}
        local got = {}
        local c = client({ ["GET /v1/inbox/a1/file"] = { code = 206, headers = { ["content-range"] = "bytes 5-9/10" }, body = "56789" } }, log)
        local r = c:file("a1", 5, function(code)
            T.eq(code, 206)
            return function(chunk) if chunk then got[#got + 1] = chunk end return 1 end
        end)
        T.eq(r.kind, "ok")
        T.eq(r.code, 206)
        T.eq(table.concat(got), "56789")
        T.eq(log[1].req.headers.range, "bytes=5-")
    end)
    T.it("file: error bodies never reach the file sink", function()
        local called = false
        local c = client({ ["GET /v1/inbox/a1/file"] = { code = 410, body = { error = "gone" } } })
        local r = c:file("a1", 0, function() called = true return function() return 1 end end)
        T.eq(r.kind, "gone")
        T.no(called)
    end)
end)
