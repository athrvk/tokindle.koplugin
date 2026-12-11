-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
Downloads one inbox item to the delivery folder (spec section 11).
Runs inside the background subprocess. Pure Lua with injected helpers.

- Free space must be at least the bytes still to fetch plus 10 MB.
- Writes to "<folder>/<filename>.part"; resumes with Range if our own .part
  for this item exists; checks the size and the sha256; then renames.
- If a file with the final name exists: replace it when this plugin's own
  record says it holds the same calibreUuid; otherwise use "name (2).ext".
- A .part file this plugin did not create is never touched: another name is
  used for ours instead.

ctx = {
  api,                    api.lua client (file)
  fs,                     fsio.lua
  new_hasher(),           -> { update(chunk), hex() }
  free_bytes(folder),     -> bytes or nil (unknown)
  alive(),                -> false when the parent process is gone
  heartbeat(),            -> called while bytes arrive
  parts,                  part_store: { load() -> map, save(map) }
  owned_uuid(path),       -> uuid this plugin recorded for that file, or nil
  pending_ids,            set of ids the server still lists (for stale parts)
}
]]

local filename = require("tokindle/filename")

local M = {}

-- Free space kept for KOReader and the system after a book (load review M4).
M.SPACE_MARGIN = 100 * 1024 * 1024
-- Write buffer for the .part (LuaSocket hands over 2 KB blocks; M7).
M.WRITE_BUFFER = 256 * 1024
M.READ_CHUNK = 64 * 1024

--- The file size a 416 reports: Content-Range "bytes */<size>" (header),
-- else the body's `size` (server: {error = "range_not_satisfiable", size}).
function M.range_total(r)
    local h = type(r.headers) == "table" and r.headers or {}
    local cr = h["content-range"] or h["Content-Range"]
    local n = type(cr) == "string" and tonumber(cr:match("^%s*bytes%s+%*/(%d+)%s*$")) or nil
    if not n and type(r.data) == "table" then
        n = tonumber(r.data.size)
    end
    return n
end

local function fail(kind, err, extra)
    local r = { ok = false, kind = kind, error = err or kind }
    for k, v in pairs(extra or {}) do
        r[k] = v
    end
    return r
end

--- Picks the final path. Returns path, replaces_existing; or nil.
function M.choose_target(fs, folder, base, ext, uuid, owned_uuid)
    for n = 1, 99 do
        local path = folder .. "/" .. filename.numbered(base, ext, n)
        if not fs.exists(path) then
            return path, false
        end
        if uuid and owned_uuid and owned_uuid(path) == uuid then
            return path, true
        end
    end
    return nil
end

local function owner_of(parts, path)
    for id, p in pairs(parts) do
        if type(p) == "table" and p.path == path then
            return id
        end
    end
end

--- Picks the .part path for an item and updates the part map.
-- Returns part_path, resuming (bool).
function M.choose_part(ctx, parts, item, folder, base, ext)
    local fs = ctx.fs
    local mine = parts[item.id]
    if type(mine) == "table" and type(mine.path) == "string"
        and fs.dirname(mine.path) == folder and fs.exists(mine.path) then
        return mine.path, true
    end
    if type(mine) == "table" and type(mine.path) == "string" and fs.exists(mine.path) then
        -- the delivery folder changed since: drop the old partial
        fs.remove(mine.path)
    end
    local default = folder .. "/" .. filename.numbered(base, ext, 1) .. ".part"
    local part = default
    if fs.exists(default) then
        local owner = owner_of(parts, default)
        if owner and owner ~= item.id and not (ctx.pending_ids or {})[owner] then
            -- our own leftover from an item the server no longer lists
            fs.remove(default)
            parts[owner] = nil
        else
            -- a file we did not create, or one another pending item is using
            part = folder .. "/" .. filename.numbered(base, ext, 1) .. "." .. item.id .. ".part"
            if fs.exists(part) and owner_of(parts, part) ~= item.id then
                fs.remove(part)
            end
        end
    end
    parts[item.id] = { path = part }
    return part, false
end

local function hash_existing(ctx, path, hasher)
    local f = io.open(path, "rb")
    if not f then
        return false
    end
    while true do
        local chunk = f:read(M.READ_CHUNK)
        if not chunk then
            break
        end
        hasher.update(chunk)
        ctx.heartbeat()
        if not ctx.alive() then
            f:close()
            return false
        end
    end
    f:close()
    return true
end

local function forget_part(ctx, parts, item, part)
    ctx.fs.remove(part)
    parts[item.id] = nil
    ctx.parts.save(parts)
end

--- One fetch attempt into `part` from `offset`. Returns result, hasher.
local function fetch(ctx, item, part, offset, hasher)
    local sink_error
    local fh
    local reset_offset = false
    local written = 0
    local function sink_fail(msg)
        sink_error = msg
        return function()
            return nil, msg
        end
    end
    local function sink_for(code, headers)
        if code == 206 then
            local cr = headers and (headers["content-range"] or headers["Content-Range"])
            local start = cr and tonumber(cr:match("^bytes%s+(%d+)%-"))
            if start ~= offset then
                return sink_fail("bad content-range")
            end
            fh = io.open(part, "ab")
        else
            -- 200: the server sent the whole file; start over
            reset_offset = true
            hasher = ctx.new_hasher()
            fh = io.open(part, "wb")
        end
        if not fh then
            return sink_fail("cannot write")
        end
        pcall(fh.setvbuf, fh, "full", M.WRITE_BUFFER)
        -- bytes are about to flow: the parent may keep the device awake
        if ctx.downloading then
            pcall(ctx.downloading)
        end
        local base_offset = reset_offset and 0 or offset
        return function(chunk)
            if chunk == nil then
                return 1
            end
            if not ctx.alive() then
                sink_error = "aborted"
                return nil, sink_error
            end
            local ok, werr = fh:write(chunk)
            if not ok then
                sink_error = "write failed: " .. tostring(werr)
                return nil, sink_error
            end
            written = written + #chunk
            -- progress for the back-off rules (load review I2)
            ctx.bytes_added = (ctx.bytes_added or 0) + #chunk
            if base_offset + written > item.size then
                sink_error = "too much data"
                return nil, sink_error
            end
            hasher.update(chunk)
            ctx.heartbeat()
            return 1
        end
    end
    local r = ctx.api:file(item.id, offset, sink_for)
    if fh then
        fh:flush()
        if ctx.fs.fsync then
            pcall(ctx.fs.fsync, fh)
        end
        fh:close()
    end
    if sink_error then
        if sink_error == "aborted" then
            return fail("aborted", "stopped"), hasher
        elseif sink_error:find("^write failed") or sink_error == "cannot write" then
            return fail("write_failed", sink_error), hasher
        elseif sink_error == "bad content-range" then
            return fail("bad_range", sink_error), hasher
        end
        return fail("transient", sink_error), hasher
    end
    if r.kind ~= "ok" then
        return fail(r.kind, r.error, {
            retry_after = r.retry_after,
            total = (r.kind == "range") and M.range_total(r) or nil,
        }), hasher
    end
    return { ok = true }, hasher
end

--- Downloads one item. Returns { ok = true, path, replaced } or a failure
-- { ok = false, kind, error }.
function M.run(ctx, item, folder)
    local fs = ctx.fs
    local t0 = os.time()
    local bytes0 = ctx.bytes_added or 0
    local base, ext = filename.for_device(item.title, item.authors, item.format)
    if not base then
        return fail("unsupported_format", "unsupported format: " .. tostring(item.format))
    end
    local parts = ctx.parts.load()
    local part, resuming = M.choose_part(ctx, parts, item, folder, base, ext)
    ctx.parts.save(parts)

    for attempt = 1, 2 do
        local offset = resuming and (fs.size(part) or 0) or 0
        if offset > item.size then
            fs.remove(part)
            offset, resuming = 0, false
        end
        local free = ctx.free_bytes(folder)
        if free and free < (item.size - offset) + M.SPACE_MARGIN then
            return fail("no_space", "not enough free space", { need = item.size - offset + M.SPACE_MARGIN, free = free })
        end
        local hasher = ctx.new_hasher()
        if offset > 0 and not hash_existing(ctx, part, hasher) then
            if not ctx.alive() then
                return fail("aborted", "stopped")
            end
            fs.remove(part)
            offset, resuming = 0, false
            hasher = ctx.new_hasher()
        end
        if offset == 0 then
            -- start clean (a stale partial would otherwise be appended to)
            fs.remove(part)
        end

        if offset < item.size or item.size == 0 then
            local r
            r, hasher = fetch(ctx, item, part, offset, hasher)
            -- A 416 for a .part that already holds the whole item: go on and
            -- verify it. Any other 416 (or a bad Content-Range): restart.
            -- (when the server reports a size, it must be the listed one too)
            local complete = (not r.ok) and r.kind == "range" and (fs.size(part) or 0) == item.size
                and (r.total == nil or r.total == item.size)
            if complete then
                -- hash the whole .part again: the running hash only covers
                -- the bytes up to the offset this request started from
                hasher = ctx.new_hasher()
                if not hash_existing(ctx, part, hasher) then
                    return fail(ctx.alive() and "transient" or "aborted", "cannot read the .part")
                end
            end
            if not r.ok and not complete then
                if r.kind == "gone" or r.kind == "not_found" then
                    forget_part(ctx, parts, item, part)
                    return r
                elseif (r.kind == "range" or r.kind == "bad_range") and attempt == 1 then
                    fs.remove(part)
                    resuming = false
                    goto continue
                end
                return r
            end
        end

        do
            local size = fs.size(part) or 0
            if size ~= item.size then
                if size > item.size then
                    forget_part(ctx, parts, item, part)
                end
                return fail("transient", "incomplete download")
            end
            local hex = hasher.hex()
            if hex ~= item.sha256 then
                forget_part(ctx, parts, item, part)
                parts = ctx.parts.load()
                if attempt == 1 then
                    -- retry once from zero; never loop
                    parts[item.id] = { path = part }
                    ctx.parts.save(parts)
                    resuming = false
                    goto continue
                end
                return fail("hash_mismatch", "file check failed")
            end
        end

        do
            local target, replaces = M.choose_target(fs, folder, base, ext, item.calibreUuid, ctx.owned_uuid)
            if not target then
                return fail("write_failed", "no free file name")
            end
            local ok, rerr = fs.rename(part, target)
            if not ok then
                return fail("write_failed", "rename failed: " .. tostring(rerr))
            end
            parts = ctx.parts.load()
            parts[item.id] = nil
            ctx.parts.save(parts)
            -- one line per book, for timing it on a device (load review M1)
            if ctx.log then
                pcall(ctx.log, string.format("saved %d bytes (%d this run) in %d s",
                    item.size, (ctx.bytes_added or 0) - bytes0, os.time() - t0))
            end
            return { ok = true, path = target, replaced = replaces }
        end

        ::continue::
    end
    return fail("hash_mismatch", "file check failed")
end

return M
