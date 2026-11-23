-- The Lua code that the kernel's macros for events and authority compile to (see
-- kernel.nom). These functions build the Lua code from the syntax trees of the code that
-- Nomsu is compiling. `env` is the Nomsu environment that's compiling the code. Each
-- function fails with a compile error at the wrong code. The error shows a correct use,
-- like `example`. The macros share these functions, so the functions are in Lua. A sealed
-- sandbox compiles code with the values on Nomsu's root (see compile_helpers in
-- sandbox.lua). Functions that kernel.nom defines aren't on the root.
local Text = require("text")
local LuaCode = require("code_obj").LuaCode
local tree_to_inline_nomsu = require("nomsu_printer").tree_to_inline_nomsu

local macros = {}

-- Fails unless some code is a call of an action
local function check_action(env, tree, example)
    if type(tree) ~= "table" or tree.type ~= "Action" then
        env.at_1_fail(tree, "Compile error: This needs " .. example .. ".")
    end
end

-- How code like (after ...) matches an event, like ($player's points went from 0 to
-- $new). The match format is {event, stub, args, vars, bound, check, guard}. `event` is
-- the event's syntax tree, and `stub` is the event's stub. `args` has a Lua name for each
-- of the event's arguments. `vars` has the variables in the event, and `bound` has the Lua
-- name of the argument that each variable gets. `check` is Lua code that's true when the
-- other arguments match. `check` is nil if there are no other arguments. An argument that
-- isn't a variable, like 0, has to equal the event's argument. A variable that's used
-- again has to equal the argument that the variable got the first time.
local function match_event(env, event, example)
    check_action(env, event, example)
    local match = {event=event, stub=event:get_stub(), args={}, vars={}, bound={}}
    local bound_to, checks = {}, {}
    for i, arg in ipairs(event:get_args()) do
        local name = "_event_arg_" .. i
        match.args[i] = name
        local var = arg.type == "Var" and env:compile(arg):text()
        if var and not bound_to[var] then
            bound_to[var] = name
            match.vars[#match.vars + 1], match.bound[#match.bound + 1] = arg, name
        else
            checks[#checks + 1] = name .. " == " .. (bound_to[var] or env:_1_as_lua_expr(arg):text())
        end
    end
    match.check = #checks > 0 and "(" .. table.concat(checks, ") and (") .. ")" or nil
    -- Lua code for a function that takes the event's arguments. If the arguments match,
    -- the function calls `fn` with the variables' values.
    function match:guard(fn)
        if not self.check then return fn end
        return LuaCode("(function(_guarded) return function(", table.concat(self.args, ", "),
            ") if ", self.check, " then return _guarded(", table.concat(self.bound, ", "),
            ") end return nil end end)(", fn, ")")
    end
    return match
end

-- The matches for the events that code gives to (after ...) or (stop doing ...). The code
-- can give one event or a list of events, like {(a), (b)}. The result has a match from
-- match_event for each event.
function macros.events_in(env, events, example)
    local list = {events}
    if type(events) == "table" and events.type == "Action" and events:get_stub() == "table" then
        list = events[2] or {}
    end
    if #list == 0 then env.at_1_fail(events, "Compile error: This needs at least one event.") end
    local matches = {}
    for i, event in ipairs(list) do matches[i] = match_event(env, event, example .. ", or a list of them") end
    return matches
end

-- A listener's key and label. A listener does a call of an action after an event, like
-- (arrest $b) after ($a bribed $b). Each of the call's arguments is one of the event's
-- variables. The key has the action's stub and the position of the event's argument that
-- each of the call's arguments gets, like "arrest <- 2". So variables' names don't
-- matter: (arrest $y) after ($x bribed $y) has the same key. The label is the call as
-- it's written, like "arrest $b". If one of the call's arguments isn't one of the event's
-- variables, the result is nil and that argument.
function macros.listener_key(event, call)
    local positions = {}
    for i, arg in ipairs(event:get_args()) do
        if arg.type == "Var" and not positions[arg:as_var()] then positions[arg:as_var()] = i end
    end
    local mapped = {}
    for i, arg in ipairs(call:get_args()) do
        mapped[i] = arg.type == "Var" and positions[arg:as_var()]
        if not mapped[i] then return nil, arg end
    end
    return call:get_stub() .. " <- " .. table.concat(mapped, " "), tree_to_inline_nomsu(call):text()
end

-- The key and label of a listener that does a call after an event (see
-- macros.listener_key), as Lua code for two values. The call has to be an action that a
-- rule or the kernel defines, not a compile rule like (if ...).
function macros.listener_of(env, event, call)
    local example = "an action to do, like (check the outcome of $prop)"
    check_action(env, call, example)
    if env.COMPILE_RULES[call:get_stub()] then
        env.at_1_fail(call, "Compile error: What's done after an event has to be an action that a rule defines, "
            .. "not (" .. call:get_stub() .. "). To do several things, define an action that does them.")
    end
    local key, label = macros.listener_key(event, call)
    if not key then
        env.at_1_fail(label, "Compile error: Each argument of the action has to be one of the event's variables.")
    end
    return Text.as_lua(key) .. ", " .. Text.as_lua(label)
end

-- How a query of the events, like (the last time ...), matches them. A query's
-- event looks like ($person submitted proposal (?) with ID ?$id). (?) matches any
-- argument, and ?$var captures an argument. Any other argument has to equal the event's
-- argument. The query format is {stub, call, captures, vars, setter}. `stub` is the
-- event's stub. `call` is Lua code for three values: the stub, a mask with a character
-- for each argument, and a table of the values that arguments have to equal (see
-- events.lua). `captures` has the Lua names of the variables for the captured arguments,
-- by position. `vars` is the list of those Lua names. `setter` is Lua code for a function
-- that takes the event's arguments and puts the captured arguments in their variables.
-- `setter` is nil if the query captures no arguments.
function macros.match_query(env, event, example)
    check_action(env, event, example)
    local args = event:get_args()
    local mask, values, captures, vars, seen = {}, LuaCode("{n = ", tostring(#args)), {}, {}, {}
    for i, arg in ipairs(args) do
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
            values:add(", [", tostring(i), "] = ", env:compile(arg))
        end
    end
    values:add("}")
    local query = {stub=event:get_stub(), captures=captures, vars=vars}
    query.call = LuaCode(query.stub:as_lua(), ", ", Text.as_lua(table.concat(mask)), ", ", values)
    if #vars > 0 then
        local params, sets = {}, {}
        for i = 1, #args do params[i] = "_event_arg_" .. i end
        for i, var in pairs(captures) do sets[#sets + 1] = var .. " = _event_arg_" .. i end
        query.setter = LuaCode("function(", table.concat(params, ", "), ") ", table.concat(sets, "; "), " end")
        query.setter:add_free_vars(vars)
    end
    return query
end

-- The Lua code for (for each time $event $body). The code loops over the times that an
-- event happened, in chronological order or newest first. The loop puts the captured
-- arguments in variables that are local to the loop.
function macros.each_time_loop(env, event, body, newest_first)
    local query = macros.match_query(env, event, "an event, like (for each time ($player voted $vote)"
        .. (newest_first and " newest first" or "") .. ": ...)")
    local params, captured, names = {"_sequence"}, {}, {}
    for i = 1, #event:get_args() do params[i + 1] = "_event_arg_" .. i end
    for i, var in pairs(query.captures) do captured[#captured + 1], names[#names + 1] = var, "_event_arg_" .. i end
    local lua = LuaCode("for ", table.concat(params, ", "), " in kernel_each_time(", query.call, ", ",
        tostring(newest_first), ") do")
    if #captured > 0 then lua:add("\n    local ", table.concat(captured, ", "), " = ", table.concat(names, ", ")) end
    -- (do next) and (do next $var) go to the end of the loop's body
    local labels = {"::continue::"}
    for i, var in ipairs(captured) do labels[i + 1] = "::continue_" .. var .. "::" end
    lua:add("\n    ", env:compile(body), "\n    ", table.concat(labels, " "), "\nend")
    lua:remove_free_vars(captured)
    return lua
end

-- The stub of the action that a declaration names, as Lua code for the stub's text. For
-- example, the stub of (censor $message $why) is "censor". The stubs of (anything else)
-- and (the constitution) are special names (see "Authority" in kernel_md).
function macros.stub_of(env, tree, example)
    check_action(env, tree, example)
    return Text.as_lua(tree:get_stub())
end

-- The stubs of the actions that a declaration names, as Lua code for a table of the
-- stubs' text. A declaration names one action, like (censor $message $why), or a list of
-- actions, like {(a), (b)}.
function macros.stubs_of(env, tree, example)
    local list = {tree}
    if type(tree) == "table" and tree.type == "Action" and tree:get_stub() == "table" then list = tree[2] or {} end
    if #list == 0 then env.at_1_fail(tree, "Compile error: This needs at least one action.") end
    local stubs = {}
    for i, action in ipairs(list) do
        check_action(env, action, example .. ", or a list of them")
        stubs[i] = Text.as_lua(action:get_stub())
    end
    return "{" .. table.concat(stubs, ", ") .. "}"
end

-- The stubs of the actions that some code calls, as Lua code for a table of the stubs'
-- text
function macros.calls_in(tree)
    local stubs, seen = {}, {}
    local function walk(t)
        if type(t) ~= "table" then return end
        if t.type == "Action" and not seen[t:get_stub()] then
            seen[t:get_stub()] = true
            stubs[#stubs + 1] = Text.as_lua(t:get_stub())
        end
        for _, child in ipairs(t) do walk(child) end
    end
    walk(tree)
    return "{" .. table.concat(stubs, ", ") .. "}"
end

-- Some code as it's written, like "(a majority)", as Lua code for the code's text
function macros.source_of(env, tree)
    local source = tree.source and env.SOURCES[tree.source.filename]
    if not source then return Text.as_lua(tostring(tree)) end
    return Text.as_lua(string.sub(source, tree.source.start, tree.source.stop - 1))
end

return macros
