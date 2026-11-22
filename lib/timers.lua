-- Timers. A timer runs an action that rules define, later, in the game's sandbox. A timer
-- goes off once, or again and again, with the arguments that were given when it was
-- scheduled. The timer format is {action, args, due, interval, number}. `action` is the
-- action's stub. `due` is the time that the timer next goes off. `interval` is the time
-- between its runs, or nil for a timer that goes off once. `number` counts the timers in
-- the order that they were scheduled. The timers are part of the game's data, in
-- sandbox.timers. Sandbox has the functions in this file as methods (see sandbox.lua).
local Text = require("text")
local analysis = require("rule_analysis")
local describe = require("errors").describe

local timers = {}

local MIN_INTERVAL = 60        -- the fewest seconds between a timer's runs
local MAX_TIMER_RUNS = 1000   -- timer runs in one alarm entry
local MISSED_AFTER = 600000   -- milliseconds that a timer can fall behind before it skips ahead

-- A length of time in seconds, converted to a whole number of milliseconds. Returns nil
-- if a timer can't wait that length of time.
local function milliseconds(length)
    if type(length) ~= "number" or length ~= length or length < 0 then return nil end
    return math.tointeger(math.floor(length * 1000 + 0.5))
end

-- Schedule an action to run in `delay` seconds, and then every `interval` seconds if
-- `interval` is given. If `delay` is nil, the first run is in `interval` seconds. Timers
-- keep their times in milliseconds, like the history.
function timers.schedule(sandbox, stub, args, delay, interval)
    if delay == nil then delay = interval end
    if not sandbox.now then error("Timers can only be scheduled while the game handles something.", 0) end
    local fn = rawget(sandbox.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(stub))
    if type(fn) ~= "function" then
        error("Only an action that's defined can be scheduled, and (" .. analysis.event_pattern(sandbox, stub)
            .. ") isn't.", 0)
    end
    local wait = milliseconds(delay)
    if not wait then
        error("A timer's delay has to be a number of seconds, at least 0.", 0)
    end
    if interval ~= nil and (not milliseconds(interval) or interval < MIN_INTERVAL) then
        error("A timer can go off again at most once a minute.", 0)
    end
    sandbox.timer_count = sandbox.timer_count + 1
    sandbox.timers[#sandbox.timers + 1] = {action=stub, args=args, due=sandbox.now + wait,
        interval=interval and milliseconds(interval), number=sandbox.timer_count}
end

-- Cancel every timer that runs an action
function timers.cancel(sandbox, stub)
    for i = #sandbox.timers, 1, -1 do
        if sandbox.timers[i].action == stub then table.remove(sandbox.timers, i) end
    end
end

-- When the next timer is due, or nil if none is scheduled
function timers.next_due(sandbox)
    local due
    for _, timer in ipairs(sandbox.timers) do
        if not due or timer.due < due then due = timer.due end
    end
    return due
end

-- Run every timer that's due by now, in the order of their due times. Timers that are
-- due at the same time run in the order that they were scheduled. Each timer runs as if
-- at its own due time, and the action reads that time as (now). A repeating timer is next
-- due one interval after its last due time, so a timer that's a little behind catches up.
-- A timer can fall more than MISSED_AFTER (ten minutes) behind, like when the server was
-- down. Such a timer runs once, and then it's due one interval after now. Each timer's run
-- is atomic, like the actions after an event. If a timer's action fails, the action's
-- work is undone, and the other timers still run.
function timers.run(sandbox)
    local now = sandbox.now
    local ids = sandbox.people.ids
    -- A copy of some data. The copy keeps people as they are, and it shares tables in the
    -- same way as the original.
    local function copy(value, copies)
        if type(value) ~= "table" or ids[value] then return value end
        if copies[value] then return copies[value] end
        local result = {}
        copies[value] = result
        for k, v in next, value do result[copy(k, copies)] = copy(v, copies) end
        return result
    end
    for _ = 1, MAX_TIMER_RUNS do
        local next_timer, index
        for i, timer in ipairs(sandbox.timers) do
            if timer.due <= now and (not next_timer or timer.due < next_timer.due
                    or (timer.due == next_timer.due and timer.number < next_timer.number)) then
                next_timer, index = timer, i
            end
        end
        if not next_timer then break end
        local due = next_timer.due
        if next_timer.interval then
            next_timer.due = due + next_timer.interval
            if next_timer.due <= now - MISSED_AFTER then next_timer.due = now + next_timer.interval end
        else
            table.remove(sandbox.timers, index)
        end
        sandbox.now = due
        local fn = rawget(sandbox.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(next_timer.action))
        local ok, err = pcall(sandbox.atomically, sandbox, function()
            if type(fn) ~= "function" then error("The action isn't defined anymore.", 0) end
            -- A copy, so that the action's changes to its arguments don't affect the next run
            local args = copy(next_timer.args, {})
            fn(table.unpack(args, 1, args.n))
        end)
        sandbox.now = now
        if not ok then
            if type(err) == "table" and err.limit then error(err, 0) end
            sandbox.effects.print("Doing (" .. analysis.event_pattern(sandbox, next_timer.action)
                .. ") on time failed: " .. describe(err) .. "\n")
        end
    end
end

return timers
