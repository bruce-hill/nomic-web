-- What the rules define and use, worked out from their code and the sandbox that ran them:
-- the actions that people (and proposals) can use, where each rule uses actions that rules
-- define, which definitions have been replaced since, and calls to actions that nothing
-- defines. These are for showing the rules to people, and catching mistakes in proposals.
local NOMSU_DIRECTORY = require("nomsu_install")
local Text = require("text")
local tree_to_inline_nomsu = require("nomsu_printer").tree_to_inline_nomsu
local find_suggestions = require("error_handling").find_suggestions

local analysis = {}

-- The function that a rule defined, if the kernel wrapped it (see Sandbox:attributed).
-- Otherwise, it's the function itself.
local function unwrapped(sandbox, fn)
    return sandbox.wrapped and sandbox.wrapped[fn] or fn
end

-- How an action that's defined by some function is used, like "greet $who nicely", from
-- its stub ("greet 1 nicely") and the names of the function's parameters. Compile rules
-- get two other arguments before the action's. quoted is which arguments are code, which
-- go after a colon, like "propose: $code".
local function action_pattern(stub, fn, skip, quoted)
    local names, info = {}, debug.getinfo(fn, "u")
    for i = skip + 1, info.nparams do
        local name = Text.from_lua_id(debug.getlocal(fn, i))
        name = string.find(name, " ") and "$(" .. name .. ")" or "$" .. name
        names[#names + 1] = (quoted and quoted[#names + 1] and ": " or "") .. name
    end
    if info.isvararg then names[#names + 1] = "$..." end
    -- A stub leaves out the arguments at the end, so they go after its last word
    local used = 0
    local pattern = string.gsub(stub, "%f[%w]%d+%f[%W]", function(n)
        used = math.max(used, tonumber(n))
        return names[tonumber(n)] or "$"
    end)
    for i = used + 1, #names do pattern = pattern .. " " .. names[i] end
    -- Stubs have spaces around apostrophes, like "isn ' t" or "1 's", and code has them
    -- before its colon, which aren't typed
    return (string.gsub(string.gsub(pattern, " ' ?", "'"), " : ", ": "))
end

-- How an event is used, like "$player voted $vote"
function analysis.event_pattern(sandbox, stub)
    local fn = unwrapped(sandbox, rawget(sandbox.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(stub)))
    if type(fn) == "function" then return action_pattern(stub, fn, 0) end
    return (string.gsub(stub, "%f[%w]%d+%f[%W]", "$"))
end

-- Whether a function is the game's (defined by the kernel or the rules), rather than
-- part of Nomsu, which is written in Nomsu's directory or in C
local function is_games_function(fn)
    local source = debug.getinfo(fn, "S").source
    return string.sub(source, 1, 1) == "@" and string.sub(source, 2, #NOMSU_DIRECTORY + 1) ~= NOMSU_DIRECTORY
end

-- The function for an action in a sandbox: its compile rule, or else the function that
-- it calls, or nil if nothing defines it
local function definition_of(sandbox, stub)
    local env = sandbox.nomsu.environment
    local fn = rawget(env.COMPILE_RULES, stub) or unwrapped(sandbox, rawget(env.RUNTIME_ENV, Text.as_lua_id(stub)))
    return type(fn) == "function" and fn or nil
end

-- Whether an action is the game's, in this sandbox: one of the game's actions that
-- players can use, or one that the kernel or the rules define, rather than part of Nomsu
function analysis.is_the_games(sandbox, stub)
    local fn = definition_of(sandbox, stub)
    return fn ~= nil and (sandbox.origins[fn] ~= nil or is_games_function(fn))
end

-- The number of the rule that defines a function, if one does. Nomsu keeps the code that
-- it ran from each chunk, which is named like "<anonymous file #3>", and functions know
-- which chunk they're from.
function analysis.rule_of(sandbox, fn)
    fn = unwrapped(sandbox, fn)
    local chunk = string.match(debug.getinfo(fn, "S").source, "^@(.-)%[")
    return chunk and sandbox.rule_numbers[sandbox.nomsu.environment.SOURCES[chunk]]
end

-- Whether an action is an internal one, which isn't for people or rules to use: one named
-- in capitals, like the kernel's PLAYER_ACTION (see Sandbox.new) or Nomsu's COMPILE_RULES
local function is_internal(stub)
    return string.match(stub, "^[%u_ ]+$") ~= nil
end

-- Call visit(stub, fn, pattern, origin) for each action that can be used in this
-- sandbox, where fn is the function or compile rule for it, pattern is how it's used
-- (see action_pattern), and origin is the function in the game that a player's action
-- stands for. Internal actions (see is_internal) are left out.
function analysis.each_action(sandbox, visit)
    local env = sandbox.nomsu.environment
    local function add(stub, fn, skip)
        if type(stub) ~= "string" or type(fn) ~= "function" or stub == "" or is_internal(stub)
                or sandbox.action_rules[fn] then
            return
        end
        -- A player's action is described by the function it stands for in the game, and
        -- in the game, (when $person says ...) defined it, which says which arguments are code
        local origin = sandbox.origins[fn]
        local is_player_action = origin or sandbox.player_actions[stub] == fn
        visit(stub, fn, action_pattern(stub, origin or fn, skip, is_player_action and sandbox.quoted[stub]), origin)
    end
    for name, fn in pairs(env.RUNTIME_ENV) do
        if type(name) == "string" then add(Text.from_lua_id(name), unwrapped(sandbox, fn), 0) end
    end
    for stub, rule in pairs(env.COMPILE_RULES) do add(stub, rule, 2) end
end

-- The actions that can be used in this sandbox, sorted, as {pattern=text, game=boolean,
-- rule=number}, where pattern is how the action is used, like "greet $who nicely", game
-- is whether the kernel or the rules define it (otherwise it's part of Nomsu), and rule
-- is the number of the rule that defines it, if one does.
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

-- The actions that defining ones define, like (greeting) in ((greeting) means "hi"), by
-- the stubs of those
local DEFINERS = {["1 means"]=true, ["1 compiles to"]=true, ["1 parses as"]=true, ["when 1 says"]=true,
    ["1 is an event"]=true}

-- Statements that keep doing something after their rule is enacted, though they aren't
-- definitions, by their stubs: what's scheduled to happen again and again, and what can be
-- clicked
local LASTING = {["schedule 1 every"]=true, ["1 is clickable"]=true}

-- What defines a section of a menu, like (menu "Vote" on (Proposal $n) for $viewer: ...),
-- by its stub
local MENU_STUB = "menu 1 on 2 for"

-- The actions that a defining action defines: its first argument that's an action, with
-- the choices in it, like {a, b} in ({a, b} means ...) or (give $n {point, points})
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

-- Where some code defines actions, as a table of {start, stop} by stub, where start and
-- stop are the byte offsets of the action (from 0, with stop just past its end). If code
-- defines an action more than once, this is where it does last.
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

-- What each definition in some code calls, as a set of stubs. Each set is keyed by the stub
-- of the action that the definition defines. A mandate's definition is keyed by "mandate "
-- and the mandate's name (see ($mandate is earned when $body) in kernel.nom). What the code
-- calls outside its definitions is keyed by "". The table is empty if the code can't be
-- parsed.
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
        elseif stub == "1 is earned when" then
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

-- The text of some code that's plain text, like "Scoreboard", or nil if it isn't
local function plain_text(tree)
    if type(tree) == "table" and tree.type == "Text" and #tree == 1 and type(tree[1]) == "string" then
        return tree[1]
    end
end

-- The statements at the top level of some code (rule number `number`), as a list of
-- {start, stop, sep, comment, lasting, defines, in_force, replaces}: start and stop are
-- byte offsets (from 0, with stop just past the end), which include the comment just
-- before a statement (unless it's the first statement, which is the rule's title), sep is
-- the text between it and the one before, comment is whether it's only comments, lasting
-- is whether it keeps doing something though it isn't a definition (see LASTING), defines
-- is a list of what it defines (see below), or nil if it isn't a definition, in_force is
-- whether it's a definition that hasn't been replaced since, by later rules or later in
-- it, or removed, and replaces is a list of the other rules that define what it defines
-- now, in order, which it would replace (if it's new, like a proposal's).
-- A definition is an action's (see DEFINERS), a panel's or what's done after an event,
-- and it's replaced when everything it defines is. Empty if the code can't be parsed.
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
    -- What each statement defines, as keys like "action greet 1", "player action approve",
    -- "panel Scoreboard", "menu message Reply" and "listener 1 voted tally",
    -- with the rule that defines it now, and which statement defines each last
    local defines, last = {}, {}
    for i, statement in ipairs(tree) do
        local keys = {}
        if type(statement) == "table" and statement.type == "Action" then
            local stub = statement:get_stub()
            if DEFINERS[stub] then
                -- (when $player says ...) defines what players can do, which a function
                -- with the same name doesn't replace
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
                -- Its events (one, or a list of them, like {(a), (b)}) and name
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
        -- The comment just before a statement (each of its lines) goes with it, except the
        -- rule's first statement, which is its title, so it stays
        if not comment or i == 1 or i == #tree then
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

-- Where some code (rule number `number`) has definitions, as two lists of {start, stop}
-- (see analysis.statements): the ones that have been replaced since and the ones that are
-- still in force, which can be edited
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

-- Where some code (rule number `number`) uses actions that rules define, as a list of
-- {start, stop, rule, action_start, action_stop, defined_start, defined_stop}, one for
-- each of an action's words, where start and stop are the word's byte offsets (from 0,
-- with stop just past its end), rule is the number of the rule that defines the action
-- now, action_start and action_stop are where the action is, with its arguments, and
-- defined_start and defined_stop are where in that rule it does, if that's known (see
-- analysis.definitions), from `definitions`, which has them for each rule. Words in an
-- action's own definition aren't included. Empty if the code can't be parsed.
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
            -- Trees only know where their arguments are, so each word is looked for
            -- after the argument before it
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

-- Call fn, and return what it returns. While it runs, each action that this sandbox
-- compiles into a call of a function (rather than with a compile rule) is added to
-- `calls`, as its syntax tree.
-- HACK: this wraps Nomsu's compile function, and relies on its internals: that it
-- compiles nested code with self:compile, and that a call's LuaCode starts with the
-- function's name and "(". If those change, the tests of undefined actions fail.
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

-- The problem with some code, if it calls an action that nothing defines, like a
-- misspelled one in an action's body, which wouldn't fail until it's used. `calls` is
-- the actions that running the code called (see analysis.with_calls_gathered). An action
-- counts as defined if this sandbox has it after the code ran, or if the code defines it
-- anywhere (like a local action). Nil if there's no problem.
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
    -- The action as it was written, if its code is known
    local source = env.SOURCES[missing.source.filename]
    local written = source and string.sub(source, missing.source.start, missing.source.stop - 1)
        or tree_to_inline_nomsu(missing):text()
    local problem = "The action (" .. written .. ") isn't defined."
    -- Suggest actions with similar names, as they're used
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
