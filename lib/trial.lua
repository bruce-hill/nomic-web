-- Trying a proposal in the game, to find the problem with enacting it.
local Sandbox = require("sandbox")
local analysis = require("rule_analysis")
local Limits = require("nomsu_limits")

local SILENT, LIVE_LIMITS = Sandbox.SILENT, Sandbox.LIVE_LIMITS
local errors = require("errors")
local short, describe = errors.short, errors.describe

-- The problem with enacting a proposal, as {problem, description}, or {} if there's no
-- problem. This function finds the problem by running the proposal's code in the sandbox,
-- and it leaves the sandbox as the code left it. The code runs like a dry run (see
-- Sandbox:dry_run_of). So the proposal's own lacks count as met, and the trial finds the
-- problems that the code would have once the proposal has what it lacks.
local function problem_with(sandbox, prop)
    sandbox.limits = LIVE_LIMITS
    local ok, author, code = pcall(sandbox.proposal_of, sandbox, prop)
    if not ok then return {short(author), describe(author)} end
    local calls = {}
    local function run(fn)
        return analysis.with_calls_gathered(sandbox, calls, function() return sandbox:run(fn, SILENT) end)
    end
    local function checks()
        sandbox:check_new_actions()
        sandbox:check_variables()
        -- Calling an action that isn't defined is a mistake, like code that doesn't compile
        local problem = analysis.problem_with_calls(sandbox, calls, code)
        if problem then error(problem, 0) end
        -- The code has to work the same after a restart, like enacted code (see
        -- Sandbox:enact_proposal). The rollback undoes all of this, so the code can be added
        -- to the enactments here. The kernel wraps the rules' actions, like enacted rules'
        -- actions.
        sandbox:wrap_actions()
        sandbox.event_log.enactments:add(sandbox:enactment_count() + 1, sandbox.entry_number or 0, code,
            sandbox.people.ids[author], tostring(prop), sandbox.last_message or 0)
        local restart = sandbox:restart_problem()
        if restart then error("This wouldn't work the same after the game restarts: " .. restart, 0) end
    end
    sandbox.dry_run, sandbox.proposal = {prop=prop, lacks={}, seen={}, events={}}, prop
    sandbox.listener_stack = {}
    local report, err = sandbox:run_as_enactment(code, run, checks)
    if not report then return {short(err), describe(err)} end
    return {}
end

-- The result of problem_with. Nothing that the code does lasts (see
-- Sandbox:rolled_back).
local function tried(sandbox, prop, log)
    local results = table.pack(pcall(sandbox.rolled_back, sandbox, problem_with, sandbox, prop))
    if results[1] then return results[3] end
    log("trying a proposal failed: " .. describe(results[2]))
    return {"Trying that didn't work."}
end

-- Try enacting a proposal in the game, and return the problem with it, or nil if there
-- isn't one. The code runs in the game's sandbox as the sandbox is at the time, which can
-- be partway through an entry. Nothing that the code does lasts (see tried). Trying a
-- proposal is the kernel's work, so it doesn't count against the limits of the running
-- code. The code that's tried has limits of its own. The whole text of the problem goes
-- to log(text).
return function(sandbox, prop, log)
    local result = Limits.run_unlimited(tried, sandbox, prop, log)
    if result[2] then log("trying a proposal failed: " .. tostring(result[2])) end
    return result[1]
end
