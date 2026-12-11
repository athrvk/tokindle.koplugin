-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
Delivery journal: a small file the background child writes right after each
book is saved (before the ack), so the UI process learns about every saved
book even when the child is stopped (sleep, watchdog, KOReader exiting) before
it can send its result. The UI process merges the journal into the result,
applies it, then clears the journal. Pure Lua; fs (fsio) and json injected.
]]

local M = {}

local FIELDS = { "id", "path", "replaced", "acked", "title", "authors", "uuid", "size", "sha256" }

local function valid(e)
    return type(e) == "table" and type(e.id) == "string" and e.id ~= ""
        and type(e.path) == "string" and e.path ~= ""
end

local function copy(e)
    local c = {}
    for _, k in ipairs(FIELDS) do
        c[k] = e[k]
    end
    return c
end

function M.new(fs, json, path)
    local j = {}

    function j.load()
        local text = fs.read(path, 1024 * 1024)
        if not text or text == "" then
            return {}
        end
        local ok, v = pcall(json.decode, text)
        if not ok or type(v) ~= "table" then
            return {}
        end
        local out = {}
        for _, e in ipairs(v) do
            if valid(e) then
                out[#out + 1] = e
            end
        end
        return out
    end

    local function write(list)
        local arr = json.array({})
        for i, e in ipairs(list) do
            arr[i] = copy(e)
        end
        local ok, text = pcall(json.encode, arr)
        if ok and text then
            return fs.write_atomic(path, text)
        end
        return nil, "encode failed"
    end

    function j.add(entry)
        if not valid(entry) then
            return nil, "invalid entry"
        end
        local list = j.load()
        for i = #list, 1, -1 do
            if list[i].id == entry.id then
                table.remove(list, i)
            end
        end
        list[#list + 1] = entry
        return write(list)
    end

    function j.set_acked(id, acked)
        local list = j.load()
        for _, e in ipairs(list) do
            if e.id == id then
                e.acked = acked and true or false
            end
        end
        return write(list)
    end

    function j.clear()
        fs.remove(path)
    end

    return j
end

--- Adds journal entries missing from res.delivered (matched by id).
-- Returns res (a new table if res was nil) and the number added.
function M.merge(res, entries)
    res = type(res) == "table" and res or { status = "aborted" }
    local delivered = {}
    for _, d in ipairs(type(res.delivered) == "table" and res.delivered or {}) do
        delivered[#delivered + 1] = d
    end
    local seen = {}
    for _, d in ipairs(delivered) do
        if type(d) == "table" and d.id then
            seen[d.id] = true
        end
    end
    local added = 0
    for _, e in ipairs(entries or {}) do
        if valid(e) and not seen[e.id] then
            delivered[#delivered + 1] = copy(e)
            seen[e.id] = true
            added = added + 1
        end
    end
    res.delivered = delivered
    return res, added
end

return M
