-- Analysis of the rules' definitions and uses. This module reads the rules' code and the
-- sandbox that ran the code. It finds the actions that people and proposals can use, the
-- places in each rule that use actions that rules define, the definitions that later code
-- replaced, and calls to actions that nothing defines. The game uses this analysis to show
-- the rules to people and to catch mistakes in proposals.
local NOMSU_DIRECTORY = require("nomsu_install")
local Text = require("text")
local tree_to_inline_nomsu = require("nomsu_printer").tree_to_inline_nomsu
local find_suggestions = require("error_handling").find_suggestions

local analysis = {}

-- The function that a rule defined, if the kernel wrapped that function (see
-- Sandbox:attributed). Otherwise, the result is `fn` itself.
local function unwrapped(sandbox, fn)
    return sandbox.wrapped and sandbox.wrapped[fn] or fn
end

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
    -- A stub leaves out the arguments at the end, so the pattern puts those arguments
    -- after the stub's last word.
    local used = 0
    local pattern = string.gsub(stub, "%f[%w]%d+%f[%W]", function(n)
        used = math.max(used, tonumber(n))
        return names[tonumber(n)] or "$"
    end)
    for i = used + 1, #names do pattern = pattern .. " " .. names[i] end
    -- Stubs have spaces around apostrophes, like "isn ' t" or "1 's". Code arguments have
    -- a space before their colon. People don't type these spaces, so the pattern drops them.
    return (string.gsub(string.gsub(pattern, " ' ?", "'"), " : ", ": "))
end

-- The usage pattern of an event, like "$player voted $vote"
function analysis.event_pattern(sandbox, stub)
    local fn = unwrapped(sandbox, rawget(sandbox.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(stub)))
    if type(fn) == "function" then return action_pattern(stub, fn, 0) end
    return (string.gsub(stub, "%f[%w]%d+%f[%W]", "$"))
end

-- Whether the kernel or the rules define a function, rather than Nomsu. Nomsu's functions
-- are written in C or in files in Nomsu's directory.
local function is_games_function(fn)
    local source = debug.getinfo(fn, "S").source
    return string.sub(source, 1, 1) == "@" and string.sub(source, 2, #NOMSU_DIRECTORY + 1) ~= NOMSU_DIRECTORY
end

-- The function that defines an action in a sandbox. The result is the action's compile
-- rule if it has one, and otherwise the function that the action calls. The
-- result is nil if nothing defines the action.
local function definition_of(sandbox, stub)
    local env = sandbox.nomsu.environment
    local fn = rawget(env.COMPILE_RULES, stub) or unwrapped(sandbox, rawget(env.RUNTIME_ENV, Text.as_lua_id(stub)))
    return type(fn) == "function" and fn or nil
end

-- Whether an action in this sandbox is the game's, rather than part of Nomsu. The game's
-- actions are the actions that players can use and the actions that the kernel or the
-- rules define.
function analysis.is_the_games(sandbox, stub)
    local fn = definition_of(sandbox, stub)
    return fn ~= nil and (sandbox.origins[fn] ~= nil or is_games_function(fn))
end

-- The number of the rule that defines a function, or nil if no rule does. Nomsu keeps the
-- code of each chunk that it ran, by the chunk's name, like "<anonymous file #3>". A
-- function's debug info names the function's chunk.
function analysis.rule_of(sandbox, fn)
    fn = unwrapped(sandbox, fn)
    local chunk = string.match(debug.getinfo(fn, "S").source, "^@(.-)%[")
    return chunk and sandbox.rule_numbers[sandbox.nomsu.environment.SOURCES[chunk]]
end

-- Whether an action is internal. Internal actions aren't for people or rules to use. Their
-- names are in capitals, like the kernel's PLAYER_ACTION (see Sandbox.new) or Nomsu's
-- COMPILE_RULES.
local function is_internal(stub)
    return string.match(stub, "^[%u_ ]+$") ~= nil
end

-- Call visit(stub, fn, pattern, origin) for each action that code can use in this sandbox.
-- `fn` is the action's function or compile rule. `pattern` is the action's usage pattern
-- (see action_pattern). `origin` is the game's function that a player's action stands
-- for. This function skips internal actions (see is_internal).
function analysis.each_action(sandbox, visit)
    local env = sandbox.nomsu.environment
    local function add(stub, fn, skip)
        if type(stub) ~= "string" or type(fn) ~= "function" or stub == "" or is_internal(stub)
                or sandbox.action_rules[fn] then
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
        if type(name) == "string" then add(Text.from_lua_id(name), unwrapped(sandbox, fn), 0) end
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
    analysis.each_action(sandbox, function(_, fn, pattern, origin)
        if seen[pattern] then return end
        seen[pattern] = true
        local rule = origin and analysis.rule_of(sandbox.game, origin) or analysis.rule_of(sandbox, fn)
        found[#found + 1] = {pattern=pattern, game=origin ~= nil or is_games_function(fn),
            rule=rule}
    end)
    table.sort(found, function(a, b) return a.pattern < b.pattern end)
    return found
end

-- The stubs of the actions that define other actions. For example, ((greeting) means "hi")
-- defines (greeting).
local DEFINERS = {["1 means"]=true, ["1 compiles to"]=true, ["1 parses as"]=true, ["when 1 says"]=true,
    ["1 is an event"]=true}

-- The stubs of statements that keep acting after their rule is enacted, though the
-- statements aren't definitions. A statement that schedules a repeating task and a
-- statement that makes something clickable both keep acting.
local LASTING = {["schedule 1 every"]=true, ["1 is clickable"]=true}

-- The stub of the statement that defines a section of a menu, like
-- (menu "Vote" on (Proposal $n) for $viewer: ...)
local MENU_STUB = "menu 1 on 2 for"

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

-- The locations of the actions that some code defines, by stub. The location format is
-- {start, stop}. `start` and `stop` are the defined action's byte offsets, counting from
-- 0, and `stop` is just past the action's end. If the code defines an action more than
-- once, the location is the last definition's.
function analysis.definitions(sandbox, code)
    local ok, tree = pcall(sandbox.nomsu.environment._1_parsed, code)
    if not ok or not tree then return {} end
    local found = {}
    local function walk(t)
        if type(t) ~= "table" then return end
        if t.type == "Action" and DEFINERS[t:get_stub()] then
            for _, action in ipairs(defined_by(t)) do
                found[action:get_stub()] = {action.source.start - 1, action.source.stop - 1}
            end
        end
        for _, child in ipairs(t) do walk(child) end
    end
    walk(tree)
    return found
end

-- The actions that each definition in some code calls, as sets of stubs. The result has a
-- set for each defined action, keyed by the defined action's stub. A mandate's definition
-- has the key "mandate " followed by the mandate's stub (see ($mandate is when $test) in
-- kernel.nom). The key "" has the calls outside the code's definitions. If the
-- code can't be parsed, the result has only the key "", with an empty set.
function analysis.calls_by_definition(sandbox, code)
    local ok, tree = pcall(sandbox.nomsu.environment._1_parsed, code)
    local found = {[""] = {}}
    if not ok or type(tree) ~= "table" then return found end
    local function collect(t, into)
        if type(t) ~= "table" then return end
        if t.type == "Action" then into[t:get_stub()] = true end
        for _, child in ipairs(t) do collect(child, into) end
    end
    local function walk(t, into)
        if type(t) ~= "table" then return end
        local stub = t.type == "Action" and t:get_stub()
        if stub and DEFINERS[stub] then
            local defined, calls = defined_by(t), {}
            for _, arg in ipairs(t) do
                if type(arg) == "table" and arg ~= defined.tree then collect(arg, calls) end
            end
            for _, action in ipairs(defined) do
                local key = action:get_stub()
                found[key] = found[key] or {}
                for called in next, calls do found[key][called] = true end
            end
            return
        elseif stub == "1 is when" then
            local mandate, body = t:get_args()[1], t:get_args()[2]
            if type(mandate) == "table" and mandate.type == "Action" then
                local key = "mandate " .. mandate:get_stub()
                found[key] = found[key] or {}
                collect(body, found[key])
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

-- The statements at the top level of some code. `number` is the code's rule number. The
-- statement format is {start, stop, sep, comment, lasting, defines, in_force, replaces}.
-- `start` and `stop` are byte offsets, counting from 0, and `stop` is just past the
-- statement's end. The offsets include the comment just before the statement, unless a
-- blank line comes between the comment and the statement.
-- `sep` is the text between this statement and the statement before it. `comment` is
-- whether the statement is only comments. `lasting` is whether the statement keeps acting
-- though it isn't a definition (see LASTING). `defines` is the list of keys that the
-- statement defines (see below), or nil if the statement isn't a definition. `in_force` is
-- whether the statement is a definition that nothing has replaced or removed. Later rules
-- and later statements in the same code can replace a definition. `replaces` is the list
-- of other rules that now define what the statement defines, in increasing order. If the
-- statement is new, like a proposal's, the statement would replace those rules'
-- definitions.
-- A definition defines an action (see DEFINERS), a panel, a section of a menu, or a
-- listener for events. A definition is replaced when everything that it defines is
-- replaced. The list is empty if the code can't be parsed.
function analysis.statements(sandbox, code, number)
    local env = sandbox.nomsu.environment
    local ok, tree = pcall(env._1_parsed, code)
    if not ok or not tree then return {} end
    local function current_rule(stub)
        local fn = definition_of(sandbox, stub)
        return fn and analysis.rule_of(sandbox, fn)
    end
    local function player_rule(stub)
        local fn = sandbox.player_actions[stub]
        return type(fn) == "function" and analysis.rule_of(sandbox, fn)
    end
    local function panel_rule(name)
        for _, panel in ipairs(sandbox.panels) do
            if panel.name == name then return analysis.rule_of(sandbox, panel.fn) end
        end
    end
    local function menu_rule(stub, name)
        local clickable = sandbox.clickables and sandbox.clickables[stub]
        for _, section in ipairs(clickable and clickable.sections or {}) do
            if section.name == name then return analysis.rule_of(sandbox, section.fn) end
        end
    end
    local function listener_rule(stub, name)
        for _, listener in ipairs(sandbox.events[stub] or {}) do
            if listener.name == name then return analysis.rule_of(sandbox, listener.fn) end
        end
    end
    -- `defines` has the keys that each statement defines, like "action greet 1", "player
    -- action approve", "panel Scoreboard", "menu message Reply" and "listener 1 voted
    -- tally". Each key comes with the rule that defines the key now. `last` has the index
    -- of the last statement that defines each key.
    local defines, last = {}, {}
    for i, statement in ipairs(tree) do
        local keys = {}
        if type(statement) == "table" and statement.type == "Action" then
            local stub = statement:get_stub()
            if DEFINERS[stub] then
                -- (when $player says ...) defines an action that players can do. A
                -- function with the same name doesn't replace a player's action.
                local players = string.match(stub, "^when ")
                for _, action in ipairs(defined_by(statement)) do
                    local defined = action:get_stub()
                    keys[#keys + 1] = players
                        and {"player action " .. defined, player_rule(defined)}
                        or {"action " .. defined, current_rule(defined)}
                end
            elseif stub == "panel 1 for" then
                local name = plain_text(statement[2])
                if name then keys[1] = {"panel " .. name, panel_rule(name)} end
            elseif stub == MENU_STUB then
                local call, name = statement[4], plain_text(statement[2])
                if name and type(call) == "table" and call.type == "Action" then
                    keys[1] = {"menu " .. call:get_stub() .. " " .. name, menu_rule(call:get_stub(), name)}
                end
            elseif stub == "after 1 do" then
                -- The listener's events and name. The events are one event or a list of
                -- events, like {(a), (b)}.
                local events, name = statement[2], plain_text(statement[4])
                if type(events) == "table" and events.type == "Action" and events:get_stub() == "table" then
                    events = events[2] or {}
                else
                    events = {events}
                end
                if name then
                    for _, event in ipairs(events) do
                        if type(event) == "table" and event.type == "Action" then
                            local event_stub = event:get_stub()
                            keys[#keys + 1] = {"listener " .. event_stub .. " " .. name,
                                listener_rule(event_stub, name)}
                        end
                    end
                end
            end
        end
        for _, key in ipairs(keys) do last[key[1]] = i end
        defines[i] = keys
    end
    local statements, first, stop = {}, 1, 0
    for i, keys in ipairs(defines) do
        local comment = type(tree[i]) == "table" and tree[i].type == "Comment"
        -- Each comment line just before a statement goes with the statement. A blank line
        -- after a comment keeps the comment on its own.
        local alone = comment and (i == #tree
            or string.find(string.sub(code, tree[i].source.stop, tree[i + 1].source.start - 1), "\n%s*\n"))
        if not comment or alone then
            local statement = {tree[first].source.start - 1, tree[i].source.stop - 1,
                sep=string.sub(code, stop + 1, tree[first].source.start - 1), comment=comment,
                lasting=type(tree[i]) == "table" and tree[i].type == "Action" and LASTING[tree[i]:get_stub()] == true}
            if #keys > 0 then
                statement.defines, statement.in_force, statement.replaces = {}, false, {}
                local seen = {}
                for _, key in ipairs(keys) do
                    statement.defines[#statement.defines + 1] = key[1]
                    if last[key[1]] == i and key[2] == number then statement.in_force = true end
                    if key[2] and key[2] ~= number and not seen[key[2]] then
                        seen[key[2]] = true
                        statement.replaces[#statement.replaces + 1] = key[2]
                    end
                end
                table.sort(statement.replaces)
            end
            statements[#statements + 1] = statement
            first, stop = i + 1, tree[i].source.stop - 1
        end
    end
    return statements
end

-- The locations of the definitions in some code, as two lists of {start, stop} (see
-- analysis.statements). `number` is the code's rule number. The first list has the
-- definitions that later code replaced. The second list has the definitions that are
-- still in force. People can edit the definitions that are in force.
function analysis.chunks(sandbox, code, number)
    local replaced, editable = {}, {}
    for _, statement in ipairs(analysis.statements(sandbox, code, number)) do
        if statement.defines then
            local list = statement.in_force and editable or replaced
            list[#list + 1] = {statement[1], statement[2]}
        end
    end
    return replaced, editable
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
            local fn = definition_of(sandbox, stub)
            local rule = fn and analysis.rule_of(sandbox, fn)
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
                    links[#links + 1] = {start - 1, stop, rule, t.source.start - 1, t.source.stop - 1,
                        defined[1], defined[2]}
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
-- compile rule compiles aren't added.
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
    local results = table.pack(pcall(fn))
    env.compile = compile
    if not results[1] then error(results[2], 0) end
    return table.unpack(results, 2, results.n)
end

-- The problem with some code if the code calls an action that nothing defines. For
-- example, an action's body might call a misspelled action. That call wouldn't fail until
-- the body runs. `calls` is the list of actions that running the code called (see
-- analysis.with_calls_gathered). An action counts as defined if this sandbox has the
-- action after the code ran, or if the code defines it anywhere, like a local
-- action. The result is nil if there's no problem.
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

return analysis
