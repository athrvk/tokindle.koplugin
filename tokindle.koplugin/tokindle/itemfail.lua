-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
Per-book failure records (review I1, M5). Pure Lua.

A book that fails in a way a retry a few minutes later will not fix (its file
does not match its sha256, it cannot be written to the delivery folder, or
the server says it is gone) is
held back instead of being downloaded again at every check: 1 h after the
first failed check, then 6 h, then 24 h. A new sha256 for the same id (the
server replaced the file) clears the hold at once.

State (kept in the plugin's settings as `item_fail`):
  map id -> { sha256, count, next_try, kind, at }
]]

local M = {}

M.DELAYS = { 3600, 6 * 3600, 24 * 3600 }
M.MAX_RECORDS = 50
M.MAX_AGE = 30 * 24 * 3600

--- Kinds that put a book on hold. Everything else is retried normally.
-- gone: the server answered 410 (file deleted or expired); it should not
-- list the item again, but if it does, the book is not fetched every check.
M.KINDS = { hash_mismatch = true, write_failed = true, gone = true }

local function delay_for(count)
    return M.DELAYS[math.min(count, #M.DELAYS)]
end

--- Records one failed check for err = { id, sha256, kind }. Returns the record
-- or nil when the kind does not put a book on hold.
function M.record(map, err, now)
    if type(err) ~= "table" or not M.KINDS[err.kind] or type(err.id) ~= "string" then
        return nil
    end
    local r = map[err.id]
    if type(r) ~= "table" or r.sha256 ~= err.sha256 then
        r = { sha256 = err.sha256, count = 0 }
    end
    r.count = (tonumber(r.count) or 0) + 1
    r.kind = err.kind
    r.at = now
    r.next_try = now + delay_for(r.count)
    map[err.id] = r
    return r
end

function M.clear(map, id)
    map[id] = nil
end

--- Drops old records and keeps at most MAX_RECORDS (the newest).
function M.prune(map, now)
    local list = {}
    for id, r in pairs(map) do
        local at = type(r) == "table" and tonumber(r.at) or nil
        if not at or at > now + 3600 or now - at > M.MAX_AGE then
            map[id] = nil
        else
            list[#list + 1] = { id = id, at = at }
        end
    end
    if #list > M.MAX_RECORDS then
        table.sort(list, function(a, b) return a.at > b.at end)
        for i = M.MAX_RECORDS + 1, #list do
            map[list[i].id] = nil
        end
    end
end

--- Map id -> sha256 of books on hold now (snapshot for the child).
-- A record whose next_try is more than a day ahead (the clock went back) is
-- treated as due.
function M.skip_map(map, now)
    local skip = {}
    for id, r in pairs(map) do
        local nt = type(r) == "table" and tonumber(r.next_try) or nil
        if nt and nt > now and nt - now <= M.DELAYS[#M.DELAYS] then
            skip[id] = r.sha256 or true
        end
    end
    return skip
end

--- Number of books on hold now, and the earliest next try.
function M.held(map, now)
    local n, first = 0, nil
    for id in pairs(M.skip_map(map, now)) do
        n = n + 1
        local nt = tonumber(map[id].next_try)
        if not first or nt < first then
            first = nt
        end
    end
    return n, first
end

--- Whether the child should skip this list item.
function M.should_skip(skip, item)
    local s = skip and skip[item.id]
    if not s then
        return false
    end
    return s == true or s == item.sha256
end

return M
