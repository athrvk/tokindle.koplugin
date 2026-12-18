-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
Reading outcomes: what became of each delivered book, decided on the device
and sent to toKindle at most once a day (POST /v1/inbox/outcomes), only
after the reader said yes (st.share_outcomes == true).

One outcome per book: read, skimmed, abandoned, untouched or removed. The
facts come from KOReader itself (gathered by main.lua in the check's child
process): the book's progress and status (its sidecar, BookList's cache),
when it was last opened (ReadHistory) and, while KOReader's reading
statistics are on, how many pages were really read and for how long
(statistics.sqlite3, matched by util.partialMD5, so a moved book is still
found). Nothing else leaves the device: no titles, pages, notes or times.

Pure Lua, no I/O.
]]

local M = {}

M.DAY = 24 * 3600
-- An article never opened this long after delivery is "untouched"; a Calibre
-- book gets longer (books take longer to get to).
M.UNTOUCHED_AFTER = 7 * M.DAY
M.UNTOUCHED_AFTER_CALIBRE = 21 * M.DAY
-- Opened, not finished, and not opened again this long: "abandoned".
M.ABANDONED_AFTER = 7 * M.DAY
-- At or past this share of the book counts as finished.
M.DONE_AT = 0.9
-- Finished, but fewer than this share of pages really read (a page counts in
-- KOReader's statistics after a few seconds on it), or less than this many
-- seconds a page on average: "skimmed".
M.SKIM_PAGES = 0.5
M.SKIM_SECONDS_PER_PAGE = 10
-- The server forgets a book's outcome with its title, 30 days after it left
-- the inbox: nothing older is sent.
M.SEND_WITHIN = 30 * M.DAY
M.BATCH_MAX = 100
-- After a failed send, the next try waits at least this long.
M.RETRY_AFTER = 3600

M.OUTCOMES = { read = true, skimmed = true, abandoned = true, untouched = true, removed = true }

local function num(v)
    v = tonumber(v)
    if v and v == v and v ~= math.huge and v ~= -math.huge then
        return v
    end
    return nil
end

--- The reader's local day of `t`, YYYY-MM-DD. `date` is os.date (injected).
function M.day(date, t)
    return date("%Y-%m-%d", t)
end

--[[--
Decides one book's outcome from its facts, or nil while it is too early to
tell (or the file is no longer the book that was delivered).

f = {
  exists       the file is still at its path (or was found by its hash)
  changed      the file at the path is another file now (hash differs)
  opened       KOReader has opened it (sidecar, history or statistics)
  status       "complete", "abandoned", "reading" or nil (the book's status)
  percent      0..1, progress from the sidecar or cache, or nil
  last_open    time it was last opened, or nil
  pages        pages in the book per the statistics, or nil
  read_pages   pages really read per the statistics, or nil
  read_time    seconds read per the statistics, or nil
  delivered_at time it was delivered
  calibre      true for a book from Calibre (it has a Calibre uuid)
}
Returns outcome, when (the time the outcome happened), or nil.
]]
function M.decide(f, now)
    if f.changed then
        return nil
    end
    local delivered_at = num(f.delivered_at) or now
    if not f.opened then
        if not f.exists then
            return "removed", now
        end
        local wait = f.calibre and M.UNTOUCHED_AFTER_CALIBRE or M.UNTOUCHED_AFTER
        if now - delivered_at >= wait then
            return "untouched", now
        end
        return nil
    end
    local last = num(f.last_open)
    local when = last or now
    if when > now then when = now end
    local pages = num(f.pages)
    local read_pages = num(f.read_pages)
    local percent = num(f.percent)
    if (not percent) and pages and pages > 0 and read_pages then
        percent = read_pages / pages
    end
    local done = f.status == "complete" or (percent ~= nil and percent >= M.DONE_AT)
    if done then
        if pages and pages > 0 then
            if read_pages and read_pages < pages * M.SKIM_PAGES then
                return "skimmed", when
            end
            local read_time = num(f.read_time)
            if read_time and read_time < pages * M.SKIM_SECONDS_PER_PAGE then
                return "skimmed", when
            end
        end
        return "read", when
    end
    if f.status == "abandoned" or not f.exists then
        return "abandoned", when
    end
    if last and now - last >= M.ABANDONED_AFTER then
        return "abandoned", when
    end
    return nil
end

--- The records (st.delivered) whose outcome may still be worth sending: new
-- enough for the server to keep it, and not a Calibre book whose outcome
-- was already sent (those are sent once).
function M.candidates(records, now)
    local out = {}
    for _, r in ipairs(records or {}) do
        local at = num(r.delivered_at)
        if type(r.id) == "string" and at and now - at < M.SEND_WITHIN
                and not (r.uuid and r.sent_outcome) then
            out[#out + 1] = r
        end
    end
    return out
end

--[[--
Builds the batch for POST /v1/inbox/outcomes. `facts_for(record)` returns the
facts of one record (or nil to skip it). Only outcomes that differ from the
one already sent go in, at most BATCH_MAX, oldest delivery first.
Returns list of { id, outcome, day }, and map id -> md5 learned on the way
(facts.md5) so the parent can keep it.
]]
function M.batch(records, now, facts_for, date)
    local list, md5s = {}, {}
    local cands = M.candidates(records, now)
    table.sort(cands, function(a, b) return a.delivered_at < b.delivered_at end)
    for _, r in ipairs(cands) do
        if #list >= M.BATCH_MAX then break end
        local ok, f = pcall(facts_for, r)
        if ok and type(f) == "table" then
            if f.md5 and f.md5 ~= r.md5 then
                md5s[r.id] = f.md5
            end
            f.delivered_at = r.delivered_at
            f.calibre = r.uuid ~= nil
            local o, when = M.decide(f, now)
            if o and o ~= r.sent_outcome then
                list[#list + 1] = { id = r.id, outcome = o, day = M.day(date, when) }
            end
        end
    end
    return list, md5s
end

--- Whether today's send is due (the parent decides before starting a check).
function M.due(st, now, date)
    if st.share_outcomes ~= true or not st.token then
        return false
    end
    if num(st.outcomes_retry_at) and now < st.outcomes_retry_at then
        return false
    end
    return st.outcomes_day ~= M.day(date, now)
end

--[[--
Applies the child's result (res.outcomes) in the parent:
r = {
  kind     api kind of the send ("ok", ...), or "none" when nothing was due
  sent     list of { id, outcome, day } that was sent
  md5s     map id -> md5 learned
  day      the day the batch was built for
  retry_after  seconds, from a 429
}
]]
function M.after_send(st, r, now)
    if type(r) ~= "table" then
        return
    end
    local by_id = {}
    for _, rec in ipairs(st.delivered or {}) do
        by_id[rec.id] = rec
    end
    for id, md5 in pairs(r.md5s or {}) do
        if by_id[id] and type(md5) == "string" then
            by_id[id].md5 = md5
        end
    end
    if r.kind == "ok" or r.kind == "none" then
        for _, e in ipairs(r.sent or {}) do
            local rec = by_id[e.id]
            if rec then
                rec.sent_outcome = e.outcome
            end
        end
        st.outcomes_day = r.day
        st.outcomes_retry_at = nil
        return
    end
    local wait = math.max(M.RETRY_AFTER, num(r.retry_after) or 0)
    st.outcomes_retry_at = now + wait
end

-- The KOReader collection that holds delivered articles nobody opened, so
-- they are easy to find again (the server keeps no copy past a day).
M.UNREAD_COLLECTION = "toKindle: Unread"

--[[--
After a good send (r.kind == "ok"): what changes in the Unread collection.
Articles only (a record without a Calibre uuid); a Calibre book stays where
Calibre put it. An article sent as "untouched" goes in, and the first time,
the reader is reminded once (unless st.bring_back is false: then nothing
goes in and nobody is reminded). An article in the collection whose newer
outcome is anything else comes out.
Returns { add = {record...}, remove = {record...}, remind = {record...} }.
The caller marks what it managed with M.mark_unread.
]]
function M.unread_changes(st, r)
    local ch = { add = {}, remove = {}, remind = {} }
    if type(r) ~= "table" or r.kind ~= "ok" then
        return ch
    end
    local by_id = {}
    for _, rec in ipairs(st.delivered or {}) do
        by_id[rec.id] = rec
    end
    local on = st.bring_back ~= false
    for _, e in ipairs(r.sent or {}) do
        local rec = by_id[e.id]
        if rec and not rec.uuid and type(rec.path) == "string" and rec.path ~= "" then
            if e.outcome == "untouched" then
                if on then
                    if not rec.in_unread then
                        ch.add[#ch.add + 1] = rec
                    end
                    if not rec.reminded then
                        ch.remind[#ch.remind + 1] = rec
                    end
                end
            elseif rec.in_unread then
                ch.remove[#ch.remove + 1] = rec
            end
        end
    end
    return ch
end

--- Records what the parent did with M.unread_changes: `added` and `removed`
-- are maps record -> true of the items it managed. A record in ch.remind
-- that is now in the collection is marked reminded (once, never again);
-- ch.reminded is how many, for the one notice.
function M.mark_unread(ch, added, removed)
    for _, rec in ipairs(ch.add or {}) do
        if added and added[rec] then
            rec.in_unread = true
        end
    end
    for _, rec in ipairs(ch.remove or {}) do
        if removed and removed[rec] then
            rec.in_unread = nil
        end
    end
    ch.reminded = 0
    for _, rec in ipairs(ch.remind or {}) do
        if rec.in_unread then
            rec.reminded = true
            ch.reminded = ch.reminded + 1
        end
    end
end

return M
