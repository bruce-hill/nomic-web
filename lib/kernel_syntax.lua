-- The Lua code that the kernel's syntax for events and timers (see kernel.nom) compiles
-- to, worked out from the code's syntax trees while it's compiled. `env` is the Nomsu
-- environment that's compiling it. Each fails with a compile error at the code that's wrong,
-- which says how it's used, like `example`.
local Text = require("text")
local LuaCode = require("code_obj").LuaCode

local syntax = {}

-- Fails unless some code is a call of an action
local function check_action(env, tree, example)
    if type(tree) ~= "table" or tree.type ~= "Action" then
        env.at_1_fail(tree, "Compile error: This needs " .. example .. ".")
    end
end

-- How code (like (after ...)) matches an event, like ($player's points went from 0 to $new),
-- as the event's stub, a Lua name for each of its arguments (args), the variables in it
-- (vars, which each get the argument named in bound), and Lua code that's true when the
-- other arguments match (check), or nil if they all do. An argument that isn't a variable,
-- like 0, has to be equal to it, and so does an argument that's a variable used again, to
-- what that variable got the first time.
local function match_event(env, event, example)
    check_action(env, event, example)
    local match, bound_to, checks = {stub=event:get_stub(), args={}, vars={}, bound={}}, {}, {}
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
    -- A function (as Lua code) that's given the event's arguments, and calls `fn` with what
    -- the vars get, if they match, or else returns `otherwise`
    function match.guard(fn, otherwise)
        if not match.check then return fn end
        return LuaCode("(function(_guarded) return function(", table.concat(match.args, ", "),
            ") if ", match.check, " then return _guarded(", table.concat(match.bound, ", "),
            ") end return ", otherwise or "nil", " end end)(", fn, ")")
    end
    return match
end

-- The events that (after ...) and (stop doing ...) are given, one, or a list of them, like
-- {(a), (b)}, each as match_event gives it
function syntax.events_in(env, events, example)
    local list = {events}
    if type(events) == "table" and events.type == "Action" and events:get_stub() == "table" then
        list = events[2] or {}
    end
    if #list == 0 then env.at_1_fail(events, "Compile error: This needs at least one event.") end
    local matches = {}
    for i, event in ipairs(list) do matches[i] = match_event(env, event, example .. ", or a list of them") end
    return matches
end

-- How a query of the events (like (the last time ...)) matches them, like
-- ($person submitted proposal (?) with ID ?$id), where (?) matches any argument, ?$var
-- captures one, and anything else has to be equal to it. It's the event's stub, `call`
-- (Lua code for the stub, a mask with a character for each argument, and a table of the
-- values that arguments have to be equal to; see events.lua), `captures` (the Lua names
-- of the variables that captured arguments go in, by position), and `setter` (Lua code for
-- a function that's given the arguments and puts the captured ones in their variables,
-- or nil if none are).
function syntax.match_query(env, event, example)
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

-- The Lua code for (for each time $event $body): a loop over the times that an event
-- happened, in order (or the newest first), with the captured arguments in their
-- variables, which are local to the loop
function syntax.each_time_loop(env, event, body, newest_first)
    local query = syntax.match_query(env, event, "an event, like (for each time ($player voted $vote)"
        .. (newest_first and " newest first" or "") .. ": ...)")
    local params, captured, names = {"_sequence"}, {}, {}
    for i = 1, #event:get_args() do params[i + 1] = "_event_arg_" .. i end
    for i, var in pairs(query.captures) do captured[#captured + 1], names[#names + 1] = var, "_event_arg_" .. i end
    local lua = LuaCode("for ", table.concat(params, ", "), " in EACH_TIME(", query.call, ", ",
        tostring(newest_first), ") do")
    if #captured > 0 then lua:add("\n    local ", table.concat(captured, ", "), " = ", table.concat(names, ", ")) end
    -- (do next) and (do next $var) go to the end of the loop's body
    local labels = {"::continue::"}
    for i, var in ipairs(captured) do labels[i + 1] = "::continue_" .. var .. "::" end
    lua:add("\n    ", env:compile(body), "\n    ", table.concat(labels, " "), "\nend")
    lua:remove_free_vars(captured)
    return lua
end

-- The Lua code for (schedule $call in $delay) or, if delay is nil, (schedule $call every
-- $interval): the call's stub and arguments, worked out now, and when (see timers.schedule)
function syntax.schedule(env, call, delay, interval)
    check_action(env, call, "an action to do later, like (schedule (tick) "
        .. (delay and "in (10 minutes)" or "every (5 minutes)") .. ")")
    local lua = LuaCode("SCHEDULE(", call:get_stub():as_lua(), ", {n = ", tostring(#call:get_args()))
    for _, arg in ipairs(call:get_args()) do lua:add(", ", env:compile(arg)) end
    lua:add("}, ", delay and env:compile(delay) or "nil", ", ", interval and env:compile(interval) or "nil", ")")
    return lua
end

-- The stub of the action that a declaration names, as Lua code for the stub's text. For
-- example, the stub of (censor $message $why) is "censor". (anything else) and (the
-- constitution) are names of their own (see "Authority" in KERNEL.md).
function syntax.stub_of(env, tree, example)
    check_action(env, tree, example)
    return Text.as_lua(tree:get_stub())
end

-- The stubs of the actions that a declaration names, as Lua code for a table of their text.
-- A declaration names one action, like (censor $message $why), or a list of them, like
-- {(a), (b)}.
function syntax.stubs_of(env, tree, example)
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

-- The stubs of the actions that some code calls, as Lua code for a table of their text
function syntax.calls_in(tree)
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

-- Some code as it's written, like "(a majority)", as Lua code for its text
function syntax.source_of(env, tree)
    local source = tree.source and env.SOURCES[tree.source.filename]
    if not source then return Text.as_lua(tostring(tree)) end
    return Text.as_lua(string.sub(source, tree.source.start, tree.source.stop - 1))
end

-- The Lua code for (cancel scheduled $call)
function syntax.cancel(env, call)
    check_action(env, call, "an action that was scheduled, like (cancel scheduled (tick))")
    return LuaCode("CANCEL(", call:get_stub():as_lua(), ")")
end

return syntax
