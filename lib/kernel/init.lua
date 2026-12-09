-- The game's kernel, where the rules run as Nomsu code that players can change. The
-- kernel is a sandbox (see sandbox/init.lua) that keeps the rules, their definitions and
-- the events, and that handles the entries of the history. The kernel's Nomsu code is
-- kernel.nom, and kernel/actions.lua has what the kernel gives the rules. Other files add
-- methods to the kernel by the part of the game that they're about. KERNEL.md lists the
-- kernel's powers.
local Sandbox = require("sandbox")
local nomsu = require("nomsu")
local Text = require("text")
local analysis = require("kernel.analysis")
local Limits = require("nomsu_limits")
local code_obj = require("code_obj")
local references = require("references")
local errors = require("errors")
local actions = require("kernel.actions")
local reading = require("kernel.reading")
local enactment = require("kernel.enactment")
local attestations = require("kernel.attestations")
local tables = require("tables")
local views = require("kernel.views")
local timers = require("kernel.timers")
local hmac = require("openssl.hmac")
local find_by, copy_of, sorted_keys = tables.find_by, tables.copy_of, tables.sorted_keys
local ENACTED, DEFINED, PROFILED = actions.ENACTED, actions.DEFINED, actions.PROFILED
local KERNEL_ONLY = actions.KERNEL_ONLY
local short, describe, for_log = errors.short, errors.describe, errors.for_log
local NomsuCode, LuaCode, Source = code_obj.NomsuCode, code_obj.LuaCode, code_obj.Source
local enhance_error = require("error_handling").enhance_error
local SILENT, REPLAYED_LIMITS, new_people, replaying = Sandbox.SILENT, Sandbox.REPLAYED_LIMITS, Sandbox.new_people,
    Sandbox.replaying

local Kernel = setmetatable({}, {__index=Sandbox})
Kernel.__index = Kernel

local HERE = string.match(debug.getinfo(1, "S").source, "^@(.*/)") or "./"
local function read(path)
    local f = assert(io.open(path, "rb"))
    local text = f:read("a")
    f:close()
    return text
end

-- The kernel's Nomsu code
local kernel_code = read(HERE .. "kernel.nom")

-- The starting rules in a directory, like rules/, in the order that the directory's ORDER
-- file lists them. ORDER has one file name per line, like replies.nom. Each starting rule
-- has its own file. Rules run in order. So a later rule, like a rule that a proposal adds,
-- can redefine anything that an earlier rule defined. The function raises an error when
-- ORDER and the directory's .nom files differ.
local function starting_rules(dir)
    local listed, in_order = {}, {}
    for name in string.gmatch(read(dir .. "/ORDER"), "[^\n]+") do
        assert(not listed[name], dir .. "/ORDER lists " .. name .. " twice.")
        listed[name] = true
        table.insert(in_order, name)
    end
    for _, path in ipairs(assert(require("files").list(dir), "Couldn't list " .. dir)) do
        local name = string.match(path, "([^/]*%.nom)$")
        if name then
            assert(listed[name], dir .. "/ORDER doesn't list " .. name .. ". Add it to ORDER.")
            listed[name] = nil
        end
    end
    local missing = next(listed)
    assert(not missing, dir .. "/ORDER lists " .. tostring(missing) .. ", which doesn't exist. Remove it from ORDER.")
    local rules = {}
    for _, name in ipairs(in_order) do table.insert(rules, read(dir .. "/" .. name)) end
    return rules
end

local default_rules = starting_rules(HERE .. "../../rules")

-- The Lua code that Kernel.new compiled, shared by every sandbox in this process. Each
-- node is the code that Kernel.new ran after the code of the node's parent. The node
-- format is {children, lua, filename, start, stop, clickables, map}. `children` has the
-- next nodes, by the stubs of the clickable calls and then the text of the Nomsu code,
-- since buttons compile differently for clickable calls (see views.button_lua). `lua` is
-- the compiled code without the line that names the file. The sandbox puts the new code's
-- file name in place of `filename` in `lua`. `start` and `stop` are the compiled code's
-- source positions. `clickables` has the {stub, pattern} of each call that compiling made
-- clickable. `map` is the source map, or nil until a sandbox uses the node again. The
-- tree is emptied when it has MAX_COMPILED nodes.
local MAX_COMPILED = 1000
local compiled, compiled_count = {children={}}, 0

-- Wrap Nomsu's run(env, code) so that Nomsu code compiles with a copy of the run's
-- limits. So the run's instruction count is the same when the compiled code comes from
-- the cache (the replay invariant). `self.compiling` is the node of the code that ran
-- last, and while it's set, compiled code comes from the cache. The cache relies on
-- Kernel.new running the same code in the same order every time. clickable_call adds the
-- calls that compiling makes clickable to `self.recording`. Kernel:clickable makes a call
-- clickable again when the compiled code comes from the cache.
local function compiling_run(self, run)
    local function compile(env, code)
        local tree = env._1_parsed(code)
        if tree == nil then return true, nil end
        local lua = env:compile_file(tree)
        lua:declare_locals()
        return true, lua
    end
    return function(env, code)
        if not NomsuCode:is_instance(code) then return run(env, code) end
        local filename, text = code.source.filename, code:text()
        local header = "-- File: " .. filename:gsub("\n.*", "...") .. "\n"
        local parent, key = self.compiling, nil
        if parent then
            key = table.concat(sorted_keys(self.clickables), "\0") .. "\0\0" .. tostring(self.current_rule) .. "\0"
                .. text
        end
        local node = parent and parent.children[key]
        if node and node.lua then
            self.compiling = node
            for _, call in ipairs(node.clickables) do self:clickable(call[1], call[2]) end
            local lua_text = node.lua
            if filename ~= node.filename then
                lua_text = lua_text:gsub(node.filename:gsub("%p", "%%%0"), (filename:gsub("%%", "%%%%")))
            end
            local lua = LuaCode:from(Source(filename, node.start, node.stop), header .. lua_text)
            if node.maps then node.map, node.maps = node.maps[node.chunk], nil end
            env.SOURCE_MAP[tostring(lua.source)] = node.map
            return run(env, lua)
        end
        -- Code that compiling runs, like a module that (use ...) loads, goes after this
        -- code in the cache.
        if parent then
            if compiled_count >= MAX_COMPILED then compiled, compiled_count = {children={}}, 0 end
            node, compiled_count = {children={}, clickables={}}, compiled_count + 1
            parent.children[key] = node
        end
        local limits = self.nomsu.limits and copy_of(self.nomsu.limits)
        local recording = self.recording
        self.compiling, self.recording = node, node and node.clickables
        local ok, finished, lua = pcall(Limits.run_unlimited, Limits.run_limited, limits, compile, env, code)
        self.recording = recording
        if not (ok and finished) then
            if parent then parent.children[key], self.compiling = nil, nil end
            error(finished or lua, 0)
        end
        if lua == nil then return nil end
        if node then
            node.lua, node.filename, node.start, node.stop = lua:text(), filename, lua.source.start, lua.source.stop
        end
        lua:prepend(header)
        if node then node.maps, node.chunk = env.SOURCE_MAP, tostring(lua.source) end
        return run(env, lua)
    end
end

-- Fail unless ($event is an event) declared the event with this stub
function Kernel:check_is_event(stub)
    if not self.events[stub] then error("(" .. analysis.event_pattern(self, stub) .. ") isn't an event.", 0) end
end

-- The clickable entry for a stub. A stub that isn't clickable yet becomes clickable.
function Kernel:clickable(stub, pattern)
    if type(stub) ~= "string" or type(pattern) ~= "string" then error("Only an action can be clickable.", 0) end
    if not self.clickables[stub] then
        self.clickables[stub] = {pattern=pattern, menu={}, page={}}
        self:changed_definition("", stub, " is clickable", "clickable: " .. stub)
    end
    return self.clickables[stub]
end

-- Make an event happen after its checks (see Kernel:guard), and return the handle of the
-- time that it happened. The log keeps the event's number among all events, its ordinal,
-- time and arguments (see storage/events.lua) before any listener runs. The handle is the
-- event's name with the ordinal, like "(Proposal 7)", or "(Event 12)" with the number for
-- an event without a name. Each listener gets the original arguments, and runs
-- atomically, even if an earlier listener failed. While the rules run in Kernel.new, the
-- log already has the events, so it doesn't keep them again, and there's no handle.
--
-- A private event is in the scope of the person whose code makes it happen (see
-- Kernel:in_scope). Its checks and listeners read the public events and that person's
-- private events, and they can only make private events happen in that scope. A public
-- event's checks and listeners read only public events. So no public event depends on a
-- private event.
function Kernel:fire(stub, ...)
    self:check_is_event(stub)
    local private, scope = self.private_events[stub], nil
    if private then
        scope = self.writer
        if not scope then
            error("Only code that runs for a person can make a private event happen, like a request's handler.", 0)
        end
    elseif self.private_only then
        error("Code that runs for a private event can only make private events happen.", 0)
    end
    local _ <close> = self:in_scope(scope, scope, private)
    self:guard(stub, ...)
    local handle, args = nil, table.pack(...)
    if not self.setting_up then
        local sequence = self.event_count + 1
        local ordinal
        if private then ordinal = self.event_log:next_private(scope)
        elseif self.event_names[stub] then ordinal = self.event_log:next_ordinal(stub)
        else ordinal = self.public_count + 1 end
        if not private then self.public_count = self.public_count + 1 end
        self.event_log:add(sequence, self.entry_number, self.now, stub, ordinal, scope, self.id_of, args.n, ...)
        self.event_count = sequence
        handle = self:handle_of(stub, sequence, ordinal, scope)
        if self.dry_run then
            local text = Limits.run_unlimited(self.event_text, self, stub, args)
            table.insert(self.dry_run.events, {handle=handle, text=text})
        end
    end
    -- Each listener calls its action by stub, with the event's arguments in the
    -- listener's positions. The listener is on the stack while the action runs.
    local function run(listener)
        local fn = rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(listener.action))
        if type(fn) ~= "function" then error("(" .. listener.label .. ") isn't an action.", 0) end
        if not listener.rule then error("(" .. listener.label .. ") isn't done by any rule.", 0) end
        local mapped = {}
        for i, position in ipairs(listener.positions) do mapped[i] = args[position] end
        table.insert(self.listener_stack, listener.key)
        local done = table.pack(pcall(fn, table.unpack(mapped, 1, #listener.positions)))
        table.remove(self.listener_stack)
        if not done[1] then error(done[2], 0) end
    end
    for _, listener in ipairs({table.unpack(self.events[stub] or {})}) do
        local ok, err = pcall(self.atomically, self, run, listener)
        if not ok then
            if type(err) == "table" and err.limit then error(err, 0) end
            self:listener_failed(stub, listener, err)
        end
    end
    return handle
end

-- A sandbox for the game. The sandbox records events in `event_log` (see
-- storage/events.lua), and it runs the code of the log's definition events in order. The
-- game starts again this way (see Game:rebuild). `starting` is a list of the starting
-- rules' code for a new game, or nil (see Kernel.start). While the rules run, `time` is
-- the sandbox's time. A rule that fails doesn't stop the other rules, and self.problems
-- lists the failed rule's problem. While the rules run in Kernel.new, the sandbox records
-- no events, and the rules see no events and nobody's profile. So each rule defines the
-- same things as when it was enacted.
function Kernel.new(event_log, time, starting)
    -- The sandbox's fields:
    -- - rules: each rule, by number. A rule is a definition event, ($definer defined the
    --   $kind $name as $code), called (Rule $n). The format is {key, code, definer,
    --   time}. `key` is the kind and the name, like "action: wave" (see analysis.split).
    --   `code` is nil for a removal. `definer` is the proposal that made the definition,
    --   or nil for a starting rule. `time` is the event's time in milliseconds, or nil
    --   for a starting rule.
    -- - owners: the number of the rule that defined each key last, by key.
    -- - current_rule: the number of the rule whose statement the kernel is running, or
    --   nil.
    -- - player_actions: the actions that players can use, by stub. Each action is the
    --   function that (when $player says ...) defined.
    -- - quoted: which arguments of each player action are code, like (propose: $code), by
    --   stub. Each entry is a list of booleans.
    -- - feeds: the feeds that (feed $name for $viewer: ...) defined, in the order they
    --   were first defined, in the same format as `panels`.
    -- - panels: the panels that (panel $name for $viewer: ...) defined, in the order they
    --   were first defined. Each panel is {name, fn}.
    -- - clickables: the calls that ($call is clickable) made clickable, by the call's
    --   stub. The format is {pattern, menu, page}. `pattern` is the call with "$" for
    --   each argument, like "Proposal $". `menu` has the sections of the call's menu, and
    --   `page` has the sections that the call's page shows after the menu. Both are in
    --   the same format as `panels`.
    -- - events: the events that ($event is an event with checks ...) defined, by stub.
    --   Each event has a list of the listeners that run after the event, in the order
    --   they were first added. Each listener is {key, action, positions, label, rule}
    --   (see kernel_after).
    -- - event_checks: the function that checks each event, by stub (see Kernel:guard).
    -- - event_names: the name of each event that has one, by the event's stub. The format
    --   is {stub, pattern}, like {"Proposal", "Proposal $"}.
    -- - named_events: the stub of each event with a name, by the name's stub.
    -- - private_events: true for the stub of each private event (see Kernel:fire).
    -- - reader, writer, private_only: the scope that the running code reads and writes (see
    --   Kernel:in_scope).
    -- - public_views: true while the views read only public events, for any viewer (see
    --   Kernel:broken_views).
    -- - public_count: the number of public events. The next public event without a name
    --   has the next number, like (Event 12).
    -- - listener_stack: the keys of the listeners whose actions are running, innermost
    --   last. A key is a listener's key, like "after ($1 voted $2 on $3): decide $3" (see
    --   Kernel:fire).
    -- - handlers: the handler for each type of request, from (when $player says ...).
    -- - hooks: the stub of the action of each hook that the rules registered, by the hook's
    --   name, like "the protected definitions" for "protection" (see kernel_hook).
    -- - timing: how many timers' actions are running (see timers.run).
    -- - proposal: the proposal whose code is running, or nil (see Kernel:enact_proposal).
    -- - dry_run: the dry run that's running, or nil (see Kernel:dry_run_of).
    -- - statement_defines: whether each statement defines something, by the statement's
    --   text (see Kernel:run_rule).
    -- - event_log: the record of every event that happened (see storage/events.lua).
    -- - event_count: how many events of every kind have happened. This count is the
    --   number of the last event, and the rules can see events up to this number.
    -- - building: the widgets of each view that the sandbox is computing, innermost last
    --   (see Kernel:collect).
    -- - now: the time of the entry that the sandbox is handling, or nil when it isn't
    --   handling an entry. The events that happen then have this time. The rules read it
    --   as (the current time).
    -- - alarm_time: the time of the alarm entry while a timer runs, or nil. A delay that
    --   the timer's action schedules starts at this time (see timers.schedule).
    -- - viewing: the function of the view that the game is working out, or nil (see
    --   Kernel:run_view).
    -- - viewing_for: the viewer of the panel, menu or feed that the game is working out,
    --   or nil (see Kernel:attest).
    -- - reads: what the running view has read so far, or nil (see Kernel:noting_reads).
    -- - viewing_views: true while the sandbox works out views (see Kernel:worked_out).
    -- - views_kept: the views that the sandbox keeps (see Kernel:kept_views).
    local self
    self = setmetatable({rules={}, owners={}, player_actions={},
        quoted={}, action_rules={}, origins={}, effects=SILENT, panels={}, feeds={}, clickables={},
        events={}, event_checks={}, event_names={}, named_events={}, private_events={}, listener_stack={}, timing=0,
        statement_defines={}, handlers={}, hooks={},
        event_log=event_log, event_count=event_log:latest(), enacting=0,
        people=new_people(function(id) return self:profile(id) end),
        building={}}, Kernel)
    -- The ID of a person, and the person with an ID, for the event log
    self.id_of = function(value) return self.people.ids[value] end
    self.person_of = function(id) return self:person(id) end
    local built = actions.of(self)
    local stub_actions, internals, compile_helpers = built.actions, built.internals, built.compile_helpers
    local environment = {}
    for name, fn in pairs(internals) do environment["kernel_" .. name] = fn end
    for stub, fn in pairs(stub_actions) do environment[Text.as_lua_id(stub)] = fn end
    self.nomsu = nomsu.Runtime{
        print=function(text) self.effects.print(text) end,
        environment=environment,
        modules={kernel=kernel_code},
        limits=REPLAYED_LIMITS,
    }
    -- The compile-time helpers go on the root, which sealed code compiles with. The
    -- rules' runtime only gets the runtime's environment, so the rules can't call the
    -- helpers.
    for name, fn in pairs(compile_helpers) do self.nomsu.root[name] = fn end
    self.limits = REPLAYED_LIMITS
    local root = self.nomsu.root
    root.run = compiling_run(self, root.run)
    self.nomsu.environment.run = root.run
    self.compiling = compiled
    -- Random numbers that rules use have to come out the same in every replay (the replay
    -- invariant)
    self.enacting = 1
    assert(self.nomsu:run("seed random with 1"))
    -- The kernel is the game's own code, so the limits don't apply to it. Loading the
    -- kernel does the same work every time.
    self.nomsu.limits, self.loading_kernel = nil, true
    assert(self.nomsu:run("use \"kernel\""))
    self.nomsu.limits, self.loading_kernel = REPLAYED_LIMITS, nil
    -- Sealing drops some macros that the analysis names, like (1 compiles to), so the
    -- check comes first.
    analysis.check_stub_tables(self.nomsu.environment)
    self:seal()
    -- The rules can't exit, and they can't ask for the server's input. Asking for input
    -- would stop the game while the server waits. The starting rules define the players'
    -- (say $message) in place of Nomsu's (say), which writes to the server's output.
    --
    -- An error or a yield inside a coroutine would leave a listener on the stack of the
    -- listeners that are running (see Kernel:fire). Then other code would run as that
    -- listener. So the rules can't use coroutines.
    local runtime = self.nomsu.environment.RUNTIME_ENV
    for _, name in ipairs({"ask", "exit", "quit", "say", "say_1_inline", "yield", "resume", "coroutine_status_of",
            "coroutine_wrap", "coroutine_from", "coroutine_values"}) do
        runtime[name] = nil
    end
    -- (try $action if it fails with $msg $fallback) gives the rules an error as only its
    -- message, like "Too late!", which the rules can keep. Nomsu's whole error text names
    -- chunks of code by the order that they ran in, and a replay runs fewer chunks (the
    -- replay invariant). An error that isn't text, like going over a limit, stays as it
    -- is.
    runtime.enhance_error = function(err)
        if type(err) ~= "string" then return enhance_error(err) end
        return Limits.run_unlimited(short, err)
    end
    -- The globals that the rules can't replace, with their values (see
    -- Sandbox:check_variables): the kernel's internals, Nomsu's own actions and Lua's
    -- functions. Compiled macros call some of them by another name, like at_1_fail for
    -- (fail $msg). The call graph only sees the macro's stub, so replacing one of these
    -- globals would change the constitution unseen. The call graph does see the calls of
    -- the kernel's actions and the stdlib's actions, so rules can redefine those.
    self.base = copy_of(runtime)
    for stub in pairs(stub_actions) do self.base[Text.as_lua_id(stub)] = nil end
    -- The rules register the checks of these kernel events by defining them again
    for _, stub in ipairs({DEFINED, timers.CANCELLED}) do self.base[Text.as_lua_id(stub)] = nil end
    -- The calls in each chunk of code, by the chunk's text (see calls_in in
    -- kernel/analysis.lua)
    self.calls = {}
    self.problems, self.now, self.setting_up = {}, time, true
    -- The rules' random numbers are the same each time that the rules run again
    self.nomsu.environment.RANDOM.seed(1)
    if starting then self:record_starting_rules(starting) end
    self:load_definitions()
    self.public_count = event_log:public_count()
    for name, value in pairs(self.base) do
        if rawget(self.nomsu.environment.RUNTIME_ENV, name) ~= value then
            self.problems[#self.problems + 1] = self:base_problem(name)
        end
    end
    self.enacting, self.now, self.setting_up = 0, nil, nil
    self.compiling = nil
    return self
end

-- A sandbox for a new game. `rules` is a list of the starting rules' code, by default
-- rules/*.nom. The kernel records the rules' definition events, and then runs their code
-- like a restart. So each definition's code compiles with its rule. A starting rule that
-- fails is the kernel's error.
function Kernel.start(event_log, rules)
    local sandbox = Kernel.new(event_log, nil, rules or default_rules)
    if #sandbox.problems > 0 then error("A starting rule failed: " .. sandbox.problems[1], 0) end
    return sandbox
end

-- Record the definition events of the starting rules, with no definer, no entry and no
-- time. The rules haven't registered the definition event's checks yet, so its checks and
-- listeners don't run.
-- The events' handles number the rules from 1. A starting rule can only define things,
-- since only definitions run again. Each variant of an action has an event.
function Kernel:record_starting_rules(rules)
    for _, code in ipairs(rules) do
        local statements = analysis.split(self, code)
        if not statements then error("A starting rule can't be parsed: " .. code, 0) end
        for _, statement in ipairs(statements) do
            if not statement.comment and #statement.keys == 0 then
                error("A starting rule can only define things, so this statement can't be a starting rule: "
                    .. statement.text, 0)
            end
            for _, key in ipairs(statement.keys) do
                local kind, name = string.match(key, "^(%w+): (.*)$")
                local sequence = self.event_count + 1
                local ordinal = self.event_log:next_ordinal(DEFINED)
                self.event_log:add(sequence, nil, nil, DEFINED, ordinal, nil, self.id_of, 4, nil, kind, name,
                    not statement.removes and statement.text or nil)
                self.event_count = sequence
            end
        end
    end
end

-- Run the code of each definition event in order, so each definition's code compiles with
-- the macros of its time. A removal removes its definition. Variants of one action have
-- an event each with the same code, and the code runs once. A definition that fails goes
-- in self.problems.
function Kernel:load_definitions()
    local next_time = self.event_log:each(DEFINED, "????", {n=4}, self.id_of, self.person_of, self.event_log:latest(),
        false)
    local last_code, last_definer
    while true do
        local sequence, number, definer, kind, name, code = next_time()
        if not sequence then break end
        local _, _, time = self.event_log:by_sequence(sequence)
        self:note_rule(number, kind, name, code, definer, time)
        if code == nil then
            self:remove_definition(kind, name)
        elseif code ~= last_code or definer ~= last_definer then
            self.statement_defines[code], self.current_rule = true, number
            local ok, err = self:run(function() self.nomsu.environment:run(code) end, SILENT)
            self.current_rule = nil
            if not ok then self.problems[#self.problems + 1] = "rule " .. number .. ": " .. describe(err) end
        end
        last_code, last_definer = code, definer
    end
end

-- Note a rule (see self.rules). A rule is the latest one for its key.
function Kernel:note_rule(number, kind, name, code, definer, time)
    local key = kind .. ": " .. name
    self.rules[number] = {key=key, code=code, definer=definer, time=time}
    self.owners[key] = number
end

-- Remove a definition, like a statement that removes it (see analysis.split). Only
-- panels, sections of menus and pages, and listeners can be removed.
function Kernel:remove_definition(kind, name)
    if kind == "panel" or kind == "feed" then
        views.remove_named(self[kind .. "s"], name)
    elseif kind == "menu" or kind == "page" then
        local stub, section = string.match(name, "^(.-): (.*)$")
        local clickable = stub and self.clickables[stub]
        if clickable then views.remove_named(clickable[kind], section) end
    elseif kind == "listener" then
        local event, key = string.match(name, "^(.-): (.*)$")
        local _, i = find_by(event and self.events[event] or {}, "key", key)
        if i then table.remove(self.events[event], i) end
    end
end

-- Report that a listener for an event failed to the server's log and to the person who
-- sent the request, like 'Doing (tally $prop) after ($person voted on $prop) failed:
-- ...'.
function Kernel:listener_failed(stub, listener, err)
    local what = "Doing (" .. listener.label .. ") after (" .. analysis.event_pattern(self, stub) .. ") failed: "
    self.effects.print(what .. for_log(err) .. "\n")
    local id = self.handling and self.people.ids[self.handling.person]
    if id then self.effects.notice(id, what .. short(err)) end
end

-- Record one of the events that only the kernel records (see Kernel:guard)
function Kernel:record_own(stub, ...)
    self.recording_own = true
    local ok, result = pcall(self.fire, self, stub, ...)
    self.recording_own = nil
    if not ok then error(result, 0) end
    return result
end

-- Whether the kernel has enacted a proposal
function Kernel:was_enacted(prop)
    return self.event_log:last(ENACTED, "=", {n=1, prop}, self.id_of, nil, 0, self:visible_count()) ~= nil
end

-- An event as code, like '(Person "carol") became a moderator', for a dry run's report.
-- `args` is the event's arguments. Text that isn't a reference is cut short. A timer's
-- scheduling event shows as its call, like "(end the voting on (Proposal 3)) was
-- scheduled for (Timestamp 1700000000)". The call leaves out the action's nil arguments
-- at the end.
function Kernel:event_text(stub, args)
    if stub == timers.SCHEDULED then
        local call = {n=timers.MAX_TIMER_ARGUMENTS}
        for i = 1, call.n do call[i] = args[i + 1] end
        while call.n > 0 and call[call.n] == nil do call.n = call.n - 1 end
        return "(" .. self:event_text(args[1], call) .. ") was scheduled for "
            .. references.timestamp(args[timers.MAX_TIMER_ARGUMENTS + 2])
    end
    local function value_text(value)
        local id = self.people.ids[value]
        if id then return references.person(id) end
        if type(value) == "string" then
            if self:reference(value) then return value end
            local line = self.summary(value)
            return '"' .. string.gsub(line, '["$\n]', "") .. '"'
        end
        if type(value) == "boolean" then return value and "(yes)" or "(no)" end
        if value == nil then return "(nil)" end
        if type(value) == "table" then return "{...}" end
        return tostring(value)
    end
    local _, numbers = string.gsub(stub, "%f[%w]%d+%f[%W]", "")
    local texts = {}
    for i = 1, math.max(numbers, args.n or #args) do texts[i] = value_text(args[i]) end
    return analysis.filled(stub, texts)
end

-- An action as people write it, like "(censor $message $why)", from its stub, like
-- "censor"
function Kernel:label(stub)
    return "(" .. analysis.event_pattern(self, stub) .. ")"
end

-- A person's profile from their last ($person set their profile to $profile) event, or
-- nil. While the rules run again, nobody has a profile, so a rule that runs again defines
-- the same things whoever has come to the game since.
function Kernel:profile(id)
    if self.setting_up or type(id) ~= "string" then return nil end
    return self.event_log:latest_second(PROFILED, id, self.event_count, self.person_of)
end

-- The IDs of everyone who has come to the game, in the order that they came. While the
-- rules run again, the list is empty, like Kernel:profile.
function Kernel:everyone_ids()
    if self.setting_up then return {} end
    return self.event_log:firsts(PROFILED, self.event_count)
end

-- Everyone's profile, by their ID
function Kernel:profiles()
    local profiles = {}
    for _, id in ipairs(self:everyone_ids()) do profiles[id] = self:profile(id) end
    return profiles
end

-- The number of rules, including the rules that aren't in force any more
function Kernel:rule_count()
    return #self.rules
end

-- The code of the rule with a number, or nil for a removal or a missing rule
function Kernel:rule_code(number)
    local rule = self.rules[number]
    return rule and rule.code
end

-- The code of every rule, in order of the rules' numbers. A removal's code is "".
function Kernel:rule_texts()
    local texts = {}
    for number = 1, #self.rules do texts[number] = self:rule_code(number) or "" end
    return texts
end

-- Whether the rule with a number is in force. A rule is in force while it's the latest
-- definition of its key, unless it's a removal.
function Kernel:rule_in_force(number)
    local rule = self.rules[number]
    return rule ~= nil and rule.code ~= nil and self.owners[rule.key] == number
end

-- Run an event's checks before the event happens. The checks stop the event by failing.
-- Checks don't run while the rules run again. Only the kernel records its own events.
function Kernel:guard(stub, ...)
    -- The kernel's permission covers only this event, and not the events of its listeners
    local own = self.recording_own
    self.recording_own = nil
    if self.setting_up then return end
    if (KERNEL_ONLY[stub] or stub == DEFINED) and not own then
        error("Only the kernel records (" .. analysis.event_pattern(self, stub) .. ").", 0)
    end
    local checks = self.event_checks[stub]
    if checks then checks(...) end
end

-- The number of the last event that the rules can see. While the rules run again (see
-- Kernel.new), the rules see no events.
function Kernel:visible_count()
    return self.setting_up and 0 or self.event_count
end

-- The handle of the time that an event happened, from its stub and ordinal. (The second
-- argument, the event's sequence number, isn't part of a handle.) A private event's handle
-- has its scope, which is the reader's unless `scope` is given, like (Private
-- "guest:alice" 3). A public event's handle is its name with the ordinal, like (Proposal
-- 7), or (Event 12) for an event without a name.
function Kernel:handle_of(stub, _, ordinal, scope)
    if self.private_events[stub] then
        return references.call("Private $ $", {scope or self.reader, ordinal})
    end
    local name = self.event_names[stub]
    if name then return references.call(name.pattern, {ordinal}) end
    return references.event(ordinal)
end

-- Run code in a scope until the result is closed, like (local _ <close> =
-- self:in_scope(...)). `reader` is the ID of the person whose private events the code's
-- queries read (see EventLog.reader), or nil for public events only. `writer` is the ID
-- of the person in whose scope the code's private events happen, or nil if the code can't
-- make private events happen. `private_only` is true for code that can only make private
-- events happen, like a private event's checks and listeners.
local scope_closer = {__close=function(saved)
    local self = saved.sandbox
    self.reader, self.writer, self.private_only = saved.reader, saved.writer, saved.private_only
    self.event_log.reader = saved.reader
end}
function Kernel:in_scope(reader, writer, private_only)
    local saved = setmetatable({sandbox=self, reader=self.reader, writer=self.writer,
        private_only=self.private_only}, scope_closer)
    self.reader, self.writer, self.private_only = reader, writer, private_only or nil
    self.event_log.reader = reader
    return saved
end

-- The sequence number, stub, time in milliseconds and scope of the time that a handle
-- refers to, or nil if the rules can't see such a time
function Kernel:occurrence(handle)
    local name, args = self:reference(handle)
    if not name then return nil end
    local sequence
    if name == "Event" then
        local number = math.tointeger(args[1])
        local function is_named(stub) return self.event_names[stub] end
        sequence = number and self.event_log:by_public_number(number, is_named)
        -- An event without a name that hasn't happened yet can be any kind of event
        if self.reads and not sequence then self.reads.every = true end
    elseif name == "Private" then
        -- The code can read a private event of its reader, or the event that the kernel is
        -- delivering (see Kernel:deliver)
        if args[1] ~= self.reader and handle ~= self.delivering then return nil end
        sequence = self.event_log:by_private_number(args[1], args[2])
        -- A private event that hasn't happened yet can be any kind of event
        if self.reads and not sequence then self.reads.every = true end
    elseif self.named_events[name] then
        sequence = self.event_log:by_ordinal(self.named_events[name], args[1])
    end
    local upto = self:visible_count()
    if not sequence or sequence < 1 or sequence > upto then return nil end
    local stub, _, time, _, scope = self.event_log:by_sequence(sequence)
    if not stub then return nil end
    if name == "Private" then
        if not self.private_events[stub] then return nil end
    elseif self.private_events[stub] or (name == "Event") ~= (self.event_names[stub] == nil) then
        return nil
    end
    return sequence, stub, time, scope
end

-- The person who sent the request that the game is handling, if the request matches a
-- pattern (see kernel/actions.lua). `stub` is the request's type. The result is nil while
-- code other than the request's handler runs, like a listener, a timer or a proposal's
-- code.
function Kernel:saying(stub, mask, values)
    local handling = self.handling
    if not handling or #self.listener_stack > 0 or self.timing > 0 or self.proposal then return nil end
    local request = handling.request
    if type(request) ~= "table" or request.type ~= stub then return nil end
    local args = type(request.args) == "table" and request.args or {}
    local quoted = self.quoted[stub] or {}
    for i = 1, #mask do
        if string.sub(mask, i, i) == "=" then
            local wanted, given = values[i], args[i]
            if quoted[i] then wanted, given = tostring(wanted), tostring(given) end
            if wanted ~= given then return nil end
        end
    end
    return handling.person
end

-- A key for the entry, the events and the time, which a dry run's report depends on
function Kernel:state_key()
    return table.concat({tostring(self.entry_number), self.event_count, tostring(self.now)}, " ")
end

-- The problem with a rule that replaces one of the kernel's internals, one of Nomsu's own
-- actions or one of Lua's functions (see self.base)
function Kernel:base_problem(name)
    local pattern = analysis.event_pattern(self, Text.from_lua_id(name))
    return "Rules can't redefine (" .. pattern .. "), since the kernel or Nomsu needs it. "
        .. "Give the action another name."
end

-- Have the rules handle an entry from the history. `number` is the entry's number in the
-- history. Return whether the rules handled the entry, and then the answer or the error.
-- The answer is a plain copy of the result of (handle $event). An entry with a profile
-- instead of a request records ($person set their profile to $profile), and the rules
-- don't handle the entry. A person's first profile is how they come to the game. An alarm entry runs the timers
-- that are due.
--
-- The rules handle the entry in a transaction. If the rules fail, the rollback puts the
-- sandbox back as if nobody made the request. The rollback also undoes the effects'
-- changes to Lua values outside the sandbox. So this function calls effects.failed()
-- before the rollback, and returns the result third, like the text that the code printed.
-- The result has to be a new table, or the rollback undoes it too. If the entry worked,
-- self.handled_tries has the results of the tries.
local FAILED = {}
function Kernel:handle(entry, effects, number)
    local runtime = self.nomsu.environment.RUNTIME_ENV
    -- No listener is running before the entry, even after a failure that left one running
    self.listener_stack, self.timing = {}, 0
    if entry.profile then
        -- The kernel records the profile as an event. A failure is the kernel's own error.
        self.now, self.entry_number = entry.time, number
        local ok, err = self:run(function()
            return self:record_own(PROFILED, self:person(entry.person), entry.profile)
        end, effects or SILENT)
        self.now, self.entry_number = nil, nil
        if not ok then error(err, 0) end
        return true
    end
    if not entry.alarm then
        -- The rules can change $event, but (handle $event) uses the kernel's own copy
        local person = self:person(entry.person)
        self.handling = {person=person, request=self:from_plain(entry.request), replies=0, deliveries={}}
        runtime.event = {person=person, request=self:from_plain(entry.request)}
    end
    self.delivered_bytes = 0
    -- While the sandbox handles the entry, its events have the entry's time. The rules
    -- read times only from events, so a replay gives the rules the same times.
    self.now, self.entry_number = entry.time, number
    -- Each entry's random numbers come from the game's secret and the entry's number, so
    -- a replay gives the same random numbers
    local seed = hmac.new(self.event_log:fact("secret"), "sha256"):final(tostring(number))
    self.nomsu.environment.RANDOM.seed(string.unpack(">I4", seed))
    local ok, result = pcall(self.transaction, self, function()
        local code = entry.alarm and "kernel run timers" or "return (handle $event)"
        -- A request's handler reads public events, and its private events happen in the
        -- scope of the person who sent it (see Kernel:fire)
        local _ <close> = self:in_scope(nil, not entry.alarm and entry.person or nil)
        local ran, answer = self:run(code, effects)
        -- Each run starts a new list of tries, so the handler's tries are kept before the
        -- deliveries run
        local tried = self.tried
        if ran and self.handling then self:deliver_all(effects) end
        if ran then
            -- If a rule kept data in a variable, the rollback undoes the request
            local kept, problem = pcall(self.check_variables, self)
            if not kept then ran, answer = false, problem end
        end
        if not ran then error({FAILED, answer, effects and effects.failed and effects.failed()}, 0) end
        self.handled_tries = tried
        return answer
    end)
    local salvaged
    -- Any other error is the kernel's own error, and the rollback undoes the entry the
    -- same way
    if not ok and type(result) == "table" and result[1] == FAILED then result, salvaged = result[2], result[3] end
    runtime.event, self.handling = nil, nil
    self.now, self.entry_number = nil, nil
    return ok, result, salvaged
end

-- Run the deliveries of the request that the game is handling (see kernel_deliver), after
-- the request's handler. Each delivery runs the rules' delivery hook in the recipient's
-- scope, with the delivered event's handle and the recipient, in a transaction of its own.
-- The hook reads the delivered event, the public events and the recipient's private
-- events, and it decides what happens in the recipient's scope. The hook can make a copy
-- of the event, or nothing. A delivery that fails does nothing, and nobody hears about it,
-- so the sender's reply never depends on the recipient. Nobody is saying anything while a
-- hook runs. A hook can't try enacting code, since the entry records only the handler's
-- tries.
function Kernel:deliver_all(effects)
    local deliveries, handling = self.handling.deliveries, self.handling
    if #deliveries == 0 then return end
    effects = setmetatable({try=function() error("A delivery can't try enacting code.", 0) end},
        {__index=effects or SILENT})
    local stub = self.hooks.delivery
    local fn = stub and rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(stub))
    self.handling = nil
    for _, delivery in ipairs(deliveries) do
        if type(fn) == "function" then
            self:run(function()
                self:atomically(function()
                    local _ <close> = self:in_scope(delivery.recipient, delivery.recipient, true)
                    self.delivering = delivery.handle
                    local ok, err = pcall(fn, delivery.handle, self:person(delivery.recipient))
                    self.delivering = nil
                    if not ok then error(err, 0) end
                end)
            end, effects)
        end
    end
    self.handling = handling
end

-- Replay the entries of the history at some indices, in order. Return the errors that
-- happened. The error format is {entry=number, err=error}.
function Kernel:replay(history, indices)
    local failures = {}
    for _, i in ipairs(indices) do
        local entry = history[i]
        -- An entry that failed did nothing, so there's nothing to replay
        if not entry.failed then
            -- The game never saves an entry that the sandbox can't handle. So this
            -- failure only happens when the game replays the history after the code
            -- changes.
            local handled, ok, err = pcall(self.handle, self, entry, replaying(entry), i)
            if not handled then ok, err = false, ok end
            if not ok then failures[#failures + 1] = {entry=i, err=err} end
        end
    end
    return failures
end

-- Timers (see kernel/timers.lua)
Kernel.schedule, Kernel.cancel, Kernel.is_pending, Kernel.next_due, Kernel.run_timers =
    timers.schedule, timers.cancel, timers.is_pending, timers.next_due, timers.run

Kernel.starting_rules, Kernel.KERNEL = starting_rules, kernel_code
-- The capture check skips the functions that this file makes (see kernel/enactment.lua)
Kernel.SOURCE = debug.getinfo(1, "S").source

-- The kernel's methods that other files define, by the part of the game that they're
-- about
for _, module in ipairs({analysis, views, reading, enactment, attestations}) do
    for name, fn in pairs(module.methods) do
        assert(rawget(Kernel, name) == nil, name)
        Kernel[name] = fn
    end
end

return Kernel
