local T = _G.T
local reading = require("tokindle/reading")

local DAY = 24 * 3600
local NOW = 1800000000

local function decide(f)
    f.delivered_at = f.delivered_at or (NOW - 2 * DAY)
    if f.exists == nil then f.exists = true end
    return reading.decide(f, NOW)
end

T.describe("reading.decide", function()
    T.it("finished with the pages really read is read", function()
        T.eq(decide({ opened = true, percent = 1, pages = 10, read_pages = 9, read_time = 900, last_open = NOW - 3600 }), "read")
        T.eq(decide({ opened = true, status = "complete", percent = 0.4 }), "read", "marked finished")
        T.eq(decide({ opened = true, percent = 0.95 }), "read", "no statistics: progress decides")
    end)

    T.it("the day is the day it was last opened", function()
        local o, when = decide({ opened = true, percent = 1, last_open = NOW - DAY })
        T.eq(o, "read")
        T.eq(when, NOW - DAY)
    end)

    T.it("finished, but few pages read or too fast, is skimmed", function()
        T.eq(decide({ opened = true, percent = 1, pages = 20, read_pages = 6, read_time = 600 }), "skimmed")
        T.eq(decide({ opened = true, percent = 1, pages = 20, read_pages = 20, read_time = 120 }), "skimmed")
    end)

    T.it("marked on hold, or left unfinished for a week, is abandoned", function()
        T.eq(decide({ opened = true, status = "abandoned", percent = 0.3 }), "abandoned")
        T.eq(decide({ opened = true, status = "reading", percent = 0.3, last_open = NOW - 8 * DAY }), "abandoned")
        T.eq(decide({ opened = true, status = "reading", percent = 0.3, last_open = NOW - 2 * DAY }), nil, "still reading")
    end)

    T.it("opened and deleted before the end is abandoned; finished and deleted is read", function()
        T.eq(decide({ exists = false, opened = true, last_open = NOW - DAY, pages = 10, read_pages = 3 }), "abandoned")
        T.eq(decide({ exists = false, opened = true, last_open = NOW - DAY, pages = 10, read_pages = 10, read_time = 1200 }), "read")
    end)

    T.it("never opened: untouched after a week (three for Calibre books); removed if deleted", function()
        T.eq(decide({ delivered_at = NOW - 3 * DAY }), nil)
        T.eq(decide({ delivered_at = NOW - 8 * DAY }), "untouched")
        T.eq(decide({ delivered_at = NOW - 8 * DAY, calibre = true }), nil)
        T.eq(decide({ delivered_at = NOW - 22 * DAY, calibre = true }), "untouched")
        T.eq(decide({ exists = false }), "removed")
    end)

    T.it("another file at the path decides nothing", function()
        T.eq(decide({ changed = true, opened = true, percent = 1 }), nil)
    end)
end)

T.describe("reading.batch", function()
    local function date(fmt, t) return os.date("!" .. fmt, t) end

    T.it("sends only what changed, skips old records and sent Calibre books", function()
        local records = {
            { id = "a", path = "/a", delivered_at = NOW - 2 * DAY },
            { id = "b", path = "/b", delivered_at = NOW - 3 * DAY, sent_outcome = "read" },
            { id = "c", path = "/c", delivered_at = NOW - 40 * DAY },
            { id = "d", path = "/d", delivered_at = NOW - 25 * DAY, uuid = "u", sent_outcome = "untouched" },
            { id = "e", path = "/e", delivered_at = NOW - 9 * DAY, sent_outcome = "untouched" },
        }
        local facts = {
            a = { exists = true, opened = true, percent = 1, md5 = "m-a" },
            b = { exists = true, opened = true, percent = 1 },
            c = { exists = true, opened = true, percent = 1 },
            d = { exists = true, opened = true, percent = 1 },
            e = { exists = true, opened = true, percent = 1, last_open = NOW },
        }
        local list, md5s = reading.batch(records, NOW, function(r) return facts[r.id] end, date)
        T.eq(#list, 2)
        T.eq(list[1].id, "e", "oldest delivery first")
        T.eq(list[1].outcome, "read", "untouched became read")
        T.eq(list[2].id, "a")
        T.eq(list[2].day, date("%Y-%m-%d", NOW))
        T.eq(md5s.a, "m-a")
    end)

    T.it("a failing fact reader skips that book only", function()
        local records = {
            { id = "a", delivered_at = NOW - 2 * DAY },
            { id = "b", delivered_at = NOW - 2 * DAY },
        }
        local list = reading.batch(records, NOW, function(r)
            if r.id == "a" then error("boom") end
            return { exists = false }
        end, os.date)
        T.eq(#list, 1)
        T.eq(list[1].outcome, "removed")
    end)

    T.it("at most 100 a day", function()
        local records = {}
        for i = 1, 130 do records[i] = { id = "i" .. i, delivered_at = NOW - 2 * DAY } end
        local list = reading.batch(records, NOW, function() return { exists = false } end, os.date)
        T.eq(#list, 100)
    end)
end)

T.describe("reading.due and after_send", function()
    local function date(fmt, t) return os.date("!" .. fmt, t) end
    local today = date("%Y-%m-%d", NOW)

    T.it("due once a day, only when shared and paired", function()
        T.no(reading.due({ token = "t" }, NOW, date), "not asked")
        T.no(reading.due({ token = "t", share_outcomes = false }, NOW, date))
        T.no(reading.due({ share_outcomes = true }, NOW, date), "not paired")
        T.ok(reading.due({ token = "t", share_outcomes = true }, NOW, date))
        T.no(reading.due({ token = "t", share_outcomes = true, outcomes_day = today }, NOW, date))
        T.no(reading.due({ token = "t", share_outcomes = true, outcomes_retry_at = NOW + 10 }, NOW, date))
    end)

    T.it("a good send records the day and each outcome", function()
        local st = { delivered = { { id = "a" }, { id = "b" } }, outcomes_retry_at = 5 }
        reading.after_send(st, { kind = "ok", day = today, sent = { { id = "a", outcome = "read" } }, md5s = { b = "m" } }, NOW)
        T.eq(st.outcomes_day, today)
        T.eq(st.delivered[1].sent_outcome, "read")
        T.eq(st.delivered[2].md5, "m")
        T.eq(st.outcomes_retry_at, nil)
    end)

    T.it("nothing to send still counts as today's send", function()
        local st = { delivered = {} }
        reading.after_send(st, { kind = "none", day = today, sent = {} }, NOW)
        T.eq(st.outcomes_day, today)
    end)

    T.it("a failure waits at least an hour, longer if the server says so", function()
        local st = { delivered = { { id = "a" } } }
        reading.after_send(st, { kind = "transient", day = today, sent = { { id = "a", outcome = "read" } } }, NOW)
        T.eq(st.outcomes_day, nil)
        T.eq(st.outcomes_retry_at, NOW + 3600)
        T.eq(st.delivered[1].sent_outcome, nil)
        reading.after_send(st, { kind = "rate_limited", retry_after = 7200 }, NOW)
        T.eq(st.outcomes_retry_at, NOW + 7200)
    end)
end)

T.describe("reading.unread_changes", function()
    local function st_with(recs, extra)
        local st = { delivered = recs }
        for k, v in pairs(extra or {}) do st[k] = v end
        return st
    end
    local function ok(sent) return { kind = "ok", sent = sent } end

    T.it("an untouched article goes in and is reminded about once", function()
        local a = { id = "a", path = "/b/a.epub" }
        local st = st_with({ a })
        local ch = reading.unread_changes(st, ok({ { id = "a", outcome = "untouched" } }))
        T.eq(#ch.add, 1)
        T.eq(#ch.remind, 1)
        reading.mark_unread(ch, { [a] = true }, {})
        T.eq(a.in_unread, true)
        T.eq(a.reminded, true)
        T.eq(ch.reminded, 1)
        -- the same outcome again (a reinstall that lost sent_outcome): no second reminder
        local again = reading.unread_changes(st, ok({ { id = "a", outcome = "untouched" } }))
        T.eq(#again.add, 0, "already in")
        T.eq(#again.remind, 0, "reminded once")
    end)

    T.it("any other outcome takes it out", function()
        local a = { id = "a", path = "/b/a.epub", in_unread = true, reminded = true }
        local ch = reading.unread_changes(st_with({ a }), ok({ { id = "a", outcome = "skimmed" } }))
        T.eq(#ch.remove, 1)
        reading.mark_unread(ch, {}, { [a] = true })
        T.eq(a.in_unread, nil)
        T.eq(a.reminded, true)
    end)

    T.it("Calibre books, a failed send and the setting turned off change nothing", function()
        local book = { id = "b", path = "/b/b.epub", uuid = "u" }
        local ch = reading.unread_changes(st_with({ book }), ok({ { id = "b", outcome = "untouched" } }))
        T.eq(#ch.add + #ch.remind, 0, "a Calibre book")
        local a = { id = "a", path = "/b/a.epub" }
        ch = reading.unread_changes(st_with({ a }), { kind = "transient", sent = { { id = "a", outcome = "untouched" } } })
        T.eq(#ch.add + #ch.remind, 0, "nothing was sent")
        ch = reading.unread_changes(st_with({ a }, { bring_back = false }), ok({ { id = "a", outcome = "untouched" } }))
        T.eq(#ch.add + #ch.remind, 0, "turned off")
    end)

    T.it("an article it could not add is not marked, so nobody is reminded", function()
        local a = { id = "a", path = "/gone/a.epub" }
        local ch = reading.unread_changes(st_with({ a }), ok({ { id = "a", outcome = "untouched" } }))
        reading.mark_unread(ch, {}, {})
        T.eq(a.in_unread, nil)
        T.eq(a.reminded, nil)
        T.eq(ch.reminded, 0)
    end)
end)
