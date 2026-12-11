local T = _G.T
local awake = require("tokindle/awake")

local function env(opts)
    opts = opts or {}
    local e = { prevent = 0, scheduled = {}, t1 = 0, ps = opts.ps or {} }
    e.ui = {
        preventStandby = function() e.prevent = e.prevent + 1 end,
        allowStandby = function()
            assert(e.prevent > 0, "allow without prevent")
            e.prevent = e.prevent - 1
        end,
        scheduleIn = function(_, s, f) e.scheduled[#e.scheduled + 1] = { s = s, f = f } end,
        unschedule = function(_, f)
            for i = #e.scheduled, 1, -1 do
                if e.scheduled[i].f == f then table.remove(e.scheduled, i) end
            end
        end,
    }
    e.pd = {
        cap = opts.cap or 80,
        charging = opts.charging or false,
        charged = opts.charged or false,
        getCapacity = function(self) return self.cap end,
        isCharging = function(self) return self.charging end,
        isCharged = function(self) return self.charged end,
        resetT1Timeout = function() e.t1 = e.t1 + 1 end,
    }
    e.as = opts.as
    e.a = awake.new({
        UIManager = e.ui, PluginShare = e.ps,
        powerd = function() return e.pd end,
        autosuspend = function() return e.as end,
        is_kindle = opts.kindle ~= false,
    })
    return e
end

local function take(e, s)
    for i, x in ipairs(e.scheduled) do
        if x.s == s then return table.remove(e.scheduled, i) end
    end
end

T.describe("awake (keep the device up while downloading)", function()
    T.it("Kindle: holds without the pause flag and releases everything", function()
        local e = env()
        T.ok(e.a.hold())
        T.eq(e.prevent, 1)
        T.eq(e.ps.pause_auto_suspend, nil, "never the flag on Kindle (review C1)")
        T.eq(e.t1, 1, "Kindle t1 reset at once")
        T.ok(e.a.hold(), "a second hold is a no-op")
        T.eq(e.prevent, 1)
        e.a.release()
        T.eq(e.prevent, 0)
        T.eq(e.ps.pause_auto_suspend, nil)
        T.eq(#e.scheduled, 0, "timers gone")
        e.a.release()
        T.eq(e.prevent, 0, "release is idempotent")
    end)
    T.it("other devices: sets the pause flag and clears it again", function()
        local e = env({ kindle = false })
        T.ok(e.a.hold())
        T.eq(e.ps.pause_auto_suspend, true)
        T.eq(e.t1, 0)
        T.eq(take(e, awake.TICK), nil, "no Kindle tick")
        e.a.release()
        T.eq(e.ps.pause_auto_suspend, false)
        T.eq(#e.scheduled, 0)
    end)
    T.it("Kindle: tells AutoSuspend the user is active on every tick", function()
        local as = { auto_suspend_timeout_seconds = 480, pokes = 0 }
        function as:onInputEvent() self.pokes = self.pokes + 1 end
        local e = env({ as = as })
        e.a.hold()
        T.eq(as.pokes, 1, "at hold start")
        take(e, awake.TICK).f()
        T.eq(as.pokes, 2)
        T.ok(take(e, awake.TICK), "re-armed")
    end)
    T.it("the tick stays under half the auto-suspend timeout", function()
        local as = { auto_suspend_timeout_seconds = 60, onInputEvent = function() end }
        local e = env({ as = as })
        e.a.hold()
        T.ok(take(e, 30), "60 s timeout: 30 s tick")
        as.auto_suspend_timeout_seconds = 20
        local e2 = env({ as = as })
        e2.a.hold()
        T.ok(take(e2, awake.MIN_TICK), "never below the minimum tick")
    end)
    T.it("Kindle: resets t1 every 4 minutes of ticks", function()
        local e = env()
        e.a.hold()
        for _ = 1, 3 do take(e, awake.TICK).f() end
        T.eq(e.t1, 1)
        take(e, awake.TICK).f()
        T.eq(e.t1, 2, "after 240 s")
    end)
    T.it("no t1 reset while KeepAlive is on or charging and not full; none on other devices", function()
        local e = env({ ps = { keepalive = true } })
        e.a.hold()
        T.eq(e.t1, 0)
        local c = env({ charging = true })
        c.a.hold()
        T.eq(c.t1, 0)
        local full = env({ charging = true, charged = true })
        full.a.hold()
        T.eq(full.t1, 1, "full on the charger behaves like AutoSuspend: reset")
        local k = env({ kindle = false })
        k.a.hold()
        T.eq(k.t1, 0)
    end)
    T.it("never holds below 30 % unless charging", function()
        local low = env({ cap = 29 })
        T.no(low.a.hold())
        T.eq(low.prevent, 0)
        T.eq(low.ps.pause_auto_suspend, nil)
        T.ok(env({ cap = 10, charging = true }).a.hold())
        T.ok(env({ cap = 30 }).a.hold())
    end)
    T.it("is released by the hard cap", function()
        local e = env({ kindle = false })
        e.a.hold()
        take(e, awake.MAX_HOLD).f()
        T.no(e.a.held)
        T.eq(e.prevent, 0)
        T.eq(e.ps.pause_auto_suspend, false)
    end)
    T.it("leaves a pause it did not set alone, and one KeepAlive took over", function()
        local e = env({ kindle = false, ps = { pause_auto_suspend = true } })
        e.a.hold()
        e.a.release()
        T.eq(e.ps.pause_auto_suspend, true)
        local k = env({ kindle = false })
        k.a.hold()
        k.ps.keepalive = true
        k.a.release()
        T.eq(k.ps.pause_auto_suspend, true)
    end)
end)

-- A model of KOReader v2026.07.1 on a Kindle, to keep review C1 from coming
-- back. AutoSuspend:_schedule and :_schedule_kindle are transcribed from
-- plugins/autosuspend.koplugin/main.lua (lines 55-163; shutdown and standby
-- left out, they are off on a Kindle). The fake UIManager keeps one cached
-- `now` per frame and runs again, in the same frame, every task already due,
-- as UIManager:_checkTasks does; a task scheduled with a delay of 0 or less
-- therefore runs again at once. FRAME_CAP stands in for "frozen".
local FRAME_CAP = 1000

local function kindle(opts)
    local s = { now = 1000, tasks = {}, prevent = 0, suspended_at = nil, looped = false,
                t1_at = 1000, saver_at = nil, kindle_runs = 0, max_frame = 0, ps = {} }
    local pd = {
        isCharging = function() return opts.charging == true end,
        isCharged = function() return false end,
        getCapacity = function() return 80 end,
        resetT1Timeout = function() s.t1_at = s.now end,
    }
    local UI = {}
    function UI.getElapsedTimeSinceBoot() return s.now end
    function UI:scheduleIn(d, f) s.tasks[#s.tasks + 1] = { at = s.now + d, f = f } end
    function UI:unschedule(f)
        for i = #s.tasks, 1, -1 do
            if s.tasks[i].f == f then table.remove(s.tasks, i) end
        end
    end
    function UI:preventStandby() s.prevent = s.prevent + 1 end
    function UI:allowStandby() s.prevent = s.prevent - 1 end
    function UI:suspend() s.suspended_at = s.suspended_at or s.now end

    local T_SUSP = opts.timeout
    local as = { auto_suspend_timeout_seconds = T_SUSP, last_action_time = s.now, last_t1_reset_time = 0 }
    function as:_schedule()
        local delay
        if s.ps.pause_auto_suspend or (pd:isCharging() and not pd:isCharged()) then
            delay = T_SUSP
        else
            delay = T_SUSP - (UI.getElapsedTimeSinceBoot() - self.last_action_time)
        end
        if delay <= 0 then
            UI:suspend()
        else
            UI:scheduleIn(delay, self.task)
        end
    end
    function as:_schedule_kindle()
        s.kindle_runs = s.kindle_runs + 1
        if s.ps.keepalive then return end
        if pd:isCharging() and not pd:isCharged() then return end
        local now = UI.getElapsedTimeSinceBoot()
        local r = 240 - (now - self.last_t1_reset_time)
        local sd = T_SUSP - (now - self.last_action_time)
        if sd > 0 and r <= 0 then
            pd:resetT1Timeout()
            self.last_t1_reset_time = now
            UI:scheduleIn(240, self.kindle_task)
        else
            UI:scheduleIn(r, self.kindle_task)
        end
    end
    function as:onInputEvent() self.last_action_time = UI.getElapsedTimeSinceBoot() end
    as.task = function() as:_schedule() end
    as.kindle_task = function() as:_schedule_kindle() end
    as:_schedule()
    as:_schedule_kindle()

    s.as = as
    s.a = awake.new({
        UIManager = UI, PluginShare = s.ps,
        powerd = function() return pd end,
        autosuspend = function() return as end,
        is_kindle = true,
    })

    local function due()
        local best
        for i, t in ipairs(s.tasks) do
            if t.at <= s.now and (not best or t.at < s.tasks[best].at) then best = i end
        end
        return best
    end
    local function frame()
        local n = 0
        local i = due()
        while i do
            local t = table.remove(s.tasks, i)
            t.f()
            n = n + 1
            if n >= FRAME_CAP then
                s.looped = true
                break
            end
            i = due()
        end
        if n > s.max_frame then s.max_frame = n end
    end
    -- powerd: the screensaver comes about 600 s after the last t1 reset
    local function saver()
        if not s.saver_at and s.now - s.t1_at >= 600 then s.saver_at = s.t1_at + 600 end
    end
    function s.run_until(t_end)
        while not s.looped and not s.suspended_at and not s.saver_at do
            frame()
            if s.looped then return end
            local nxt
            for _, t in ipairs(s.tasks) do
                if not nxt or t.at < nxt then nxt = t.at end
            end
            -- no task due before powerd's own deadline: powerd wins
            local deadline = math.min(t_end, s.t1_at + 600)
            if not nxt or nxt > deadline then
                s.now = deadline
                saver()
                frame()
                return
            end
            s.now = math.max(s.now, nxt)
            saver()
        end
    end
    return s
end

T.describe("awake against a model of KOReader's AutoSuspend on a Kindle (review C1)", function()
    T.it("control: the model reproduces C1 when the pause flag is set on a Kindle", function()
        local s = kindle({ timeout = 480 })
        s.ps.pause_auto_suspend = true -- what the plugin used to do
        s.run_until(1000 + 1100)
        T.ok(s.looped, "AutoSuspend's t1 task busy-loops")
    end)
    for _, timeout in ipairs({ 480, 900, 60 }) do
        T.it("a hold keeps the device up without a loop (auto-suspend " .. timeout .. " s)", function()
            local s = kindle({ timeout = timeout })
            T.ok(s.a.hold())
            s.run_until(1000 + awake.MAX_HOLD - 1)
            T.no(s.looped, "no busy loop")
            T.ok(s.max_frame <= 3, "a few tasks per frame at most, got " .. s.max_frame)
            T.eq(s.suspended_at, nil, "AutoSuspend did not suspend")
            T.eq(s.saver_at, nil, "powerd's t1 never ran out")
            T.ok(s.kindle_runs <= math.ceil(awake.MAX_HOLD / 240) + 2, "t1 task ran " .. s.kindle_runs .. " times")
        end)
    end
    T.it("after the cap, AutoSuspend suspends within one timeout", function()
        local s = kindle({ timeout = 480 })
        s.a.hold()
        s.run_until(1000 + awake.MAX_HOLD + 480 + 60)
        T.no(s.a.held)
        T.no(s.looped)
        T.ok(s.suspended_at, "suspended")
        T.ok(s.suspended_at <= 1000 + awake.MAX_HOLD + 480, "at " .. tostring(s.suspended_at))
        T.eq(s.prevent, 0)
    end)
    T.it("on a charger (not full) a Kindle is not held: powerd's screensaver ends it (documented limit)", function()
        local s = kindle({ timeout = 480, charging = true })
        T.ok(s.a.hold())
        s.run_until(1000 + awake.MAX_HOLD)
        T.no(s.looped)
        T.ok(s.saver_at and s.saver_at <= 1000 + 600, "screensaver at about 10 min")
    end)
end)
