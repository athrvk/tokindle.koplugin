-- SPDX-License-Identifier: AGPL-3.0-or-later
--[[--
Keeps the device awake while books are downloading (load review I1), with
KOReader's own mechanisms only, and only within strict bounds.

What it holds (all of it only delays IDLE sleep):
- Every device: UIManager:preventStandby() / allowStandby(), KOReader's
  counter for the light "standby" some Kobos use (frontend/ui/uimanager.lua).
- Not Kindle (Kobo and others): PluginShare.pause_auto_suspend. KOReader's
  AutoSuspend waits a full timeout again instead of suspending while it is
  set (plugins/autosuspend.koplugin/main.lua, AutoSuspend:_schedule). The
  KeepAlive plugin uses the same flag on Kobo and Cervantes.
- Kindle: never that flag. AutoSuspend:_schedule_kindle ignores it, and once
  the idle time passes the auto-suspend timeout it reschedules itself with a
  zero or negative delay, which UIManager runs again at once: a busy loop
  that freezes the UI (B wave 2 review C1). Instead, on a short tick, the
  plugin tells the live AutoSuspend instance that the user is active
  (AutoSuspend:onInputEvent, which only sets last_action_time). AutoSuspend
  then neither suspends nor loops, and keeps resetting powerd's t1 timer
  itself. The tick is under half the auto-suspend timeout (at most 60 s).
- Kindle: PowerD:resetT1Timeout() every 4 minutes as well. powerd's own idle
  timer (t1, about 10 minutes) would otherwise show the screensaver. It is
  the call AutoSuspend makes every 4 minutes while the user is active; the
  plugin makes it too because AutoSuspend may be off, and because
  AutoSuspend's t1 task stops for good once it sees the device charging
  (it is restarted only on resume). Same guards as AutoSuspend: skipped while
  KeepAlive is on, and while charging and not yet full.

On a charger (charging, not yet full) a Kindle is NOT held: neither
AutoSuspend nor this module resets t1 then (upstream: "causes problems when
charging"), so powerd shows the screensaver about 10 minutes after the last
touch and the plugin's onSuspend stops the download. The only known way to
hold there is KeepAlive's lipc `preventScreenSaver`, a powerd property that
outlives a crash; it is deliberately not used.

What it never does: it does not touch suspend requests. The power button,
the sleep cover and "Sleep" from the menu reach KOReader's Suspend event as
before; the plugin's onSuspend then releases the hold and stops the download.

Bounds: only when charging or the battery is at MIN_BATTERY % or more; at
most MAX_HOLD seconds per hold; released when the pull ends for any reason.
Nothing is written that outlives KOReader.

deps = {
  UIManager, PluginShare,
  powerd = function() -> powerd object or nil,
  autosuspend = function() -> live AutoSuspend instance or nil (optional),
  is_kindle = bool,
  logger (optional),
}
]]

local M = {}

M.T1_RESET = 4 * 60
M.MAX_HOLD = 20 * 60
M.MIN_BATTERY = 30
M.TICK = 60
M.MIN_TICK = 15

function M.new(deps)
    local self = { held = false }
    local set_pause = false
    local tick, cap
    local since_t1 = 0

    local function powerd()
        local ok, pd = pcall(deps.powerd)
        return ok and pd or nil
    end

    local function autosuspend()
        if type(deps.autosuspend) ~= "function" then
            return nil
        end
        local ok, as = pcall(deps.autosuspend)
        return ok and type(as) == "table" and as or nil
    end

    local function call(pd, name)
        local ok, v = pcall(function() return pd[name](pd) end)
        return ok and v == true
    end

    -- the battery gate: any charging counts
    local function charging(pd)
        return pd ~= nil and call(pd, "isCharging")
    end

    -- AutoSuspend's test for skipping the t1 reset: charging and not yet full
    local function charging_not_full(pd)
        return charging(pd) and not call(pd, "isCharged")
    end

    --- Whether the battery allows a hold now.
    function self.battery_ok()
        local pd = powerd()
        if not pd then
            return true
        end
        if charging(pd) then
            return true
        end
        local ok, cap_pct = pcall(function() return pd:getCapacity() end)
        if not ok or type(cap_pct) ~= "number" or cap_pct <= 0 then
            return true -- unknown: the other bounds still apply
        end
        return cap_pct >= M.MIN_BATTERY
    end

    local function reset_t1()
        if deps.PluginShare.keepalive then
            return
        end
        local pd = powerd()
        if not pd or type(pd.resetT1Timeout) ~= "function" or charging_not_full(pd) then
            return
        end
        pcall(pd.resetT1Timeout, pd)
    end

    -- Kindle: tell AutoSuspend the user is active. Returns the next tick.
    local function poke()
        local as = autosuspend()
        local t
        if as then
            if type(as.onInputEvent) == "function" then
                pcall(as.onInputEvent, as)
            end
            t = tonumber(as.auto_suspend_timeout_seconds)
        end
        if t and t > 0 then
            return math.max(M.MIN_TICK, math.min(M.TICK, math.floor(t / 2)))
        end
        return M.TICK
    end

    function self.release()
        if not self.held then
            return
        end
        self.held = false
        pcall(deps.UIManager.allowStandby, deps.UIManager)
        local ps = deps.PluginShare
        -- KeepAlive switched on during the hold owns the flag now
        if set_pause and ps.pause_auto_suspend and not ps.keepalive then
            ps.pause_auto_suspend = false
        end
        set_pause = false
        if tick then
            pcall(deps.UIManager.unschedule, deps.UIManager, tick)
        end
        if cap then
            pcall(deps.UIManager.unschedule, deps.UIManager, cap)
        end
        tick, cap = nil, nil
    end

    --- Starts a hold. Returns true when held (or already held).
    function self.hold()
        if self.held then
            return true
        end
        if not self.battery_ok() then
            return false
        end
        self.held = true
        deps.UIManager:preventStandby()
        local ps = deps.PluginShare
        if deps.is_kindle then
            -- the user may already be near the auto-suspend timeout
            local delay = poke()
            reset_t1()
            since_t1 = 0
            tick = function()
                if not self.held then
                    return
                end
                local d = poke()
                since_t1 = since_t1 + delay
                if since_t1 >= M.T1_RESET then
                    reset_t1()
                    since_t1 = 0
                end
                delay = d
                deps.UIManager:scheduleIn(delay, tick)
            end
            deps.UIManager:scheduleIn(delay, tick)
        elseif not ps.pause_auto_suspend then
            ps.pause_auto_suspend = true
            set_pause = true
        end
        cap = function()
            if deps.logger then
                deps.logger.info("tokindle: keep-awake limit reached; the device may sleep now")
            end
            self.release()
        end
        deps.UIManager:scheduleIn(M.MAX_HOLD, cap)
        return true
    end

    return self
end

return M
