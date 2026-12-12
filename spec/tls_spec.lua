local T = _G.T
local tls = require("tokindle/tls")

T.describe("name_matches", function()
    local cases = {
        { "api.tokindle.in", "api.tokindle.in", true },
        { "API.tokindle.in", "api.TOKINDLE.in", true },
        { "api.tokindle.in.", "api.tokindle.in", true },
        { "api.tokindle.in", "*.tokindle.in", true },
        { "tokindle.in", "*.tokindle.in", false },
        { "a.b.tokindle.in", "*.tokindle.in", false },
        { "api.tokindle.in", "*.in", false },
        { "api.tokindle.in", "a*.tokindle.in", false },
        { "api.tokindle.in", "api.*.in", false },
        { "api.tokindle.in", "evil.com", false },
        { "api.tokindle.in.evil.com", "api.tokindle.in", false },
        { "1.2.3.4", "*.2.3.4", false },
        { "", "*.x.y", false },
    }
    for _, c in ipairs(cases) do
        T.it(c[1] .. " vs " .. c[2], function()
            T.eq(tls.name_matches(c[1], c[2]), c[3])
        end)
    end
end)

local function cert(sans, cn)
    return {
        extensions = function()
            if not sans then return {} end
            return { ["2.5.29.17"] = { name = "X509v3 Subject Alternative Name", dNSName = sans } }
        end,
        subject = function()
            return cn and { { name = "commonName", value = cn } } or {}
        end,
    }
end

T.describe("cert_names", function()
    T.it("uses the DNS SANs", function()
        local n = tls.cert_names(cert({ "a.x.y", "b.x.y" }, "c.x.y"))
        T.eq(#n, 2)
        T.eq(n[1], "a.x.y")
    end)
    T.it("ignores the CN when SANs exist", function()
        T.no(tls.hostname_matches("c.x.y", tls.cert_names(cert({ "a.x.y" }, "c.x.y"))))
    end)
    T.it("falls back to the CN without SANs", function()
        T.ok(tls.hostname_matches("c.x.y", tls.cert_names(cert(nil, "c.x.y"))))
    end)
    T.it("survives a cert object that throws", function()
        local bad = { extensions = function() error("boom") end, subject = function() error("boom") end }
        T.eq(#tls.cert_names(bad), 0)
    end)
end)

--- Fake LuaSocket + LuaSec for creator().
local function fakes(peer_names, opts)
    opts = opts or {}
    local log = { closed = 0 }
    local tls_mt = { __index = {} }
    function tls_mt.__index:sni(h) log.sni = h end
    function tls_mt.__index:settimeout(t) log.tls_timeout = t return 1 end
    function tls_mt.__index:dohandshake()
        if opts.handshake_error then return nil, opts.handshake_error end
        log.handshake = true
        return true
    end
    function tls_mt.__index:getpeercertificate() return cert(peer_names) end
    function tls_mt.__index:send(d) log.sent = (log.sent or "") .. d return #d end
    function tls_mt.__index:close() log.closed = log.closed + 1 return 1 end

    local tcp_mt = { __index = {} }
    function tcp_mt.__index:settimeout(t) log.tcp_timeout = t return 1 end
    function tcp_mt.__index:connect(h, p)
        -- like LuaSocket: a socket whose connect timed out cannot be used again
        if self.used then return nil, "Operation already in progress" end
        self.used = true
        log.connect = h .. ":" .. p
        log.tried = log.tried or {}
        log.tried[#log.tried + 1] = h .. " " .. tostring(log.tcp_timeout)
        if opts.dead and opts.dead[h] then return nil, "timeout" end
        return 1
    end
    function tcp_mt.__index:close() log.closed = log.closed + 1 return 1 end

    local socket = {
        tcp = function() return setmetatable({}, tcp_mt) end,
        try = function(ok, err)
            if not ok then error({ err }, 0) end
            return ok
        end,
    }
    if opts.addresses then
        socket.dns = { getaddrinfo = function()
            local out = {}
            for i, a in ipairs(opts.addresses) do out[i] = { family = "inet", addr = a } end
            return out
        end }
    end
    local ssl = {
        wrap = function(_, params)
            log.params = params
            return setmetatable({}, tls_mt)
        end,
    }
    return socket, ssl, log
end

T.describe("creator", function()
    T.it("verifies the peer with the plugin CA file and checks the host", function()
        local socket, ssl, log = fakes({ "api.tokindle.in" })
        local create = tls.creator({ socket = socket, ssl = ssl, cafile = "/p/cacert.pem", timeout = function() return 15 end })
        local conn = create()
        T.eq(conn:connect("api.tokindle.in", 443), 1)
        T.eq(log.params.verify, "peer")
        T.eq(log.params.cafile, "/p/cacert.pem")
        T.eq(log.params.mode, "client")
        T.eq(log.sni, "api.tokindle.in")
        T.ok(log.handshake)
        -- calls are forwarded to the TLS socket after connect
        conn:send("GET / HTTP/1.1\r\n")
        T.eq(log.sent, "GET / HTTP/1.1\r\n")
    end)
    T.it("refuses a certificate for another host, before sending anything", function()
        local socket, ssl, log = fakes({ "evil.example.com" })
        local create = tls.creator({ socket = socket, ssl = ssl, cafile = "x", timeout = function() return 15 end })
        local conn = create()
        local ok, err = pcall(conn.connect, conn, "api.tokindle.in", 443)
        T.no(ok)
        T.ok(tostring(err[1]):find("hostname does not match"), tostring(err[1]))
        T.eq(log.sent, nil)
        T.ok(log.closed >= 1, "socket closed")
        T.eq(conn.send, nil, "no forwarded send on a refused connection")
    end)
    T.it("a failed handshake raises and closes", function()
        local socket, ssl, log = fakes({ "api.tokindle.in" }, { handshake_error = "certificate verify failed" })
        local create = tls.creator({ socket = socket, ssl = ssl, cafile = "x", timeout = function() return 15 end })
        local conn = create()
        local ok, err = pcall(conn.connect, conn, "api.tokindle.in", 443)
        T.no(ok)
        T.eq(err[1], "certificate verify failed")
        T.ok(log.closed >= 1)
    end)
    T.it("an address that does not answer is skipped: the next one gets a fresh socket", function()
        local socket, ssl, log = fakes({ "api.tokindle.in" },
            { addresses = { "10.0.0.1", "10.0.0.2", "10.0.0.3" }, dead = { ["10.0.0.1"] = true } })
        local create = tls.creator({ socket = socket, ssl = ssl, cafile = "x", timeout = function() return 15 end })
        local conn = create()
        T.eq(conn:connect("api.tokindle.in", 443), 1)
        T.eq(table.concat(log.tried, ","), "10.0.0.1 5,10.0.0.2 5")
        T.eq(log.closed, 1, "the dead socket is closed")
        T.eq(log.sni, "api.tokindle.in", "still the name, not the address")
        T.eq(log.tls_timeout, 15, "the short wait is for connecting only")
    end)
    T.it("no address answers: the error is a timeout and nothing stays open", function()
        local socket, ssl, log = fakes({ "api.tokindle.in" },
            { addresses = { "10.0.0.1", "10.0.0.2" }, dead = { ["10.0.0.1"] = true, ["10.0.0.2"] = true } })
        local create = tls.creator({ socket = socket, ssl = ssl, cafile = "x", timeout = function() return 15 end })
        local conn = create()
        local ok, err = pcall(conn.connect, conn, "api.tokindle.in", 443)
        T.no(ok)
        T.eq(err[1], "timeout")
        T.eq(log.closed, 2)
    end)
    T.it("a single address keeps the full timeout", function()
        local socket, ssl, log = fakes({ "api.tokindle.in" }, { addresses = { "10.0.0.1" } })
        local create = tls.creator({ socket = socket, ssl = ssl, cafile = "x", timeout = function() return 15 end })
        local conn = create()
        T.eq(conn:connect("api.tokindle.in", 443), 1)
        T.eq(log.tried[1], "10.0.0.1 15")
    end)
    T.it("never sets verify to none", function()
        T.eq(tls.PARAMS.verify, "peer")
    end)
end)
