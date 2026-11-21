-- Timers: an action (which rules define) that the game's sandbox does later, once or again
-- and again, with arguments that were given when it was scheduled. Each one is
-- {action=its stub, args, due (the time it's next done), interval (or nil, if it's done
-- once), number (in the order they were scheduled)}. They're part of the game's data, in
-- sandbox.timers. Sandbox has these functions as methods (see sandbox.lua).
local Text = require("text")
local analysis = require("rule_analysis")
local describe = require("errors").describe

local timers = {}

local MIN_INTERVAL = 60        -- seconds between the times a timer is done, at least
local MAX_TIMER_RUNS = 1000   -- times timers can be done in one alarm entry
local MISSED_AFTER = 600000   -- milliseconds after which a timer that's behind skips ahead

-- A length of time in seconds, as a whole number of milliseconds, or nil if it isn't a
-- length of time that a timer can wait
local function milliseconds(length)
    if type(length) ~= "number" or length ~= length or length < 0 then return nil end
    return math.tointeger(math.floor(length * 1000 + 0.5))
end

-- Schedule an action to be done in `delay` seconds (or, if it's nil, in `interval`
-- seconds), and then every `interval` seconds if that's given. Timers keep their times in
-- milliseconds, like the history.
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
        error("How long to wait before a timer goes off has to be a number of seconds, at least 0.", 0)
    end
    if interval ~= nil and (not milliseconds(interval) or interval < MIN_INTERVAL) then
        error("A timer can go off again at most once a minute.", 0)
    end
    sandbox.timer_count = sandbox.timer_count + 1
    sandbox.timers[#sandbox.timers + 1] = {action=stub, args=args, due=sandbox.now + wait,
        interval=interval and milliseconds(interval), number=sandbox.timer_count}
end

-- Cancel every timer that does an action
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

-- Do every timer that's due by now, in order of when they're due (and then of when they
-- were scheduled), as if each was done at its own time, which it reads as (now). A timer
-- that goes off again is due its interval later, so one that's a little behind catches
-- up. One that's more than MISSED_AFTER (ten minutes) behind, like after the server was
-- down, is done once, and then it's due its interval after now. Each one does all it does or, if it
-- fails, nothing, like what's done after an event, and the others are still done.
function timers.run(sandbox)
    local now = sandbox.now
    local ids = sandbox.people.ids
    -- A copy of some data, with people as they are, which shares tables like it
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
            if type(fn) ~= "function" then error("It isn't defined any more.", 0) end
            -- A copy, so what the action does to its arguments isn't done to the next time's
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
