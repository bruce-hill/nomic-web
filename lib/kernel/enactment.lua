-- Enacting proposals: the rules that a proposal's code makes, dry runs and trials of
-- proposals, and the authority that each definition needs (see AUTHORITY.md).
local Text = require("text")
local Sandbox = require("sandbox")
local Limits = require("nomsu_limits")
local analysis = require("kernel.analysis")
local views = require("kernel.views")
local actions = require("kernel.actions")
local tables = require("tables")
local short = require("errors").short
local sorted_keys = tables.sorted_keys
local DEFINED, ENACTED = actions.DEFINED, actions.ENACTED

local MAX_TRIES = 2       -- the most uses of (try enacting) in one run (see methods:try_enacting)
local SUMMARY_LENGTH = 48 -- the most codepoints in a summary of code for a title

local enactments = {}

-- The methods that this module adds to the kernel (see kernel/init.lua)
local methods = {}
enactments.methods = methods

-- In a dry run, a rollback also keeps the proposal's lacks (see Sandbox:atomically). In
-- the real run, each lack is a denial, so the dry run's report has to list it.
function methods:kept_by_rollback()
    local kept = Sandbox.kept_by_rollback(self)
    kept.lacks = self.dry_run and {table.unpack(self.dry_run.lacks)}
    return kept
end

function methods:keep_after_rollback(kept)
    Sandbox.keep_after_rollback(self, kept)
    for _, text in ipairs(kept.lacks or {}) do self:add_lack(text) end
end

-- Add a reason to the running dry run's lacks, unless the lacks already have it (see
-- kernel_lacks)
function methods:add_lack(text)
    local dry_run = self.dry_run
    if not dry_run.seen[text] then
        dry_run.seen[text] = true
        table.insert(dry_run.lacks, text)
    end
end

-- Note that the running enactment changes a definition that isn't an action, like 'panel
-- "Scoreboard"' (see Kernel:finish_enactment). The definition as code is `before`, then
-- the label of the action `stub` if `stub` is non-nil, and then `after`.
function methods:changed_definition(before, stub, after, key)
    if key and self.statement_changes then self.statement_changes[key] = true end
    if not (self.enactment and self.enactment.before) then return end
    local label = stub and Limits.run_unlimited(self.label, self, stub) or ""
    self.enactment.definitions[before .. label .. (after or "")] = true
end

-- Enact some code as a proposal, like (enact $code as (Proposal 3)). The rules pass the
-- code and the proposal's handle, and the kernel never reads the rules' proposal event.
-- Each of the code's top-level statements becomes a rule (see Kernel:plan). Then the
-- kernel records (proposal $prop was enacted). If the code fails or doesn't compile, it has done
-- nothing, and none of its statements are rules (the definitions-are-rules invariant).
-- The caller gets the error. A caller that catches the error carries on, and the steps
-- that led to the enactment still count, like the vote that approved the code.
function methods:enact_proposal(prop, code)
    if self.viewing then error("A panel can't enact anything.", 0) end
    if self.setting_up then error("A rule can't enact anything while the rules run again.", 0) end
    if not self.entry_number then error("Proposals can only be enacted while the game handles an entry.", 0) end
    -- Code that's being enacted or tried can't enact other code. Otherwise a proposal's
    -- code could enact the proposal, and the trial of that enactment would try the code
    -- again.
    if self.enactment or self.proposal then
        error("Nothing can be enacted while other code is being enacted or tried.", 0)
    end
    self:check_unenacted(prop, code)
    self:atomically(function()
        self.proposal = prop
        self:enact_code(prop, code, function()
            self:check_new_actions()
            self:check_variables()
        end)
        self.proposal = nil
    end)
end

-- Fail if the code isn't text, or if the kernel has enacted the proposal
function methods:check_unenacted(prop, code)
    if type(code) ~= "string" then error("A proposal's code has to be text.", 0) end
    if prop == nil then error("Code is enacted as a proposal, like (enact $code as (Proposal 3)).", 0) end
    if self:was_enacted(prop) then error(tostring(prop) .. " has already been enacted.", 0) end
end

-- Run a proposal's code as an enactment in the running code's limits, and then record
-- (proposal $prop was enacted). The listeners of that event run after the enactment. This
-- function fails with the code's problem (see Kernel:run_as_enactment).
function methods:enact_code(prop, code, checks)
    local enacted, err = self:run_as_enactment(code, function(fn) return self.run_in_limits(self.nomsu, fn) end, checks)
    if not enacted then error(err, 0) end
    self.enacting = self.enacting - 1
    self:record_own(ENACTED, prop)
end

-- The key of a running listener that isn't protected, or nil. A listener is protected
-- only if the rules' protection hook gives true for "listener" and the key (see
-- kernel_hook). Without the hook, no listener is protected.
function methods:unprotected_listener()
    local stub = self.hooks.protection
    local protected = stub and rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(stub))
    for _, key in ipairs(self.listener_stack) do
        local ok, answer = pcall(protected, "listener", key)
        if not (ok and answer == true) then return key end
    end
end

-- The statements of some code, in order (see analysis.split). Code that can't be parsed
-- is one statement that defines nothing, and running it fails.
function methods:plan(code)
    return analysis.split(self, code) or {{text=code, keys={}}}
end

-- Run a statement in the running code's limits. A statement that defines something is a
-- rule. The kernel records the statement's definition events first, so the statement's
-- rule is known as it compiles. The statement's errors pass through.
local rule_closer = {__close=function(running) running.sandbox.current_rule = running.outer end}
function methods:run_rule(planned)
    self.statement_defines[planned.text] = #planned.keys > 0
    if planned.several then error("A statement can define only one thing.", 0) end
    local number = self:record_definitions(planned)
    if number then self.rule_numbers[planned.text] = number end
    local _ <close> = setmetatable({sandbox=self, outer=self.current_rule}, rule_closer)
    self.current_rule = number
    -- The statement runs in a transaction of its own, so the kernel can see what it
    -- changed (see Kernel:changed_definitions)
    self:transaction(function()
        self.statement_changes = {}
        self.nomsu.environment:run(planned.text)
        local allowed = {}
        for _, key in ipairs(planned.keys) do allowed[key] = true end
        for key in next, self:changed_definitions() do
            if not allowed[key] and not self:implied_by(key, allowed) then
                self.statement_changes = nil
                error("This statement defined something that its syntax didn't show.", 0)
            end
        end
        self.statement_changes = nil
    end)
end

-- Record that a statement adds, changes or removes a definition, before the statement
-- runs, and return the number of the statement's first rule. The event is ($definer
-- defined the $kind $name as $code), called (Rule $n), if the rules define it. `$definer`
-- is the proposal being enacted. `$code` is the statement's code with the comment before
-- it, or nil for a removal. Variants of one action, like (give $n {points, point}), give
-- one event each.
function methods:record_definitions(planned)
    if not self.events[DEFINED] then return nil end
    local first
    for _, key in ipairs(planned.keys) do
        local kind, name = string.match(key, "^(%w+): (.*)$")
        local code = not planned.removes and planned.text or nil
        local rule = self:record_own(DEFINED, self.proposal, kind, name, code)
        local number = tonumber(string.match(tostring(rule), "^%(Rule (%d+)%)$"))
        if number then self:note_rule(number, kind, name, code, self.proposal, self.now) end
        first = first or number
    end
    return first
end

-- The keys of the definitions that the running statement changed (see analysis.split).
-- The statement runs in its own transaction, so the transaction's writes are the
-- statement's changes (see changedkeys in vendor/lua/CHANGES-FROM-LUA.md). The kernel's
-- functions for other definitions, like panels, note their keys in `statement_changes`.
function methods:changed_definitions()
    local changed = {}
    for key in next, self.statement_changes or {} do changed[key] = true end
    local env = self.nomsu.environment
    for _, name in ipairs(changedkeys(env.RUNTIME_ENV)) do
        -- A variable that holds data isn't a definition (see Sandbox:check_variables)
        local value = rawget(env.RUNTIME_ENV, name)
        if value == nil or type(value) == "function" then
            local stub = Text.from_lua_id(name)
            local kind = self.events[stub] and "event" or self.player_actions[stub] and "handler" or "action"
            changed[kind .. ": " .. stub] = true
        end
    end
    for _, stub in ipairs(changedkeys(env.COMPILE_RULES)) do changed["action: " .. stub] = true end
    for _, kept in ipairs({self.events, self.event_checks, self.event_names, self.private_events}) do
        for _, stub in ipairs(changedkeys(kept)) do changed["event: " .. stub] = true end
    end
    for _, kept in ipairs({self.handlers, self.player_actions, self.quoted}) do
        for _, stub in ipairs(changedkeys(kept)) do changed["handler: " .. stub] = true end
    end
    for _, name in ipairs(changedkeys(self.hooks)) do changed["hook: " .. name] = true end
    return changed
end

-- Whether a change that a statement made goes with one of the statement's own
-- definitions. An event's name is clickable and is an action. A menu, a page or a title
-- makes its call clickable, and something clickable is an action.
function methods:implied_by(key, allowed)
    local kind, name = string.match(key, "^(%w+): (.*)$")
    if kind ~= "clickable" and kind ~= "action" then return false end
    for other in next, allowed do
        local other_kind, other_name = string.match(other, "^(%w+): (.*)$")
        local event_name = other_kind == "event" and self.event_names[other_name]
        if event_name and event_name.stub == name then return true end
        if kind == "clickable" and (other_kind == "menu" or other_kind == "page" or other_kind == "title")
            and string.match(other_name, "^(.-): ") == name or other_name == name and other_kind == "title" then
            return true
        end
        if kind == "action" and other_kind == "clickable" and other_name == name then return true end
    end
    return false
end

-- The dry run of some code as a proposal: what enacting the code would do now. The report format
-- is {lacks, events, broken}, or {problem} if the code fails. `broken` lists the views
-- that would fail (see Kernel:broken_views). `lacks` lists the reasons that the
-- proposal lacks, in order, without duplicates. The proposal's own lacks count as met, so
-- the dry run takes the path that the real run takes once the proposal has what it lacks.
-- `events` lists the events that the dry run recorded, in order, as {handle, text}.
--
-- The code runs in a transaction that's always rolled back. The code's limits don't
-- depend on time, so a replay computes the same answer. The code's work doesn't count
-- against the limits of the code that asks. The dry run reads only public events, so its
-- report is the same for every reader (the read-contexts invariant). The sandbox keeps
-- each report while the game stays the same (see Kernel:state_key).
function methods:dry_run_of(prop, code)
    if self.enactment or self.proposal then
        error("A dry run can't start while code is being enacted or tried.", 0)
    end
    local _ <close> = self:in_scope(nil, self.writer)
    local key, kept = self:state_key(), self.dry_runs
    local which = tostring(prop) .. "\0" .. tostring(code) .. "\0" .. tostring(self.writer)
    if kept and kept.key == key and kept.reports[which] then
        -- Code that gets a kept report depends on what the dry run read
        self:add_reads(kept.reads[which])
        return kept.reports[which]
    end
    -- The reads are noted inside the rolled-back work, since the rollback undoes changes
    -- to tables that were made outside it (see Kernel:worked_out_noting_reads)
    local report, reads = Limits.run_unlimited(function()
        local _, worked = self:rolled_back(function()
            local reads, result = self:noting_reads(function()
                self.limits = self.REPLAYED_LIMITS
                local ok, problem = self:run(function()
                    self:check_unenacted(prop, code)
                    -- The dry run's own code isn't run by the listeners that asked for it
                    self.dry_run, self.proposal = {prop=prop, lacks={}, seen={}, events={}}, prop
                    self.listener_stack = {}
                    self:enact_code(prop, code)
                end, self.SILENT)
                if not ok then return {problem=short(problem)} end
                local report = {lacks=self.dry_run.lacks, events=self.dry_run.events}
                self.dry_run, self.proposal = nil, nil
                report.broken = self:broken_views()
                return report
            end)
            return {reads=reads, result=result}
        end)
        return worked.result, worked.reads
    end)
    if not (self.dry_runs and self.dry_runs.key == key) then self.dry_runs = {key=key, reports={}, reads={}} end
    self.dry_runs.reports[which], self.dry_runs.reads[which] = report, reads
    return report
end

-- The problems of the panels and feeds that fail for a sample viewer, the first person in
-- the game, as text. A dry run reports them, so voters see a proposal that would break the
-- page. The views read no private events, so the problems can't show the viewer's private
-- events to the people who read the report.
function methods:broken_views()
    local ids = self:everyone_ids()
    if #ids == 0 then return {} end
    local viewer, broken = self:person(ids[1]), {}
    local outer = self.public_views
    self.public_views = true
    local _ <close> = setmetatable({}, {__close=function() self.public_views = outer end})
    for _, panel in ipairs(self.panels) do
        local shown = self:view_panel(panel, viewer)
        if shown.error then broken[#broken + 1] = 'the panel "' .. panel.name .. '": ' .. shown.error end
    end
    for _, feed in ipairs(self.feeds) do
        local shown = self:view_feed(feed, viewer)
        if shown.error then broken[#broken + 1] = 'the feed "' .. feed.name .. '": ' .. shown.error end
    end
    return broken
end

-- Run some code as the next enactment would run it, and return the code's report (see
-- Kernel:finish_enactment), or nil and the error. Each statement runs as a rule. run(fn)
-- calls fn, and returns whether fn worked and then fn's error. checks() makes more checks
-- after the code has run, and fails with the problem. kernel/trial.lua runs code this way
-- too.
function methods:run_as_enactment(code, run, checks)
    local plan = self:plan(code)
    self.enacting = self.enacting + 1
    local enactment = self:start_enactment()
    local ran, problem = run(function()
        for _, planned in ipairs(plan) do self:run_rule(planned) end
    end)
    if ran then ran, problem = pcall(self.finish_enactment, self, enactment) end
    if ran and checks then ran, problem = pcall(checks) end
    if not ran then
        self.enactment = enactment.outer
        return nil, problem
    end
    return enactment.report
end

-- Start noting what some code does as it's enacted or tried
function methods:start_enactment()
    local enactment = {definitions={}, outer=self.enactment}
    if not self.setting_up then enactment.before = true end
    self.enactment = enactment
    return enactment
end

-- Finish noting what some code does after it has run. The enactment's report is {changed,
-- definitions, patterns}. `changed` has the sorted stubs of the actions that the code
-- changed. `definitions` has the other definitions that the code changed, like 'panel
-- "Scoreboard"'. `patterns` has each changed action's new pattern, like "hide $message".
function methods:finish_enactment(enactment)
    self.enactment = enactment.outer
    if self.setting_up then return end
    Limits.run_unlimited(function()
        local changed = sorted_keys(self:changed_stubs())
        local patterns = {}
        for _, stub in ipairs(changed) do patterns[stub] = analysis.event_pattern(self, stub) end
        enactment.report = {changed=changed, definitions=sorted_keys(enactment.definitions), patterns=patterns}
    end)
end

-- The stubs of the actions that the running enactment changed, as a set. Each caller of
-- Kernel:start_enactment opens a transaction just before it, so the innermost
-- transaction's writes are the code's changes (see changedkeys in
-- vendor/lua/CHANGES-FROM-LUA.md). An action changes with its function in Nomsu's
-- globals, or with the kernel's record of the action, like an event's checks.
function methods:changed_stubs()
    local changed = {}
    -- A variable has the same name in Nomsu's globals as an action with one word, like
    -- $handle and (handle $event). So replacing an action with data, like $handle = 5,
    -- changes the action too.
    for _, name in ipairs(changedkeys(self.nomsu.environment.RUNTIME_ENV)) do
        changed[Text.from_lua_id(name)] = true
    end
    for _, kept in ipairs({self.events, self.event_checks, self.handlers, self.player_actions}) do
        for _, stub in ipairs(changedkeys(kept)) do changed[stub] = true end
    end
    return changed
end

-- Every definition in the game, like an action or a panel, has to come from a rule as
-- it's enacted. Then running the rules again defines everything again (the
-- definition-events invariant). Nomsu code can only define a global at the top level of a
-- rule. A definition inside a function defines a local. So only the kernel's own
-- functions for definitions, like panels, have to call this check.
local DEFINE_ADVICE = " can only be defined by a rule, as it's enacted. To remember something "
    .. "from one request to the next, make an event happen, and ask about it with (the last time ...)."
function methods:may_define(what, fn)
    if self.enacting == 0 then error(what .. DEFINE_ADVICE, 0) end
    if fn ~= nil then self:check_captures(what, fn) end
end

-- The name of a local variable with data that a function captures, directly or through a
-- function that it captures, or nil. A definition can't capture data, like ($x -> ...)
-- inside a (with ...) block. A restart runs the rules again, and the variable could get
-- other values then. Data that a definition needs goes in events.
local function captured_data(fn, seen)
    if seen[fn] then return nil end
    seen[fn] = true
    for i = 1, math.huge do
        local name, value = debug.getupvalue(fn, i)
        if not name then return nil end
        if name ~= "_ENV" then
            if type(value) == "function" then
                local inner = captured_data(value, seen)
                if inner then return inner end
            elseif value ~= nil then
                return name
            end
        end
    end
end

-- Fail if an action that the innermost transaction defined captures data. The code that
-- defines the actions runs in that transaction (see Kernel:enact_proposal).
function methods:check_new_actions()
    local runtime = self.nomsu.environment.RUNTIME_ENV
    for _, name in ipairs(changedkeys(runtime)) do
        local value, stub = rawget(runtime, name), Text.from_lua_id(name)
        if type(value) == "function" then self:check_captures(self:label(stub), value) end
    end
end

-- Fail if a definition captures data (see captured_data). This check skips functions that
-- sandbox/init.lua and kernel/actions.lua make, since those files make them the same way
-- when the rules run again.
local ACTIONS_SOURCE = debug.getinfo(actions.of, "S").source
function methods:check_captures(what, fn)
    if type(fn) ~= "function" then return end
    local info = debug.getinfo(fn, "S")
    if info.what ~= "Lua" or info.source == self.SOURCE or info.source == ACTIONS_SOURCE then return end
    local name = captured_data(fn, {})
    if name then
        error(what .. " can't use the local variable $" .. Text.from_lua_id(name) .. " from outside itself, "
            .. "since it would have another value after the game restarts. Keep it in an event instead, "
            .. "and ask about it with (the last time ...).", 0)
    end
end

-- Try enacting some code as a proposal, and return the problem, or nil (see
-- kernel/trial.lua).
-- self.tried keeps the result of each try in a run, and the entry records the results for
-- replays.
function methods:try_enacting(prop, code)
    if self.enactment or self.proposal then
        error("Code that's being enacted or tried can't try enacting anything.", 0)
    end
    self:check_unenacted(prop, code)
    self.tries = self.tries + 1
    if self.tries > MAX_TRIES then error("That's too many tries at enacting.", 0) end
    local problem = self.effects.try(prop, code, self.tries)
    self.tried[self.tries] = problem or false
    return problem
end

-- A short summary of some code for a title, like "(winning points) means 100"
function methods.summary(code)
    return views.summary(code, SUMMARY_LENGTH)
end

-- The changes that some code would make to the rules if it were enacted now, as the
-- widgets of (show changes $code). Each statement gives one change. The change format is
-- {kind="change", code, old, rule, amends, once}. `code` is the statement and the text
-- before it. `old` is the code of the rules that the statement would replace, or nil.
-- `rule` is the number of the first of those rules. `amends` is true if the statement
-- would be a new version of that rule. `once` is true for a statement that would only run
-- once (see analysis.split). Code that can't be parsed gives one change.
function methods:changes(code)
    local statements = analysis.split(self, code)
    if not statements or #statements == 0 then return {{kind="change", code=code}} end
    local changes, stop = {}, 0
    for _, statement in ipairs(statements) do
        local change = {kind="change", code=string.sub(code, stop + 1, statement[2])}
        local old, seen = {}, {}
        change.once = not statement.comment and #statement.keys == 0 or nil
        for _, key in ipairs(statement.keys) do
            local owner = self.owners[key]
            local text = owner and self:rule_code(owner)
            if text and not seen[text] then
                seen[text] = true
                change.rule, change.amends = change.rule or owner, true
                old[#old + 1] = text
            end
        end
        if #old > 0 then change.old = table.concat(old, "\n\n") end
        changes[#changes + 1], stop = change, statement[2]
    end
    return changes
end

return enactments
