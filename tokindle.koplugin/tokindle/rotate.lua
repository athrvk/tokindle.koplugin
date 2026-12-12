-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
Token rotation: the device token replaces itself about once a month. Pure Lua.

State fields (kept in the plugin's settings):
  token         the device token
  token_next    its replacement, until the server has accepted it once
  rotate_asked  time of the last ask

1. An answer to a check says that the token is due (api.lua, X-Tokindle-Rotate).
2. The plugin asks for a new one, at most once a day, and keeps it in
   token_next. `token` is not touched: the server takes both until the new one
   is used.
3. Requests now use token_next (only if it is really on disk). A 2xx makes it
   the token. A 401 for it drops it. Any other answer, or none, proves
   nothing and changes nothing.

So a lost reply, a crash or a full disk always leaves a token that works.
]]

local M = {}

M.ASK_EVERY = 24 * 3600

--- The token to send. Every request picks its token here.
function M.token(st)
    return st.token_next or st.token
end

--- The tokens to revoke, in the order to try them: the one in use, then the
-- older one in case the server does not know the first.
function M.tokens(st)
    local list = { st.token_next }
    list[#list + 1] = st.token
    return list
end

--- Whether a new token may be asked for now (a clock that went back does not
-- block it).
function M.due(st, now)
    local t = tonumber(st.rotate_asked)
    return not t or now < t or now - t >= M.ASK_EVERY
end

--- Keeps the new token of a rotate answer. `asked` is the token that asked:
-- after an unpair or a new pairing the answer is for nobody.
-- Returns true when there is a token_next to save.
function M.store(st, res, asked)
    if res.kind ~= "ok" or not res.token or st.token ~= asked or st.token_next then
        return false
    end
    st.token_next = res.token
    return true
end

--- Applies what a finished check proves about token_next. `used` is the token
-- the check sent. A refused token_next turns res.status into "next_refused",
-- which is not an error: the next check asks with the old token. That holds
-- for token_revoked too: token_next may be left over from an older pairing,
-- so only the old token's answer can unpair the device.
function M.settle(st, res, used)
    if not st.token_next or used ~= st.token_next then
        return
    end
    if res.token_refused or res.list_kind == "revoked" then
        st.token_next = nil
        res.status = "next_refused"
    -- a saved book (maybe only known from the journal) means the list answered
    elseif res.list_kind == "ok" or res.list_kind == "empty" or #(res.delivered or {}) > 0 then
        st.token = st.token_next
        st.token_next = nil
    end
end

return M
