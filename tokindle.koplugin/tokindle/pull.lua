-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
One pull: list the inbox, download each new item, ack it (spec section 11).
Runs inside the background subprocess; never touches the screen or the
plugin's settings. It returns a small plain table the parent applies.

ctx = {
  api,             api.lua client for the current address
  make_api(base),  -> api.lua client for another address (candidate test)
  candidate,       a server address to test first, or nil
  online(),        -> bool; optional (checked here so the UI never waits on DNS)
  folder,          delivery folder (exists)
  delivered,       map id -> true for items this plugin already saved
  skip,            map id -> sha256 of books on hold after failed checks (itemfail.lua)
  download,        download.lua (or a fake)
  dl_ctx,          context for download.run (see download.lua)
  journal,         journal.lua object (optional): saved books, written before the ack
  alive(),         -> false when the parent process is gone
  max_pages,       inbox pages this check may list (default 1)
}

Result:
  status      ok | offline | revoked | paused | tls | transient | rate_limited
              | client_error | aborted
  error       text for the status line
  retry_after seconds (optional)
  list_kind   kind of the list call (for the address rules and rotate.lua)
  token_refused  true when the list call got 401 invalid_token
  rotate      true when the server says that the token is due for a new one
  adopt       tested candidate to switch to (optional)
  candidate_failed  true when the candidate did not answer
  announced   address the server announced (optional)
  delivered   { {id, path, replaced, acked, title, authors, uuid, size, sha256}, ... }
  reacked     number of already-saved items acked again
  errors      { {id, title, sha256, kind, error}, ... }   per-item problems
  held        number of listed books skipped because they are on hold
  invalid     number of listed items that could not be read (set when the list answered)
  waiting     items still waiting on the server after this pull
  more        true when more items wait beyond the last page listed
  lists       number of inbox list calls made (for the hourly budget)
  progress    true when a book was saved or bytes were added to a .part
]]

local itemfail = require("tokindle/itemfail")

local M = {}

M.PAGE = 20

-- Item failures that stop the whole pull (the next ones would fail too).
local STOP_KINDS = {
    revoked = true, paused = true, unauthorized = true, tls = true, offline = true,
    transient = true, rate_limited = true, aborted = true, client_error = true,
}

local function short(s)
    s = tostring(s or "")
    if #s > 200 then
        s = s:sub(1, 200)
    end
    return s
end

--- Handles one listed item. Returns a stop kind (string) to end the pull,
-- or nil to go on. `n` counts items done (saved or re-acked).
local function handle(ctx, api, res, item, n)
    if itemfail.should_skip(ctx.skip, item) then
        -- failed its check recently; held back (see itemfail.lua)
        res.held = res.held + 1
        return nil
    end
    if ctx.delivered[item.id] then
        -- saved earlier but the ack did not reach the server
        local a = api:ack(item.id)
        if a.kind == "ok" then
            res.reacked = res.reacked + 1
            n.done = n.done + 1
        elseif STOP_KINDS[a.kind] then
            res.error = short(a.message or a.error)
            return a.kind
        end
        return nil
    end
    local d = ctx.download.run(ctx.dl_ctx, item, ctx.folder)
    if not d.ok then
        res.errors[#res.errors + 1] = {
            id = item.id, title = item.title, sha256 = item.sha256,
            kind = d.kind, error = short(d.error),
        }
        if STOP_KINDS[d.kind] then
            res.error = short(d.error)
            res.retry_after = d.retry_after
            return d.kind
        end
        return nil
    end
    local entry = {
        id = item.id,
        path = d.path,
        replaced = d.replaced or false,
        acked = false,
        title = item.title,
        authors = item.authors,
        uuid = item.calibreUuid,
        size = item.size,
        sha256 = item.sha256,
    }
    -- journal first, so the UI process learns of the saved book even if this
    -- process is stopped before it can report
    if ctx.journal then
        pcall(ctx.journal.add, entry)
    end
    local a = api:ack(item.id)
    entry.acked = a.kind == "ok"
    if ctx.journal and entry.acked then
        pcall(ctx.journal.set_acked, item.id, true)
    end
    res.delivered[#res.delivered + 1] = entry
    n.done = n.done + 1
    if a.kind ~= "ok" and STOP_KINDS[a.kind] then
        res.error = short(a.message or a.error)
        return a.kind
    end
    return nil
end

function M.run(ctx)
    local res = { status = "ok", delivered = {}, errors = {}, reacked = 0, waiting = 0, held = 0, lists = 0,
        token_refused = false, rotate = false }

    if ctx.online and not ctx.online() then
        res.status = "offline"
        return res
    end

    local api, list = ctx.api, nil
    if ctx.candidate then
        -- the test call is a normal list call; its answer is used as the list
        -- (inbox calls are rate-limited by the server)
        local capi = ctx.make_api(ctx.candidate)
        local test = capi:list()
        res.lists = res.lists + 1
        if test.kind == "ok" or test.kind == "empty" then
            res.adopt = ctx.candidate
            api, list = capi, test
        else
            res.candidate_failed = true
        end
    end

    ctx.dl_ctx.api = api

    -- Pages: list again while the server says `more`, within ctx.max_pages
    -- (the hourly budget). Each later page asks for the items after the last
    -- one listed (`after`), so items this device cannot take (held, too big,
    -- unreadable) never hide newer ones (load review I5). The cursor is the
    -- last listed id, readable or not (review m2). Paging ends when the
    -- cursor does not move on: a server that ignores `after` lists the same
    -- page again.
    local max_pages = math.max(1, tonumber(ctx.max_pages) or 1)
    local pending, tried = {}, {}
    local page = 0
    local after
    local used = {}
    while true do
        page = page + 1
        if not list then
            list = api:list(after)
            res.lists = res.lists + 1
        end
        if page == 1 then
            res.list_kind = list.kind
            res.token_refused = list.kind == "unauthorized" and list.error == "invalid_token"
        end
        res.rotate = res.rotate or list.rotate == true
        -- the server did not know the cursor (400 bad_cursor): list from the
        -- top once; items already tried in this check are stepped over
        if list.kind == "client_error" and list.error == "bad_cursor" and after and page < max_pages then
            after = nil
            list = nil
            goto next_page
        end
        if list.kind == "empty" then
            res.invalid = res.invalid or 0
            res.more = false
            res.waiting = 0
            break
        end
        if list.kind ~= "ok" then
            if page == 1 then
                res.status = list.kind
                res.error = short(list.message or list.error)
                res.retry_after = list.retry_after
                return res
            end
            -- a later page failed (often the rate limit): keep this pull's
            -- work; the next check goes on from here
            res.more = true
            break
        end
        if page == 1 then
            res.announced = list.api_base
        end
        -- items that cannot be read are never acked, so each page lists them again
        res.invalid = math.max(res.invalid or 0, list.invalid or 0)
        local more
        if list.more ~= nil then
            more = list.more
        else
            more = (list.count or 0) >= M.PAGE -- a server without the flag
        end
        for _, item in ipairs(list.items) do
            pending[item.id] = true
        end
        ctx.dl_ctx.pending_ids = pending

        local n = { done = 0 }
        local stop
        for _, item in ipairs(list.items) do
            if not ctx.alive() then
                stop = "aborted"
                break
            end
            if not tried[item.id] then
                tried[item.id] = true
                stop = handle(ctx, api, res, item, n)
                if stop then
                    break
                end
            end
        end
        if stop then
            res.status = stop
        end
        res.waiting = math.max(0, (list.count or #list.items) - n.done)
        res.more = more
        local last = list.items[#list.items]
        local cursor = list.last_id or (last and last.id)
        if stop or not more or not cursor or used[cursor] or page >= max_pages then
            break
        end
        used[cursor] = true
        after = cursor
        list = nil
        ::next_page::
    end
    res.progress = #res.delivered > 0 or (ctx.dl_ctx.bytes_added or 0) > 0

    -- Our own partial files for items the server no longer lists.
    if not res.more and res.status == "ok" then
        local parts = ctx.dl_ctx.parts.load()
        local changed = false
        for id, p in pairs(parts) do
            if not pending[id] then
                if type(p) == "table" and type(p.path) == "string" then
                    ctx.dl_ctx.fs.remove(p.path)
                end
                parts[id] = nil
                changed = true
            end
        end
        if changed then
            ctx.dl_ctx.parts.save(parts)
        end
    end
    return res
end

return M
