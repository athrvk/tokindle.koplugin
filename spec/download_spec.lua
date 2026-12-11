local T = _G.T
local H = require("support/helpers")
local fsio = require("tokindle/fsio")
local download = require("tokindle/download")

--- Fake api with a file() that serves `content`, honouring Range unless told not to.
local function fake_api(content, opts)
    opts = opts or {}
    local a = { calls = {} }
    function a:file(id, offset, sink_for)
        self.calls[#self.calls + 1] = { id = id, offset = offset }
        if opts.status then
            return { kind = opts.status, error = opts.status }
        end
        local code, body, headers = 200, content, {}
        if offset > 0 and not opts.ignore_range then
            if offset >= #content then
                return { kind = "range", error = "http_416" }
            end
            code = 206
            body = content:sub(offset + 1)
            headers["content-range"] = string.format("bytes %d-%d/%d", offset, #content - 1, #content)
            if opts.bad_range then
                headers["content-range"] = "bytes 0-9/10"
            end
        end
        if opts.corrupt then
            body = body:gsub("^.", "#")
        end
        local sink = sink_for(code, headers)
        local cut = opts.cut_after and math.min(opts.cut_after, #body) or #body
        for i = 1, cut, 3 do
            local ok, err = sink(body:sub(i, math.min(i + 2, cut)))
            if not ok then
                return { kind = (err == "aborted") and "transient" or "transient", error = err }
            end
        end
        if opts.cut_after then
            return { kind = "transient", error = "closed" }
        end
        sink(nil)
        return { kind = "ok", code = code }
    end
    return a
end

local function item(content, extra)
    local it = {
        id = "item1", title = "The Book", authors = { "Ann Author" }, format = "epub",
        size = #content, sha256 = H.fakehash(content), calibreUuid = "uuid-1",
    }
    for k, v in pairs(extra or {}) do it[k] = v end
    return it
end

local function ctx(api, parts, extra)
    local c = {
        api = api,
        fs = fsio,
        new_hasher = H.fake_hasher,
        free_bytes = function() return 1e12 end,
        alive = function() return true end,
        heartbeat = function() end,
        parts = parts or H.mem_parts(),
        owned_uuid = function() return nil end,
        pending_ids = {},
    }
    for k, v in pairs(extra or {}) do c[k] = v end
    return c
end

local CONTENT = "0123456789abcdefghijklmnopqrstuvwxyz"

T.describe("download.run", function()
    T.it("saves a new book as 'Author - Title.ext' and leaves no .part", function()
        local dir = H.tmpdir()
        local r = download.run(ctx(fake_api(CONTENT)), item(CONTENT), dir)
        T.ok(r.ok, r.error)
        T.eq(r.path, dir .. "/Ann Author - The Book.epub")
        T.eq(H.read(r.path), CONTENT)
        T.no(H.exists(r.path .. ".part"))
        H.rmdir(dir)
    end)

    T.it("reports progress: bytes added, one downloading() call per fetch, one log line per book", function()
        local dir = H.tmpdir()
        local flags, logs = 0, {}
        local c = ctx(fake_api(CONTENT), nil, { downloading = function() flags = flags + 1 end,
            log = function(l) logs[#logs + 1] = l end })
        local r = download.run(c, item(CONTENT), dir)
        T.ok(r.ok, r.error)
        T.eq(c.bytes_added, #CONTENT)
        T.eq(flags, 1)
        T.eq(#logs, 1)
        T.ok(logs[1]:find("saved " .. #CONTENT .. " bytes", 1, true))
        H.rmdir(dir)
    end)

    T.it("an interrupted download still counts its bytes as progress", function()
        local dir = H.tmpdir()
        local c = ctx(fake_api(CONTENT, { cut_after = 10 }))
        local r = download.run(c, item(CONTENT), dir)
        T.no(r.ok)
        T.eq(c.bytes_added, 10)
        H.rmdir(dir)
    end)

    T.it("the free-space margin is 100 MB", function()
        T.eq(download.SPACE_MARGIN, 100 * 1024 * 1024)
    end)

    T.it("refuses when free space is below size + margin, before downloading", function()
        local dir = H.tmpdir()
        local api = fake_api(CONTENT)
        local r = download.run(ctx(api, nil, { free_bytes = function() return 10 * 1024 * 1024 end }), item(CONTENT), dir)
        T.no(r.ok)
        T.eq(r.kind, "no_space")
        T.eq(#api.calls, 0)
        H.rmdir(dir)
    end)

    T.it("resumes an interrupted download with Range", function()
        local dir = H.tmpdir()
        local parts = H.mem_parts()
        local r1 = download.run(ctx(fake_api(CONTENT, { cut_after = 10 }), parts), item(CONTENT), dir)
        T.no(r1.ok)
        local part = dir .. "/Ann Author - The Book.epub.part"
        T.eq(H.read(part), CONTENT:sub(1, 10))
        local api2 = fake_api(CONTENT)
        local r2 = download.run(ctx(api2, parts), item(CONTENT), dir)
        T.ok(r2.ok, r2.error)
        T.eq(api2.calls[1].offset, 10)
        T.eq(H.read(r2.path), CONTENT)
        T.no(H.exists(part))
        T.eq(next(parts.map()), nil, "part record removed")
        H.rmdir(dir)
    end)

    T.it("starts over when the server ignores Range (200)", function()
        local dir = H.tmpdir()
        local parts = H.mem_parts()
        download.run(ctx(fake_api(CONTENT, { cut_after = 10 }), parts), item(CONTENT), dir)
        local r = download.run(ctx(fake_api(CONTENT, { ignore_range = true }), parts), item(CONTENT), dir)
        T.ok(r.ok, r.error)
        T.eq(H.read(r.path), CONTENT)
        H.rmdir(dir)
    end)

    T.it("retries once from zero on a bad Content-Range", function()
        local dir = H.tmpdir()
        local parts = H.mem_parts()
        download.run(ctx(fake_api(CONTENT, { cut_after = 10 }), parts), item(CONTENT), dir)
        local api = fake_api(CONTENT, { bad_range = true })
        local r = download.run(ctx(api, parts), item(CONTENT), dir)
        T.ok(r.ok, r.error)
        T.eq(#api.calls, 2)
        T.eq(api.calls[2].offset, 0)
        T.eq(H.read(r.path), CONTENT)
        H.rmdir(dir)
    end)

    T.it("a hash mismatch deletes the file, retries once, then gives up", function()
        local dir = H.tmpdir()
        local api = fake_api(CONTENT, { corrupt = true })
        local r = download.run(ctx(api), item(CONTENT), dir)
        T.no(r.ok)
        T.eq(r.kind, "hash_mismatch")
        T.eq(#api.calls, 2)
        T.no(H.exists(dir .. "/Ann Author - The Book.epub.part"))
        T.no(H.exists(dir .. "/Ann Author - The Book.epub"))
        H.rmdir(dir)
    end)

    T.it("a complete .part from an earlier run is verified without a request", function()
        local dir = H.tmpdir()
        local parts = H.mem_parts()
        local part = dir .. "/Ann Author - The Book.epub.part"
        H.write(part, CONTENT)
        parts.save({ item1 = { path = part } })
        local api = fake_api(CONTENT)
        local r = download.run(ctx(api, parts), item(CONTENT), dir)
        T.ok(r.ok, r.error)
        T.eq(#api.calls, 0)
        H.rmdir(dir)
    end)

    T.it("416 with Content-Range bytes */size: a complete .part is verified, not deleted", function()
        local dir = H.tmpdir()
        local parts = H.mem_parts()
        local part = dir .. "/Ann Author - The Book.epub.part"
        H.write(part, CONTENT:sub(1, 10))
        parts.save({ item1 = { path = part } })
        -- the rest of the file lands before the server answers 416 (another
        -- writer); the plugin must verify what it has, not throw it away
        local a = { calls = {} }
        function a:file(id, offset)
            self.calls[#self.calls + 1] = { offset = offset }
            H.write(part, CONTENT)
            return { kind = "range", error = "range_not_satisfiable", code = 416,
                headers = { ["content-range"] = "bytes */" .. #CONTENT } }
        end
        local r = download.run(ctx(a, parts), item(CONTENT), dir)
        T.ok(r.ok, r.error)
        T.eq(#a.calls, 1)
        T.eq(H.read(r.path), CONTENT)
        H.rmdir(dir)
    end)

    T.it("416 reporting a different size than listed: the .part is not trusted", function()
        local dir = H.tmpdir()
        local parts = H.mem_parts()
        local part = dir .. "/Ann Author - The Book.epub.part"
        H.write(part, CONTENT:sub(1, 10))
        parts.save({ item1 = { path = part } })
        local a = { calls = {} }
        function a:file(id, offset, sink_for)
            self.calls[#self.calls + 1] = { offset = offset }
            if offset > 0 then
                H.write(part, CONTENT)
                return { kind = "range", error = "range_not_satisfiable", data = { size = 99 },
                    headers = { ["content-range"] = "bytes */99" } }
            end
            local sink = sink_for(200, {})
            sink(CONTENT)
            sink(nil)
            return { kind = "ok", code = 200 }
        end
        local r = download.run(ctx(a, parts), item(CONTENT), dir)
        T.ok(r.ok, r.error)
        T.eq(#a.calls, 2, "restarted from 0")
        T.eq(a.calls[2].offset, 0)
        H.rmdir(dir)
    end)

    T.it("range_total reads the header, else the body", function()
        T.eq(download.range_total({ headers = { ["content-range"] = "bytes */36" } }), 36)
        T.eq(download.range_total({ headers = {}, data = { size = 12 } }), 12)
        T.eq(download.range_total({ headers = { ["content-range"] = "bytes 0-1/2" } }), nil)
    end)

    T.it("any other 416 deletes the .part and starts over", function()
        local dir = H.tmpdir()
        local parts = H.mem_parts()
        local part = dir .. "/Ann Author - The Book.epub.part"
        H.write(part, CONTENT:sub(1, 10))
        parts.save({ item1 = { path = part } })
        local served = 0
        local a = { calls = {} }
        function a:file(id, offset, sink_for)
            self.calls[#self.calls + 1] = { offset = offset }
            if offset > 0 then
                return { kind = "range", error = "range_not_satisfiable" }
            end
            served = served + 1
            local sink = sink_for(200, {})
            sink(CONTENT)
            sink(nil)
            return { kind = "ok", code = 200 }
        end
        local r = download.run(ctx(a, parts), item(CONTENT), dir)
        T.ok(r.ok, r.error)
        T.eq(a.calls[1].offset, 10)
        T.eq(a.calls[2].offset, 0)
        T.eq(served, 1)
        H.rmdir(dir)
    end)

    T.it("never touches a .part it did not create", function()
        local dir = H.tmpdir()
        local foreign = dir .. "/Ann Author - The Book.epub.part"
        H.write(foreign, "not ours")
        local r = download.run(ctx(fake_api(CONTENT)), item(CONTENT), dir)
        T.ok(r.ok, r.error)
        T.eq(H.read(foreign), "not ours")
        T.eq(H.read(r.path), CONTENT)
        H.rmdir(dir)
    end)

    T.it("removes its own stale .part of an item the server no longer lists", function()
        local dir = H.tmpdir()
        local parts = H.mem_parts()
        local part = dir .. "/Ann Author - The Book.epub.part"
        H.write(part, "old junk")
        parts.save({ olditem = { path = part } })
        local r = download.run(ctx(fake_api(CONTENT), parts, { pending_ids = { item1 = true } }), item(CONTENT), dir)
        T.ok(r.ok, r.error)
        T.no(H.exists(part))
        T.eq(parts.map().olditem, nil)
        H.rmdir(dir)
    end)

    T.it("same name, not ours: saves as 'name (2).ext'", function()
        local dir = H.tmpdir()
        H.write(dir .. "/Ann Author - The Book.epub", "user's own copy")
        local r = download.run(ctx(fake_api(CONTENT)), item(CONTENT), dir)
        T.ok(r.ok, r.error)
        T.eq(r.path, dir .. "/Ann Author - The Book (2).epub")
        T.eq(H.read(dir .. "/Ann Author - The Book.epub"), "user's own copy")
        H.rmdir(dir)
    end)

    T.it("same name with our record of the same calibreUuid: replaces it", function()
        local dir = H.tmpdir()
        local existing = dir .. "/Ann Author - The Book.epub"
        H.write(existing, "old version")
        local owned = function(p) if p == existing then return "uuid-1" end end
        local r = download.run(ctx(fake_api(CONTENT), nil, { owned_uuid = owned }), item(CONTENT), dir)
        T.ok(r.ok, r.error)
        T.eq(r.path, existing)
        T.ok(r.replaced)
        T.eq(H.read(existing), CONTENT)
        H.rmdir(dir)
    end)

    T.it("our record with a different uuid does not replace", function()
        local dir = H.tmpdir()
        local existing = dir .. "/Ann Author - The Book.epub"
        H.write(existing, "other book")
        local owned = function(p) if p == existing then return "uuid-OTHER" end end
        local r = download.run(ctx(fake_api(CONTENT), nil, { owned_uuid = owned }), item(CONTENT), dir)
        T.eq(r.path, dir .. "/Ann Author - The Book (2).epub")
        H.rmdir(dir)
    end)

    T.it("410 gone forgets the partial", function()
        local dir = H.tmpdir()
        local parts = H.mem_parts()
        local r = download.run(ctx(fake_api(CONTENT, { status = "gone" }), parts), item(CONTENT), dir)
        T.eq(r.kind, "gone")
        T.eq(next(parts.map()), nil)
        H.rmdir(dir)
    end)

    T.it("revoked and network errors keep the partial for later", function()
        local dir = H.tmpdir()
        local parts = H.mem_parts()
        local r = download.run(ctx(fake_api(CONTENT, { status = "revoked" }), parts), item(CONTENT), dir)
        T.eq(r.kind, "revoked")
        T.ok(parts.map().item1)
        H.rmdir(dir)
    end)

    T.it("stops when the parent process is gone", function()
        local dir = H.tmpdir()
        local r = download.run(ctx(fake_api(CONTENT), nil, { alive = function() return false end }), item(CONTENT), dir)
        T.no(r.ok)
        T.eq(r.kind, "aborted")
        H.rmdir(dir)
    end)

    T.it("too much data is refused", function()
        local dir = H.tmpdir()
        local it = item(CONTENT, { size = 5 })
        local r = download.run(ctx(fake_api(CONTENT)), it, dir)
        T.no(r.ok)
        H.rmdir(dir)
    end)

    T.it("unsupported format is skipped without a request", function()
        local dir = H.tmpdir()
        local api = fake_api(CONTENT)
        local r = download.run(ctx(api), item(CONTENT, { format = "exe" }), dir)
        T.eq(r.kind, "unsupported_format")
        T.eq(#api.calls, 0)
        H.rmdir(dir)
    end)

    T.it("a write failure is reported, not raised", function()
        local r = download.run(ctx(fake_api(CONTENT)), item(CONTENT), "/nonexistent-dir-tokindle")
        T.no(r.ok)
        T.eq(r.kind, "write_failed")
    end)

    T.it("Cyrillic names are written as UTF-8", function()
        local dir = H.tmpdir()
        local it = item(CONTENT, { title = "\208\146\208\190\208\185\208\189\208\176", authors = {} })
        local r = download.run(ctx(fake_api(CONTENT)), it, dir)
        T.ok(r.ok, r.error)
        T.eq(r.path, dir .. "/\208\146\208\190\208\185\208\189\208\176.epub")
        H.rmdir(dir)
    end)
end)

T.describe("choose_target", function()
    T.it("numbers past existing copies", function()
        local dir = H.tmpdir()
        H.write(dir .. "/A.epub", "1")
        H.write(dir .. "/A (2).epub", "2")
        T.eq(download.choose_target(fsio, dir, "A", "epub", nil, nil), dir .. "/A (3).epub")
        H.rmdir(dir)
    end)
end)
