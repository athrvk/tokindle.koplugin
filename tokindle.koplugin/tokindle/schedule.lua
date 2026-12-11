-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
When automatic checks may run (spec section 11). Pure Lua.

- Debounce: at most one automatic check per 60 s.
- After errors: back off 60 s, 120 s, 240 s ... up to 1 h, with +/-10 % jitter
  so that many devices do not retry in step after an outage. A server
  Retry-After is honoured, capped at 1 h.
- Wall-clock jumps (e-readers often fix their clock after waking) are
  clamped, so a bad clock can never block checks for longer than 1 h.

- Budget: the server allows LIST_CALLS_PER_HOUR inbox checks per device per
  hour (spec section 4.3). Automatic checks use at most that number minus
  MANUAL_RESERVE in any hour, so Check now always has room left.

State: { last_attempt = epoch, failures = n, not_before = epoch,
         recent = { epoch, ... } (every check started in the last hour) }
]]

local M = {}

M.DEBOUNCE = 60
M.BASE_DELAY = 60
M.MAX_DELAY = 3600
-- The server's limit on GET /v1/inbox per device token per hour. The only
-- place this number lives; change it here if the server limit changes.
M.LIST_CALLS_PER_HOUR = 12
M.MANUAL_RESERVE = 4
M.AUTO_PER_HOUR = M.LIST_CALLS_PER_HOUR - M.MANUAL_RESERVE
-- At most this many inbox pages (list calls) in one check.
M.MAX_PAGES = 3
local WINDOW = 3600

function M.new()
    return { last_attempt = 0, failures = 0, not_before = 0 }
end

local function sanitize(st, now)
    st.last_attempt = tonumber(st.last_attempt) or 0
    st.failures = tonumber(st.failures) or 0
    st.not_before = tonumber(st.not_before) or 0
    -- clock went backwards: forget the future timestamps
    if st.last_attempt > now then
        st.last_attempt = 0
    end
    if st.not_before > now + M.MAX_DELAY then
        st.not_before = now + M.MAX_DELAY
    end
    -- keep only checks of the last hour (and none from the future)
    local recent = {}
    if type(st.recent) == "table" then
        for _, t in ipairs(st.recent) do
            t = tonumber(t)
            if t and t <= now and now - t < WINDOW then
                recent[#recent + 1] = t
            end
        end
    end
    while #recent > M.LIST_CALLS_PER_HOUR do
        table.remove(recent, 1)
    end
    st.recent = recent
end

--- Whether an automatic check may start now. Returns ok, reason.
function M.can_auto(st, now)
    sanitize(st, now)
    if now - st.last_attempt < M.DEBOUNCE then
        return false, "debounce"
    end
    if now < st.not_before then
        return false, "backoff"
    end
    if #st.recent >= M.AUTO_PER_HOUR then
        return false, "budget"
    end
    return true
end

--- Records that a check (automatic or manual) is starting.
function M.started(st, now)
    sanitize(st, now)
    st.last_attempt = now
    st.recent[#st.recent + 1] = now
end

function M.succeeded(st)
    st.failures = 0
    st.not_before = 0
end

--- How many inbox pages this check may list (at least 1), given the calls
-- of the last hour. Call after started() (which counted the first page).
function M.pages_allowed(st, now, manual)
    sanitize(st, now)
    local cap = manual and M.LIST_CALLS_PER_HOUR or M.AUTO_PER_HOUR
    local left = cap - #st.recent
    return math.max(1, math.min(M.MAX_PAGES, 1 + left))
end

--- Counts extra inbox calls a check made (pages after the first, a
-- candidate test), so the hourly budget stays true.
function M.note_calls(st, now, n)
    sanitize(st, now)
    for _ = 1, math.min(tonumber(n) or 0, M.LIST_CALLS_PER_HOUR) do
        st.recent[#st.recent + 1] = now
    end
    while #st.recent > M.LIST_CALLS_PER_HOUR do
        table.remove(st.recent, 1)
    end
end

--- Records an error. Returns the delay in seconds before the next automatic try.
-- rand() returns a number in [0, 1); defaults to math.random.
-- progress = true when the failed check still saved a book or added bytes to
-- a .part: the back-off starts over at the base delay (load review I2), so
-- only failures in a row WITHOUT progress make the wait grow.
function M.failed(st, now, retry_after, rand, progress)
    sanitize(st, now)
    rand = rand or math.random
    if progress then
        -- not counted: the next failure without progress waits BASE_DELAY
        st.failures = 0
        local delay = M.BASE_DELAY * (0.9 + 0.2 * rand())
        if retry_after and retry_after > 0 then
            delay = math.max(delay, retry_after)
        end
        delay = math.floor(math.min(delay, M.MAX_DELAY))
        st.not_before = now + delay
        return delay
    end
    st.failures = st.failures + 1
    local exp = math.min(st.failures - 1, 16)
    local delay = math.min(M.MAX_DELAY, M.BASE_DELAY * 2 ^ exp)
    delay = delay * (0.9 + 0.2 * rand())
    if retry_after and retry_after > 0 then
        delay = math.max(delay, retry_after)
    end
    delay = math.floor(math.min(delay, M.MAX_DELAY))
    st.not_before = now + delay
    return delay
end

--- Seconds until the next automatic check, given the user's interval.
function M.next_delay(st, now, interval)
    sanitize(st, now)
    local wait = interval
    if st.not_before > now then
        wait = math.max(wait, st.not_before - now)
    end
    if #st.recent >= M.AUTO_PER_HOUR then
        -- wait until enough checks have left the one-hour window
        local oldest = st.recent[#st.recent - M.AUTO_PER_HOUR + 1]
        wait = math.max(wait, oldest + WINDOW - now)
    end
    return math.max(M.DEBOUNCE, math.floor(wait))
end

return M
