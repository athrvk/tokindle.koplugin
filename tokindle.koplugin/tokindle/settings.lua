-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
The plugin's own settings file (spec section 11): a separate LuaSettings
file in DataStorage:getSettingsDir(). The device token is stored here and is
never logged. Pure Lua: the store (a LuaSettings object or a fake with
readSetting/saveSetting/delSetting/flush) is injected.
]]

local M = {}

M.FILE = "tokindle.lua"

-- Every key the file holds. Keys missing from DEFAULTS default to nil.
M.KEY_LIST = {
    "token",
    "token_next", "rotate_asked", -- rotate.lua
    "api_base", "api_base_prev", "api_base_fail", "api_base_candidate",
    "folder",               -- nil: automatic (see main.lua resolveFolder)
    "auto_check",
    "interval_min",         -- minutes (O16)
    "last_check", "last_ok", "last_error", "last_error_kind",
    "waiting", "waiting_more",
    "sched",                -- schedule.lua state
    "delivered",            -- list of records (outcome.lua)
    "item_fail",            -- map id -> failure record (itemfail.lua)
    "auth_fail",            -- 401s in a row without token_revoked
    "invalid",              -- list items the last check could not read
    -- reading outcomes (reading.lua)
    "share_outcomes",       -- true / false: the reader's answer; nil: not asked yet
    "outcomes_day",         -- local day (YYYY-MM-DD) of the last good send
    "outcomes_retry_at",    -- after a failed send: no try before this time
    "bring_back",           -- false: no Unread collection, no reminder (default true)
    -- plugin updates (update.lua); kept on unpair
    "update_auto",          -- check for updates automatically
    "update_checked",       -- time of the last update check
    "update_available",     -- release record of a newer version, or nil
    "update_snooze",        -- { version, till }: "Not now"
    "update_ask",           -- true: announced over an open book, still to ask
    "sui_button",           -- 2: the SimpleUI button was added once (true: by 0.1.9); kept on unpair
}
local KEY_LIST = M.KEY_LIST

M.DEFAULTS = {
    api_base_fail = 0,
    auto_check = true,
    interval_min = 15,
    waiting = 0,
    waiting_more = false,
    update_auto = true,
    bring_back = true,
}

-- 90 seconds, kept in minutes like the others: versions that do not know it
-- fall back to the default.
M.FAST_INTERVAL = 1.5
M.INTERVALS = { M.FAST_INTERVAL, 15, 60 }
-- choices of earlier versions -> the choice that replaces them
local MOVED_INTERVALS = { [30] = 15, [180] = 60 }

local function valid_interval(n)
    for _, v in ipairs(M.INTERVALS) do
        if v == n then
            return true
        end
    end
    return false
end

--- Reads the store into a plain table, with defaults and type checks.
function M.load(store)
    local st = {}
    for _, k in ipairs(KEY_LIST) do
        local v = store:readSetting(k)
        if v == nil then
            v = M.DEFAULTS[k]
        end
        st[k] = v
    end
    if type(st.token) ~= "string" or st.token == "" then
        st.token = nil
    end
    if type(st.token_next) ~= "string" or st.token_next == "" or not st.token then
        st.token_next = nil
    end
    st.rotate_asked = tonumber(st.rotate_asked)
    if type(st.auto_check) ~= "boolean" then
        st.auto_check = true
    end
    st.interval_min = MOVED_INTERVALS[st.interval_min] or st.interval_min
    if not valid_interval(st.interval_min) then
        st.interval_min = 15
    end
    if type(st.delivered) ~= "table" then
        st.delivered = {}
    end
    if type(st.sched) ~= "table" then
        st.sched = nil
    end
    if type(st.item_fail) ~= "table" then
        st.item_fail = {}
    end
    st.auth_fail = tonumber(st.auth_fail) or 0
    st.invalid = tonumber(st.invalid) or 0
    if type(st.folder) ~= "string" or st.folder == "" then
        st.folder = nil
    end
    if type(st.update_auto) ~= "boolean" then
        st.update_auto = true
    end
    st.update_checked = tonumber(st.update_checked)
    if type(st.update_available) ~= "table" then
        st.update_available = nil
    end
    if type(st.update_snooze) ~= "table" then
        st.update_snooze = nil
    end
    if st.update_ask ~= true then
        st.update_ask = nil
    end
    if type(st.share_outcomes) ~= "boolean" then
        st.share_outcomes = nil
    end
    if type(st.outcomes_day) ~= "string" then
        st.outcomes_day = nil
    end
    st.outcomes_retry_at = tonumber(st.outcomes_retry_at)
    if type(st.bring_back) ~= "boolean" then
        st.bring_back = true
    end
    return st
end

--- Writes the table back and flushes the file.
function M.save(store, st)
    for _, k in ipairs(KEY_LIST) do
        local v = st[k]
        if v == nil then
            store:delSetting(k)
        else
            store:saveSetting(k, v)
        end
    end
    store:flush()
end

--- Whether the file really holds `value` under `key`. flush() reports no write
-- error, so the file is read again: open() must return a fresh reader of it
-- (LuaSettings:open, which falls back to the .old file as a restart would).
function M.on_disk(open, key, value)
    local ok, stored = pcall(function() return open():readSetting(key) end)
    return ok and stored == value
end

--- Forgets the pairing (keeps the folder and check preferences, and the
-- records of delivered books). The server address goes back to the default.
function M.unpair(st)
    st.token = nil
    st.token_next = nil
    st.api_base = nil
    st.api_base_prev = nil
    st.api_base_fail = 0
    st.api_base_candidate = nil
    st.item_fail = {}
    st.auth_fail = 0
    st.invalid = 0
    st.last_error = nil
    st.last_error_kind = nil
    st.waiting = 0
    st.waiting_more = false
    st.sched = nil
    -- a new pairing may be another account: ask about sharing again
    st.share_outcomes = nil
    st.outcomes_day = nil
    st.outcomes_retry_at = nil
end

return M
