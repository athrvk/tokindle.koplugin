-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
toKindle API client (spec section 4, device side).

Pure Lua. The HTTP transport and the JSON codec are injected:

  transport(req) -> code, headers      on an HTTP answer (any status)
                 -> nil, err            on a network or TLS failure
  req = { url, method, headers, body, sink_for = function(code, headers) -> ltn12 sink }

  json = { decode(s) -> v | nil, err;  encode(v) -> s;  null = sentinel }

Every call returns one result table. `kind` is one of:
  ok, empty, revoked, paused, unauthorized (a JSON 401 other than
  token_revoked), rate_limited, transient, tls, offline, not_found, gone,
  range, client_error
]]

local M = {}

M.MAX_JSON_BYTES = 256 * 1024
M.MAX_FILE_BYTES = 200 * 1024 * 1024

local TLS_PATTERNS = {
    "certificate", "hostname does not match", "handshake", "ssl", "tls",
    "unknown ca", "self signed", "not yet valid", "expired",
}

--- Classifies a transport failure string.
function M.transport_error_kind(err)
    local e = tostring(err or ""):lower()
    if e == "wantread" or e == "wantwrite" or e == "timeout" then
        return "transient"
    end
    for _, p in ipairs(TLS_PATTERNS) do
        if e:find(p, 1, true) then
            return "tls"
        end
    end
    if e:find("host not found", 1, true) or e:find("name or service", 1, true)
        or e:find("network is unreachable", 1, true) or e:find("no route", 1, true) then
        return "offline"
    end
    return "transient"
end

--- Replaces the codec's null sentinel by nil, recursively for one level of
-- object fields (enough for API answers).
local function denull(v, null)
    if v == null then
        return nil
    end
    return v
end
M.denull = denull

--- A sink that keeps at most `cap` bytes in `buf`; past that it fails.
function M.capped_sink(buf, cap)
    local used = 0
    return function(chunk, err)
        if chunk then
            used = used + #chunk
            if used > cap then
                return nil, "reply too large"
            end
            buf[#buf + 1] = chunk
        end
        return 1
    end
end

local function header(headers, name)
    if type(headers) ~= "table" then
        return nil
    end
    return headers[name] or headers[name:lower()]
end

--- Parses a Retry-After header given in seconds. Dates are ignored.
function M.retry_after(headers)
    local v = header(headers, "retry-after")
    local n = tonumber(v)
    if n and n >= 0 then
        return math.floor(n)
    end
    return nil
end

--- Classifies an HTTP answer. `body` is the raw text (may be empty).
function M.classify(code, headers, body, json)
    if type(code) ~= "number" then
        local err = headers -- transport returns nil, err
        return { kind = M.transport_error_kind(err), error = tostring(err or "network error") }
    end
    local data
    if body and body ~= "" and json then
        local ok, v = pcall(json.decode, body)
        if ok and type(v) == "table" then
            data = v
        end
    end
    local err_code = data and type(denull(data.error, json and json.null)) == "string" and data.error or nil
    local res = { code = code, data = data, error = err_code }
    if data and type(data.message) == "string" then
        res.message = data.message
    end
    if code == 204 then
        res.kind = "empty"
    elseif code >= 200 and code < 300 then
        if data then
            res.kind = "ok"
        else
            -- A 2xx that is not JSON (a captive portal, a proxy page) is not trusted.
            res.kind = "transient"
            res.error = res.error or "bad_reply"
        end
    elseif code == 401 then
        if err_code == "token_revoked" then
            res.kind = "revoked"
        elseif data then
            -- the server answered (JSON) but did not accept the token
            res.kind = "unauthorized"
        else
            res.kind = "transient"
        end
    elseif code == 403 then
        res.kind = (err_code == "device_paused") and "paused" or "transient"
    elseif code == 404 then
        res.kind = "not_found"
    elseif code == 410 then
        res.kind = "gone"
    elseif code == 416 then
        res.kind = "range"
    elseif code == 429 then
        res.kind = "rate_limited"
        res.retry_after = M.retry_after(headers)
    elseif code >= 500 then
        res.kind = "transient"
        res.retry_after = M.retry_after(headers)
    else
        res.kind = "client_error"
    end
    if res.kind == "ok" or res.kind == "empty" then
        -- the server says that this token is due for a new one (rotate.lua)
        res.rotate = header(headers, "x-tokindle-rotate") == "1"
    elseif not res.error then
        res.error = "http_" .. tostring(code)
    end
    return res
end

---------------------------------------------------------------- item checks

local function is_str(v)
    return type(v) == "string"
end

--- Whether v can be an item id (and so a list cursor).
local function is_id(v)
    return is_str(v) and #v > 0 and #v <= 64 and v:match("^[%w_%-]+$") ~= nil
end
M.is_id = is_id

--- Validates and normalises one inbox item. Returns item or nil, reason.
function M.normalize_item(it, null)
    if type(it) ~= "table" then
        return nil, "not an object"
    end
    local id = denull(it.id, null)
    if not is_id(id) then
        return nil, "bad id"
    end
    local size = tonumber(denull(it.size, null))
    if not size or size < 0 or size ~= math.floor(size) or size > M.MAX_FILE_BYTES then
        return nil, "bad size"
    end
    local sha = denull(it.sha256, null)
    if not is_str(sha) or not sha:match("^%x+$") or #sha ~= 64 then
        return nil, "bad sha256"
    end
    local authors = denull(it.authors, null)
    local list = {}
    if is_str(authors) then
        list[1] = authors
    elseif type(authors) == "table" then
        for _, a in ipairs(authors) do
            if is_str(a) then
                list[#list + 1] = a
            end
        end
    end
    local title = denull(it.title, null)
    local uuid = denull(it.calibreUuid, null)
    return {
        id = id,
        title = is_str(title) and title or "",
        authors = list,
        format = is_str(denull(it.format, null)) and it.format or "",
        size = size,
        sha256 = sha:lower(),
        calibreUuid = (is_str(uuid) and uuid ~= "") and uuid or nil,
    }
end

---------------------------------------------------------------- client

local Client = {}
Client.__index = Client

function M.new(o)
    assert(type(o.transport) == "function", "transport required")
    assert(type(o.json) == "table", "json codec required")
    return setmetatable({
        transport = o.transport,
        json = o.json,
        base = o.base,
        token = o.token,
        user_agent = o.user_agent,
        plugin_version = o.plugin_version,
    }, Client)
end

function Client:_headers(extra)
    local h = { accept = "application/json" }
    if self.token then
        h.authorization = "Bearer " .. self.token
    end
    if self.plugin_version then
        h["x-plugin-version"] = self.plugin_version
    end
    for k, v in pairs(extra or {}) do
        h[k] = v
    end
    return h
end

--- JSON request. body_tbl may be nil.
function Client:call(method, path, body_tbl)
    local body
    local extra = {}
    if body_tbl ~= nil then
        body = self.json.encode(body_tbl)
        extra["content-type"] = "application/json"
    elseif method == "POST" then
        body = ""
    end
    local buf = {}
    local code, headers = self.transport({
        url = self.base .. path,
        method = method,
        headers = self:_headers(extra),
        body = body,
        sink_for = function()
            return M.capped_sink(buf, M.MAX_JSON_BYTES)
        end,
    })
    return M.classify(code, headers, table.concat(buf), self.json)
end

--- POST /v1/pair/start
function Client:pair_start(name, model)
    local r = self:call("POST", "/v1/pair/start",
        { purpose = "device", name = name, model = model, version = self.plugin_version })
    if r.kind ~= "ok" then
        return r
    end
    local d, null = r.data, self.json.null
    local dc = denull(d.device_code, null)
    local uc = denull(d.user_code, null)
    if not is_str(dc) or dc == "" or (not is_str(uc) and type(uc) ~= "number") then
        return { kind = "transient", error = "bad_reply" }
    end
    uc = tostring(uc)
    if not uc:match("^%d%d%d%d%d%d$") then
        return { kind = "transient", error = "bad_reply" }
    end
    local interval = tonumber(denull(d.interval, null)) or 5
    if interval < 1 then interval = 5 end
    local expires_in = tonumber(denull(d.expires_in, null)) or 600
    local verify_url = denull(d.verify_url, null)
    if not is_str(verify_url) or not verify_url:match("^https://") then
        verify_url = "https://tokindle.in/connect?code=" .. uc
    end
    return {
        kind = "ok",
        device_code = dc,
        user_code = uc,
        verify_url = verify_url,
        interval = interval,
        expires_in = expires_in,
    }
end

-- Server state -> plugin state. The server (routes/v1/pair.mjs) answers
-- 400 {error = authorization_pending | slow_down | denied | expired}; the
-- RFC 8628 spellings access_denied and expired_token are accepted too.
local POLL_STATES = {
    authorization_pending = "authorization_pending", slow_down = "slow_down",
    denied = "denied", access_denied = "denied",
    expired = "expired", expired_token = "expired",
}

--- POST /v1/pair/poll. Result kind "ok" carries `state`:
-- approved (with token, api_base), authorization_pending, slow_down (with the
-- server's interval, if given), denied, expired. "denied" also covers an
-- approval the server refused when the token was claimed (device limit).
function Client:pair_poll(device_code)
    local r = self:call("POST", "/v1/pair/poll", { device_code = device_code })
    local d, null = r.data, self.json.null
    if d then
        local token = denull(d.token, null)
        if r.code and r.code >= 200 and r.code < 300 and is_str(token) and token ~= "" then
            local base = denull(d.api_base, null)
            return { kind = "ok", state = "approved", token = token, api_base = is_str(base) and base or nil }
        end
        for _, field in ipairs({ "error", "status", "state" }) do
            local s = denull(d[field], null)
            if is_str(s) and POLL_STATES[s] then
                local out = { kind = "ok", state = POLL_STATES[s] }
                if out.state == "slow_down" then
                    out.interval = tonumber(denull(d.interval, null))
                end
                return out
            end
        end
    end
    if r.kind == "ok" then
        return { kind = "transient", error = "bad_reply" }
    end
    return r
end

--- GET /v1/inbox. On "ok": items (normalised), invalid (count), more,
-- api_base, rotate.
-- `after` (an item id) asks for the items after that one, so a check can
-- page past items it cannot take (load review I5).
function Client:list(after)
    local path = "/v1/inbox"
    if is_id(after) then
        path = path .. "?after=" .. after
    end
    local r = self:call("GET", path)
    if r.kind ~= "ok" then
        return r
    end
    local null = self.json.null
    local raw = denull(r.data.items, null)
    if type(raw) ~= "table" then
        return { kind = "transient", error = "bad_reply" }
    end
    local items, invalid = {}, 0
    -- the cursor for the next page: the id of the last listed entry with a
    -- usable id, readable or not, so a page of unreadable entries does not
    -- end paging (review m2)
    local last_id
    for _, it in ipairs(raw) do
        local n = M.normalize_item(it, null)
        if n then
            items[#items + 1] = n
        else
            invalid = invalid + 1
        end
        local id = type(it) == "table" and denull(it.id, null) or nil
        if is_id(id) then
            last_id = id
        end
    end
    local base = denull(r.data.api_base, null)
    local more = denull(r.data.more, null)
    if type(more) ~= "boolean" then
        more = nil
    end
    return {
        kind = "ok",
        code = r.code,
        items = items,
        invalid = invalid,
        count = #raw,
        last_id = last_id,
        -- true/false from the server; nil when the server does not send it
        more = more,
        api_base = is_str(base) and base or nil,
        rotate = r.rotate,
    }
end

--- POST /v1/inbox/:id/ack. The server answers 200 {ok, state = "delivered"}.
-- A 404 (not this device's item) and a 410 (expired meanwhile) also count as
-- done: the book is saved and the server will not list the item again.
function Client:ack(id)
    local r = self:call("POST", "/v1/inbox/" .. id .. "/ack")
    if r.kind == "ok" or r.kind == "empty" or r.kind == "not_found" or r.kind == "gone" then
        return { kind = "ok" }
    end
    return r
end

--- POST /v1/inbox/outcomes: reading outcomes (reading.lua), a list of
-- { id, outcome, day }. Returns the classified answer; data holds
-- { accepted, skipped } on success.
function Client:outcomes(list)
    local arr = list
    if self.json.array then
        arr = self.json.array(list)
    end
    return self:call("POST", "/v1/inbox/outcomes", { outcomes = arr })
end

--- POST /v1/token/revoke: retires this device's own token (best effort, on
-- Unpair). The server answers 204; a repeat call gets 401 token_revoked,
-- which also means done; `already` then says that this token was cancelled
-- before, so it may not be the one in use. Anything else (401 invalid_token
-- included) is returned for the log.
function Client:revoke()
    local r = self:call("POST", "/v1/token/revoke")
    if r.kind == "empty" or r.kind == "revoked" then
        return { kind = "ok", already = r.kind == "revoked" or nil }
    end
    return r
end

--- POST /v1/token/rotate: asks for the token that replaces this one. "ok"
-- carries `token`, or no token when the server says it is not due yet
-- ({rotated = false}). Only the kind of a failure is passed on (a 404 from a
-- server without the route included).
function Client:rotate()
    local r = self:call("POST", "/v1/token/rotate")
    if r.kind ~= "ok" then
        return { kind = r.kind }
    end
    if r.data.rotated ~= true then
        return { kind = "ok" }
    end
    local token = r.data.token
    -- it goes into a header line: printable characters only, no spaces
    if not is_str(token) or #token > 512 or not token:match("^[%w%p]+$") then
        return { kind = "transient" }
    end
    return { kind = "ok", token = token }
end

--- GET /v1/inbox/:id/file, raw. `sink_for(code, headers)` must return the
-- sink for a 200/206 answer; other answers are read into a small buffer and
-- classified. Returns the classify() result plus `code` and `headers`.
function Client:file(id, offset, sink_for)
    local extra = { accept = "application/octet-stream" }
    if offset and offset > 0 then
        extra.range = "bytes=" .. string.format("%d", offset) .. "-"
    end
    local buf = {}
    local code, headers = self.transport({
        url = self.base .. "/v1/inbox/" .. id .. "/file",
        method = "GET",
        headers = self:_headers(extra),
        sink_for = function(c, h)
            if c == 200 or c == 206 then
                return sink_for(c, h)
            end
            return M.capped_sink(buf, 64 * 1024)
        end,
    })
    if type(code) ~= "number" then
        return M.classify(code, headers, nil, self.json)
    end
    if code == 200 or code == 206 then
        return { kind = "ok", code = code, headers = headers }
    end
    local r = M.classify(code, headers, table.concat(buf), self.json)
    r.headers = headers
    return r
end

return M
