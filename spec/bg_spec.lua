local T = _G.T
local H = require("support/helpers")
local bg = require("tokindle/bg")

local clock = 1000
local real_time = os.time

--- Fake KOReader pieces. The "child" runs at once inside runInSubProcess;
-- `done` controls what isSubProcessDone reports.
local function setup(opts)
    opts = opts or {}
    local env = { scheduled = {}, killed = 0, done = opts.done ~= false, pipes = {}, hb = nil, warns = 0 }
    local ffiutil = {
        runInSubProcess = function(fn)
            local fd = #env.pipes + 1
            env.pipes[fd] = ""
            fn(4242, fd)
            return 4242, fd
        end,
        writeToFD = function(fd, data) env.pipes[fd] = env.pipes[fd] .. data return true end,
        isSubProcessDone = function() return env.done end,
        getNonBlockingReadSize = function(fd) return #(env.pipes[fd] or "") end,
        readAllFromFD = function(fd) local d = env.pipes[fd]; env.pipes[fd] = nil; return d end,
        terminateSubProcess = function() env.killed = env.killed + 1; env.done = true end,
    }
    local UIManager = {
        scheduleIn = function(_, s, f) env.scheduled[#env.scheduled + 1] = { s = s, f = f } end,
        unschedule = function(_, f)
            for i = #env.scheduled, 1, -1 do
                if env.scheduled[i].f == f then table.remove(env.scheduled, i) end
            end
        end,
    }
    local lfs = { attributes = function() return env.hb end }
    bg.job = nil
    bg.init({ ffiutil = ffiutil, UIManager = UIManager, lfs = lfs, json = H.json,
              logger = { warn = function() env.warns = env.warns + 1 end } })
    return env
end

local function run_scheduled(env)
    local s = table.remove(env.scheduled, 1)
    if s then s.f() end
    return s
end

local function with_clock(fn)
    os.time = function() return clock end -- luacheck: ignore
    local ok, err = pcall(fn)
    os.time = real_time -- luacheck: ignore
    if not ok then error(err, 0) end
end

--- Moves the clock in steps of 30 s (polls keep coming while awake);
-- with `hb`, the child touches its heartbeat at every step.
local function advance(env, secs, hb)
    while secs > 0 do
        local step = math.min(30, secs)
        clock = clock + step
        secs = secs - step
        if hb then env.hb = clock end
        run_scheduled(env)
    end
end

T.describe("bg", function()
    T.it("runs the task, decodes the result and calls on_done", function()
        with_clock(function()
            local env = setup()
            local got
            T.ok(bg.start({ name = "x", task = function() return { status = "ok", n = 3 } end,
                on_done = function(r) got = r end }))
            T.ok(bg.busy())
            run_scheduled(env)
            T.eq(got.status, "ok")
            T.eq(got.n, 3)
            T.no(bg.busy())
        end)
    end)

    T.it("one job at a time", function()
        with_clock(function()
            setup({ done = false })
            T.ok(bg.start({ task = function() return {} end, on_done = function() end }))
            local ok, why = bg.start({ task = function() return {} end, on_done = function() end })
            T.no(ok)
            T.eq(why, "busy")
        end)
    end)

    T.it("a task that raises gives a transient result, not a crash", function()
        with_clock(function()
            local env = setup()
            local got
            bg.start({ task = function() error("boom") end, on_done = function(r) got = r end })
            run_scheduled(env)
            T.eq(got.status, "transient")
            T.ok(got.error:find("boom"))
        end)
    end)

    T.it("an on_done that raises is logged, and the job slot is freed", function()
        with_clock(function()
            local env = setup()
            bg.start({ task = function() return {} end, on_done = function() error("ui bug") end })
            run_scheduled(env)
            T.eq(env.warns, 1)
            T.no(bg.busy())
        end)
    end)

    T.it("keeps polling while the child runs", function()
        with_clock(function()
            local env = setup({ done = false })
            local got
            bg.start({ task = function() return { status = "ok" } end, on_done = function(r) got = r end,
                idle_timeout = 300, poll = 2 })
            env.pipes[1] = "" -- nothing written yet
            run_scheduled(env)
            T.eq(got, nil)
            T.eq(#env.scheduled, 1)
            T.eq(env.scheduled[1].s, 2)
        end)
    end)

    T.it("on_poll runs while the child runs, never after it ended, and may raise", function()
        with_clock(function()
            local env = setup({ done = false })
            local polls = 0
            bg.start({ task = function() return { status = "ok" } end, on_done = function() end,
                on_poll = function() polls = polls + 1 error("boom") end, idle_timeout = 300, poll = 2 })
            env.pipes[1] = ""
            run_scheduled(env)
            T.eq(polls, 1)
            env.done = true
            env.pipes[1] = '{"status":"ok"}'
            run_scheduled(env)
            T.eq(polls, 1)
            T.eq(bg.busy(), false)
        end)
    end)

    T.it("watchdog: kills a child with no heartbeat for idle_timeout", function()
        with_clock(function()
            local env = setup({ done = false })
            local got
            bg.start({ task = function() return {} end, on_done = function(r) got = r end,
                hb_path = "/hb", idle_timeout = 300 })
            env.pipes[1] = ""
            advance(env, 200)
            T.eq(env.killed, 0)
            env.hb = clock - 10 -- fresh heartbeat
            advance(env, 270)
            T.eq(env.killed, 0, "heartbeat 280 s old")
            advance(env, 150) -- heartbeat now 430 s old
            T.eq(env.killed, 1)
            T.eq(got.status, "transient")
            T.eq(got.error, "timed out")
            T.no(bg.busy())
        end)
    end)

    T.it("watchdog: hard timeout even with a heartbeat", function()
        with_clock(function()
            local env = setup({ done = false })
            bg.start({ task = function() return {} end, on_done = function() end,
                hb_path = "/hb", idle_timeout = 300, hard_timeout = 1000 })
            env.pipes[1] = ""
            advance(env, 990, true)
            T.eq(env.killed, 0)
            advance(env, 30, true)
            T.eq(env.killed, 1)
        end)
    end)

    T.it("watchdog: time the device slept does not count (no kill at wake)", function()
        with_clock(function()
            local env = setup({ done = false })
            bg.start({ task = function() return {} end, on_done = function() end,
                hb_path = "/hb", idle_timeout = 120, hard_timeout = 900, poll = 1 })
            env.pipes[1] = ""
            clock = clock + 1
            env.hb = clock
            run_scheduled(env)
            -- asleep for an hour: the child was frozen, its heartbeat is old
            clock = clock + 3600
            run_scheduled(env)
            T.eq(env.killed, 0, "not killed on the first poll after wake")
            -- but a child that makes no progress after wake is still stopped
            for _ = 1, 4 do
                clock = clock + 30
                run_scheduled(env)
            end
            T.eq(env.killed, 0, "120 s after wake")
            clock = clock + 30
            run_scheduled(env)
            T.eq(env.killed, 1)
        end)
    end)

    T.it("watchdog: the hard timeout counts awake time only", function()
        with_clock(function()
            local env = setup({ done = false })
            bg.start({ task = function() return {} end, on_done = function() end,
                hb_path = "/hb", idle_timeout = 1000, hard_timeout = 900, poll = 1 })
            env.pipes[1] = ""
            clock = clock + 1
            run_scheduled(env)
            clock = clock + 5000 -- slept
            env.hb = clock
            run_scheduled(env)
            T.eq(env.killed, 0)
            for _ = 1, 30 do
                clock = clock + 29
                env.hb = clock
                run_scheduled(env)
            end
            T.eq(env.killed, 0, "871 s awake")
            clock = clock + 30
            env.hb = clock
            run_scheduled(env)
            T.eq(env.killed, 1, "past 900 s awake")
        end)
    end)

    T.it("cancel stops the child and reports aborted", function()
        with_clock(function()
            local env = setup({ done = false })
            local got
            bg.start({ task = function() return {} end, on_done = function(r) got = r end })
            env.pipes[1] = ""
            bg.cancel("aborted")
            T.eq(env.killed, 1)
            run_scheduled(env)
            T.eq(got.status, "aborted")
        end)
    end)

    T.it("garbage on the pipe gives a transient result", function()
        with_clock(function()
            local env = setup()
            local got
            bg.start({ task = function() return {} end, on_done = function(r) got = r end })
            env.pipes[1] = "not json"
            run_scheduled(env)
            T.eq(got.status, "transient")
        end)
    end)
end)
