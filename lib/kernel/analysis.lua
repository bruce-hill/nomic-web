-- Analysis of the rules' definitions and uses. This module reads the rules' code and the
-- sandbox that ran the code. It finds the actions that people and proposals can use, the
-- places in each rule that use actions that rules define, the definitions that later code
-- replaced, and calls to actions that nothing defines. The game uses this analysis to
-- show the rules to people and to catch mistakes in proposals.
local NOMSU_DIRECTORY = require("nomsu_install")
local Text = require("text")
local tree_to_inline_nomsu = require("nomsu_printer").tree_to_inline_nomsu
local find_suggestions = require("error_handling").find_suggestions
local Limits = require("nomsu_limits")
local tables = require("tables")

local analysis = {}


-- The usage pattern of an action that a function defines, like "greet $who nicely". The
-- pattern comes from the action's stub, like "greet 1 nicely", and the names of the
-- function's parameters. Compile rules get two extra arguments before the action's
-- arguments, and `skip` is the number of extra arguments. `quoted` says which arguments
-- are code. Code arguments go after a colon, like "propose: $code".
local function action_pattern(stub, fn, skip, quoted)
    local names, info = {}, debug.getinfo(fn, "u")
    for i = skip + 1, info.nparams do
        local name = Text.from_lua_id(debug.getlocal(fn, i))
        name = string.find(name, " ") and "$(" .. name .. ")" or "$" .. name
        names[#names + 1] = (quoted and quoted[#names + 1] and ": " or "") .. name
    end
    if info.isvararg then names[#names + 1] = "$..." end
    return analysis.filled(stub, names)
end

-- An action's stub with some texts in place of the numbers of the action's arguments,
-- like "greet $who nicely" for "greet 1 nicely". A number without a text becomes "$". A
-- stub leaves out the arguments at the end, so the texts that the stub's numbers don't
-- use go after the stub's last word.
function analysis.filled(stub, texts)
    local used = 0
    local filled = string.gsub(stub, "%f[%w]%d+%f[%W]", function(n)
        used = math.max(used, tonumber(n))
        return texts[tonumber(n)] or "$"
    end)
    for i = used + 1, #texts do filled = filled .. " " .. texts[i] end
    -- Stubs have spaces around apostrophes, like "isn ' t" or "1 's". Code arguments have
    -- a space before their colon. People don't type these spaces, so the result drops
    -- them.
    return (string.gsub(string.gsub(filled, " ' ?", "'"), " : ", ": "))
end

-- The usage pattern of an event, like "$player voted $vote"
function analysis.event_pattern(sandbox, stub)
    local fn = rawget(sandbox.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(stub))
    if type(fn) == "function" then return action_pattern(stub, fn, 0) end
    return analysis.filled(stub, {})
end

-- Whether the kernel or the rules define a function, rather than Nomsu. Nomsu's functions
-- are written in C or in files in Nomsu's directory.
local function is_games_function(fn)
    local source = debug.getinfo(fn, "S").source
    return string.sub(source, 1, 1) == "@" and string.sub(source, 2, #NOMSU_DIRECTORY + 1) ~= NOMSU_DIRECTORY
end

-- The kinds of definitions whose key is a stub (see keys_of), in the order that
-- analysis.rule_of tries them
local STUB_KINDS = {"action", "handler", "event"}

-- The number of the rule that defines an action now, or nil if no rule does. A request's
-- handler and an event define their stubs too.
function analysis.rule_of(sandbox, stub)
    for _, kind in ipairs(STUB_KINDS) do
        local number = sandbox.owners[kind .. ": " .. stub]
        if number then return number end
    end
end

-- Call visit(stub, fn, pattern, origin) for each action that code can use in this
-- sandbox. `fn` is the action's function or compile rule. `pattern` is the action's usage
-- pattern (see action_pattern). `origin` is the game's function that a player's action
-- stands for.
function analysis.each_action(sandbox, visit)
    local env = sandbox.nomsu.environment
    local function add(stub, fn, skip)
        if type(stub) ~= "string" or type(fn) ~= "function" or stub == "" or sandbox.action_rules[fn] then
            return
        end
        -- A player's action gets its pattern from the game's function that the action
        -- stands for. In the game, (when $person says ...) defined that function and said
        -- which arguments are code.
        local origin = sandbox.origins[fn]
        local is_player_action = origin or sandbox.player_actions[stub] == fn
        visit(stub, fn, action_pattern(stub, origin or fn, skip, is_player_action and sandbox.quoted[stub]), origin)
    end
    for name, fn in pairs(env.RUNTIME_ENV) do
        if type(name) == "string" then add(Text.from_lua_id(name), fn, 0) end
    end
    for stub, rule in pairs(env.COMPILE_RULES) do add(stub, rule, 2) end
end

-- The actions that code can use in this sandbox, sorted by pattern. The entry format is
-- {pattern, game, rule}. `pattern` is the action's usage pattern, like "greet $who
-- nicely". `game` is true if the kernel or the rules define the action, and false if the
-- action is part of Nomsu. `rule` is the number of the rule that defines the action, or
-- nil if no rule does.
function analysis.actions(sandbox)
    local found, seen = {}, {}
    analysis.each_action(sandbox, function(stub, fn, pattern, origin)
        if seen[pattern] then return end
        seen[pattern] = true
        local rule = analysis.rule_of(origin and sandbox.game or sandbox, stub)
        found[#found + 1] = {pattern=pattern, game=origin ~= nil or is_games_function(fn),
            rule=rule}
    end)
    table.sort(found, function(a, b) return a.pattern < b.pattern end)
    return found
end

-- The stubs of the actions that define other actions. For example, ((greeting) means
-- "hi") defines (greeting).
-- An event's checks are part of the event's definition, so the event calls what the
-- checks call. A state predicate, like (($message is hidden) is true from ($message was
-- hidden by (?)) until ($message was shown again)), defines an action. Each stub's value
-- is the kind of definition that the statement makes.
local DEFINERS = {["1 means"]="action", ["1 compiles to"]="action", ["1 parses as"]="action", ["when 1 says"]="handler",
    ["1 is an event"]="event", ["1 is an event with checks"]="event", ["1 is an event called 2 with checks"]="event",
    ["1 is a private event with checks"]="event", ["1 is true from 2 until"]="action"}
-- The stubs of the actions whose arguments are patterns of events or requests, like (the
-- last time ($person voted (?))), or names of definitions, like (the definition of action
-- (decide $prop)). A pattern isn't a call (see analysis.calls_by_definition). A block
-- argument, like a loop's body, is code.
local PATTERNS = {["the last time"]=true, ["the last time 1 since"]=true, ["the number of times"]=true,
    ["the number of times 1 since"]=true, ["1 is the event"]=true, ["for 1 in times"]=true,
    ["for 1 in times 2 newest first"]=true, ["the person who is saying"]=true, ["1 is saying"]=true,
    ["1 never happened"]=true, ["1 happened"]=true, ["the last timer for"]=true,
    ["the definition of action"]=true, ["the definition of event"]=true,
    ["the definition of the handler for"]=true, ["the definition of the listener doing 1 after"]=true}
-- The first argument of these patterns' actions is code that runs, like (the author of
-- $p) in ((the author of $p) is the event ...). So that argument's calls count.
local SUBJECTS = {["1 is the event"]=true, ["1 is saying"]=true}
-- The statements that define or remove a panel, a feed, a section of a menu or a page, or
-- a clickable action, by stub. The format is {kind, name, call, removes}. `kind` is the
-- kind of the statement's key. `name` is the position of the argument that's the name as
-- plain text, and `call` is the position of the argument that's the clickable call. A key
-- has the call's stub, then ": " and the name, or only the one that the statement has.
-- `removes` is true for a statement that removes the definition. `key` is the whole key
-- after the kind, like the name of the hook that a statement registers (see kernel_hook).
local SHAPES = {["panel 1 for"]={"panel", name=2}, ["feed 1 for"]={"feed", name=2},
    ["remove panel"]={"panel", name=3, removes=true}, ["remove feed"]={"feed", name=3, removes=true},
    ["menu 1 on 2 for"]={"menu", name=2, call=4}, ["stop showing 1 on"]={"menu", name=3, call=5, removes=true},
    ["page 1 on 2 for"]={"page", name=2, call=4}, ["stop showing page 1 on"]={"page", name=4, call=6, removes=true},
    ["1 is clickable"]={"clickable", call=1}, ["protect the definitions listed by"]={"hook", key="protection"},
    ["receive deliveries with"]={"hook", key="delivery"}, ["titles are recorded by"]={"hook", key="titles"}}

-- Fail if a stub in the tables above names no macro and no action. A macro or action that
-- changes its name would otherwise drop out of the analysis without any error. `env` is
-- the environment that has the macros and the actions.
function analysis.check_stub_tables(env)
    for table_name, stubs in pairs({DEFINERS=DEFINERS, PATTERNS=PATTERNS, SUBJECTS=SUBJECTS, SHAPES=SHAPES}) do
        for stub in pairs(stubs) do
            if not env.COMPILE_RULES[stub] and env[Text.as_lua_id(stub)] == nil then
                error("The analysis's " .. table_name .. " table names (" .. stub .. "), but no macro or action has "
                    .. "that stub. Change the table to the new stub.", 0)
            end
        end
    end
end

-- The actions that a defining action defines. The result is each variant of the defining
-- action's first argument that is an action. For example, ({a, b} means ...) defines (a)
-- and (b), and ((give $n {point, points}) means ...) defines both variants of (give $n).
local function defined_by(definer)
    for _, arg in ipairs(definer) do
        if type(arg) == "table" and arg.type == "Action" then
            local variants = arg:definition_variants() or {}
            variants.tree = arg
            return variants
        end
    end
    return {}
end

-- Call visit(action) with the syntax tree of each action that a tree defines, in order.
-- The actions include the actions that definitions inside other definitions define.
local function each_defined(t, visit)
    if type(t) ~= "table" then return end
    if t.type == "Action" and DEFINERS[t:get_stub()] then
        for _, action in ipairs(defined_by(t)) do visit(action) end
    end
    for _, child in ipairs(t) do each_defined(child, visit) end
end

-- The locations of the actions that some code defines, by stub. The location format is
-- {start, stop}. `start` and `stop` are the defined action's byte offsets, counting from
-- 0, and `stop` is just past the action's end. If the code defines an action more than
-- once, the location is the last definition's.
function analysis.definitions(sandbox, code)
    local ok, tree = pcall(sandbox.nomsu.environment._1_parsed, code)
    if not ok or not tree then return {} end
    local found = {}
    each_defined(tree, function(action)
        found[action:get_stub()] = {action.source.start - 1, action.source.stop - 1}
    end)
    return found
end

-- The actions that each definition in some code calls, as sets of stubs. The result has a
-- set for each defined action, keyed by the defined action's stub. The key "" has the
-- calls outside the code's definitions. If the code can't be parsed, the result has only
-- the key "", with an empty set.
function analysis.calls_by_definition(sandbox, code)
    local ok, tree = pcall(sandbox.nomsu.environment._1_parsed, code)
    local found = {[""] = {}}
    if not ok or type(tree) ~= "table" then return found end
    local collect
    -- A pattern names an event or a request without calling it, like ($person voted (?))
    -- in a query. The pattern's arguments are code that runs, so their calls count. A
    -- list of patterns, like {($p resigned), ($p left)}, is patterns too.
    local function collect_pattern(t, into)
        if type(t) ~= "table" or t.type ~= "Action" then return collect(t, into) end
        if t:get_stub() == "table" then
            for _, item in ipairs(t[2] or {}) do collect_pattern(item, into) end
            return
        end
        for _, arg in ipairs(t:get_args()) do collect(arg, into) end
    end
    collect = function(t, into)
        if type(t) ~= "table" then return end
        if t.type == "Action" then
            local stub = t:get_stub()
            into[stub] = true
            if PATTERNS[stub] then
                for i, arg in ipairs(t:get_args()) do
                    if arg.type == "Block" or (i == 1 and SUBJECTS[stub]) then
                        collect(arg, into)
                    else
                        collect_pattern(arg, into)
                    end
                end
                return
            end
        end
        for _, child in ipairs(t) do collect(child, into) end
    end
    local function walk(t, into)
        if type(t) ~= "table" then return end
        local stub = t.type == "Action" and t:get_stub()
        if stub and DEFINERS[stub] then
            local defined, calls, own = defined_by(t), {}, {}
            for _, arg in ipairs(t) do
                if type(arg) == "table" and arg ~= defined.tree then
                    if stub == "1 is true from 2 until" then collect_pattern(arg, calls) else collect(arg, calls) end
                    -- A definition inside the definition is local, so a call of the local
                    -- action isn't a call of the global action.
                    each_defined(arg, function(action) own[action:get_stub()] = true end)
                end
            end
            for name in next, own do calls[name] = nil end
            for _, action in ipairs(defined) do
                local key = action:get_stub()
                found[key] = found[key] or {}
                for called in next, calls do found[key][called] = true end
            end
            return
        end
        if stub then into[stub] = true end
        for _, child in ipairs(t) do walk(child, into) end
    end
    walk(tree, found[""])
    return found
end

-- The text of a syntax tree that is plain text, like "Scoreboard". The result is nil if
-- the tree isn't plain text.
local function plain_text(tree)
    if type(tree) == "table" and tree.type == "Text" and #tree == 1 and type(tree[1]) == "string" then
        return tree[1]
    end
end

-- The name of a listener, like "after ($1 voted $2 on $3): decide $3". The name has the
-- event's pattern and the action's call. Each argument of the call is the number of the
-- event's argument that it gets, so variables' names don't matter. `positions` is the
-- list of those numbers.
function analysis.listener_name(event_stub, action, positions)
    local count, slots, args = 0, {}, {}
    for number in string.gmatch(event_stub, "%f[%w](%d+)%f[%W]") do count = math.max(count, tonumber(number)) end
    for i, position in ipairs(positions) do
        args[i] = "$" .. position
        count = math.max(count, position)
    end
    for i = 1, count do slots[i] = "$" .. i end
    return "after (" .. analysis.filled(event_stub, slots) .. "): " .. analysis.filled(action, args)
end

-- A listener's key and label. A listener does a call of an action after an event, like
-- (arrest $b) after ($a bribed $b). Each of the call's arguments is one of the event's
-- variables. The key is the listener's name (see analysis.listener_name), like "after ($1
-- bribed $2): arrest $2". So variables' names don't matter: the listener "after ($x
-- bribed $y): arrest $y" has the same key. The label is the call as it's written, like
-- "arrest $b". The third result is the list of positions. If one of the call's arguments
-- isn't one of the event's variables, the result is nil and that argument.
function analysis.listener_key(event, call)
    local positions = {}
    for i, arg in ipairs(event:get_args()) do
        if arg.type == "Var" and not positions[arg:as_var()] then positions[arg:as_var()] = i end
    end
    local mapped = {}
    for i, arg in ipairs(call:get_args()) do
        mapped[i] = arg.type == "Var" and positions[arg:as_var()]
        if not mapped[i] then return nil, arg end
    end
    return analysis.listener_name(event:get_stub(), call:get_stub(), mapped), tree_to_inline_nomsu(call):text(), mapped
end

-- The keys of the listeners that do a call after some events (see keys_of). The events
-- are one event or a list of events, like {(a), (b)}.
local function listener_keys(events, call)
    local keys = {}
    if type(events) == "table" and events.type == "Action" and events:get_stub() == "table" then
        events = events[2] or {}
    else
        events = {events}
    end
    if type(call) ~= "table" or call.type ~= "Action" then return keys end
    for _, event in ipairs(events) do
        local key = type(event) == "table" and event.type == "Action" and analysis.listener_key(event, call)
        if key then keys[#keys + 1] = "listener: " .. key end
    end
    return keys
end

-- The keys that a top-level statement defines, from the statement's syntax alone. Each
-- key is a kind and a name, like "action: greet 1", "event: 1 waved", "handler: approve",
-- "panel: Scoreboard", "menu: Reply: Reply", "page: Post: Replies", "title: Proposal",
-- "clickable: Post" and "listener: after ($1 voted $2): tally $2" (see
-- analysis.listener_key). A definition defines an action (see DEFINERS), an event, a
-- request's handler, a panel, a section of a menu or a page, a title, a clickable action,
-- or a listener for events. The first result is empty for a statement that isn't a
-- definition. The second result is true for a statement that removes a panel, a section
-- of a menu or a page, or a listener. Its key is the key of the definition that it
-- removes. The third result is true for a statement that defines several things, like a
-- listener for a list of events. Variants of one action, like (give $n {points, point}),
-- are one thing.
local function keys_of(statement)
    local keys, removes, several = {}, false, false
    if type(statement) ~= "table" or statement.type ~= "Action" then return keys end
    local stub = statement:get_stub()
    local shape = SHAPES[stub]
    if shape then
        local name = shape.name and plain_text(statement[shape.name])
        local call = shape.call and statement[shape.call]
        call = type(call) == "table" and call.type == "Action" and call:get_stub()
        local key = shape.key or name or call
        if shape.name and shape.call then key = name and call and call .. ": " .. name end
        if key then keys[1] = shape[1] .. ": " .. key end
        removes = shape.removes == true
    elseif stub == "stop doing 1 after" then
        keys = listener_keys(statement[5], statement[3])
        removes, several = true, #keys > 1
    elseif DEFINERS[stub] then
        -- (when $player says ...) defines an action that players can do. A function with
        -- the same name doesn't replace a player's action.
        local kind = DEFINERS[stub]
        for _, action in ipairs(defined_by(statement)) do keys[#keys + 1] = kind .. ": " .. action:get_stub() end
    elseif stub == "after 1 do" then
        keys = listener_keys(statement[2], statement[4])
        several = #keys > 1
    end
    table.sort(keys)
    local unique = {}
    for _, key in ipairs(keys) do
        if unique[#unique] ~= key then unique[#unique + 1] = key end
    end
    return unique, removes, several
end

-- The top-level statements of some code. Each statement becomes a rule (see Kernel:plan).
-- The statement format is {start, stop, text, keys, comment, removes, several}. `start`
-- and `stop` are byte offsets, counting from 0, and `stop` is just past the statement's
-- end. `text` is the statement's code. The statement includes the comment just before it,
-- unless a blank line comes between the comment and the statement. `keys` is the sorted
-- list of the keys that the statement defines (see keys_of). `comment` is whether the
-- statement is only a comment. A comment on its own is a note. `removes` is whether the
-- statement removes the definitions of its keys, and `several` is whether the statement
-- defines several things (see keys_of). The result is nil if the code can't be parsed.
function analysis.split(sandbox, code)
    local ok, tree = pcall(sandbox.nomsu.environment._1_parsed, code)
    if not ok then return nil end
    if not tree then return {} end
    -- A file with one statement parses as that statement
    if tree.type ~= "Block" and tree.type ~= "File" then tree = {tree} end
    local statements, first = {}, 1
    for i, node in ipairs(tree) do
        local comment = type(node) == "table" and node.type == "Comment"
        -- Each comment line just before a statement goes with the statement. A blank line
        -- after a comment keeps the comment on its own.
        local alone = comment and (i == #tree
            or string.find(string.sub(code, node.source.stop, tree[i + 1].source.start - 1), "\n%s*\n"))
        if not comment or alone then
            local start, stop = tree[first].source.start - 1, node.source.stop - 1
            local keys, removes, several = {}, false, false
            if not comment then keys, removes, several = keys_of(node) end
            statements[#statements + 1] = {start, stop, text=string.sub(code, start + 1, stop), keys=keys,
                comment=comment, removes=removes == true, several=several == true}
            first = i + 1
        end
    end
    return statements
end

-- The words in some code that belong to actions that rules define. `number` is the code's
-- rule number. The entry format is {start, stop, rule, action_start, action_stop,
-- defined_start, defined_stop}. `start` and `stop` are the word's byte offsets, counting
-- from 0, and `stop` is just past the word's end. `rule` is the number of the rule that
-- defines the action now. `action_start` and `action_stop` are the offsets of the whole
-- action, with the action's arguments. `defined_start` and `defined_stop` are the offsets
-- of the action's definition in that rule, if the definition's location is known.
-- `definitions` has the result of analysis.definitions for each rule. The list leaves out
-- the words in an action's own definition. The list is empty if the code can't be parsed.
function analysis.rule_links(sandbox, code, number, definitions)
    local env = sandbox.nomsu.environment
    local ok, tree = pcall(env._1_parsed, code)
    if not ok or not tree then return {} end
    local links = {}
    local function walk(t)
        if type(t) ~= "table" then return end
        if t.type == "Action" then
            local stub = t:get_stub()
            local rule = analysis.rule_of(sandbox, stub)
            local defined = rule and definitions[rule] and definitions[rule][stub] or {}
            local own = rule == number and defined[1] == t.source.start - 1
            -- A syntax tree only has the locations of the tree's arguments. So the loop
            -- searches for each word after the argument before the word.
            local pos = t.source.start
            for _, child in ipairs(t) do
                if type(child) == "table" then
                    pos = child.source.stop
                elseif rule and not own then
                    local start, stop = string.find(code, child, pos, true)
                    if not start or start >= t.source.stop then break end
                    links[#links + 1] = {
                        start - 1, stop,
                        rule,
                        t.source.start - 1, t.source.stop - 1,
                        defined[1], defined[2],
                    }
                    pos = stop + 1
                end
            end
        end
        for _, child in ipairs(t) do walk(child) end
    end
    walk(tree)
    return links
end

-- Call fn and return fn's results. While fn runs, this function adds a syntax tree to
-- `calls` for each action that the sandbox compiles into a function call. Actions that a
-- compile rule compiles aren't added. Actions that the code names are added, like
-- (action: decide $prop).
-- HACK: This function wraps Nomsu's compile function and relies on two of Nomsu's
-- internals. Nomsu compiles nested code with self:compile, and a call's LuaCode starts
-- with the function's name and "(". If Nomsu changes either one, the tests of undefined
-- actions fail.
function analysis.with_calls_gathered(sandbox, calls, fn)
    local env = sandbox.nomsu.environment
    local compile = env.compile
    env.compile = function(compiler, tree, ...)
        local lua = compile(compiler, tree, ...)
        if type(tree) == "table" and tree.type == "Action" and lua.bits[2] == "("
                and lua.bits[1] == Text.as_lua_id(tree:get_stub()) then
            calls[#calls + 1] = tree
        end
        return lua
    end
    sandbox.named = calls
    local results = table.pack(pcall(fn))
    env.compile, sandbox.named = compile, nil
    if not results[1] then error(results[2], 0) end
    return table.unpack(results, 2, results.n)
end

-- The problem with some code if the code calls an action that nothing defines. For
-- example, an action's body might call a misspelled action. That call wouldn't fail until
-- the body runs. `calls` is the list of actions that running the code called (see
-- analysis.with_calls_gathered). An action counts as defined if this sandbox has the
-- action after the code ran, or if the code defines it anywhere, like a local action. The
-- result is nil if there's no problem.
function analysis.problem_with_calls(sandbox, calls, code)
    local env, defined = sandbox.nomsu.environment, analysis.definitions(sandbox, code)
    local missing
    for _, tree in ipairs(calls) do
        local stub = tree:get_stub()
        if not defined[stub] and type(env.RUNTIME_ENV[Text.as_lua_id(stub)]) ~= "function" then
            missing = tree
            break
        end
    end
    if not missing then return nil end
    -- The action as it was written, if the action's source code is known
    local source = env.SOURCES[missing.source.filename]
    local written = source and string.sub(source, missing.source.start, missing.source.stop - 1)
        or tree_to_inline_nomsu(missing):text()
    local problem = "The action (" .. written .. ") isn't defined."
    -- Suggest actions with similar names, written as usage patterns
    local names, patterns = {}, {}
    analysis.each_action(sandbox, function(stub, _, pattern)
        names[#names + 1], patterns[stub] = Text.as_lua_id(stub), "(" .. pattern .. ")"
    end)
    local suggestions, seen = {}, {}
    for _, stub in ipairs(find_suggestions(missing:get_stub(), names, {})) do
        if not seen[patterns[stub]] then
            seen[patterns[stub]] = true
            suggestions[#suggestions + 1] = patterns[stub]
        end
    end
    if #suggestions > 0 then
        table.sort(suggestions)
        problem = problem .. " Maybe you meant " .. table.concat(suggestions, " or ") .. "?"
    end
    return problem
end

-- The methods that this module adds to the kernel (see kernel/init.lua)
local methods = {}
analysis.methods = methods

-- The calls of each definition in some code (see analysis.calls_by_definition), kept by
-- the code's text
function methods:calls_in(code)
    local calls = self.calls[code]
    if not calls then
        calls = analysis.calls_by_definition(self, code)
        self.calls[code] = calls
    end
    return calls
end

-- Work out the calls of every rule once, outside any transaction, after the game runs the
-- rules. A trial's rollback forgets the calls that the trial worked out, so each trial
-- would work out the same calls again.
function methods:work_out_calls()
    Limits.run_unlimited(function()
        for number = 1, self:rule_count() do self:calls_in(self:rule_code(number) or "") end
    end)
end

-- The current calls of an action's definition, as a set of stubs, from the Nomsu code
-- that defines the action. A function written in Lua has no calls here. An event's calls
-- are the calls in its checks. A request's handler has the calls of the request's stub.
function methods:calls_of(stub)
    local calls = {}
    local number = self.owners["handler: " .. stub] or analysis.rule_of(self, stub)
    local code = number and self:rule_code(number)
    if not code then return calls end
    for called in next, self:calls_in(code)[stub] or {} do calls[called] = true end
    return calls
end

-- The keys of the definitions that a definition calls, as a set. A key is like "action
-- decide 1" (see analysis.split). A listener and a hook call their actions. Panels,
-- menus, pages, titles and clickable actions call nothing here.
function methods:calls_of_key(key)
    local kind, name = string.match(key, "^(%w+): (.*)$")
    local stubs = {}
    if kind == "action" or kind == "event" or kind == "handler" then
        stubs = self:calls_of(name)
    elseif kind == "listener" then
        for _, listeners in pairs(self.events) do
            local listener = tables.find_by(listeners, "key", name)
            if listener then stubs[listener.action] = true end
        end
    elseif kind == "hook" and self.hooks[name] then
        stubs[self.hooks[name]] = true
    end
    local keys = {}
    for stub in next, stubs do keys[(self.events[stub] and "event: " or "action: ") .. stub] = true end
    return keys
end

-- Some definitions and everything that they call, directly or not, as a sorted list of
-- keys (see methods:calls_of_key). `roots` is a list of keys, or one key. This work is
-- the kernel's, so it doesn't count against the limits.
function methods:reachable_from(roots)
    return Limits.run_unlimited(function()
        local reached, queue = {}, {}
        for _, key in ipairs(type(roots) == "table" and roots or {roots}) do queue[#queue + 1] = key end
        while #queue > 0 do
            local key = table.remove(queue)
            if type(key) == "string" and string.find(key, " ") and not reached[key] then
                reached[key] = true
                for called in next, self:calls_of_key(key) do queue[#queue + 1] = called end
            end
        end
        return tables.sorted_keys(reached)
    end)
end

-- The keys of the protected definitions: the ones that the protection hook's action lists,
-- and everything that they call. The action has no arguments and gives a list of keys.
function methods:protected_keys()
    local stub = self.hooks.protection
    if not stub then return {} end
    local lister = rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(stub))
    if not lister then error("The protection hook's action (" .. stub .. ") isn't defined.", 0) end
    local keys = {}
    for _, key in ipairs(self:reachable_from(lister())) do keys[key] = true end
    return keys
end

-- Whether a definition is protected. An action and an event with the same name are one
-- definition.
function methods:is_protected(kind, name)
    local keys = self:protected_keys()
    local other = ({action="event", event="action"})[kind]
    return keys[kind .. ": " .. name] or (other ~= nil and keys[other .. ": " .. name]) or false
end

return analysis
