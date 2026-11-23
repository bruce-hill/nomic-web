-- Trying some code in the game, like a proposal's code, to find the problem with it.
local Sandbox = require("sandbox")
local analysis = require("rule_analysis")
local Limits = require("nomsu_limits")
local Text = require("text")

local SILENT, LIVE_LIMITS = Sandbox.SILENT, Sandbox.LIVE_LIMITS
local errors = require("errors")
local short, describe = errors.short, errors.describe

local MAX_CHECK_TRIES = 32    -- the most uses of (try enacting) in one check of the game
local CHECK = Text.as_lua_id("check the game")

local tried
local function ignore() end

-- Try some code without checking the game, like the code of a hypothetical proposal in a
-- check. Return the problem, or nil. If the code works, this function keeps the code's
-- needs for Sandbox:needs_of, like a trial that checks the game.
local function tried_in_check(sandbox, code, log)
    local key = sandbox:state_key()
    local result = Limits.run_unlimited(tried, sandbox, code, false, log)
    if result[1] then return result[1] end
    sandbox.needs_kept = {code=code, key=key, enactment=result.enactment}
end

-- The problem that the rules' check of the game finds, or nil. The rules check the game
-- with (check the game), if the rules define it (see KERNEL.md). The check can try code,
-- like the code of a hypothetical proposal. Those trials don't check the game again. The
-- game is only checked while the game handles an entry, because a hypothetical request
-- needs an entry's time and number.
local function check_the_game(sandbox, log)
    if not sandbox.entry_number then return nil end
    if type(rawget(sandbox.nomsu.environment.RUNTIME_ENV, CHECK)) ~= "function" then return nil end
    sandbox.checking_game = true
    local effects = {print=ignore, message=ignore, mark=ignore, send=ignore, try=function(code)
        return tried_in_check(sandbox, code, log)
    end}
    local ok, err = sandbox:run("check the game", effects, MAX_CHECK_TRIES)
    if not ok then return err end
end

-- The problem with some code, as {problem, description}. This function finds the problem
-- by running the code in the sandbox, and it leaves the sandbox as the code left it. If
-- the code has no problem, the result is {enactment}, with the enactment that running the
-- code started (see Sandbox:start_enactment). If `checks` is set, the rules check the game
-- after the code runs. If only the check finds a problem, the result also has the
-- enactment, and `stuck` is true. If the check went over its limits, `unfinished` is true
-- too.
local function problem_with(sandbox, code, checks, log)
    local enacting, hypothetical = sandbox.enacting, sandbox.supposing
    sandbox.limits = LIVE_LIMITS
    sandbox.checking_game, sandbox.supposing = nil, nil
    sandbox.enacting = 1  -- (the code is tried as if it was being enacted)
    sandbox.rule_numbers[code] = sandbox:rule_count() + 1
    local calls = {}
    local before = sandbox:actions_now()
    local enactment = sandbox:start_enactment(sandbox.rule_numbers[code])
    sandbox:running(sandbox.rule_numbers[code])
    local ok, err = analysis.with_calls_gathered(sandbox, calls, function()
        return sandbox:run(code, SILENT)
    end)
    sandbox:finished()
    if ok then ok, err = pcall(sandbox.check_new_actions, sandbox, before) end
    if ok then ok, err = pcall(sandbox.check_variables, sandbox) end
    if ok then ok, err = pcall(sandbox.finish_enactment, sandbox, enactment, code) end
    if not ok then return {short(err), describe(err)} end
    -- Calling an action that isn't defined is a mistake, like code that doesn't compile
    local problem = analysis.problem_with_calls(sandbox, calls, code)
    if problem then return {problem, problem} end
    -- The code has to work the same after a restart, like an enacted rule (see
    -- Sandbox:enact). The transaction undoes all of this, so the code can be added to the
    -- rules here. The rule is like an enacted rule while the rules check the game. So the
    -- kernel wraps the rule's actions, and the rule holds each mandate that it asks for.
    sandbox:wrap_actions()
    local number = sandbox:rule_count() + 1
    sandbox.event_log.rules:add(number, sandbox.entry_number or 0, code, nil, sandbox.last_message or 0)
    sandbox.event_log.rules:hold(number, sandbox:held_mandates(enactment.authorized or {}))
    -- Nothing in a hypothetical lasts, so code that's tried in a hypothetical never has to
    -- work after a restart.
    local restart = not hypothetical and sandbox:restart_problem()
    if restart then
        problem = "This wouldn't work the same after the game restarts: " .. restart
        return {problem, problem}
    end
    if checks then
        sandbox.enacting = enacting
        local stuck = check_the_game(sandbox, log)
        if stuck then
            local unfinished = type(stuck) == "table" and stuck.limit ~= nil
            return {short(stuck), describe(stuck), enactment=enactment, stuck=true, unfinished=unfinished}
        end
    end
    return {enactment=enactment}
end

-- Call fn(...) in a transaction that's always rolled back (see Sandbox:transaction). So
-- nothing that fn does lasts, including the events that happen. Return true and fn's
-- result, or false and the error if fn failed. This function carries the result out of the
-- transaction in an error, so the result survives.
local KEPT = {}
local function rolled_back(sandbox, fn, ...)
    local ok, err = pcall(sandbox.transaction, sandbox, function(...)
        error({KEPT, fn(...)}, 0)
    end, ...)
    assert(not ok)
    if type(err) == "table" and err[1] == KEPT then return true, err[2] end
    return false, err
end

-- The result of problem_with. Nothing that the code does lasts (see rolled_back).
function tried(sandbox, code, checks, log)
    local ok, result = rolled_back(sandbox, problem_with, sandbox, code, checks, log)
    if ok then return result end
    log("trying some code failed: " .. describe(result))
    return {"Trying that didn't work."}
end

-- The description of the problem that the rules' check finds in the game as it is, or nil
-- (see check_the_game). Nothing that the check does lasts.
local function stuck_now(sandbox, log)
    local ok, result = rolled_back(sandbox, function()
        sandbox.limits = LIVE_LIMITS
        local stuck = check_the_game(sandbox, log)
        return stuck and describe(stuck)
    end)
    if not ok then return describe(result) end
    return result
end

-- Try running some code in the game, and return the problem with it, or nil if there
-- isn't one. The code runs in the game's sandbox as the sandbox is at the time, which can
-- be partway through an entry. Nothing that the code does lasts (see tried). Then the
-- rules check the game with the code in force (see check_the_game). Trying code is the
-- kernel's work, so it doesn't count against the limits of the running code. The code
-- that's tried has limits of its own. The whole text of the problem goes to log(text).
-- If the code works, this function keeps the code's needs for Sandbox:needs_of.
--
-- The check's problem is a problem with the code only if the check finished, and the check
-- finds no problem in the game as it is. Otherwise, a check that can't pass would stop every
-- proposal, including a proposal that fixes the check. So the check can never stop the game.
return function(sandbox, code, log)
    local key = sandbox:state_key()
    local result = Limits.run_unlimited(tried, sandbox, code, true, log)
    if result.unfinished then
        log("the check of the game didn't finish, so the check doesn't count: " .. result[2])
        result = {enactment=result.enactment}
    elseif result.stuck then
        local already = Limits.run_unlimited(stuck_now, sandbox, log)
        if already then
            log("the check of the game fails without the code too, so the check doesn't count: " .. already)
            result = {enactment=result.enactment}
        end
    end
    if result[1] then
        if result[2] then log("trying some code failed: " .. tostring(result[2])) end
        return result[1]
    end
    sandbox.needs_kept = {code=code, key=key, enactment=result.enactment}
end
