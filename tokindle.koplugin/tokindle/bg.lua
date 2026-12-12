-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
Background jobs: one forked subprocess at a time (KOReader glue).

Network work never runs in KOReader's UI process: it runs in a child made by
ffiutil.runInSubProcess, and the UI process polls ffiutil.isSubProcessDone
with UIManager:scheduleIn. Nothing here traps input, so page turns keep
working during a download (spec section 11: not Trapper, whose invisible
trap widget cancels the task on the first tap).

- The child runs task() under pcall, encodes the returned table as JSON and
  writes it to the pipe once, at the end. It never touches the screen.
- Watchdog: the child touches a heartbeat file while it works. If the
  heartbeat is older than idle_timeout, or the job is older than
  hard_timeout, the child is killed. Name resolution is outside socketutil's
  timeouts, so without this a stuck child would block every later check.
- The job state lives in this module, not in a plugin instance, so it
  survives the switch between the file browser and the reader.
]]

local M = {}

M.job = nil
-- A gap between two polls longer than this (seconds) is taken as sleep.
M.SLEEP_GAP = 60

local deps -- set by M.init

--- deps = { ffiutil, UIManager, lfs, json (encode/decode), logger }
function M.init(d)
    deps = d
end

function M.busy()
    return M.job ~= nil
end

function M.name()
    return M.job and M.job.name
end

local function finish(job, res)
    M.job = nil
    local ok, err = pcall(job.on_done, res)
    if not ok and deps.logger then
        deps.logger.warn("tokindle: job callback failed:", err)
    end
end

local function heartbeat_time(path)
    if not path then
        return nil
    end
    local ok, t = pcall(deps.lfs.attributes, path, "modification")
    if ok and type(t) == "number" then
        return t
    end
end

local poll

poll = function()
    local job = M.job
    if not job then
        return
    end
    local ffiutil = deps.ffiutil
    local now = os.time()
    if now < job.started then
        job.started = now -- wall clock went back
    end
    -- Polls come every few seconds. A much longer gap means the device
    -- slept (the child was frozen too) or the UI was blocked: that time
    -- does not count, so a child is not killed on the first poll at wake.
    local gap = now - (job.last_poll or now)
    if gap > M.SLEEP_GAP then
        job.started = job.started + gap
        job.resumed_at = now
    end
    job.last_poll = now

    local done = ffiutil.isSubProcessDone(job.pid)
    if job.fd then
        local avail = 0
        if not done then
            local ok, n = pcall(ffiutil.getNonBlockingReadSize, job.fd)
            avail = (ok and n) or 0
        end
        if done or avail > 0 then
            -- the child writes once and then exits, so this does not block long
            local ok, data = pcall(ffiutil.readAllFromFD, job.fd)
            job.fd = nil
            if ok then
                job.data = data
            end
        end
    end

    if not done and not job.killed and job.on_poll then
        pcall(job.on_poll)
    end

    if not done and not job.killed then
        local last = math.max(job.started, job.resumed_at or 0)
        local hb = heartbeat_time(job.hb_path)
        if hb and hb > last and hb <= now + 60 then
            last = hb
        end
        if now - last > job.idle_timeout or now - job.started > job.hard_timeout then
            job.killed = "timeout"
            pcall(ffiutil.terminateSubProcess, job.pid)
        end
    end

    if done then
        if job.fd then
            pcall(ffiutil.readAllFromFD, job.fd)
            job.fd = nil
        end
        local res
        if job.killed then
            res = { status = job.killed == "timeout" and "transient" or "aborted",
                    error = job.killed == "timeout" and "timed out" or "stopped" }
        elseif job.data and job.data ~= "" then
            local ok, v = pcall(deps.json.decode, job.data)
            if ok and type(v) == "table" then
                res = v
            end
        end
        res = res or { status = "transient", error = "no result" }
        finish(job, res)
        return
    end
    deps.UIManager:scheduleIn(job.poll, poll)
end

--- Starts a job. opts = {
--   name, task (function -> table, runs in the child), on_done(res),
--   hb_path, idle_timeout (s), hard_timeout (s), poll (s),
--   on_poll() (optional, called in the UI process at each poll while running)
-- }
-- Returns true, or false and a reason.
function M.start(opts)
    if M.job then
        return false, "busy"
    end
    local ffiutil, json = deps.ffiutil, deps.json
    local task = opts.task
    local pid, fd = ffiutil.runInSubProcess(function(_, write_fd)
        local ok, res = pcall(task)
        if not ok or type(res) ~= "table" then
            res = { status = "transient", error = "task failed: " .. tostring(res) }
        end
        local eok, data = pcall(json.encode, res)
        if not eok or type(data) ~= "string" then
            data = '{"status":"transient","error":"encode failed"}'
        end
        ffiutil.writeToFD(write_fd, data, true)
    end, true)
    if not pid then
        return false, tostring(fd)
    end
    M.job = {
        name = opts.name,
        pid = pid,
        fd = fd,
        started = os.time(),
        last_poll = os.time(),
        hb_path = opts.hb_path,
        idle_timeout = opts.idle_timeout or 300,
        hard_timeout = opts.hard_timeout or 3 * 3600,
        poll = opts.poll or 2,
        on_done = opts.on_done,
        on_poll = opts.on_poll,
    }
    deps.UIManager:scheduleIn(M.job.poll, poll)
    return true
end

--- Stops the running job (its on_done still runs, with status "aborted").
function M.cancel(reason)
    local job = M.job
    if job and not job.killed then
        job.killed = reason or "aborted"
        pcall(deps.ffiutil.terminateSubProcess, job.pid)
        deps.UIManager:unschedule(poll)
        deps.UIManager:scheduleIn(1, poll)
    end
end

return M
