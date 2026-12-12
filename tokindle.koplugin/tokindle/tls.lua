-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
Verified TLS connections for LuaSocket (spec section 11, O33).

LuaSec's own https.lua defaults to verify = "none", and KOReader before the
2026-10 LuaSec patches (koreader-base thirdparty/luasec: default_verify,
check_hostname) neither verified certificates nor checked host names.
KOReader v2026.07.1 is such a version. So the plugin builds its own
connection: verify = "peer" with the CA bundle shipped in the plugin folder,
then checks the certificate's names against the host, inside connect(),
before any byte of the request (and so the token) is sent. It never falls
back to an unchecked connection.

hostname_matches() is pure; creator() takes LuaSocket/LuaSec as arguments so
the tests can pass fakes.
]]

local M = {}

local function lower_trim_dot(s)
    s = s:lower()
    return (s:gsub("%.$", ""))
end

local function is_ip(host)
    return host:match("^%d+%.%d+%.%d+%.%d+$") ~= nil or host:find(":", 1, true) ~= nil
end

--- RFC 6125 style match of one certificate name against the host.
-- A wildcard is allowed only as the whole left-most label ("*.example.com"),
-- matches exactly one label, and never matches an IP address.
function M.name_matches(host, name)
    if type(host) ~= "string" or type(name) ~= "string" or host == "" or name == "" then
        return false
    end
    host, name = lower_trim_dot(host), lower_trim_dot(name)
    if name:sub(1, 2) == "*." then
        if is_ip(host) then
            return false
        end
        local suffix = name:sub(2) -- ".example.com"
        if not suffix:find("%.", 2) then
            return false -- "*.com" is too broad
        end
        local first, rest = host:match("^([^%.]+)(%..+)$")
        return first ~= nil and rest == suffix
    end
    if name:find("*", 1, true) then
        return false -- partial wildcards are not accepted
    end
    return host == name
end

--- Names to check: the DNS SANs; the subject CN only when there is no DNS SAN.
function M.cert_names(cert)
    local names = {}
    local ok_ext, ext = pcall(function() return cert:extensions() end)
    local san = ok_ext and type(ext) == "table" and ext["2.5.29.17"]
    if type(san) == "table" and type(san.dNSName) == "table" then
        for _, n in ipairs(san.dNSName) do
            names[#names + 1] = n
        end
    end
    if #names == 0 then
        local ok_sub, subject = pcall(function() return cert:subject() end)
        if ok_sub and type(subject) == "table" then
            for _, v in ipairs(subject) do
                if v.name == "commonName" then
                    names[#names + 1] = v.value
                end
            end
        end
    end
    return names
end

function M.hostname_matches(host, names)
    for _, n in ipairs(names or {}) do
        if M.name_matches(host, n) then
            return true
        end
    end
    return false
end

M.PARAMS = {
    mode = "client",
    protocol = "any",
    options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1" },
    verify = "peer",
}

-- A host with several addresses: how long to wait for one of them, and how
-- many to try.
M.ADDRESS_TIMEOUT = 5
M.MAX_ADDRESSES = 6

--- The addresses to try for a host; the host itself when they are unknown
-- (connect then looks it up and reports the lookup error).
local function addresses(socket, host)
    local out = {}
    local ok, list = pcall(function() return socket.dns.getaddrinfo(host) end)
    for _, a in ipairs(ok and type(list) == "table" and list or {}) do
        if #out < M.MAX_ADDRESSES then
            out[#out + 1] = a.addr
        end
    end
    if #out == 0 then
        out[1] = host
    end
    return out
end

--- Returns a LuaSocket `create` function (see socket.http open()) that makes
-- a verified TLS connection.
-- deps = { socket, ssl, cafile, timeout() -> seconds }
function M.creator(deps)
    local socket, ssl = deps.socket, deps.ssl
    local try = socket.try
    local params = {}
    for k, v in pairs(M.PARAMS) do
        params[k] = v
    end
    params.cafile = deps.cafile
    return function()
        local conn = {}
        conn.sock = try(socket.tcp())
        local st = getmetatable(conn.sock).__index.settimeout
        function conn:settimeout()
            return st(self.sock, deps.timeout())
        end
        function conn:close()
            return self.sock:close()
        end
        function conn:connect(host, port)
            local function check(ok, err)
                if not ok then
                    pcall(self.sock.close, self.sock)
                end
                return try(ok, err)
            end
            -- One address at a time, each on its own socket. LuaSocket does
            -- try them all, but on one socket: when the first does not
            -- answer, every other fails with "Operation already in progress".
            local addrs = addresses(socket, host)
            local ok, err
            for i, addr in ipairs(addrs) do
                if i > 1 then
                    pcall(self.sock.close, self.sock)
                    self.sock = try(socket.tcp())
                end
                local t = deps.timeout()
                self.sock:settimeout(#addrs > 1 and math.min(t, M.ADDRESS_TIMEOUT) or t)
                ok, err = self.sock:connect(addr, port)
                if ok then
                    break
                end
            end
            check(ok, err)
            local wrapped, werr = ssl.wrap(self.sock, params)
            check(wrapped, werr)
            self.sock = wrapped
            self.sock:sni(host)
            self.sock:settimeout(deps.timeout())
            check(self.sock:dohandshake())
            local cert = self.sock:getpeercertificate()
            if not cert or not M.hostname_matches(host, M.cert_names(cert)) then
                check(nil, "hostname does not match certificate")
            end
            -- forward the remaining calls to the TLS socket (as LuaSec's https.lua does)
            local mt = getmetatable(self.sock).__index
            for name, method in pairs(mt) do
                if type(method) == "function" and name ~= "connect" then
                    self[name] = function(_, ...)
                        return method(self.sock, ...)
                    end
                end
            end
            return 1
        end
        return conn
    end
end

return M
