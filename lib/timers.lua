-- Timers. A timer runs an action that rules define, later, in the game's sandbox. A timer
-- goes off once, or again and again, with the arguments that were given when it was
-- scheduled. The game's database keeps the timers (see timer_log.lua). Sandbox has the
-- functions in this file as methods (see sandbox.lua).
local Text = require("text")
local analysis = require("rule_analysis")
local for_log = require("errors").for_log

local timers = {}

local MIN_INTERVAL = 600       -- the fewest seconds between a timer's runs

-- A length of time in seconds, converted to a whole number of milliseconds. Returns nil
-- if a timer can't wait that length of time.
local function milliseconds(length)
    if type(length) ~= "number" or length ~= length or length < 0 then return nil end
    return math.tointeger(math.floor(length * 1000 + 0.5))
end

-- Schedule an action to run in `delay` seconds, and then every `interval` seconds if
-- `interval` is given. If `delay` is nil, the first run is in `interval` seconds. Timers
-- keep their times in milliseconds, like the history. While the rules run again (see
-- Game:rebuild), scheduling does nothing, because the database already has the timers
-- that the rules scheduled. A new game's starting rules run without a time (see
-- Sandbox.start), so they can't schedule anything.
function timers.schedule(sandbox, stub, args, delay, interval)
    if delay == nil then delay = interval end
    if not sandbox.now then error("Timers can only be scheduled while the game handles something.", 0) end
    if sandbox.setting_up then return end
    if not sandbox.entry_number then error("Timers can only be scheduled while the game handles an entry.", 0) end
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
        error("A timer can go off again at most once every 10 minutes.", 0)
    end
    -- The database keeps a copy of the arguments, so they have to be data
    local ids = sandbox.people.ids
    local function id_of(value) return ids[value] end
    local name = "what (" .. analysis.event_pattern(sandbox, stub) .. ") was scheduled with"
    sandbox.event_log.timers:add(sandbox.entry_number, stub, args, id_of, name, sandbox.now + wait,
        interval and milliseconds(interval))
end

-- Cancel every timer that runs an action. While the rules run again, cancelling does
-- nothing, like scheduling.
function timers.cancel(sandbox, stub)
    if sandbox.setting_up then return end
    if not sandbox.entry_number then error("Timers can only be cancelled while the game handles an entry.", 0) end
    sandbox.event_log.timers:cancel(stub, sandbox.entry_number)
end

-- When the next timer is due, or nil if none is scheduled
function timers.next_due(sandbox)
    return sandbox.event_log.timers:next_due()
end

-- Run every timer that's due by now once, in the order of their due times. Timers that
-- are due at the same time run in the order that they were scheduled. Each timer runs as
-- if at its own due time, and the action reads that time as (now). A repeating timer
-- keeps its schedule: it's next due at the first of its times after now. So a repeating
-- timer that missed some runs, like while the server was down, runs once. Each timer's
-- run is atomic, like the actions after an event. If a timer's action fails, the action's
-- work is undone, and the other timers still run. Only the timers that earlier entries
-- scheduled run. A timer that a run schedules waits for the next alarm entry, even if it's
-- due now. So each timer runs at most once in an entry.
function timers.run(sandbox)
    local now, entry, log = sandbox.now, sandbox.entry_number, sandbox.event_log.timers
    local function person(id) return sandbox:person(id) end
    while true do
        local next_timer = log:next(entry, now, person)
        if not next_timer then break end
        local due = next_timer.due
        if next_timer.interval then
            local runs = (now - due) // next_timer.interval + 1
            log:set_next_due(next_timer.number, entry, due + runs * next_timer.interval)
        else
            log:finish(next_timer.number, entry)
        end
        sandbox.now = due
        local fn = rawget(sandbox.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(next_timer.action))
        -- While the timer's action runs, no request is being said (see Sandbox:saying)
        local ok, err = pcall(sandbox.atomically, sandbox, function()
            if type(fn) ~= "function" then error("The action isn't defined anymore.", 0) end
            -- Each run reads its own copy of the arguments from the database, so the
            -- action's changes to its arguments don't affect the next run
            local args = next_timer.args
            sandbox.timing = sandbox.timing + 1
            local done, problem = pcall(fn, table.unpack(args, 1, args.n))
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
