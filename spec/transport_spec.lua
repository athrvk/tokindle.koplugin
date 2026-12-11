local T = _G.T
local transport = require("tokindle/transport")

-- Minimal url.parse, enough for the transport.
local url = {
    parse = function(u)
        local scheme, rest = u:match("^(%a[%w+.-]*)://(.*)$")
        if not scheme then return nil end
        local authority, path = rest:match("^([^/?#]*)(.*)$")
        local userinfo, hostport = authority:match("^(.*)@(.*)$")
        hostport = hostport or authority
        local host, port = hostport:match("^(.-):(%d+)$")
        host = host or hostport
        local p, q = path:match("^([^?]*)%??(.*)$")
        return { scheme = scheme, host = host, port = port, userinfo = userinfo,
                 path = p ~= "" and p or nil, query = q ~= "" and q or nil }
    end,
}

local ltn12 = {
    source = { string = function(s) return function() local x = s; s = nil; return x end end },
    sink = { null = function() return function() return 1 end end },
}

--- Fake socket.http: open() returns a scripted connection.
local function fake_http(script, log)
    local http = { USERAGENT = "LuaSocket" }
    function http.open(host, port, create)
        log.open = { host = host, port = port, create = create }
        local h = {}
        function h:sendrequestline(m, uri) log.line = m .. " " .. uri end
        function h:sendheaders(hd) log.headers = hd end
        function h:sendbody(_, src) log.body = src() end
        local statuses = { unpack(script.codes or { 200 }) }
        function h:receivestatusline()
            local c = table.remove(statuses, 1)
            return c, "HTTP/1.1 " .. tostring(c)
        end
        function h:receiveheaders() return script.headers or {} end
        function h:receivebody(_, sink)
            log.body_read = true
            for _, chunk in ipairs(script.chunks or {}) do
                local ok, err = sink(chunk)
                if not ok then error({ err }, 0) end
            end
            sink(nil)
        end
        function h:close() log.closed = true end
        return h
    end
    return http
end

local socket = {
    protect = function(f)
        return function(...)
            local res = { n = 0 }
            local function pack(...) res.n = select("#", ...); for i = 1, res.n do res[i] = (select(i, ...)) end end
            pack(pcall(f, ...))
            if res[1] then return unpack(res, 2, res.n) end
            local e = res[2]
            if type(e) == "table" then return nil, e[1] end
            error(e, 0)
        end
    end,
}

local tls = { creator = function() return function() end end }

local function make(script, log)
    local http = fake_http(script, log)
    return transport.new({ http = http, socket = socket, url = url, ltn12 = ltn12, tls = tls,
        ssl = {}, cafile = "x", timeout = function() return 15 end, user_agent = "UA" }), http
end

T.describe("transport", function()
    T.it("sends a request and passes the status to sink_for", function()
        local log = {}
        local t = make({ codes = { 206 }, headers = { ["content-range"] = "bytes 1-2/3" }, chunks = { "ab" } }, log)
        local got = {}
        local code, headers = t({
            url = "https://api.tokindle.in/v1/inbox/x/file", method = "GET",
            headers = { Authorization = "Bearer t", Range = "bytes=1-" },
            sink_for = function(c, h)
                T.eq(c, 206)
                T.eq(h["content-range"], "bytes 1-2/3")
                return function(chunk) if chunk then got[#got + 1] = chunk end return 1 end
            end,
        })
        T.eq(code, 206)
        T.eq(headers["content-range"], "bytes 1-2/3")
        T.eq(table.concat(got), "ab")
        T.eq(log.line, "GET /v1/inbox/x/file")
        T.eq(log.headers.authorization, "Bearer t")
        T.eq(log.headers.range, "bytes=1-")
        T.eq(log.headers.host, "api.tokindle.in")
        T.eq(log.headers["user-agent"], "UA")
        T.eq(log.open.port, 443)
        T.ok(log.closed)
    end)
    T.it("refuses plain http", function()
        local log = {}
        local t = make({}, log)
        local code, err = t({ url = "http://api.tokindle.in/v1/inbox", method = "GET" })
        T.eq(code, nil)
        T.eq(err, "https required")
        T.eq(log.open, nil)
    end)
    T.it("refuses to use a proxy", function()
        local log = {}
        local t, http = make({}, log)
        http.PROXY = "http://proxy:3128"
        local code, err = t({ url = "https://api.tokindle.in/v1/inbox", method = "GET" })
        T.eq(code, nil)
        T.eq(err, "proxy not supported")
        T.eq(log.open, nil)
    end)
    T.it("does not follow redirects", function()
        local log = {}
        local t = make({ codes = { 302 }, headers = { location = "https://evil.example/" } }, log)
        local code = t({ url = "https://api.tokindle.in/v1/inbox", method = "GET",
            sink_for = function() return function() return 1 end end })
        T.eq(code, 302)
        T.eq(log.line, "GET /v1/inbox")
    end)
    T.it("skips 100 Continue", function()
        local log = {}
        local t = make({ codes = { 100, 200 }, chunks = { "{}" } }, log)
        T.eq(t({ url = "https://api.tokindle.in/v1/inbox", method = "GET" }), 200)
    end)
    T.it("sends a body with its length", function()
        local log = {}
        local t = make({ codes = { 200 } }, log)
        t({ url = "https://api.tokindle.in/v1/pair/poll", method = "POST", body = '{"a":1}' })
        T.eq(log.headers["content-length"], "7")
        T.eq(log.body, '{"a":1}')
    end)
    T.it("an empty POST sends Content-Length 0 and no body", function()
        local log = {}
        local t = make({ codes = { 204 } }, log)
        t({ url = "https://api.tokindle.in/v1/inbox/a/ack", method = "POST", body = "" })
        T.eq(log.headers["content-length"], "0")
        T.eq(log.body, nil)
        T.no(log.body_read, "no body read for 204")
    end)
    T.it("a sink error becomes a transport error", function()
        local log = {}
        local t = make({ codes = { 200 }, chunks = { "abc" } }, log)
        local code, err = t({ url = "https://api.tokindle.in/x", method = "GET",
            sink_for = function() return function() return nil, "aborted" end end })
        T.eq(code, nil)
        T.eq(err, "aborted")
    end)
    T.it("never raises, even on a Lua error inside", function()
        local log = {}
        local t = make({ codes = { 200 }, chunks = { "abc" } }, log)
        local code, err = t({ url = "https://api.tokindle.in/x", method = "GET",
            sink_for = function() error("bug") end })
        T.eq(code, nil)
        T.ok(tostring(err):find("bug"))
    end)
    T.it("keeps a non-default port in the Host header", function()
        local log = {}
        local t = make({ codes = { 204 } }, log)
        t({ url = "https://api.tokindle.in:8443/v1/inbox", method = "GET" })
        T.eq(log.headers.host, "api.tokindle.in:8443")
        T.eq(log.open.port, 8443)
    end)
end)
