-- Everything that the game's Nomsu code can call (see KERNEL.md). There are three parts.
-- The stdlib's actions and the kernel's actions are by stub, and the rules can redefine
-- them. The kernel's internals are globals with "kernel_" before their names, which the
-- Lua code of the kernel's macros calls (see kernel.nom). The compile-time helpers build
-- that Lua code as Nomsu compiles the macros.
local Text = require("text")
local LuaCode = require("code_obj").LuaCode
local analysis = require("kernel.analysis")
local Limits = require("nomsu_limits")
local plain_data = require("plain_data")
local MAX_ARGUMENTS = require("storage.events").MAX_ARGUMENTS
local references = require("references")
local views = require("kernel.views")
local tables = require("tables")
local timers = require("kernel.timers")
local in_seconds, SCHEDULED, MAX_TIMER_ARGUMENTS = timers.in_seconds, timers.SCHEDULED, timers.MAX_TIMER_ARGUMENTS
local find_by, sorted_keys = tables.find_by, tables.sorted_keys
local define_named, remove_named = views.define_named, views.remove_named

local MAX_REPLIES = 8 -- views that handling one request can send back to its sender

-- The stubs of the kernel's own references (see references.lua). Only the definition
-- event can be called (Rule $n), and no event can have another of these names.
local KERNEL_REFERENCES = {Person=true, Timestamp=true, Rule=true, Event=true, Private=true}

-- The instructions that each query of the events costs, and each event that (for each
-- time ...) visits. SQLite does the work, and Nomsu can't count SQLite's work.
local QUERY_COST = 1000
local VISIT_COST = 100

-- A deep copy of a report, so code that changes the copy can't change the kernel's
-- report. People and tables with a metatable stay the same, so rules can still compare
-- people.
local function report_copy(value, people)
    if type(value) ~= "table" or getmetatable(value) or people.ids[value] then return value end
    local c = {}
    for k, v in next, value do c[k] = report_copy(v, people) end
    return c
end

local actions = {}

-- The kernel's hooks, with the number of arguments of each hook's action (see
-- kernel_hook)
local HOOKS = {protection=0, delivery=2, titles=2}
-- The most events that one request can deliver (see kernel_deliver)
local MAX_DELIVERIES = 20
actions.HOOKS = HOOKS

-- The events that only the kernel records, so only the kernel defines them (see
-- kernel.nom)
local KERNEL_ONLY = {["proposal 1 was enacted"]=true, ["1 went off at"]=true, ["1 set their profile to"]=true,
    [SCHEDULED]=true}
-- The stubs of the events that the kernel reads
local ENACTED, DEFINED = "proposal 1 was enacted", "1 defined the 2 3 as"
local PROFILED = "1 set their profile to"
actions.ENACTED, actions.DEFINED, actions.PROFILED, actions.KERNEL_ONLY = ENACTED, DEFINED, PROFILED, KERNEL_ONLY

-- The stdlib: general-purpose actions for text, lists and lengths of time, by stub.
-- Nothing in the stdlib is about the game, so the rules can use these actions without
-- defining them. The rules' limits count these functions' instructions like the rules'
-- own instructions. Each function here takes time linear in the length of its text, since
-- the limits don't count the time inside Lua's string functions.
local stdlib = {}

-- Text without whitespace at the start or the end
stdlib["1 with whitespace trimmed"] = function(text) return views.trimmed(Text(text)) end

-- Text with four spaces at the start of each line
stdlib["1 indented"] = function(text) return "    " .. (string.gsub(Text(text), "\n", "\n    ")) end

-- The first line of some text that isn't blank, without whitespace at the start or the
-- end, or nil if every line is blank
stdlib["the first nonblank line of"] = function(text)
    for line in string.gmatch(Text(text), "[^\n]+") do
        local trimmed = views.trimmed(line)
        if trimmed ~= "" then return trimmed end
    end
    return nil
end

-- The number of Unicode codepoints in some text, like 1 for "🐱" and 2 for "👍🏽". Each byte
-- that isn't part of valid UTF-8 counts as one codepoint.
stdlib["the number of codepoints in"] = function(text)
    text = Text(text)
    local count, at = 0, 1
    while at <= #text do
        local length, bad = utf8.len(text, at)
        if length then return count + length end
        count, at = count + utf8.len(text, at, bad - 1) + 1, bad + 1
    end
    return count
end

-- Text cut short to at most some number of bytes. The text is cut after the last word
-- that fits, if a word fits. Otherwise the text is cut between two UTF-8 codepoints. Text
-- that fits isn't changed.
stdlib["1 cut short to 2 bytes"] = function(text, most)
    text = Text(text)
    if type(most) ~= "number" then error("The most bytes has to be a number, like 48.", 0) end
    if #text <= most then return text end
    if most < 1 then return "" end
    local words = string.match(string.sub(text, 1, most + 1), "^(.*%S)%s")
    if words then return words end
    return string.sub(text, 1, utf8.offset(text, 0, most + 1) - 1)
end

-- Items joined into a phrase with a conjunction, like "a, b and c" or "a or b"
stdlib["1 joined in a phrase with"] = function(items, conjunction)
    local texts = {}
    for i, item in ipairs(items) do texts[i] = Text(item) end
    if #texts < 2 then return texts[1] or "" end
    local last = table.remove(texts)
    return table.concat(texts, ", ") .. " " .. Text(conjunction) .. " " .. last
end

-- A short summary of some Nomsu code, like "when $p says (foo)…" (see views.summary). The
-- summary shows at most some number of codepoints.
stdlib["the summary of the code 1 in 2 codepoints"] = function(code, most)
    if type(most) ~= "number" then error("The most codepoints has to be a number, like 48.", 0) end
    return views.summary(Text(code), most)
end

-- Lengths of time, in seconds, like (the time of $handle). For example, (how long
-- proposals stay open) can mean (7 days).
local UNITS = {{"day", 86400}, {"hour", 3600}, {"minute", 60}, {"second", 1}}
for _, unit in ipairs(UNITS) do
    local word, seconds = unit[1], unit[2]
    local function length(n) return n * seconds end
    stdlib["1 " .. word], stdlib["1 " .. word .. "s"] = length, length
end

-- A length of time as text, like "2 hours, 3 minutes". The time is rounded up to whole
-- seconds.
stdlib["how long 1 is"] = function(seconds)
    if type(seconds) ~= "number" then error("A length of time has to be a number of seconds, like 60.", 0) end
    local left = math.ceil(seconds)
    local parts = {}
    for _, unit in ipairs(UNITS) do
        local word, size = unit[1], unit[2]
        local n = left // size
        if n > 0 then parts[#parts + 1], left = n .. " " .. word .. (n == 1 and "" or "s"), left - n * size end
    end
    return #parts == 0 and "0 seconds" or table.concat(parts, ", ")
end

-- The Lua code that the kernel's macros compile to (see kernel.nom). These functions
-- build the Lua code from the syntax trees of the code that Nomsu is compiling. `env` is
-- the Nomsu environment that's compiling the code. Each function fails with a compile
-- error at the wrong code. The error shows a correct use, like `example`. A sealed
-- sandbox compiles code with the values on Nomsu's root, so the compile-time helpers wrap
-- these functions (see actions.of). Functions that kernel.nom defines aren't on the root.
local macros = {}

-- Fails unless some code is a call of an action
local function check_action(env, tree, example)
    if type(tree) ~= "table" or tree.type ~= "Action" then
        env.at_1_fail(tree, "Compile error: This needs " .. example .. ".")
    end
end

-- The events that code gives to (after ...) or (stop doing ...), as a list of syntax
-- trees. The code can give one event or a list of events, like {(a), (b)}.
function macros.events_in(env, events, example)
    local list = {events}
    if type(events) == "table" and events.type == "Action" and events:get_stub() == "table" then
        list = events[2] or {}
    end
    if #list == 0 then env.at_1_fail(events, "Compile error: This needs at least one event.") end
    for _, event in ipairs(list) do check_action(env, event, example .. ", or a list of them") end
    return list
end

-- The listener that does a call after an event, as Lua code for the arguments of
-- kernel_after: the event's stub, the action's stub, the positions of the event's
-- arguments that the action gets, and the listener's label (see analysis.listener_key).
-- Each of the event's arguments has to be a different variable. The call has to be an
-- action that a rule or the kernel defines, not a compile rule like (if ...).
function macros.listener_of(env, event, call)
    local seen = {}
    for _, arg in ipairs(event:get_args()) do
        if arg.type ~= "Var" or seen[arg:as_var()] then
            env.at_1_fail(arg, "Compile error: Each of the event's arguments has to be a different variable. "
                .. "To do something only for some arguments, check the arguments in the action.")
        end
        seen[arg:as_var()] = true
    end
    check_action(env, call, "an action to do, like (check the outcome of $prop)")
    if env.COMPILE_RULES[call:get_stub()] then
        env.at_1_fail(call, "Compile error: What's done after an event has to be an action that a rule defines, "
            .. "not (" .. call:get_stub() .. "). To do several things, define an action that does them.")
    end
    local key, label, positions = analysis.listener_key(event, call)
    if not key then
        env.at_1_fail(label, "Compile error: Each argument of the action has to be one of the event's variables.")
    end
    return Text.as_lua(event:get_stub()) .. ", " .. Text.as_lua(call:get_stub()) .. ", {"
        .. table.concat(positions, ", ") .. "}, " .. Text.as_lua(label)
end

-- The key of a definition, as Lua code for the key's text, like "action: decide" for the
-- action (decide $prop). `kind` is "action", "event", "handler" or "listener". A
-- listener's definition is the call after an event (see analysis.listener_key).
function macros.definition_key(env, kind, tree, call)
    check_action(env, tree, "a call, like (the definition of action (decide $prop))")
    local key = tree:get_stub()
    if kind == "listener" then
        key = analysis.listener_key(tree, call)
        if not key then env.at_1_fail(call, "Compile error: Each argument has to be one of the event's variables.") end
    end
    return Text.as_lua(kind .. ": " .. key)
end

-- A query of an event (see macros.match_query). The event's first arguments match `mask`
-- and `values`, and its other arguments match the syntax trees in `args`.
local function query_of(env, stub, mask, values, args)
    local first, captures, vars, seen = #mask, {}, {}, {}
    for j, arg in ipairs(args) do
        local i = first + j
        local wildcard = arg.type == "Action" and arg:get_stub() == "?"
        local captured = wildcard and arg:get_args()[1]
        if wildcard and captured == nil then
            mask[i] = "_"
        elseif wildcard then
            if captured.type ~= "Var" or #arg:get_args() > 1 then
                env.at_1_fail(arg, "Compile error: Only a variable can be captured, like ?$id.")
            end
            local var = env:compile(captured):text()
            if seen[var] then env.at_1_fail(arg, "Compile error: A variable can only be captured once.") end
            mask[i], captures[i], seen[var] = "?", var, true
            vars[#vars + 1] = var
        else
            mask[i] = "="
            values[#values + 1] = LuaCode("[", tostring(i), "] = ", env:compile(arg))
        end
    end
    local count = #mask
    local lua_values = LuaCode("{n = ", tostring(count))
    for _, value in ipairs(values) do lua_values:add(", ", value) end
    lua_values:add("}")
    local query = {stub=stub, captures=captures, vars=vars}
    query.call = LuaCode(Text.as_lua(stub), ", ", Text.as_lua(table.concat(mask)), ", ", lua_values)
    if #vars > 0 then
        local params, sets = {}, {}
        for i = 1, count do params[i] = "_event_arg_" .. i end
        for i, var in pairs(captures) do sets[#sets + 1] = var .. " = _event_arg_" .. i end
        query.setter = LuaCode("function(", table.concat(params, ", "), ") ", table.concat(sets, "; "), " end")
        query.setter:add_free_vars(vars)
    end
    query.args = LuaCode(query.call, ", ", query.setter or "nil")
    return query
end

-- How a query of the events, like (the last time ...), matches them. A query's event
-- looks like ($person submitted proposal (?) with ID ?$id). (?) matches any argument, and
-- ?$var captures an argument. Any other argument has to equal the event's argument. The
-- query format is {stub, call, captures, vars, setter, args}. `stub` is the event's stub.
-- `call` is Lua code for three values: the stub, a mask with a character for each
-- argument, and a table of the values that arguments have to equal (see
-- storage/events.lua). `captures` has the Lua names of the variables for the captured
-- arguments, by position. `vars` is the list of those Lua names. `setter` is Lua code for
-- a function that takes the event's arguments and puts the captured arguments in their
-- variables. `setter` is nil if the query captures no arguments. `args` is Lua code for
-- the values of `call` and then `setter`, with nil in place of a missing setter.
function macros.match_query(env, event, example)
    check_action(env, event, example)
    return query_of(env, event:get_stub(), {}, {}, event:get_args())
end

-- Fail unless some code is a call of an action that a timer can run, like (end the voting
-- on $prop). The call can have at most MAX_TIMER_ARGUMENTS arguments.
local function check_timer_call(env, call, example)
    check_action(env, call, example)
    if #call:get_args() > MAX_TIMER_ARGUMENTS then
        env.at_1_fail(call, "Compile error: A scheduled action can have at most " .. MAX_TIMER_ARGUMENTS
            .. " arguments.")
    end
end

-- The Lua code for the action that (schedule ...) does later, like (end the voting on
-- $prop). The code gives two values: the action's stub, and a table of the action's
-- arguments (see timers.schedule). The code evaluates the arguments when the (schedule
-- ...) statement runs, not when the action runs.
function macros.scheduled_call(env, call, example)
    check_timer_call(env, call, example)
    local args = call:get_args()
    local lua = LuaCode(Text.as_lua(call:get_stub()), ", {n = ", tostring(#args))
    for _, arg in ipairs(args) do lua:add(", ", env:compile(arg)) end
    lua:add("}")
    return lua
end

-- How a query of the timers, like (the last timer for (end the voting on ?$prop)),
-- matches the events that schedule them (see kernel/timers.lua). The call's stub has to
-- equal the timer's action, and the call's arguments match the action's arguments like an
-- event's arguments (see macros.match_query). The query matches any due time.
function macros.timer_query(env, call, example)
    check_timer_call(env, call, example)
    return query_of(env, SCHEDULED, {"="}, {LuaCode("[1] = ", Text.as_lua(call:get_stub()))}, call:get_args())
end

-- The Lua code for (after $events do $call) or (stop doing $call after $events). Each of
-- the events gets a call of `internal` with the listener (see macros.listener_of), like
-- kernel_after.
function macros.listeners_lua(env, events, call, internal, example)
    local lines = {}
    for i, event in ipairs(macros.events_in(env, events, example)) do
        lines[i] = internal .. "(" .. macros.listener_of(env, event, call) .. ");"
    end
    return LuaCode(table.concat(lines, "\n"))
end

-- The Lua code for (for $handle in times $event $body). The code loops over the times
-- that an event happened, in chronological order or newest first. The loop puts each
-- time's handle in `handle`, and the captured arguments in variables that are local to
-- the loop.
function macros.times_loop(env, handle, event, body, newest_first)
    if type(handle) ~= "table" or handle.type ~= "Var" then
        env.at_1_fail(handle, "Compile error: This needs a variable for each time's handle, like "
            .. "(for $vote in times (?$voter voted (?)): ...).")
    end
    local query = macros.match_query(env, event, "an event, like (for $vote in times ($player voted $vote)"
        .. (newest_first and " newest first" or "") .. ": ...)")
    local var = env:compile(handle):text()
    local params, captured, names = {var}, {}, {}
    for i = 1, #event:get_args() do params[i + 1] = "_event_arg_" .. i end
    for i, name in pairs(query.captures) do captured[#captured + 1], names[#names + 1] = name, "_event_arg_" .. i end
    local lua = LuaCode("for ", table.concat(params, ", "), " in kernel_each_time(", query.call, ", ",
        tostring(newest_first), ") do")
    if #captured > 0 then lua:add("\n    local ", table.concat(captured, ", "), " = ", table.concat(names, ", ")) end
    -- (do next) and (do next $var) go to the end of the loop's body
    local labels = {"::continue::", "::continue_" .. var .. "::"}
    for _, name in ipairs(captured) do labels[#labels + 1] = "::continue_" .. name .. "::" end
    lua:add("\n    ", env:compile(body), "\n    ", table.concat(labels, " "), "\nend")
    lua:remove_free_vars({var, table.unpack(captured)})
    return lua
end

-- The Lua code for the events that the last time of an event has to come after, in (the
-- last time $event since $other). `other` is an event or a list of events (see
-- macros.events_in). The code gives the number of the last time that any of the events
-- happened, or 0.
function macros.since_query(env, other, example)
    local calls = {}
    for i, event in ipairs(macros.events_in(env, other, example)) do
        calls[i] = LuaCode("kernel_last_sequence(", macros.match_query(env, event, example).call, ")")
    end
    local lua = LuaCode("kernel_latest(")
    for i, call in ipairs(calls) do lua:add(i > 1 and ", " or "", call) end
    lua:add(")")
    return lua
end

-- How a check matches the request that the game is handling, in (the person who is saying
-- $pattern). The pattern looks like (vote yes on $prop). (?) matches any argument, and
-- any other argument has to equal the request's argument. A block with one thing in it,
-- like $code in (propose: $code), is that thing. The result is Lua code for the request's
-- type, a mask and the values, like the call of macros.match_query.
function macros.saying_query(env, pattern)
    check_action(env, pattern, "a request, like (vote yes on $prop)")
    local args = {}
    for i, arg in ipairs(pattern:get_args()) do
        if arg.type == "Block" and #arg == 1 then arg = arg[1] end
        if arg.type == "Action" and arg:get_stub() == "?" and #arg:get_args() > 0 then
            env.at_1_fail(arg, "Compile error: A request's arguments can't be captured. Use (?) for any argument.")
        end
        args[i] = arg
    end
    return query_of(env, pattern:get_stub(), {}, {}, args).call
end

-- The variables in a syntax tree, as a list of the variables' trees
local function variables_in(tree, found)
    found = found or {}
    if type(tree) ~= "table" then return found end
    if tree.type == "Var" then
        found[#found + 1] = tree
        return found
    end
    for _, child in ipairs(tree) do variables_in(child, found) end
    return found
end

-- Fail unless the events of a state predicate, like ($message is hidden) is true from
-- ($message was hidden by (?)) until ($message was shown again), use only the
-- predicate's own variables. Any other variable in an event would have to equal a
-- variable that nothing sets.
function macros.check_state_predicate(env, predicate, start, stop)
    check_action(env, predicate, "an action, like ($message is hidden)")
    local own = {}
    for _, arg in ipairs(predicate:get_args()) do
        if arg.type ~= "Var" then
            env.at_1_fail(arg, "Compile error: Each of the action's arguments has to be a variable.")
        end
        own[arg:as_var()] = true
    end
    for _, events in ipairs({start, stop}) do
        for _, var in ipairs(variables_in(events)) do
            if not own[var:as_var()] then
                env.at_1_fail(var, "Compile error: The events can only use the action's variables. "
                    .. "Use (?) for any other argument.")
            end
        end
    end
end

-- The stub of an action, as Lua code for the stub's text. For example, the stub of
-- (censor $message $why) is "censor". If `named` is a list, the action's syntax tree is
-- added to it.
function macros.stub_of(env, tree, example, named)
    check_action(env, tree, example)
    if named then named[#named + 1] = tree end
    return Text.as_lua(tree:get_stub())
end

-- The stubs of the actions in a block, as Lua code for a list of the stubs' text. For
-- example, (actions: vote yes on $prop, vote no on $prop) gives {"vote yes on", "vote no
-- on"}. If `named` is a list, each action's syntax tree is added to it.
function macros.stubs_of(env, block, example, named)
    local list = block.type == "Block" and block or {block}
    local stubs = {}
    for _, call in ipairs(list) do
        if call.type ~= "Comment" then
            check_action(env, call, example)
            if named then named[#named + 1] = call end
            stubs[#stubs + 1] = Text.as_lua(call:get_stub())
        end
    end
    return "{" .. table.concat(stubs, ", ") .. "}"
end

-- The actions of a sandbox. The result is {actions, internals, compile_helpers}.
-- `actions` has the kernel's actions and the stdlib's actions, by stub. `internals` has
-- the kernel's internals, by name without "kernel_". `compile_helpers` has the functions
-- that go on Nomsu's root, by name.
function actions.of(self)
    -- Define a clickable call's action, unless something defines it, as the function that
    -- gives the call's text, like "(Proposal 15)"
    local function define_reference(stub, pattern)
        local runtime, id = self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(stub)
        if runtime and rawget(runtime, id) == nil then
            runtime[id] = function(...) return references.call(pattern, {...}) end
        end
    end
    -- Charge some instructions against the limits of the code that's running
    local function charge(cost)
        local limits = self.nomsu.limits
        if limits and limits.instructions then limits.instructions = limits.instructions - cost end
    end
    -- Charge a query of the events against the limits of the code that runs it, and
    -- return the number of the last event that the query can see (see
    -- Kernel:visible_count)
    local function query(stub, cost)
        self:check_is_event(stub)
        charge(cost)
        return self:visible_count()
    end
    -- Everyone who has come to the game, sorted by ID, as people
    local function runtime_everyone()
        local list = {}
        for i, id in ipairs(self:everyone_ids()) do list[i] = self:person(id) end
        return list
    end
    -- The kernel's widgets go in the view that the sandbox is computing (see
    -- Kernel:collect)
    local function add_part(part)
        local building = self.building[#self.building]
        if not building then
            error("Widgets, like (show $text), can only be shown in a panel, a menu or a reply.", 0)
        end
        building[#building + 1] = views.widget(part)
    end
    -- Each value as text, the way Nomsu writes "$value"
    local function texts(...)
        local list = {}
        for i, value in ipairs({...}) do list[i] = Text(value) end
        return list
    end
    -- Define or remove a feed or a panel, by its kind ("feed" or "panel")
    local VIEW_GRANTS = {feed="Feeds", panel="Panels"}
    local function define_view(kind, name, fn)
        self:may_define(VIEW_GRANTS[kind], fn)
        if type(name) ~= "string" or type(fn) ~= "function" then
            error("A " .. kind .. " needs a name and a function.", 0)
        end
        define_named(self[kind .. "s"], name, fn)
        self:changed_definition(kind .. ' "' .. name .. '"', nil, nil, kind .. ": " .. name)
    end
    local function remove_view(kind, name)
        self:may_define(VIEW_GRANTS[kind])
        if views.named(self[kind .. "s"], name) then
            self:changed_definition(kind .. ' "' .. name .. '"', nil, nil, kind .. ": " .. name)
        end
        remove_named(self[kind .. "s"], name)
    end
    local function text_or_nil(value) return value ~= nil and Text(value) or nil end
    local function show_bar(label, count, total, meaning)
        add_part({kind="bar", label=Text(label), count=count, total=total, meaning=text_or_nil(meaning)})
    end
    local function show_editor_button(label, draft)
        if draft == nil then draft = {} end
        if type(draft) ~= "table" then
            error("A proposal editor's draft is a table, like {.title, .description, .code}.", 0)
        end
        add_part({kind="button", label=Text(label), opens="proposal editor", proposal_title=text_or_nil(draft.title),
            proposal_description=text_or_nil(draft.description), proposal_code=text_or_nil(draft.code)})
    end
    local function show_disabled_button(label, reason)
        add_part({kind="button", label=Text(label), disabled=true, reason=text_or_nil(reason)})
    end
    -- The actions that the kernel gives the rules, by stub (see KERNEL.md). Each action's
    -- pattern comes from the stub and the names of the function's parameters.
    local stub_actions = {
        -- The text that the rules print goes to the server's log
        ["print"]=function(...) self.effects.print(Text(...) .. "\n") end,
        -- Code refers to people by their IDs, never by their names. People's names can
        -- change. The page lets people type @alice for (Person "guest:alice").
        ["Person"]=function(id) return self:person(self:referred(id, "Person")) end,
        ["everyone"]=runtime_everyone,
        ["1 is a person"]=function(value) return self.people.ids[value] ~= nil end,
        -- A time in seconds since 1970 as text that the page shows like "3 hours ago",
        -- like "Proposed $(Timestamp $when)"
        ["Timestamp"]=references.timestamp,
        -- A rule by its number, as text that the page shows as a link, like "$(Rule 6)"
        ["Rule"]=references.rule,
        -- A time that an unnamed event happened, by the event's number, like "(Event 12)"
        ["Event"]=references.event,
        -- A private event by its scope and its number in the scope, like
        -- (Private "guest:alice" 3) (see Kernel:handle_of)
        ["Private"]=function(scope, number) return references.call("Private $ $", {scope, number}) end,
        -- A timer by its number, like "(Timer 3)" (see kernel/timers.lua)
        ["Timer"]=function(n) return references.call("Timer $", {n}) end,
        -- When an event happened, in seconds since 1970, by the handle of the time
        ["the time of"]=function(handle)
            charge(QUERY_COST)
            local sequence, _, when = self:occurrence(handle)
            if not sequence then error("That isn't a time that an event happened, like (Event 12).", 0) end
            return in_seconds(when)
        end,
        -- The time of the entry that the game is handling, in seconds since 1970. While a
        -- timer runs, the time is the timer's due time. Views can't read the time, so a
        -- view never has to be worked out again only because time passed.
        ["the current time"]=function()
            if not self.now or self.viewing_views then
                error("The current time is known only while the game handles an entry.", 0)
            end
            return in_seconds(self.now)
        end,
        ["1 as a reference to"]=function(text, name)
            local stub, args = self:reference(text)
            if stub ~= name then
                error("That isn't a reference to " .. tostring(name) .. ", like (" .. tostring(name) .. " ...).", 0)
            end
            if #args == 1 then return args[1] end
            return args
        end,
        ["show"]=function(text) add_part({kind="text", text=Text(text)}) end,
        ["show heading"]=function(text) add_part({kind="heading", text=Text(text)}) end,
        ["show code"]=function(code) add_part({kind="code", code=Text(code)}) end,
        -- Whether a person is online. The page shows a dot that it keeps up to date, so a
        -- view never has to be worked out again only because someone came or went.
        ["show presence of"]=function(person)
            local id = self.people.ids[person]
            if not id then error("Only a person has a presence.", 0) end
            add_part({kind="presence", person=id})
        end,
        ["show rule"]=function(number) add_part({kind="rule", number=number}) end,
        ["show header"]=function(...) add_part({kind="header", cells=texts(...)}) end,
        ["show row"]=function(...) add_part({kind="row", cells=texts(...)}) end,
        ["show link 1 to the page of"]=function(text, reference)
            reference = Text(reference)
            if not self:reference(reference) then error("A link goes to the page of a reference, like (Post 4).", 0) end
            add_part({kind="link", text=Text(text), reference=reference})
        end,
        ["redirect to the page of"]=function(reference)
            reference = Text(reference)
            if not self:reference(reference) then
                error("A redirect goes to the page of a reference, like (Post 4).", 0)
            end
            add_part({kind="redirect", reference=reference})
        end,
        ["show bar 1 at 2 of"]=show_bar,
        ["show bar 1 at 2 of 3 as"]=show_bar,
        ["show changes"]=function(code)
            if type(code) ~= "string" then error("Only code (as text) can be shown as changes.", 0) end
            for _, part in ipairs(self:changes(code)) do add_part(part) end
        end,
        ["button 1 opens the proposal editor"]=show_editor_button,
        ["button 1 opens the proposal editor with"]=show_editor_button,
        ["disabled button"]=show_disabled_button,
        ["disabled button 1 because"]=show_disabled_button,
        ["remove feed"]=function(name) remove_view("feed", name) end,
        ["remove panel"]=function(name) remove_view("panel", name) end,
        -- Cancel a timer, and ask whether a timer is still scheduled (see
        -- kernel/timers.lua)
        ["cancel"]=function(timer) self:cancel(timer) end,
        ["1 is pending"]=function(timer) return self:is_pending(timer) end,
        ["enact 1 as"]=function(code, prop) self:enact_proposal(prop, code) end,
        -- Deliver an event to a person, like a copy of a private message (see
        -- Kernel:deliver_all). Only a request's handler can deliver, at most
        -- MAX_DELIVERIES times. The event's arguments count against the sender's daily
        -- bytes (see Game:spend).
        ["deliver 1 to"]=function(handle, person)
            local handling = self.handling
            if not handling then error("Only a person's request can deliver an event.", 0) end
            local id = self.people.ids[person]
            if not id then error("An event is delivered to a person.", 0) end
            -- The handler can deliver its own private events, though it doesn't read them
            local _ <close> = self:in_scope(self.writer, self.writer, self.private_only)
            local sequence = self:occurrence(handle)
            if not sequence then error(tostring(handle) .. " isn't an event that you can deliver.", 0) end
            if #handling.deliveries >= MAX_DELIVERIES then
                error("A request can deliver at most " .. MAX_DELIVERIES .. " events.", 0)
            end
            handling.deliveries[#handling.deliveries + 1] = {handle=handle, recipient=id}
            local args = table.pack(self.event_log:arguments(sequence, self.person_of))
            local ok, text = pcall(plain_data.serialize, args, self.id_of)
            self.delivered_bytes = (self.delivered_bytes or 0) + (ok and #text or 0)
        end,
        -- The handle of the event that the delivery hook is delivering, or nil (see
        -- Kernel:deliver_all)
        ["the delivered event"]=function() return self.delivering end,
        -- Attestations (see kernel/attestations.lua)
        ["an attestation of"]=function(handle) return self:attest(handle) end,
        ["attested event of"]=function(text) return report_copy(self:attested(text), self.people) end,
        -- What enacting some code as a proposal would do now, as a report (see
        -- Kernel:dry_run_of)
        ["the effects of enacting 1 as"]=function(code, prop)
            return report_copy(self:dry_run_of(prop, code), self.people)
        end,
        -- The problem with enacting some code as a proposal now, or nil (see
        -- Kernel:try_enacting)
        ["try enacting 1 as"]=function(code, prop) return self:try_enacting(prop, code) end,
        -- The proposal whose code is running, or nil. A dry run sets it too.
        ["the proposal being enacted"]=function() return self.proposal end,
        -- An action as people write it, like "censor $message $why", from its stub
        ["the action pattern for"]=function(stub) return analysis.event_pattern(self, stub) end,
        -- Whether a definition is protected (see Kernel:is_protected)
        ["the 1 2 is protected"]=function(kind, name) return self:is_protected(kind, name) end,
        -- The actions that a rule's code calls, as a sorted list of stubs. A rule is a
        -- number or a reference, like (Rule 6).
        ["the calls in rule"]=function(rule)
            local number = tonumber(rule) or tonumber(string.match(tostring(rule), "^%(Rule (%d+)%)$"))
            local found = {}
            -- The calls are cached only sometimes, so parsing them can't count against
            -- the limits of the running code (the replay invariant)
            local calls_in = Limits.run_unlimited(self.calls_in, self, number and self:rule_code(number) or "")
            for _, calls in next, calls_in do
                for called in next, calls do found[called] = true end
            end
            return sorted_keys(found)
        end,
        -- The calls in some code, by the stub of each action that the code defines. The
        -- code's own calls are under "". Each entry is a sorted list of stubs.
        ["the calls in code"]=function(code)
            local result = {}
            for defined, calls in next, self:calls_in(Text(code)) do result[defined] = sorted_keys(calls) end
            return result
        end,
        ["handle"]=function(event)
            -- The rules can only handle the request that the sandbox is handling.
            -- Otherwise a rule could make up a request, like a request from someone else.
            if event == nil or event ~= self.nomsu.environment.RUNTIME_ENV.event then
                error("Only the request that's being handled can be handled.", 0)
            end
            -- The rules can change $event, so the kernel uses its own copy of the request
            event = self.handling
            local request = event.request
            local handler = type(request) == "table" and self.handlers[request.type]
            if not handler then
                local kind = type(request) == "table" and tostring(request.type) or type(request)
                local id = self.people.ids[event.person]
                if id then self.effects.notice(id, "Nothing handles \"" .. kind .. "\" requests.") end
                return
            end
            local args = type(request.args) == "table" and request.args or {}
            return handler(event.person, table.unpack(args, 1, args.n or #args))
        end,
    }
    -- Note a change to a section of a menu or a page (see changed_definition). `kind` is
    -- "menu" or "page".
    local function changed_section(kind, stub, name)
        self:changed_definition(kind .. ' "' .. name .. '" on ', stub, nil, kind .. ": " .. stub .. ": " .. name)
    end
    local SECTION_GRANTS = {menu="Menus", page="Pages"}
    -- Define a section of a clickable call's menu or page (see Kernel:clickable)
    local function define_section(kind, stub, pattern, name, fn)
        self:may_define(SECTION_GRANTS[kind], fn)
        if type(name) ~= "string" or type(fn) ~= "function" then
            error("A section of a " .. kind .. " needs a name and a function.", 0)
        end
        define_named(self:clickable(stub, pattern)[kind], name, fn)
        changed_section(kind, stub, name)
    end
    local function remove_section(kind, stub, name)
        self:may_define(SECTION_GRANTS[kind])
        local clickable = self.clickables[stub]
        if clickable and views.named(clickable[kind], name) then
            changed_section(kind, stub, name)
            remove_named(clickable[kind], name)
        end
    end
    -- Note a change to a listener (see changed_definition)
    local function changed_listener(stub, label, key)
        self:changed_definition("after ", stub, " do (" .. label .. ")", "listener: " .. key)
    end
    -- The functions that the Lua code of the kernel's macros calls, by name. Each
    -- function is a global with "kernel_" before its name, like kernel_fire. In Nomsu,
    -- kernel_fire is the action (kernel fire $stub $...). No variable has that Lua name.
    -- Rules can't replace these functions (see Sandbox:check_variables).
    local internals = {
        -- Send a view with a title back to the person whose request the game is handling.
        -- fn() adds the view's widgets (see Kernel:collect). The sandbox checks the limits
        -- itself, so a replay fails in the same places as the first run (the replay
        -- invariant). A replay doesn't run the code that the first run tried (see
        -- Kernel:try_enacting). So a reply from code that's being tried doesn't count, and
        -- goes nowhere.
        reply_view=function(title, fn)
            if self.effects == self.SILENT then return end
            local handling = self.handling
            if not handling then error("Only the rules that handle a request can reply to the request.", 0) end
            if type(title) ~= "string" then error("A reply's title has to be text.", 0) end
            local parts = self:collect(fn)
            if #parts == 0 then return end
            local reply = {title=title, parts=parts}
            views.check_size(reply, "This reply can't be sent: ")
            if handling.replies >= MAX_REPLIES then
                error("That's too many replies to one request (the limit is " .. MAX_REPLIES .. ").", 0)
            end
            handling.replies = handling.replies + 1
            self.effects.reply(reply)
        end,
        add_part=add_part,
        -- Show a collapsed section with a summary. fn() adds the section's widgets.
        show_details=function(summary, fn)
            add_part({kind="details", summary=Text(summary), parts=self:collect(fn)})
        end,
        -- Show a tab, a stack or a paged list. fn() adds the widgets inside it.
        -- Consecutive tabs form one bar of tabs, and the page shows one tab at a time.
        show_tab=function(label, fn) add_part({kind="tab", label=Text(label), parts=self:collect(fn)}) end,
        show_stack=function(fn) add_part({kind="stack", parts=self:collect(fn)}) end,
        show_list=function(fn) add_part({kind="list", parts=self:collect(fn)}) end,
        -- Show a message from a person, or from the game if `sender` is nil. `time` is in
        -- seconds since 1970. fn() adds the message's widgets.
        show_message=function(message, sender, time, fn)
            local from = nil
            if sender ~= nil then
                from = self.people.ids[sender]
                if not from then error("A message is from a person or from the game.", 0) end
            end
            add_part({kind="message", reference=Text(message), from=from, time=time, parts=self:collect(fn)})
        end,
        button_code=function(templates, values) return views.button_code(self, templates, values) end,
        -- Send a request (plain data) from a player's action to the game (see (when
        -- $person says ...)). In the game's own sandbox, sending a request does nothing.
        send=function(request) self.effects.send(request) end,
        -- The handler for a type of request (see (when $person says ...))
        set_handler=function(type, handler)
            self:may_define("What players can say", handler)
            self.handlers[type] = handler
        end,
        player_action=function(stub, fn, quoted)
            self:may_define("What players can say", fn)
            if type(stub) ~= "string" or type(fn) ~= "function" or type(quoted) ~= "table" then
                error("A player's action needs a stub, a function, and which arguments are code.", 0)
            end
            self.player_actions[stub] = fn
            self.quoted[stub] = quoted
        end,
        feed=function(name, fn) define_view("feed", name, fn) end,
        panel=function(name, fn) define_view("panel", name, fn) end,
        -- A call of a clickable action gives the call's text, like "(Proposal 15)",
        -- unless something defines the action. People's sandboxes work the same way. So
        -- the rules can write a reference as a call.
        clickable=function(stub, pattern)
            self:may_define("What's clickable")
            self:clickable(stub, pattern)
            -- The kernel makes its own clickable actions before the sandbox exists, and
            -- defines those actions itself.
            define_reference(stub, pattern)
        end,
        menu=function(stub, pattern, name, fn) define_section("menu", stub, pattern, name, fn) end,
        page=function(stub, pattern, name, fn) define_section("page", stub, pattern, name, fn) end,
        remove_menu=function(stub, _, name) remove_section("menu", stub, name) end,
        remove_page=function(stub, _, name) remove_section("page", stub, name) end,
        -- Define an event with its checks, or nil for an event without checks. `name` and
        -- `pattern` are the stub and pattern of the event's name, like "Proposal" and
        -- "Proposal $", or nil. `private` is true for a private event (see Kernel:fire),
        -- which has no name. Defining an event again replaces its checks, and keeps its
        -- listeners, its times, its name and whether it's private. The handles of the
        -- event's times use the name.
        event=function(stub, fn, checks, name, pattern, private)
            self:may_define("Events", checks)
            if self.events[stub] and (self.private_events[stub] or false) ~= (private or false) then
                error("An event keeps whether it's private.", 0)
            end
            if private then self.private_events[stub] = true end
            local count = debug.getinfo(fn, "u").nparams
            if count > MAX_ARGUMENTS then
                error("An event can have at most " .. MAX_ARGUMENTS .. " arguments.", 0)
            end
            if KERNEL_ONLY[stub] and not self.loading_kernel then
                error("Only the kernel defines (" .. analysis.event_pattern(self, stub) .. "), since only the "
                    .. "kernel records it.", 0)
            end
            if stub == DEFINED and name ~= "Rule" then
                error("The kernel numbers the rules by (" .. analysis.filled(stub, {}) .. "), so the event has to "
                    .. "be called (Rule $n).", 0)
            end
            if KERNEL_REFERENCES[name] and not (stub == DEFINED and name == "Rule") then
                error("The kernel's references already use (" .. name .. " $n), so pick another name.", 0)
            end
            local old_name = self.event_names[stub]
            if self.events[stub] and (old_name and old_name.stub) ~= name then
                error("An event keeps the name that it was first defined with.", 0)
            end
            if name and self.named_events[name] and self.named_events[name] ~= stub then
                error("Another event is already called (" .. pattern .. ").", 0)
            end
            if name and not old_name then
                self.event_names[stub], self.named_events[name] = {stub=name, pattern=pattern}, stub
                self:clickable(name, pattern)
                define_reference(name, pattern)
            end
            self.events[stub] = self.events[stub] or {}
            self.event_checks[stub] = checks
            return fn
        end,
        fire=function(...) return self:fire(...) end,
        -- Register a hook: an action that the kernel calls by its stub to ask the rules
        -- something, like which definitions are protected (see Kernel:hook). The titles
        -- hook is an event that the kernel reads instead (see Kernel:titles_after).
        -- `count` is the number of the action's or the event's arguments, which has to be
        -- the hook's.
        hook=function(name, stub, count)
            self:may_define("Hooks")
            local wanted = HOOKS[name]
            if not wanted then error("The kernel has no hook called " .. tostring(name) .. ".", 0) end
            if count ~= wanted then
                error("The kernel calls the " .. name .. " hook with " .. wanted .. " arguments, so the action "
                    .. "has to have " .. wanted .. " arguments.", 0)
            end
            self:changed_definition("hook ", nil, name, "hook: " .. name)
            self.hooks[name] = stub
        end,
        -- Do an action after an event, with the event's arguments in some positions (see
        -- macros.listener_of). The listener is plain data, and the kernel calls the
        -- action by stub. The listener's rule is the rule whose code declares it. Doing
        -- the same action with the same arguments after the same event again replaces the
        -- listener.
        after=function(stub, action, positions, label)
            self:may_define("What's done after an event")
            self:check_is_event(stub)
            if type(action) ~= "string" or type(positions) ~= "table" or type(label) ~= "string" then
                error("What's done after an event needs an action, positions and a label.", 0)
            end
            local key = analysis.listener_name(stub, action, positions)
            local rule = self.current_rule
            local listeners = self.events[stub]
            changed_listener(stub, label, key)
            local listener = find_by(listeners, "key", key)
            if listener then
                listener.label, listener.rule = label, rule
            else
                listeners[#listeners + 1] = {key=key, action=action, positions=positions, label=label, rule=rule}
            end
        end,
        stop_doing=function(stub, action, positions, label)
            local key = analysis.listener_name(stub, action, positions)
            self:may_define("What's done after an event")
            local listener, i = find_by(self.events[stub] or {}, "key", key)
            if listener then
                table.remove(self.events[stub], i)
                changed_listener(stub, listener.label, key)
                return
            end
            error("(" .. tostring(label) .. ") isn't done after (" .. analysis.event_pattern(self, stub) .. ").", 0)
        end,
        -- The queries of the events. Each query gets an event's stub, and a mask and
        -- values that the event's arguments have to match (see macros.match_query).
        --
        -- The handle of the last time that an event happened after the event numbered
        -- `after`, or nil. If `set` is given, set(...) gets the captured arguments, or
        -- nils.
        last_time=function(stub, mask, values, set, after)
            local upto = query(stub, QUERY_COST)
            local found = table.pack(self.event_log:last(stub, mask, values, self.id_of, self.person_of, after or 0,
                upto))
            if set then set(table.unpack(found, 3, 2 + #mask)) end
            return found[1] and self:handle_of(stub, found[1], found[2])
        end,
        -- The number of the last time an event happened, or 0 if it hasn't
        last_sequence=function(stub, mask, values)
            local upto = query(stub, QUERY_COST)
            return (self.event_log:last(stub, mask, values, self.id_of, self.person_of, 0, upto)) or 0
        end,
        -- The greatest of some event numbers (see macros.since_query)
        latest=function(...)
            local latest = 0
            for i = 1, select("#", ...) do latest = math.max(latest, (select(i, ...))) end
            return latest
        end,
        -- Whether a handle is a time that an event happened, with arguments that match.
        -- If `set` is given, set(...) gets the captured arguments, or nils.
        is_the_time=function(handle, stub, mask, values, set)
            local upto = query(stub, QUERY_COST)
            local sequence, found_stub, _, scope = self:occurrence(handle)
            local found = {}
            if sequence and found_stub == stub and sequence <= upto then
                -- The event has happened, so the answer never changes, and the query notes
                -- no read. The query reads in the event's scope, since the code can read the
                -- event, like an event that the kernel is delivering.
                local reader = self.event_log.reader
                self.event_log.reader = scope or reader
                found = table.pack(pcall(self.event_log.last, self.event_log, stub, mask, values, self.id_of,
                    self.person_of, sequence - 1, sequence, true))
                self.event_log.reader = reader
                if not found[1] then error(found[2], 0) end
                found = table.pack(table.unpack(found, 2, found.n))
            end
            if set then set(table.unpack(found, 3, 2 + #mask)) end
            return found[1] ~= nil
        end,
        -- How many times an event has happened after the event numbered `since`, if given
        count_times=function(stub, mask, values, since)
            local upto = query(stub, QUERY_COST)
            return self.event_log:count(stub, mask, values, self.id_of, since or 0, upto)
        end,
        -- An iterator over each time an event happened, oldest or newest first. The
        -- iterator gives each time's handle and captured arguments.
        each_time=function(stub, mask, values, newest_first)
            local upto = query(stub, QUERY_COST)
            local next_time = self.event_log:each(stub, mask, values, self.id_of, self.person_of, upto, newest_first)
            return function()
                query(stub, VISIT_COST)
                local found = table.pack(next_time())
                if found[1] == nil then return nil end
                return self:handle_of(stub, found[1], found[2]), table.unpack(found, 3, found.n)
            end
        end,
        -- The person whose request matches a pattern, and whether a person's request does
        -- (see Kernel:saying)
        saying=function(stub, mask, values) return self:saying(stub, mask, values) end,
        is_saying=function(person, stub, mask, values)
            return person ~= nil and self:saying(stub, mask, values) == person
        end,
        -- Run an action, and then undo everything that it did (see Sandbox:undone)
        undone=function(fn) return self:undone(fn) end,
        -- Stop an event because a subject lacks something. `source` is the place in the
        -- code.
        lacks=function(source, subject, reason)
            local dry_run = self.dry_run
            if dry_run and subject == dry_run.prop then
                if self:unprotected_listener() then
                    error("Only a protected listener can say that a proposal lacks something.", 0)
                end
                self:add_lack(Text(reason))
                return
            end
            local message
            if self.handling and subject == self.handling.person then
                message = "You lack " .. Text(reason) .. "."
            else
                message = Text(subject) .. " lacks " .. Text(reason) .. "."
            end
            self.nomsu.environment.RUNTIME_ENV.at_1_fail(source, "Denied: " .. message)
        end,
        schedule=function(...) return self:schedule(...) end,
        -- The sandbox runs these functions as the rules' code (see Kernel:handle and
        -- Kernel:run_view).
        run_timers=function() self:run_timers() end,
        view=function()
            if not self.viewing then error("Views can only be worked out by the game.", 0) end
            return self.viewing()
        end,
    }
    -- The functions that the kernel's macros call as Nomsu compiles code (see
    -- kernel.nom). Each function takes syntax trees and gives Lua code, or fails with a
    -- compile error.
    local compile_helpers = {
        -- A reference to the rule of the definition that contains a syntax tree, or nil
        -- if the tree isn't in a definition, like a proposal's one-time code
        definition_rule_of=function(tree)
            local text = self.nomsu.environment.SOURCES[tree.source.filename]
            if not self.statement_defines[text] or not self.current_rule then return nil end
            return references.rule(self.current_rule)
        end,
        -- The proposal whose code Nomsu is compiling as it's enacted or tried, or nil
        proposal_being_compiled=function() return self.proposal end,
        -- The Lua code that a button runs (see views.button_lua)
        button_code_for=function(body) return views.button_lua(self.nomsu.environment, body, self.clickables) end,
        -- The stub and pattern of a call that's made clickable, as Lua code. If `now` is
        -- set and a rule is being enacted, the call is clickable at once. Then the rest
        -- of the rule can use the call, like a button that calls (vote yes on (Proposal
        -- $id)). The button is compiled before the rule runs.
        clickable_call=function(call, now)
            local fail = self.nomsu.environment.at_1_fail
            if type(call) ~= "table" or call.type ~= "Action" then
                fail(call, "Compile error: Only a call of an action, like (Proposal $n), can be clickable.")
            end
            local parts = {}
            for i, part in ipairs(call) do
                if type(part) == "string" then
                    parts[i] = part
                elseif part.type == "Var" then
                    parts[i] = "$"
                else
                    fail(part, "Compile error: What's clickable has variables, like (Proposal $n).")
                end
            end
            if now and self.enacting > 0 then
                self:clickable(call:get_stub(), table.concat(parts, " "))
                if self.recording then table.insert(self.recording, {call:get_stub(), table.concat(parts, " ")}) end
            end
            return Text.as_lua(call:get_stub()) .. ", " .. Text.as_lua(table.concat(parts, " "))
        end,
        -- The Lua code for the kernel's macros (see the macros above)
        listeners_lua=function(events, call, internal, example)
            return macros.listeners_lua(self.nomsu.environment, events, call, internal, example)
        end,
        -- While code is tried, the actions that the code names count as calls. So the
        -- trial reports a name that isn't an action (see analysis.with_calls_gathered).
        stubs_of=function(block)
            return macros.stubs_of(self.nomsu.environment, block, "an action, like (actions: censor $message $why)",
                self.named)
        end,
        stub_of=function(tree, example)
            return macros.stub_of(self.nomsu.environment, tree, example or "an action, like (censor $message $why)",
                self.named)
        end,
        definition_key=function(kind, tree, call)
            return macros.definition_key(self.nomsu.environment, kind, tree, call)
        end,
        match_query=macros.match_query,
        timer_query=macros.timer_query,
        scheduled_call=macros.scheduled_call,
        since_query=macros.since_query,
        times_loop=macros.times_loop,
        check_state_predicate=macros.check_state_predicate,
        saying_query=function(pattern) return macros.saying_query(self.nomsu.environment, pattern) end,
    }
    -- The Lua code that defines an event. `name` is the event's name, like (Proposal $n),
    -- or nil. `checks` is the Lua code of the function that runs the checks, or nil.
    compile_helpers.event_lua = function(event, name, checks, private)
        local env = self.nomsu.environment
        if type(event) ~= "table" or event.type ~= "Action" then
            env.at_1_fail(event, "Compile error: An event has to be an action.")
        end
        local names = {}
        for i, arg in ipairs(event:get_args()) do
            if arg.type ~= "Var" then
                env.at_1_fail(arg, "Compile error: Each of an event's arguments has to be a variable.")
            end
            names[i] = env:compile(arg):text()
        end
        local stub, params = event:get_stub(), table.concat(names, ", ")
        local quoted = Text.as_lua(stub)
        local lua = LuaCode(Text.as_lua_id(stub), " = kernel_event(", quoted, ", function(", params,
            ") return kernel_fire(", quoted, #names > 0 and ", " or "", params, ") end, ")
        lua:add(checks or "nil")
        if name ~= nil then
            local args = type(name) == "table" and name.type == "Action" and name:get_args() or {}
            if #args ~= 1 or args[1].type ~= "Var" then
                env.at_1_fail(name, "Compile error: An event's name has one variable for the number, "
                    .. "like (Proposal $n).")
            end
            lua:add(", ", compile_helpers.clickable_call(name, true))
        elseif private then
            lua:add(", nil, nil, true")
        end
        lua:add(");")
        return lua
    end
    for stub, fn in pairs(stdlib) do stub_actions[stub] = fn end
    return {actions=stub_actions, internals=internals, compile_helpers=compile_helpers}
end

return actions
