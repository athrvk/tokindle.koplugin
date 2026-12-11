-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
Registers delivered books in KOReader's Calibre wireless metadata file, so
Calibre lists them as "on device" (spec section 11, D17).

Pure Lua; the file helpers (fsio) and the JSON codec are injected.

This mirrors plugins/calibre.koplugin/metadata.lua in koreader/koreader, but
never calls it: that module is a shared object used by the live wireless
session, its init prunes entries and its saveBookList writes in place.
Here: read the JSON, add or replace the entry with the same lpath, write a
temp file, rename.

- The file lives in the root of the inbox folder; `lpath` is relative to it.
- File choice copies existOrLast(): "metadata.calibre" if it exists, else
  ".metadata.calibre" (which is also the name created when neither exists).
- Only runs when driveinfo.calibre is missing or its device_name names
  KOReader; a folder owned by a Calibre USB driver is left alone.
]]

local M = {}

-- The field set KOReader keeps (metadata.lua `used_metadata`).
M.FIELDS = {
    "uuid", "lpath", "last_modified", "size", "title", "authors",
    "author_sort", "tags", "series", "series_index",
}

-- A slim KOReader file is a few hundred bytes per book; anything larger than
-- this is left alone (logged) rather than decoded on a small device.
M.MAX_FILE_BYTES = 4 * 1024 * 1024

local function exist_or_last(fs, dir, name)
    local full
    for _, option in ipairs({ name, "." .. name }) do
        full = dir .. "/" .. option
        if fs.exists(full) then
            return true, full
        end
    end
    return false, full
end

--- Returns meta_ok, meta_path, drive_ok, drive_path.
function M.find_files(fs, dir)
    local ok_meta, meta = exist_or_last(fs, dir, "metadata.calibre")
    local ok_drive, drive = exist_or_last(fs, dir, "driveinfo.calibre")
    return ok_meta, meta, ok_drive, drive
end

--- Whether the folder may be written: driveinfo missing, or naming KOReader.
function M.driver_ok(fs, json, dir)
    local _, _, ok_drive, drive_path = M.find_files(fs, dir)
    if not ok_drive then
        return true
    end
    local text = fs.read(drive_path, 1024 * 1024)
    if not text then
        return false, "driveinfo unreadable"
    end
    local ok, drive = pcall(json.decode, text)
    if not ok or type(drive) ~= "table" then
        return false, "driveinfo invalid"
    end
    local name = drive.device_name
    if type(name) == "string" and name:lower():find("koreader", 1, true) then
        return true
    end
    return false, "folder belongs to another Calibre driver"
end

local function strip_slash(p)
    return (p:gsub("/+$", ""))
end

--- lpath of file_path relative to inbox_dir, or nil if it is not inside.
function M.lpath_for(inbox_dir, file_path)
    if type(inbox_dir) ~= "string" or type(file_path) ~= "string" then
        return nil
    end
    local root = strip_slash(inbox_dir) .. "/"
    if file_path:sub(1, #root) ~= root then
        return nil
    end
    local rel = file_path:sub(#root + 1)
    if rel == "" then
        return nil
    end
    for part in rel:gmatch("[^/]+") do
        if part == ".." or part == "." then
            return nil
        end
    end
    return rel
end

--- Whether dir is inbox_dir or inside it.
function M.is_inside(inbox_dir, dir)
    if type(inbox_dir) ~= "string" or type(dir) ~= "string" then
        return false
    end
    local a, b = strip_slash(inbox_dir), strip_slash(dir)
    return a == b or b:sub(1, #a + 1) == a .. "/"
end

--- ISO 8601 UTC time, as Calibre writes it.
function M.iso8601(epoch)
    return os.date("!%Y-%m-%dT%H:%M:%S+00:00", epoch)
end

--- Builds the entry for one delivered book.
-- rec: { uuid, title, authors (list), size, delivered_at }
function M.entry(json, rec, lpath)
    local authors = json.array({})
    for _, a in ipairs(rec.authors or {}) do
        authors[#authors + 1] = a
    end
    local e = json.object({})
    e.uuid = rec.uuid or json.null
    e.lpath = lpath
    e.last_modified = M.iso8601(rec.delivered_at or os.time())
    e.size = rec.size or json.null
    e.title = (rec.title and rec.title ~= "") and rec.title or json.null
    e.authors = authors
    e.author_sort = json.null
    e.tags = json.array({})
    e.series = json.null
    e.series_index = json.null
    return e
end

local function index_of(books, lpath)
    for i, b in ipairs(books) do
        if type(b) == "table" and b.lpath == lpath then
            return i
        end
    end
end

--- Adds the entry, or replaces the one with the same lpath. Returns true.
function M.upsert(books, entry)
    local i = index_of(books, entry.lpath)
    if i then
        books[i] = entry
    else
        books[#books + 1] = entry
    end
    return true
end

--- Adds the entry only if no entry has its lpath. Returns true if added.
function M.ensure(books, entry)
    if index_of(books, entry.lpath) then
        return false
    end
    books[#books + 1] = entry
    return true
end

--- Loads the book list. A missing file gives an empty list; a file that
-- cannot be parsed gives nil (and is then never overwritten).
function M.load(fs, json, path, exists)
    if not exists then
        return json.array({})
    end
    local text, err = fs.read(path, M.MAX_FILE_BYTES)
    if not text then
        return nil, err
    end
    if text:match("^%s*$") then
        return json.array({})
    end
    local ok, books = pcall(json.decode, text)
    if not ok or type(books) ~= "table" then
        return nil, "metadata file invalid"
    end
    -- must be a JSON array: no keys other than 1..n
    local n = #books
    for k in pairs(books) do
        if type(k) ~= "number" or k < 1 or k > n then
            return nil, "metadata file is not a list"
        end
    end
    return books
end

--- Registers books in the inbox folder's metadata file.
-- opts = {
--   fs, json, inbox_dir,
--   upsert = { {path=, rec=}, ... }   new deliveries: add or replace
--   ensure = { {path=, rec=}, ... }   earlier deliveries: re-add if missing
-- }
-- Returns { written = bool, added = n, skipped = reason|nil }.
function M.register(opts)
    local fs, json, dir = opts.fs, opts.json, opts.inbox_dir
    local result = { written = false, added = 0 }
    local ok, why = M.driver_ok(fs, json, dir)
    if not ok then
        result.skipped = why
        return result
    end
    local meta_ok, meta_path = M.find_files(fs, dir)
    local books, err = M.load(fs, json, meta_path, meta_ok)
    if not books then
        result.skipped = err
        return result
    end
    local changed = false
    for _, item in ipairs(opts.upsert or {}) do
        local lpath = M.lpath_for(dir, item.path)
        if lpath and item.rec.uuid and fs.exists(item.path) then
            M.upsert(books, M.entry(json, item.rec, lpath))
            result.added = result.added + 1
            changed = true
        end
    end
    for _, item in ipairs(opts.ensure or {}) do
        local lpath = M.lpath_for(dir, item.path)
        if lpath and item.rec.uuid and fs.exists(item.path) then
            if M.ensure(books, M.entry(json, item.rec, lpath)) then
                result.added = result.added + 1
                changed = true
            end
        end
    end
    if not changed then
        return result
    end
    local text, eerr = json.encode(books, { pretty = true })
    if not text then
        result.skipped = "encode failed: " .. tostring(eerr)
        return result
    end
    local wok, werr = fs.write_atomic(meta_path, text)
    if not wok then
        result.skipped = "write failed: " .. tostring(werr)
        return result
    end
    result.written = true
    return result
end

--- One registration pass after a pull. Runs in the background child, never
-- in the UI process (review I3).
-- opts = {
--   fs, json, inbox_dir,
--   delivered = records saved by this pull (added or replaced),
--   earlier   = records of earlier deliveries (re-added if missing),
--   seen      = file mtime after the last pass, or nil,
--   mtime(path) -> number|nil,
--   now,
-- }
-- Returns { ran, mtime, written, added, skipped }. With nothing new and the
-- file unchanged since the last pass, nothing is read (ran = false).
function M.pass(opts)
    local fs = opts.fs
    local meta_ok, meta_path = M.find_files(fs, opts.inbox_dir)
    local before = meta_ok and opts.mtime(meta_path) or 0
    local delivered = opts.delivered or {}
    if #delivered == 0 and opts.seen == before then
        return { ran = false, mtime = before, written = false, added = 0 }
    end
    local upsert, ensure, fresh = {}, {}, {}
    for _, d in ipairs(delivered) do
        fresh[d.id] = true
        upsert[#upsert + 1] = { path = d.path, rec = {
            uuid = d.uuid, title = d.title, authors = d.authors, size = d.size, delivered_at = opts.now,
        } }
    end
    for _, r in ipairs(opts.earlier or {}) do
        if not fresh[r.id] then
            ensure[#ensure + 1] = { path = r.path, rec = r }
        end
    end
    local res = M.register({
        fs = fs, json = opts.json, inbox_dir = opts.inbox_dir, upsert = upsert, ensure = ensure,
    })
    meta_ok, meta_path = M.find_files(fs, opts.inbox_dir)
    res.ran = true
    res.mtime = meta_ok and opts.mtime(meta_path) or 0
    return res
end

return M
