-- Trying some code in the game, to find the problem with it, like a proposal's.
local Sandbox = require("sandbox")
local checkpoint = require("checkpoint")
local analysis = require("rule_analysis")
local Limits = require("nomsu_limits")

local SILENT, LIVE_LIMITS = Sandbox.SILENT, Sandbox.LIVE_LIMITS
local errors = require("errors")
local short, describe = errors.short, errors.describe

-- The problem with some code, as {problem, uncompiled, description}, or {} if there isn't
-- one, found by running it in the sandbox, which is left as the code left it
local function problem_with(sandbox, code)
    sandbox.limits = LIVE_LIMITS
    sandbox.enacting = 1  -- (the code is tried as if it was being enacted)
    sandbox.rule_numbers[code] = #sandbox.rules + 1
    local calls = {}
    local before = sandbox:actions_now()
    local ok, err = analysis.with_calls_gathered(sandbox, calls, function()
        return sandbox:run(code, SILENT)
    end)
    if ok then ok, err = pcall(sandbox.check_new_actions, sandbox, before) end
    if not ok then
        local problem, uncompiled = short(err)
        return {problem, uncompiled == true, describe(err)}
    end
    -- Calling an action that isn't defined is a mistake to fix, like code that doesn't
    -- compile
    local problem = analysis.problem_with_calls(sandbox, calls, code)
    if problem then return {problem, true, problem} end
    -- It has to work the same after a restart, like an enactment (see Sandbox:enact).
    -- All of this is undone, so it can be one of the rules here.
    sandbox.code[#sandbox.code + 1] = code
    sandbox.rules[#sandbox.rules + 1] = code
    local restart = checkpoint.restart_problem(sandbox, sandbox.now)
    if restart then
        problem = "This wouldn't work the same after the game restarts: " .. restart
        return {problem, false, problem}
    end
    return {}
end

-- Try running some code in the game, and return the problem with it (or nil if there
-- isn't one), and whether it's a mistake in the code to fix: that it couldn't be
-- compiled, or that it calls an action that nothing defines.
-- It's tried in the game's sandbox as it is then, which can be partway through an entry,
-- in a transaction that's always rolled back (see Sandbox:transaction), so nothing it
-- does lasts, including the events that happen. What it finds is made in the
-- transaction, so it survives. Trying it is the kernel's work, so it doesn't count
-- against the limits of the running code, and the code that's tried has limits of its
-- own. The whole of the problem goes to log(text).
local TRIED = {}
return function(sandbox, code, log)
    local result = Limits.run_unlimited(function()
        local ok, err = pcall(sandbox.transaction, sandbox, function()
            error({TRIED, problem_with(sandbox, code)}, 0)
        end)
        assert(not ok)
        if type(err) == "table" and err[1] == TRIED then return err[2] end
        log("trying some code failed: " .. describe(err))
        return {"Trying that didn't work."}
    end)
    if result[1] then
        if result[3] then log("trying some code failed: " .. tostring(result[3])) end
        return result[1], result[2]
    end
end
