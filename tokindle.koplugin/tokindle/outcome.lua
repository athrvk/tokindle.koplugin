-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
Applies a pull result (pull.lua) to the plugin state, in the parent process.
Pure Lua: returns what the UI should do, and does no I/O itself.

st: the settings table (settings.lua). Mutated in place.
Returns actions = {
  new_books     number of books saved by this pull
  delivered     list of new records (for the Calibre metadata step)
  unpaired      true: the server revoked the token
  paused        true: show the "Paused" message
  message       error text to show, or nil
  message_kind  the kind behind `message`
  retry_in      seconds until the next automatic try is allowed (on errors)
}
]]

local apibase = require("tokindle/apibase")
local itemfail = require("tokindle/itemfail")
local schedule = require("tokindle/schedule")

local M = {}

M.MAX_RECORDS = 300
-- JSON 401s in a row (not token_revoked) before Status says to pair again
M.AUTH_FAILS = 3

local MESSAGES = {
    tls = "Secure connection failed. Check that the date and time on this device are correct.",
    transient = "The toKindle server could not be reached. Will try again later.",
    rate_limited = "Checked too often. Will try again later.",
    client_error = "The toKindle server refused the request.",
    no_space = "Not enough free space for a new book.",
    hash_mismatch = "A downloaded book failed its check and was discarded.",
    unsupported_format = "A book in an unsupported format was skipped.",
    write_failed = "A book could not be saved in the delivery folder.",
    gone = "A book had expired on the server.",
    repair = "toKindle no longer accepts this device. Pair this device again.",
}
M.MESSAGES = MESSAGES

local function add_records(st, list, now)
    st.delivered = st.delivered or {}
    for _, d in ipairs(list) do
        -- one record per id
        for i = #st.delivered, 1, -1 do
            if st.delivered[i].id == d.id then
                table.remove(st.delivered, i)
            end
        end
        st.delivered[#st.delivered + 1] = {
            id = d.id,
            path = d.path,
            uuid = d.uuid,
            title = d.title,
            authors = d.authors,
            size = d.size,
            sha256 = d.sha256,
            md5 = d.md5,            -- util.partialMD5, for reading.lua
            delivered_at = now,
        }
    end
    while #st.delivered > M.MAX_RECORDS do
        table.remove(st.delivered, 1)
    end
end

--- Map id -> true of saved items (snapshot for the child).
function M.delivered_ids(st)
    local ids = {}
    for _, r in ipairs(st.delivered or {}) do
        ids[r.id] = true
    end
    return ids
end

--- Map path -> uuid of saved items (snapshot for the child).
function M.owned_paths(st)
    local m = {}
    for _, r in ipairs(st.delivered or {}) do
        if r.path and r.uuid then
            m[r.path] = r.uuid
        end
    end
    return m
end

function M.apply(st, res, now, rand)
    local actions = { new_books = 0, delivered = {} }
    st.sched = st.sched or schedule.new()
    st.last_check = now
    -- inbox calls beyond the first (pages, a candidate test) use the budget too
    if (tonumber(res.lists) or 0) > 1 then
        schedule.note_calls(st.sched, now, res.lists - 1)
    end

    -- address rules first (they do not depend on the outcome below)
    if res.adopt then
        apibase.adopt(st, res.adopt)
        st.api_base_candidate = nil
    elseif res.candidate_failed then
        st.api_base_candidate = nil
    end
    if res.list_kind then
        if apibase.record(st, apibase.outcome_for(res.list_kind)) == "reverted" then
            actions.reverted = true
        end
    end
    if res.announced then
        st.api_base_candidate = apibase.consider(st, res.announced)
    end

    if #(res.delivered or {}) > 0 then
        add_records(st, res.delivered, now)
        actions.new_books = #res.delivered
        actions.delivered = res.delivered
    end

    -- per-book holds (I1): saved books are cleared, failed checks recorded
    if type(st.item_fail) ~= "table" then
        st.item_fail = {}
    end
    for _, d in ipairs(res.delivered or {}) do
        itemfail.clear(st.item_fail, d.id)
    end
    for _, e in ipairs(res.errors or {}) do
        itemfail.record(st.item_fail, e, now)
    end
    itemfail.prune(st.item_fail, now)
    if res.invalid ~= nil then
        st.invalid = tonumber(res.invalid) or 0
    end
    st.waiting = res.waiting or 0
    st.waiting_more = res.more or false

    local status = res.status
    -- the check saved a book or added bytes to a .part (load review I2)
    local progress = res.progress == true or #(res.delivered or {}) > 0
    if status == "offline" or status == "aborted" then
        -- not the server's fault: no backoff, no message
        if status == "aborted" then
            -- stopped by sleep: let the wake-up check run at once
            st.sched.last_attempt = 0
        end
        return actions
    end
    if status == "next_refused" then
        -- the old token still works (rotate.lua); the caller checks again
        return actions
    end
    if status == "revoked" then
        st.token = nil
        st.token_next = nil
        st.api_base_candidate = nil
        st.last_error = "This device was unpaired"
        st.last_error_kind = "revoked"
        actions.unpaired = true
        return actions
    end
    if status == "unauthorized" then
        st.auth_fail = (tonumber(st.auth_fail) or 0) + 1
        local kind = st.auth_fail >= M.AUTH_FAILS and "repair" or "unauthorized"
        local msg = kind == "repair" and MESSAGES.repair or MESSAGES.transient
        st.last_error = msg
        st.last_error_kind = kind
        actions.message = msg
        actions.message_kind = kind
        actions.retry_in = schedule.failed(st.sched, now, res.retry_after, rand, progress)
        return actions
    end
    if status == "paused" then
        st.auth_fail = 0
        st.last_error = "Paused: your plan allows one device. Choose it at tokindle.in."
        st.last_error_kind = "paused"
        actions.paused = true
        actions.retry_in = schedule.failed(st.sched, now, nil, rand, progress)
        return actions
    end
    if status ~= "ok" then
        local msg = MESSAGES[status] or MESSAGES.transient
        st.last_error = msg
        st.last_error_kind = status
        actions.message = msg
        actions.message_kind = status
        actions.retry_in = schedule.failed(st.sched, now, res.retry_after, rand, progress)
        return actions
    end

    schedule.succeeded(st.sched)
    st.auth_fail = 0
    st.last_ok = now
    local first = (res.errors or {})[1]
    if first then
        local msg = MESSAGES[first.kind] or ("A book could not be saved: " .. tostring(first.error))
        st.last_error = msg
        st.last_error_kind = first.kind
        actions.message = msg
        actions.message_kind = first.kind
    else
        st.last_error = nil
        st.last_error_kind = nil
    end
    return actions
end

return M
