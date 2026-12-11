-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
Server address rules (spec section 11, D12). Pure Lua.

State fields (kept in the plugin's settings):
  api_base       current address (nil means DEFAULT)
  api_base_prev  the address used before the last switch, kept as a fallback
  api_base_fail  failures in a row on the current address since the switch

A new address announced by the server is accepted only if it is https://,
arrived over a verified connection (the plugin never makes any other kind),
and answers a test call. If the new address then fails three times in a row
(network, TLS or 5xx; never a 4xx), the old one is used again, and the one
that failed is kept as the fallback (so the swap works both ways). Unpair
resets all of this to DEFAULT (settings.unpair).
]]

local M = {}

M.DEFAULT = "https://api.tokindle.in"
M.MAX_FAILS = 3

--- Returns the normalised https address, or nil and a reason.
function M.normalize(u)
    if type(u) ~= "string" then
        return nil, "not a string"
    end
    if #u > 200 or u:find("[%s%c]") then
        return nil, "bad characters"
    end
    local rest = u:match("^[Hh][Tt][Tt][Pp][Ss]://(.+)$")
    if not rest then
        return nil, "not https"
    end
    local authority, path = rest:match("^([^/?#]+)(.*)$")
    if not authority then
        return nil, "no host"
    end
    if authority:find("@", 1, true) then
        return nil, "userinfo not allowed"
    end
    local host, port = authority:match("^([^:]+):(%d+)$")
    if not host then
        host = authority
    end
    if port then
        local p = tonumber(port)
        if not p or p < 1 or p > 65535 then
            return nil, "bad port"
        end
    end
    host = host:lower()
    if not host:match("^[%w%-]+%.[%w%-%.]*[%w]$") or host:find("..", 1, true) then
        return nil, "bad host"
    end
    if path:find("[?#]") then
        return nil, "query or fragment not allowed"
    end
    if path ~= "" and path:sub(1, 1) ~= "/" then
        return nil, "bad path"
    end
    path = path:gsub("/+$", "")
    return "https://" .. host .. (port and (":" .. port) or "") .. path
end

function M.current(st)
    return st.api_base or M.DEFAULT
end

--- Returns the candidate to test, or nil when it is invalid or already in use.
function M.consider(st, candidate)
    local n = M.normalize(candidate)
    if not n or n == M.current(st) then
        return nil
    end
    return n
end

--- Switches to a tested candidate.
function M.adopt(st, candidate)
    st.api_base_prev = M.current(st)
    st.api_base = candidate
    st.api_base_fail = 0
end

--- Maps an api.lua result kind to a record() outcome. A 4xx (revoked,
-- paused, rate limited, not found) proves the server answered, so it counts
-- as "ok" for the address; "offline" means this device has no network and
-- says nothing about the address.
function M.outcome_for(kind)
    if kind == "transient" or kind == "tls" then
        return "fail"
    end
    if kind == "offline" then
        return "ignore"
    end
    return "ok"
end

--- Records the outcome of a call on the current address.
-- outcome: "ok", or "fail" (network, TLS, 5xx), or anything else (ignored).
-- Returns "reverted" when the old address is back in use.
function M.record(st, outcome)
    if outcome == "ok" then
        st.api_base_fail = 0
        return nil
    end
    if outcome ~= "fail" or not st.api_base_prev then
        return nil
    end
    st.api_base_fail = (st.api_base_fail or 0) + 1
    if st.api_base_fail >= M.MAX_FAILS then
        -- swap: the address that failed stays as the fallback, so three
        -- failures in a row on the old one switch back again
        local failed = M.current(st)
        st.api_base = st.api_base_prev
        if st.api_base == M.DEFAULT then
            st.api_base = nil
        end
        st.api_base_prev = failed
        st.api_base_fail = 0
        return "reverted"
    end
    return nil
end

return M
