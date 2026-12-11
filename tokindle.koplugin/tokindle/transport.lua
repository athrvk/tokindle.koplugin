-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
HTTPS transport for api.lua, built on LuaSocket's socket.http open() and the
verified TLS connection from tls.lua.

It uses open() and the connection methods directly (the same steps as
socket.http's own request), because a download must know the status code
before it picks a sink: a 206 appends to the .part file, a 200 starts over.

- https only; no redirects are followed (a redirect would re-send the token);
- an HTTP proxy (http.PROXY) is refused rather than bypassed;
- timeouts come from KOReader's socketutil (set by the caller).

deps = { http, socket, url, ltn12, tls (tls.lua), ssl, cafile, timeout(), user_agent }
]]

local M = {}

function M.new(deps)
    local http, socket, url, ltn12 = deps.http, deps.socket, deps.url, deps.ltn12
    local create = deps.tls.creator({
        socket = socket, ssl = deps.ssl, cafile = deps.cafile, timeout = deps.timeout,
    })

    local function perform(req)
        if http.PROXY then
            return nil, "proxy not supported"
        end
        local u = url.parse(req.url)
        if not u or u.scheme ~= "https" or not u.host or u.host == "" then
            return nil, "https required"
        end
        if u.userinfo then
            return nil, "credentials in address not allowed"
        end
        local port = tonumber(u.port) or 443
        local path = u.path or "/"
        if path == "" then
            path = "/"
        end
        if u.query then
            path = path .. "?" .. u.query
        end
        local method = req.method or "GET"
        local headers = {
            ["host"] = (port == 443) and u.host or (u.host .. ":" .. port),
            ["user-agent"] = deps.user_agent or http.USERAGENT,
            ["connection"] = "close",
        }
        for k, v in pairs(req.headers or {}) do
            headers[string.lower(k)] = v
        end
        if req.body then
            headers["content-length"] = tostring(#req.body)
        end

        local h = http.open(u.host, port, create)
        h:sendrequestline(method, path)
        h:sendheaders(headers)
        if req.body and #req.body > 0 then
            h:sendbody(headers, ltn12.source.string(req.body))
        end
        local code, status = h:receivestatusline()
        if not code then
            h:close()
            return nil, "bad reply: " .. tostring(status)
        end
        local rheaders = h:receiveheaders()
        while code == 100 do
            code = h:receivestatusline()
            rheaders = h:receiveheaders()
        end
        if method ~= "HEAD" and code ~= 204 and code ~= 304 and code >= 200 then
            local sink = req.sink_for and req.sink_for(code, rheaders) or ltn12.sink.null()
            h:receivebody(rheaders, sink)
        end
        h:close()
        return code, rheaders
    end

    local protected = socket.protect(perform)

    --- transport(req) -> code, headers | nil, err. Never raises.
    return function(req)
        local ok, a, b = pcall(protected, req)
        if not ok then
            return nil, tostring(a)
        end
        return a, b
    end
end

return M
