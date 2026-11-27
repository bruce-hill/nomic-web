-- Timers. A timer runs an action that rules define, later, in the game's sandbox. A timer
-- goes off once, or again and again, with the arguments that were given when it was
-- scheduled. Timers are events (see KERNEL_SHAPED in sandbox.lua). Scheduling a timer
-- makes ($action with $arguments was scheduled for $due every $interval) happen. The
-- rules define that event, and the event's handle is the timer's handle, like (Timer 3).
-- The kernel records ($timer went off at $time) each time a timer runs. Cancelling a
-- timer makes ($timer was cancelled) happen, and the rules define that event too. Times
-- are in milliseconds since 1970, like the history's times. Sandbox has the functions in
-- this file as methods (see sandbox.lua).
local Text = require("text")
local analysis = require("rule_analysis")
local for_log = require("errors").for_log

local timers = {}

local MIN_INTERVAL = 600       -- the fewest seconds between a timer's runs
local SCHEDULED, WENT_OFF, CANCELLED = "1 with 2 was scheduled for 3 every", "1 went off at", "1 was cancelled"

-- A length of time in seconds, converted to a whole number of milliseconds. Returns nil
-- if a timer can't wait that length of time.
local function milliseconds(length)
    if type(length) ~= "number" or length ~= length or length < 0 then return nil end
    return math.tointeger(math.floor(length * 1000 + 0.5))
end

-- Whether a timer can be scheduled now. The result is false while the rules run again
-- (see Game:rebuild), because the database already has the timers that the rules
-- scheduled. This function fails if timers can't be scheduled at all, or if `stub` isn't
-- a defined action. A new game's starting rules run without a time (see Sandbox.start),
-- so they can't schedule anything.
local function can_schedule(sandbox, stub)
    if not sandbox.now then error("Timers can only be scheduled while the game handles something.", 0) end
    if sandbox.setting_up then return false end
    if not sandbox.entry_number then error("Timers can only be scheduled while the game handles an entry.", 0) end
    local fn = rawget(sandbox.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(stub))
    if type(fn) ~= "function" then
        error("Only an action that's defined can be scheduled, and (" .. analysis.event_pattern(sandbox, stub)
            .. ") isn't.", 0)
    end
    return true
end

-- Schedule an action to run in `delay` seconds, and then every `interval` seconds if
-- `interval` is given. If `delay` is nil, the first run is in `interval` seconds. Return
-- the timer's handle, or nil while the rules run again (see can_schedule).
function timers.schedule(sandbox, stub, args, delay, interval)
    if delay == nil then delay = interval end
    if not can_schedule(sandbox, stub) then return nil end
    local wait = milliseconds(delay)
    if not wait then
        error("A timer's delay has to be a number of seconds, at least 0.", 0)
    end
    if interval ~= nil and (not milliseconds(interval) or interval < MIN_INTERVAL) then
        error("A timer can go off again at most once every 10 minutes.", 0)
    end
    return sandbox.fire(SCHEDULED, stub, args, sandbox.now + wait, interval and milliseconds(interval))
end

-- Schedule an action to run once, `delay` seconds after `start`. `start` is the handle of
-- a time that an event happened, like (Proposal 3), or a time in seconds since 1970.
-- Return the timer's handle, or nil while the rules run again (see can_schedule). A timer
-- for a time that has passed goes off with the next alarm.
function timers.schedule_after(sandbox, stub, args, delay, start)
    if not can_schedule(sandbox, stub) then return nil end
    local wait = milliseconds(delay)
    if not wait then error("A timer's delay has to be a number of seconds, at least 0.", 0) end
    local _, _, from = sandbox:occurrence(start)
    if not from then from = milliseconds(start) end
    if not from then
        error("A timer can only start from a time that an event happened, like (Proposal 3), or from a number of "
            .. "seconds since 1970.", 0)
    end
    return sandbox.fire(SCHEDULED, stub, args, from + wait, nil)
end

-- The timers that are still scheduled, with each one's handle and next due time (see
-- EventLog:pending). A repeating timer's next due time is the first time on its schedule
-- after its last run. The list is in the order of the due times, and then in the order
-- that the timers were scheduled. The list is empty if the rules don't define the
-- scheduling event. While the rules run again, no timer is scheduled.
function timers.pending(sandbox)
    if sandbox.setting_up or not sandbox.events[SCHEDULED] then return {} end
    local name = sandbox.event_names[SCHEDULED]
    local before, after = "(Event ", ")"
    if name then before, after = string.match("(" .. name.pattern .. ")", "^(.-)%$(.*)$") end
    local list = sandbox.event_log:pending(SCHEDULED, WENT_OFF, CANCELLED, before, after,
        function(id) return sandbox:person(id) end)
    for _, timer in ipairs(list) do
        timer.handle = sandbox:handle_of(SCHEDULED, timer.sequence, timer.ordinal)
        if timer.last and timer.interval then
            timer.next = timer.due + ((timer.last - timer.due) // timer.interval + 1) * timer.interval
        else
            timer.next = timer.due
        end
    end
    table.sort(list, function(a, b)
        if a.next ~= b.next then return a.next < b.next end
        return a.sequence < b.sequence
    end)
    return list
end

-- Whether a handle is a timer that's still scheduled
function timers.is_pending(sandbox, handle)
    for _, timer in ipairs(timers.pending(sandbox)) do
        if timer.handle == handle then return true end
    end
    return false
end

-- Cancel a timer that's still scheduled. Cancelling makes ($timer was cancelled) happen,
-- and the event's checks can stop it.
function timers.cancel(sandbox, handle)
    -- While the rules run again, cancelling does nothing, like scheduling
    if sandbox.setting_up then return end
    if not timers.is_pending(sandbox, handle) then error(tostring(handle) .. " isn't pending.", 0) end
    sandbox.fire(CANCELLED, handle)
end

-- When the next timer is due, or nil if none is scheduled
function timers.next_due(sandbox)
    local first = timers.pending(sandbox)[1]
    return first and first.next
end

-- Run every timer that's due by now once, in the order of their due times. Timers that
-- are due at the same time run in the order that they were scheduled. Each timer runs as
-- if at its own due time, and the events that the action makes happen have that time. A
-- repeating timer keeps its schedule: it's next due at the first of its times after now.
-- So a repeating timer that missed some runs, like while the server was down, runs once.
-- Each timer's run is atomic, like the actions after an event. If a timer's action fails,
-- the action's work is undone, and the other timers still run. Only the timers that
-- earlier entries scheduled run. A timer that a run schedules waits for the next alarm
-- entry, even if it's due now. So each timer runs at most once in an entry. A timer runs
-- the latest definition of its action, with no proposal and no request.
function timers.run(sandbox)
    local now, entry = sandbox.now, sandbox.entry_number
    local ran = {}
    while true do
        local next_timer
        for _, timer in ipairs(timers.pending(sandbox)) do
            if timer.next > now then break end
            if timer.entry < entry and not ran[timer.handle] then
                next_timer = timer
                break
            end
        end
        if not next_timer then break end
        ran[next_timer.handle] = true
        sandbox:record_own(WENT_OFF, next_timer.handle, now)
        sandbox.now = next_timer.next
        local fn = rawget(sandbox.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(next_timer.action))
        -- While the timer's action runs, no request is being said (see Sandbox:saying)
        local ok, err = pcall(sandbox.atomically, sandbox, function()
            if type(fn) ~= "function" then error("The action isn't defined anymore.", 0) end
            -- Each run reads its own copy of the arguments from the database, so the
            -- action's changes to its arguments don't affect the next run
            local args = type(next_timer.args) == "table" and next_timer.args or {}
            sandbox.timing = sandbox.timing + 1
            local done, problem = pcall(fn, table.unpack(args, 1, args.n or #args))
            sandbox.timing = sandbox.timing - 1
            if not done then error(problem, 0) end
        end)
        sandbox.now = now
        if not ok then
            if type(err) == "table" and err.limit then error(err, 0) end
            sandbox.effects.print("Doing (" .. analysis.event_pattern(sandbox, next_timer.action)
                .. ") on time failed: " .. for_log(err) .. "\n")
        end
    end
end

return timers
