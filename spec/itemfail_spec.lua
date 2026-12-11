local T = _G.T
local itemfail = require("tokindle/itemfail")

local SHA = string.rep("a", 64)

local function err(id, kind, sha)
    return { id = id, kind = kind or "hash_mismatch", sha256 = sha or SHA }
end

T.describe("itemfail", function()
    T.it("holds a book 1 h, then 6 h, then 24 h", function()
        local m = {}
        T.eq(itemfail.record(m, err("1"), 0).next_try, 3600)
        T.eq(itemfail.record(m, err("1"), 4000).next_try, 4000 + 6 * 3600)
        T.eq(itemfail.record(m, err("1"), 30000).next_try, 30000 + 24 * 3600)
        T.eq(itemfail.record(m, err("1"), 200000).next_try, 200000 + 24 * 3600)
    end)
    T.it("only hash, write and gone (410) failures put a book on hold", function()
        local m = {}
        T.ok(itemfail.record(m, err("1", "write_failed"), 0))
        T.ok(itemfail.record(m, err("3", "gone"), 0))
        for _, k in ipairs({ "transient", "no_space", "unsupported_format", "aborted", "range" }) do
            T.eq(itemfail.record(m, err("2", k), 0), nil, k)
        end
        T.eq(m["2"], nil)
    end)
    T.it("a new sha256 starts over and is not skipped", function()
        local m = {}
        itemfail.record(m, err("1"), 0)
        itemfail.record(m, err("1"), 4000)
        local r = itemfail.record(m, err("1", nil, string.rep("b", 64)), 5000)
        T.eq(r.count, 1)
        local skip = itemfail.skip_map(m, 5001)
        T.no(itemfail.should_skip(skip, { id = "1", sha256 = SHA }))
        T.ok(itemfail.should_skip(skip, { id = "1", sha256 = string.rep("b", 64) }))
    end)
    T.it("skip ends at next_try; a far-future record (clock went back) is due", function()
        local m = {}
        itemfail.record(m, err("1"), 1000)
        T.ok(itemfail.skip_map(m, 1001)["1"])
        T.eq(itemfail.skip_map(m, 1000 + 3600)["1"], nil)
        m["2"] = { sha256 = SHA, count = 1, next_try = 10 ^ 10, at = 0 }
        T.eq(itemfail.skip_map(m, 1001)["2"], nil)
    end)
    T.it("held counts books on hold and the earliest next try", function()
        local m = {}
        itemfail.record(m, err("1"), 1000)
        itemfail.record(m, err("2"), 2000)
        local n, first = itemfail.held(m, 2001)
        T.eq(n, 2)
        T.eq(first, 1000 + 3600)
        T.eq((itemfail.held({}, 0)), 0)
    end)
    T.it("prune drops old and junk records and keeps the newest 50", function()
        local m = { junk = "x" }
        for i = 1, 60 do itemfail.record(m, err(tostring(i)), 1000 + i) end
        m.old = { at = 0, next_try = 1 }
        itemfail.prune(m, 2000)
        local n = 0
        for _ in pairs(m) do n = n + 1 end
        T.eq(n, itemfail.MAX_RECORDS)
        T.eq(m.junk, nil)
        T.eq(m["1"], nil)
        T.ok(m["60"])
        local m2 = { a = { at = 0 } }
        itemfail.prune(m2, itemfail.MAX_AGE + 1)
        T.eq(m2.a, nil)
    end)
end)
