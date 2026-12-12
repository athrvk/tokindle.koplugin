local T = _G.T
local H = require("support/helpers")
local pull = require("tokindle/pull")

local function item(id)
    return { id = id, title = "T" .. id, authors = { "A" }, format = "epub", size = 3, sha256 = string.rep("a", 64), calibreUuid = "u" .. id }
end

local function fake_api(list_result, ack_results)
    local a = { acks = {}, lists = 0 }
    function a:list()
        self.lists = self.lists + 1
        return list_result
    end
    function a:ack(id)
        self.acks[#self.acks + 1] = id
        return (ack_results or {})[id] or { kind = "ok" }
    end
    return a
end

local function fake_download(results)
    local d = { runs = {} }
    function d.run(_, it)
        d.runs[#d.runs + 1] = it.id
        return results[it.id] or { ok = true, path = "/books/" .. it.id .. ".epub" }
    end
    return d
end

local function ctx(api, dl, extra)
    local parts = H.mem_parts()
    local removed = {}
    local c = {
        api = api,
        make_api = function() return api end,
        folder = "/books",
        delivered = {},
        download = dl,
        dl_ctx = { parts = parts, fs = { remove = function(p) removed[#removed + 1] = p end } },
        alive = function() return true end,
        _removed = removed,
        _parts = parts,
    }
    for k, v in pairs(extra or {}) do c[k] = v end
    return c
end

T.describe("pull.run", function()
    T.it("offline: stops before any request", function()
        local api = fake_api({ kind = "empty" })
        local r = pull.run(ctx(api, fake_download({}), { online = function() return false end }))
        T.eq(r.status, "offline")
        T.eq(api.lists, 0)
    end)

    T.it("204: ok, nothing waiting", function()
        local r = pull.run(ctx(fake_api({ kind = "empty" }), fake_download({})))
        T.eq(r.status, "ok")
        T.eq(r.list_kind, "empty")
        T.eq(#r.delivered, 0)
    end)

    T.it("reports the rotation hint and a refused token as booleans", function()
        local function run(list, extra)
            return pull.run(ctx(fake_api(list), fake_download({}), extra))
        end
        T.eq(run({ kind = "empty", rotate = true }).rotate, true)
        T.eq(run({ kind = "empty" }).rotate, false)
        T.eq(run({ kind = "empty" }).token_refused, false)
        T.eq(run({ kind = "unauthorized", error = "invalid_token", message = "m" }).token_refused, true)
        T.eq(run({ kind = "unauthorized", error = "other" }).token_refused, false)
        -- a candidate address that does not know the token says nothing about
        -- it: the current address answers
        local r = run({ kind = "empty" }, { candidate = "https://new.tokindle.in", make_api = function()
            return fake_api({ kind = "unauthorized", error = "invalid_token" })
        end })
        T.eq(r.token_refused, false)
        T.eq(r.list_kind, "empty")
    end)

    T.it("downloads then acks each item, one at a time, oldest first", function()
        local api = fake_api({ kind = "ok", items = { item("1"), item("2") }, count = 2 })
        local dl = fake_download({})
        local r = pull.run(ctx(api, dl))
        T.eq(r.status, "ok")
        T.eq(#r.delivered, 2)
        T.eq(dl.runs[1], "1")
        T.eq(dl.runs[2], "2")
        T.eq(api.acks[1], "1")
        T.eq(api.acks[2], "2")
        T.eq(r.delivered[1].uuid, "u1")
        T.ok(r.delivered[1].acked)
        T.eq(r.waiting, 0)
    end)

    T.it("a candidate's test answer is used as the list: one inbox call (I6)", function()
        local api = fake_api({ kind = "ok", items = { item("1") }, count = 1, invalid = 0 })
        local r = pull.run(ctx(api, fake_download({}), { candidate = "https://new.tokindle.in" }))
        T.eq(api.lists, 1)
        T.eq(r.adopt, "https://new.tokindle.in")
        T.eq(#r.delivered, 1)
    end)

    T.it("skips books on hold with the same sha256, not a replaced file (I1)", function()
        local api = fake_api({ kind = "ok", items = { item("1"), item("2") }, count = 2 })
        local dl = fake_download({})
        local r = pull.run(ctx(api, dl, { skip = { ["1"] = string.rep("a", 64), ["2"] = string.rep("b", 64) } }))
        T.eq(table.concat(dl.runs, ","), "2")
        T.eq(r.held, 1)
        T.eq(r.waiting, 1)
    end)

    T.it("per-book errors carry the sha256 (for the hold record)", function()
        local api = fake_api({ kind = "ok", items = { item("1") }, count = 1 })
        local r = pull.run(ctx(api, fake_download({ ["1"] = { ok = false, kind = "hash_mismatch", error = "x" } })))
        T.eq(r.status, "ok")
        T.eq(r.errors[1].sha256, string.rep("a", 64))
    end)

    T.it("reports unreadable items (I7)", function()
        local api = fake_api({ kind = "ok", items = {}, count = 2, invalid = 2 })
        local r = pull.run(ctx(api, fake_download({})))
        T.eq(r.invalid, 2)
    end)

    T.it("a JSON 401 stops the pull as unauthorized (I5)", function()
        local api = fake_api({ kind = "unauthorized", error = "bad_token" })
        local r = pull.run(ctx(api, fake_download({})))
        T.eq(r.status, "unauthorized")
    end)

    T.it("pages while the server says more, after acking each page", function()
        local pages = {
            { kind = "ok", items = { item("1"), item("2") }, count = 2, more = true },
            { kind = "ok", items = { item("3") }, count = 1, more = false },
        }
        local api = fake_api(nil)
        local order = {}
        function api:list() self.lists = self.lists + 1 order[#order + 1] = "list" return pages[self.lists] end
        local real_ack = api.ack
        function api:ack(id) order[#order + 1] = "ack " .. id return real_ack(self, id) end
        local r = pull.run(ctx(api, fake_download({}), { max_pages = 3 }))
        T.eq(table.concat(order, ","), "list,ack 1,ack 2,list,ack 3")
        T.eq(#r.delivered, 3)
        T.eq(r.lists, 2)
        T.eq(r.more, false)
        T.eq(r.waiting, 0)
    end)

    T.it("pages no further than max_pages (the hourly budget)", function()
        local api = fake_api(nil)
        local n = 0
        function api:list()
            self.lists = self.lists + 1
            n = n + 1
            return { kind = "ok", items = { item("p" .. n) }, count = 1, more = true }
        end
        local r = pull.run(ctx(api, fake_download({}), { max_pages = 2 }))
        T.eq(api.lists, 2)
        T.eq(r.more, true)
        T.eq(r.lists, 2)
        local r1 = pull.run(ctx(fake_api({ kind = "ok", items = { item("x") }, count = 1, more = true }), fake_download({})))
        T.eq(r1.lists, 1, "default: one page")
    end)

    T.it("a server that ignores the cursor: a cursor that does not move on ends the check, no item tried twice", function()
        local api = fake_api({ kind = "ok", items = { item("1") }, count = 1, more = true })
        local dl = fake_download({ ["1"] = { ok = false, kind = "hash_mismatch", error = "x" } })
        local r = pull.run(ctx(api, dl, { max_pages = 3 }))
        T.eq(api.lists, 2)
        T.eq(#dl.runs, 1)
        T.eq(r.waiting, 1)
    end)

    T.it("stuck items do not block newer ones: later pages use after=<last id> (I5)", function()
        local afters = {}
        local pages = {
            { kind = "ok", items = { item("old1"), item("old2") }, count = 2, more = true },
            { kind = "ok", items = { item("new1") }, count = 1, more = false },
        }
        local api = fake_api(nil)
        function api:list(after)
            self.lists = self.lists + 1
            afters[#afters + 1] = tostring(after)
            return pages[self.lists]
        end
        local dl = fake_download({
            old1 = { ok = false, kind = "no_space", error = "x" },
            old2 = { ok = false, kind = "unsupported_format", error = "x" },
        })
        local r = pull.run(ctx(api, dl, { max_pages = 3 }))
        T.eq(table.concat(afters, ","), "nil,old2")
        T.eq(#r.delivered, 1)
        T.eq(r.delivered[1].id, "new1")
    end)

    T.it("a page of only unreadable entries does not end paging: the cursor is the last listed id (m2)", function()
        local afters = {}
        local pages = {
            { kind = "ok", items = {}, invalid = 20, count = 20, last_id = "bad20", more = true },
            { kind = "ok", items = { item("new1") }, count = 1, last_id = "new1", more = false },
        }
        local api = fake_api(nil)
        function api:list(after)
            self.lists = self.lists + 1
            afters[#afters + 1] = tostring(after)
            return pages[self.lists]
        end
        local r = pull.run(ctx(api, fake_download({}), { max_pages = 3 }))
        T.eq(table.concat(afters, ","), "nil,bad20")
        T.eq(#r.delivered, 1)
        T.eq(r.delivered[1].id, "new1")
        -- the same unreadable page again (cursor ignored): the check ends
        local api2 = fake_api({ kind = "ok", items = {}, invalid = 20, count = 20, last_id = "bad20", more = true })
        pull.run(ctx(api2, fake_download({}), { max_pages = 3 }))
        T.eq(api2.lists, 2)
    end)

    T.it("400 bad_cursor lists again from the top, within the page budget", function()
        local afters = {}
        local pages = {
            { kind = "ok", items = { item("a"), item("b") }, count = 2, more = true },
            { kind = "client_error", code = 400, error = "bad_cursor" },
            { kind = "ok", items = { item("c") }, count = 1, more = false },
        }
        local api = fake_api(nil)
        function api:list(after)
            self.lists = self.lists + 1
            afters[#afters + 1] = tostring(after)
            return pages[self.lists]
        end
        local r = pull.run(ctx(api, fake_download({}), { max_pages = 3 }))
        T.eq(table.concat(afters, ","), "nil,b,nil")
        T.eq(#r.delivered, 3)
        T.eq(r.status, "ok")
        -- with no page left, the check just ends (more = true)
        local api2 = fake_api(nil)
        local n = 0
        function api2:list()
            self.lists = self.lists + 1
            n = n + 1
            return n == 1 and { kind = "ok", items = { item("x") }, count = 1, more = true }
                or { kind = "client_error", error = "bad_cursor" }
        end
        local r2 = pull.run(ctx(api2, fake_download({}), { max_pages = 2 }))
        T.eq(api2.lists, 2)
        T.eq(r2.more, true)
        T.eq(r2.status, "ok")
    end)

    T.it("progress: a saved book or bytes added to a .part (I2)", function()
        local api = fake_api({ kind = "ok", items = { item("1") }, count = 1 })
        T.eq(pull.run(ctx(api, fake_download({}))).progress, true)
        local c = ctx(fake_api({ kind = "ok", items = { item("2") }, count = 1 }),
            fake_download({ ["2"] = { ok = false, kind = "transient", error = "x" } }))
        local r = pull.run(c)
        T.eq(r.status, "transient")
        T.eq(r.progress, false)
        local c2 = ctx(fake_api({ kind = "ok", items = { item("3") }, count = 1 }),
            fake_download({ ["3"] = { ok = false, kind = "transient", error = "x" } }))
        c2.dl_ctx.bytes_added = 5000
        T.eq(pull.run(c2).progress, true)
    end)

    T.it("an item listed again on the next page (ack failed) is not downloaded twice", function()
        local api = fake_api(nil, { ["1"] = { kind = "transient_soft" } })
        local pages = {
            { kind = "ok", items = { item("1"), item("2") }, count = 2, more = true },
            { kind = "ok", items = { item("1"), item("3") }, count = 2, more = false },
        }
        function api:list() self.lists = self.lists + 1 return pages[self.lists] end
        local dl = fake_download({})
        pull.run(ctx(api, dl, { max_pages = 3 }))
        T.eq(table.concat(dl.runs, ","), "1,2,3")
    end)

    T.it("a later page that fails keeps the books already saved", function()
        local pages = {
            { kind = "ok", items = { item("1") }, count = 1, more = true },
            { kind = "rate_limited", retry_after = 300 },
        }
        local api = fake_api(nil)
        function api:list() self.lists = self.lists + 1 return pages[self.lists] end
        local r = pull.run(ctx(api, fake_download({}), { max_pages = 3 }))
        T.eq(r.status, "ok")
        T.eq(#r.delivered, 1)
        T.eq(r.more, true)
    end)

    T.it("the server's more flag wins over the page size", function()
        local items = {}
        for i = 1, pull.PAGE do items[i] = item(tostring(i)) end
        local api = fake_api({ kind = "ok", items = items, count = pull.PAGE, more = false })
        local r = pull.run(ctx(api, fake_download({}), { max_pages = 3 }))
        T.eq(r.more, false, "a full page with more = false is the last")
        T.eq(api.lists, 1)
        local api2 = fake_api(nil)
        local pages = {
            { kind = "ok", items = { item("a") }, count = 1, more = true },
            { kind = "empty" },
        }
        function api2:list() self.lists = self.lists + 1 return pages[self.lists] end
        local r2 = pull.run(ctx(api2, fake_download({}), { max_pages = 3 }))
        T.eq(api2.lists, 2, "a short page with more = true lists again")
        T.eq(r2.more, false)
    end)

    T.it("without the more flag, a full page means more", function()
        local items = {}
        for i = 1, pull.PAGE do items[i] = item(tostring(i)) end
        local r = pull.run(ctx(fake_api({ kind = "ok", items = items, count = pull.PAGE }), fake_download({})))
        T.eq(r.more, true)
    end)

    T.it("journals each saved book before acking it", function()
        local order = {}
        local api = fake_api({ kind = "ok", items = { item("1") }, count = 1 })
        local real_ack = api.ack
        function api:ack(id) order[#order + 1] = "ack " .. id return real_ack(self, id) end
        local jr = {
            add = function(e) order[#order + 1] = "journal " .. e.id end,
            set_acked = function(id, v) order[#order + 1] = "acked " .. id .. " " .. tostring(v) end,
        }
        pull.run(ctx(api, fake_download({}), { journal = jr }))
        T.eq(table.concat(order, ","), "journal 1,ack 1,acked 1 true")
    end)

    T.it("an item saved earlier is only acked again, never downloaded twice", function()
        local api = fake_api({ kind = "ok", items = { item("1") }, count = 1 })
        local dl = fake_download({})
        local r = pull.run(ctx(api, dl, { delivered = { ["1"] = true } }))
        T.eq(#dl.runs, 0)
        T.eq(api.acks[1], "1")
        T.eq(r.reacked, 1)
    end)

    T.it("a failed ack is reported so the next pull can re-ack", function()
        local api = fake_api({ kind = "ok", items = { item("1") }, count = 1 }, { ["1"] = { kind = "transient" } })
        local r = pull.run(ctx(api, fake_download({})))
        T.eq(#r.delivered, 1)
        T.no(r.delivered[1].acked)
        T.eq(r.status, "transient")
    end)

    T.it("revoked on list", function()
        local r = pull.run(ctx(fake_api({ kind = "revoked", error = "token_revoked" }), fake_download({})))
        T.eq(r.status, "revoked")
    end)

    T.it("an item-level problem does not stop the others", function()
        local api = fake_api({ kind = "ok", items = { item("1"), item("2") }, count = 2 })
        local r = pull.run(ctx(api, fake_download({ ["1"] = { ok = false, kind = "hash_mismatch", error = "x" } })))
        T.eq(r.status, "ok")
        T.eq(#r.errors, 1)
        T.eq(#r.delivered, 1)
        T.eq(r.waiting, 1)
    end)

    T.it("a network failure stops the pull", function()
        local api = fake_api({ kind = "ok", items = { item("1"), item("2") }, count = 2 })
        local dl = fake_download({ ["1"] = { ok = false, kind = "transient", error = "closed" } })
        local r = pull.run(ctx(api, dl))
        T.eq(r.status, "transient")
        T.eq(#dl.runs, 1)
    end)

    T.it("candidate address: adopted when its test call answers", function()
        local api = fake_api({ kind = "empty" })
        local r = pull.run(ctx(api, fake_download({}), { candidate = "https://new.tokindle.in" }))
        T.eq(r.adopt, "https://new.tokindle.in")
    end)

    T.it("candidate address: a 401 from it is never treated as revoked", function()
        local main = fake_api({ kind = "empty" })
        local cand = fake_api({ kind = "revoked" })
        local c = ctx(main, fake_download({}), { candidate = "https://new.tokindle.in" })
        c.make_api = function() return cand end
        local r = pull.run(c)
        T.eq(r.status, "ok")
        T.ok(r.candidate_failed)
        T.eq(r.adopt, nil)
    end)

    T.it("passes on an announced address", function()
        local r = pull.run(ctx(fake_api({ kind = "ok", items = {}, count = 0, api_base = "https://x.tokindle.in" }), fake_download({})))
        T.eq(r.announced, "https://x.tokindle.in")
    end)

    T.it("full page: more may wait", function()
        local items = {}
        for i = 1, 20 do items[i] = item(tostring(i)) end
        local r = pull.run(ctx(fake_api({ kind = "ok", items = items, count = 20 }), fake_download({})))
        T.ok(r.more)
    end)

    T.it("cleans its own partials for items no longer listed", function()
        local c = ctx(fake_api({ kind = "ok", items = { item("1") }, count = 1 }), fake_download({}))
        c._parts.save({ gone = { path = "/books/x.epub.part" }, ["1"] = { path = "/books/1.part" } })
        pull.run(c)
        T.eq(c._removed[1], "/books/x.epub.part")
        T.eq(c._parts.map().gone, nil)
    end)

    T.it("stops between items when the parent is gone", function()
        local api = fake_api({ kind = "ok", items = { item("1"), item("2") }, count = 2 })
        local dl = fake_download({})
        local r = pull.run(ctx(api, dl, { alive = function() return false end }))
        T.eq(r.status, "aborted")
        T.eq(#dl.runs, 0)
    end)
end)
