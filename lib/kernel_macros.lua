-- The Lua code that the kernel's macros compile to (see kernel.nom). These functions build
-- the Lua code from the syntax trees of the code that Nomsu is compiling. `env` is the
-- Nomsu environment that's compiling the code. Each function fails with a compile error at
-- the wrong code. The error shows a correct use, like `example`. The macros share these
-- functions, so the functions are in Lua. A sealed sandbox compiles code with the values
-- on Nomsu's root (see compile_helpers in sandbox.lua). Functions that kernel.nom defines
-- aren't on the root.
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

-- A listener's key and label. A listener does a call of an action after an event, like
-- (arrest $b) after ($a bribed $b). Each of the call's arguments is one of the event's
-- variables. The key has the action's stub and the position of the event's argument that
-- each of the call's arguments gets, like "arrest <- 2". So variables' names don't
-- matter: (arrest $y) after ($x bribed $y) has the same key. The label is the call as
-- it's written, like "arrest $b". The third result is the list of positions. If one of the
-- call's arguments isn't one of the event's variables, the result is nil and that
-- argument.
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
    return call:get_stub() .. " <- " .. table.concat(mapped, " "), tree_to_inline_nomsu(call):text(), mapped
end

-- The listener that does a call after an event, as Lua code for the arguments of
-- kernel_after: the event's stub, the action's stub, the positions of the event's
-- arguments that the action gets, and the listener's label (see macros.listener_key). Each
-- of the event's arguments has to be a different variable. The call has to be an action
-- that a rule or the kernel defines, not a compile rule like (if ...). `when` is "after an
-- event", for the compile errors.
function macros.listener_of(env, event, call, when)
    local what = string.match(when, "(%a+)$")
    local seen = {}
    for _, arg in ipairs(event:get_args()) do
        if arg.type ~= "Var" or seen[arg:as_var()] then
            env.at_1_fail(arg, "Compile error: Each of the " .. what .. "'s arguments has to be a different variable. "
                .. "To do something only for some arguments, check the arguments in the action.")
        end
        seen[arg:as_var()] = true
    end
    check_action(env, call, "an action to do, like (check the outcome of $prop)")
    if env.COMPILE_RULES[call:get_stub()] then
        env.at_1_fail(call, "Compile error: What's done " .. when .. " has to be an action that a rule defines, "
            .. "not (" .. call:get_stub() .. "). To do several things, define an action that does them.")
    end
    local key, label, positions = macros.listener_key(event, call)
    if not key then
        env.at_1_fail(label, "Compile error: Each argument of the action has to be one of the " .. what
            .. "'s variables.")
    end
    return Text.as_lua(event:get_stub()) .. ", " .. Text.as_lua(call:get_stub()) .. ", {"
        .. table.concat(positions, ", ") .. "}, " .. Text.as_lua(label)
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
-- any other argument has to equal the request's argument. A block of just a variable,
-- like $code in (propose: $code), is the variable. The result is Lua code for the
-- request's type, a mask and the values, like the call of macros.match_query.
function macros.saying_query(env, pattern)
    check_action(env, pattern, "a request, like (vote yes on $prop)")
    local args = pattern:get_args()
    local mask, values = {}, LuaCode("{n = ", tostring(#args))
    for i, arg in ipairs(args) do
        if arg.type == "Action" and arg:get_stub() == "?" then
            if #arg:get_args() > 0 then
                env.at_1_fail(arg, "Compile error: A request's arguments can't be captured. Use (?) for any argument.")
            end
            mask[i] = "_"
        else
            if arg.type == "Block" and #arg == 1 and arg[1].type == "Var" then arg = arg[1] end
            mask[i] = "="
            values:add(", [", tostring(i), "] = ", env:compile(arg))
        end
    end
    values:add("}")
    return LuaCode(pattern:get_stub():as_lua(), ", ", Text.as_lua(table.concat(mask)), ", ", values)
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
-- ($message was hidden (?)) until ($message was shown again), use only the predicate's
-- own variables. Any other variable in an event would have to equal a variable that
-- nothing sets.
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
-- example, (actions: vote yes on $prop, vote no on $prop) gives
-- {"vote yes on", "vote no on"}. If `named` is a list, each action's syntax tree is added
-- to it.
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

return macros
