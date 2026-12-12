local T = _G.T
local outcome = require("tokindle/outcome")
local schedule = require("tokindle/schedule")

local function mid() return 0.5 end

local function state()
    return { token = "tok", delivered = {}, sched = schedule.new() }
end

T.describe("outcome.apply", function()
    T.it("records delivered books and resets the backoff", function()
        local st = state()
        st.sched.failures = 3
        local a = outcome.apply(st, { status = "ok", list_kind = "ok", delivered = {
            { id = "1", path = "/b/1.epub", uuid = "u1", title = "T", authors = { "A" }, size = 3 } },
            waiting = 0 }, 1000, mid)
        T.eq(a.new_books, 1)
        T.eq(#st.delivered, 1)
        T.eq(st.delivered[1].delivered_at, 1000)
        T.eq(st.sched.failures, 0)
        T.eq(st.last_ok, 1000)
        T.eq(st.last_error, nil)
    end)

    T.it("one record per id", function()
        local st = state()
        for _ = 1, 3 do
            outcome.apply(st, { status = "ok", delivered = { { id = "1", path = "/b/1.epub" } } }, 1, mid)
        end
        T.eq(#st.delivered, 1)
    end)

    T.it("caps the record list", function()
        local st = state()
        for i = 1, outcome.MAX_RECORDS + 5 do
            outcome.apply(st, { status = "ok", delivered = { { id = tostring(i), path = "/b/" .. i } } }, i, mid)
        end
        T.eq(#st.delivered, outcome.MAX_RECORDS)
        T.eq(st.delivered[1].id, "6")
    end)

    T.it("revoked clears the token, without backoff", function()
        local st = state()
        local a = outcome.apply(st, { status = "revoked", list_kind = "revoked" }, 1, mid)
        T.ok(a.unpaired)
        T.eq(st.token, nil)
        T.eq(st.sched.failures, 0)
    end)

    T.it("revoked clears both token slots", function()
        local st = state()
        st.token_next = "next"
        outcome.apply(st, { status = "revoked", list_kind = "revoked" }, 1, mid)
        T.eq(st.token, nil)
        T.eq(st.token_next, nil)
    end)

    T.it("a refused new token is not an error: no count, no message, no back-off", function()
        local st = state()
        st.auth_fail = 2
        local a = outcome.apply(st, { status = "next_refused", list_kind = "unauthorized" }, 1000, mid)
        T.eq(st.auth_fail, 2)
        T.eq(st.last_error, nil)
        T.eq(st.sched.failures, 0)
        T.eq(a.message, nil)
    end)

    T.it("transient errors keep the token and back off", function()
        local st = state()
        local a = outcome.apply(st, { status = "transient", list_kind = "transient", error = "http_502" }, 1000, mid)
        T.eq(st.token, "tok")
        T.eq(a.retry_in, 60)
        T.eq(st.sched.failures, 1)
        T.eq(a.message_kind, "transient")
    end)

    T.it("Retry-After is honoured", function()
        local st = state()
        local a = outcome.apply(st, { status = "rate_limited", list_kind = "rate_limited", retry_after = 900 }, 0, mid)
        T.eq(a.retry_in, 900)
    end)

    T.it("paused shows the message and backs off", function()
        local st = state()
        local a = outcome.apply(st, { status = "paused", list_kind = "paused" }, 0, mid)
        T.ok(a.paused)
        T.eq(st.token, "tok")
        T.ok(a.retry_in >= 54)
    end)

    T.it("offline changes nothing", function()
        local st = state()
        local a = outcome.apply(st, { status = "offline" }, 0, mid)
        T.eq(st.sched.failures, 0)
        T.eq(a.message, nil)
    end)

    T.it("aborted (sleep) clears the debounce so the wake-up check can run", function()
        local st = state()
        st.sched.last_attempt = 999
        outcome.apply(st, { status = "aborted" }, 1000, mid)
        T.eq(st.sched.last_attempt, 0)
        T.ok(schedule.can_auto(st.sched, 1001))
    end)

    T.it("tls error message mentions the date", function()
        local st = state()
        local a = outcome.apply(st, { status = "tls", list_kind = "tls" }, 0, mid)
        T.ok(a.message:find("date and time"))
    end)

    T.it("item errors are reported without backoff", function()
        local st = state()
        local a = outcome.apply(st, { status = "ok", list_kind = "ok", errors = { { id = "1", kind = "no_space", error = "x" } } }, 0, mid)
        T.eq(a.message_kind, "no_space")
        T.eq(st.sched.failures, 0)
    end)

    T.it("adopts a tested address and stores an announced one as candidate", function()
        local st = state()
        outcome.apply(st, { status = "ok", list_kind = "ok", adopt = "https://n.tokindle.in" }, 0, mid)
        T.eq(st.api_base, "https://n.tokindle.in")
        T.eq(st.api_base_prev, "https://api.tokindle.in")
        outcome.apply(st, { status = "ok", list_kind = "ok", announced = "https://m.tokindle.in" }, 0, mid)
        T.eq(st.api_base_candidate, "https://m.tokindle.in")
    end)

    T.it("reverts to the old address after three failed pulls", function()
        local st = state()
        outcome.apply(st, { status = "ok", list_kind = "empty", adopt = "https://n.tokindle.in" }, 0, mid)
        for _ = 1, 3 do
            outcome.apply(st, { status = "transient", list_kind = "transient" }, 0, mid)
        end
        T.eq(st.api_base, nil)
        T.eq(st.api_base_prev, "https://n.tokindle.in")
    end)

    T.it("a hash mismatch puts the book on hold; a later save clears it (I1)", function()
        local itemfail = require("tokindle/itemfail")
        local st = state()
        local sha = string.rep("a", 64)
        outcome.apply(st, { status = "ok", list_kind = "ok", errors = {
            { id = "7", sha256 = sha, kind = "hash_mismatch", error = "x" } } }, 1000, mid)
        T.eq(st.item_fail["7"].count, 1)
        T.eq(st.item_fail["7"].next_try, 1000 + 3600)
        T.eq(itemfail.skip_map(st.item_fail, 1001)["7"], sha)
        T.eq(st.last_error_kind, "hash_mismatch")
        outcome.apply(st, { status = "ok", delivered = { { id = "7", path = "/b/7.epub" } } }, 9000, mid)
        T.eq(st.item_fail["7"], nil)
    end)

    T.it("network errors on a book do not put it on hold", function()
        local st = state()
        outcome.apply(st, { status = "transient", list_kind = "ok", errors = {
            { id = "7", kind = "transient", error = "x" } } }, 1000, mid)
        T.eq(next(st.item_fail), nil)
    end)

    T.it("three JSON 401s in a row say to pair again, without unpairing (I5)", function()
        local st = state()
        for i = 1, 2 do
            local a = outcome.apply(st, { status = "unauthorized", list_kind = "unauthorized" }, i * 4000, mid)
            T.eq(a.message_kind, "unauthorized")
            T.eq(a.message, outcome.MESSAGES.transient)
        end
        local a = outcome.apply(st, { status = "unauthorized", list_kind = "unauthorized" }, 12000, mid)
        T.eq(a.message_kind, "repair")
        T.ok(a.message:find("Pair this device again", 1, true))
        T.eq(st.token, "tok", "token kept")
        T.no(a.unpaired)
        outcome.apply(st, { status = "ok", list_kind = "empty" }, 20000, mid)
        T.eq(st.auth_fail, 0)
    end)

    T.it("only revoked clears the token", function()
        for _, k in ipairs({ "unauthorized", "transient", "paused", "rate_limited", "client_error", "tls", "offline" }) do
            local st = state()
            outcome.apply(st, { status = k }, 1, mid)
            T.eq(st.token, "tok", k)
        end
        local st = state()
        outcome.apply(st, { status = "revoked" }, 1, mid)
        T.eq(st.token, nil)
    end)

    T.it("a 401 run is broken by a success", function()
        local st = state()
        outcome.apply(st, { status = "unauthorized" }, 1, mid)
        outcome.apply(st, { status = "unauthorized" }, 2, mid)
        outcome.apply(st, { status = "ok", list_kind = "empty" }, 3, mid)
        local a = outcome.apply(st, { status = "unauthorized" }, 4, mid)
        T.eq(a.message_kind, "unauthorized")
    end)

    T.it("extra inbox calls of a check use the hourly budget", function()
        local st = state()
        schedule.started(st.sched, 1000)
        outcome.apply(st, { status = "ok", list_kind = "ok", lists = 3 }, 1000, mid)
        T.eq(#st.sched.recent, 3)
    end)

    T.it("a dropped connection after progress does not grow the back-off (load review I2)", function()
        local st = state()
        for i = 1, 4 do outcome.apply(st, { status = "transient", list_kind = "ok" }, i, mid) end
        T.eq(st.sched.failures, 4)
        local a = outcome.apply(st, { status = "transient", list_kind = "ok", progress = true }, 10, mid)
        T.eq(st.sched.failures, 0)
        T.eq(a.retry_in, schedule.BASE_DELAY)
        -- a saved book (also from the journal) counts as progress
        for i = 1, 3 do outcome.apply(st, { status = "transient", list_kind = "ok" }, 20 + i, mid) end
        outcome.apply(st, { status = "transient", list_kind = "ok",
            delivered = { { id = "9", path = "/b/9.epub" } } }, 30, mid)
        T.eq(st.sched.failures, 0)
    end)

    T.it("keeps the count of unreadable items (I7)", function()
        local st = state()
        outcome.apply(st, { status = "ok", list_kind = "ok", invalid = 2 }, 1, mid)
        T.eq(st.invalid, 2)
        outcome.apply(st, { status = "transient", list_kind = "transient" }, 2, mid)
        T.eq(st.invalid, 2, "unchanged when the list did not answer")
        outcome.apply(st, { status = "ok", list_kind = "empty", invalid = 0 }, 3, mid)
        T.eq(st.invalid, 0)
    end)

    T.it("snapshots for the child", function()
        local st = state()
        st.delivered = { { id = "1", path = "/b/1.epub", uuid = "u1" }, { id = "2", path = "/b/2.epub" } }
        T.ok(outcome.delivered_ids(st)["2"])
        T.eq(outcome.owned_paths(st)["/b/1.epub"], "u1")
        T.eq(outcome.owned_paths(st)["/b/2.epub"], nil)
    end)

    T.it("tolerates an empty result", function()
        local st = state()
        local a = outcome.apply(st, {}, 0, mid)
        T.eq(a.new_books, 0)
    end)
end)
