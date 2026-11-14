-- A game of Nomic, played with Nomsu.
--
-- Almost everything about the game is defined by its rules, which are Nomsu code that
-- players can change. This file is only a small kernel, which gives the rules a few
-- things that can't be done in a sandbox:
-- People are everyone who has come to the game, and players are the people that the
-- rules say are playing it (like the ones who said (join the game)).
--   (print $text)          Show some text to whoever is watching this sandbox: the person
--                          whose code is running, or the server's log if it's the game's
--                          sandbox.
--   (person with ID $id)   The person with some ID, like "guest:alice". Each person is one
--                          object, so people can be compared and used as keys, and
--                          $person.id, $person.username and the rest of their profile
--                          (see Game:set_profile) can be read but not changed. As text,
--                          a person is their ID in a cartouche, like "𓊆guest:alice𓊇",
--                          which clients show as @alice.
--   (everyone)             Everyone who has come to the game, sorted by ID.
--   (send to $recipient $message)
--                          Send a message from the game to one person.
--   (send to $recipient $message from $person)
--   (privately send to $recipient $message from $person)
--                          Send someone's chat message (table talk) to one person,
--                          which shows as said by $person. Sent privately, it's just to
--                          them, and $person sees it too.
--   (send $request)        Send a request (plain data) to the game, and return its answer.
--                          (The game's sandbox ignores what it sends.)
--   (enact $code)          Run some code (as text) in this sandbox.
--   (try enacting $code)   Try running some code in a copy of the game, and return the
--                          problem with it (or nil if there isn't one), which can
--                          be that it calls an action that nothing defines.
--   when $person says (...action...): ...
--                          Define (...action...), which sends a request to the
--                          game and returns what the body returns for it, pass
--                          what to do about that request to (set the handler
--                          for $type to $handler), and let people use
--                          (...action...).
--                          An argument that's a block, like (when $person says (propose: $code): ...), is
--                          code: people give it a block (or other code), and $code is
--                          its text.
--   show panel $name to $viewer: ...
--                          Define a panel, which everyone who has come to the game sees, and
--                          which shows what the body returns for them: nil hides it, or
--                          it's a part, or a list of parts, each of which is one of
--                          {.text = $text}, {.code = $code},
--                          {.table = {.columns = {...}, .rows = {{...}, ...}}}, and
--                          {.buttons = {{.label = $label, .run = $code}, ...}}, where
--                          a button runs code as if the person typed it (or with .fill
--                          instead of .run, puts it in their editor). Defining a panel
--                          with the name of one replaces it, in its place.
--   (remove panel $name)   Stop showing a panel.
--   ($event is an event)   Define ($event), like ($person joined the game), which does
--                          what rules say to do after it, in order. Declaring it again
--                          keeps those.
--   after $event do $name: ...
--   after {$event, ...} do $name: ...
--                          Do something (with the event's arguments) after an event,
--                          or after each of a list of them, which is named, so that it
--                          can be replaced (by doing something else with that name) or
--                          stopped. If it fails, the person whose request it was is
--                          told, and the rest still happens. Arguments of $event that
--                          aren't variables, like 0 in ($player's points went from 0 to
--                          $new), and variables used again, have to be equal to what it
--                          happened with (or to each other), or nothing's done.
--   (stop doing $name after $event), (stop doing $name after {$event, ...})
--                          Stop doing something after an event, or a list of them.
--   for each time $event: ...
--   (times $event), (times $event when $condition)
--   (times $event since $other), (times $event when $condition since $other)
--                          Do something for each time an event has happened (in order,
--                          including the one that's happening, if it is), or count the
--                          times (since the last time $other happened, if it has), with
--                          their arguments matched like (after $event ...).
--                          Those are the same values the event happened with, so they're
--                          as they are now, not as they were then.
--   (handle $event)        Do what the handler for $event.request says, with
--                          $event.person and the request's arguments. Rules can redefine
--                          this to change how every request is handled.
--                          (This is syntax, which sandboxed code can't define.)
--
-- The game has a persistent sandbox, which runs everything that happens in the game,
-- once. Code that a person submits runs in a sandbox of their own, which has none of the
-- game in it: only Nomsu, (print $text), (@ $name), (person with ID $id), and the actions that
-- (when $person says ...) rules define, which send requests. The game handles each
-- request with (handle $event) when it's sent, and the action returns what that returns
-- (as plain data), like a score. That is the only way to affect the game, or to learn
-- about it (other than its rules, which are public). What a person sends that isn't code
-- (see Sandbox:is_code), like "nice proposal!", is table talk, which the game handles as
-- a request to (say $message).
--
-- People leave a sandbox (in requests, answers and panels) as their text, which is plain
-- data, and come back in as the same people.
--
-- Replaying history has to give the same results every time, so everything that gets
-- replayed runs with limits that don't depend on how fast the server is.
package.path = "/usr/local/share/nomsu/8.0.0/?.lua;" .. package.path
local nomsu = require("nomsu")
local Limits = require("nomsu_limits")
local NOMSU_DIRECTORY = require("nomsu_environment").NOMSU_DIRECTORY
-- Nomsu shows errors with the code where they happened, and finds the code of its own
-- library (like "lib/core/control_flow.nom") from NOMSU_PREFIX, which only nomsu's
-- command line sets. Without it, those errors become "Can't find file".
NOMSU_PREFIX = NOMSU_PREFIX or string.match(NOMSU_DIRECTORY, "^(.*)/share/nomsu/[^/]*$")
local Text = require("text")
local SyntaxTree = require("syntax_tree")
local LuaCode = require("code_obj").LuaCode
local tree_to_nomsu = require("nomsu_decompiler").tree_to_nomsu
local tree_to_inline_nomsu = require("nomsu_decompiler").tree_to_inline_nomsu
local find_suggestions = require("error_handling").find_suggestions
local store = require("store")
local Buffer = require("buffer")
local unistd = require("posix.unistd")
local poll = require("posix.poll")
local signal = require("posix.signal")
local wait = require("posix.sys.wait")
local time = require("posix.time")
local errno = require("posix.errno")

local MAX_REQUEST = 64 * 1024
local MAX_ANSWER = 64 * 1024  -- bytes of the answer to one request
local MAX_REQUESTS = 16       -- requests that one submission can send
local MAX_TRIES = 2           -- times that one run can use (try enacting)
local MAX_RECENT = 100        -- announcements shown to people when they connect
local MAX_MESSAGES = 64 * 1024 -- bytes of messages that handling one request can send
local MAX_PANEL = 16 * 1024   -- bytes of what one panel shows to one person
local CHAT = "say"            -- the type of request that table talk is sent as, like (say $message)
local MAX_COPY = 1e6           -- values in one copy of what leaves a sandbox
local MAX_PROFILE = 16        -- fields in a person's profile
local MAX_FIELD = 1024        -- bytes of a person's ID, or one field of their profile
local REPLAYED_LIMITS = {instructions=1e6, memory=256 * 1024}
local LIVE_LIMITS = {instructions=1e6, memory=256 * 1024, seconds=1}

-- The kernel's syntax. People's sandboxes have only the first part.
local player_kernel = [[
#!/usr/bin/env nomsu -V8.0.0
(print (*extra arguments*)) means:
    say (*extra arguments*)
(@ $name) compiles to:
    unless (($name.type == "Action") and ((#$name) == 1) and ($name.1 is text)):
        at $name fail ("
            Compile error: "@" needs a player's name after it.
            Hint: Write it like: @alice
        ")
    $text = ("Text" tree from $name.source with $name.1)
    return (\(player named \$text) as lua)
(person with ID $id) means (PERSON $id)
]]
local kernel = player_kernel .. [[
(everyone) means (EVERYONE)
(send to $recipient $message) means:
    SEND MESSAGE $recipient "\$message"
(send to $recipient $message from $person) means:
    SEND MESSAGE $recipient "\$message" $person
(privately send to $recipient $message from $person) means:
    SEND MESSAGE $recipient "\$message" $person $recipient
    if ($person != $recipient):
        SEND MESSAGE $person "\$message" $person $recipient
(show panel $name to $viewer $body) compiles to:
    return (Lua "PANEL(\($name as lua expr), \(\($viewer -> \$body) as lua))")
(remove panel $name) means:
    REMOVE PANEL $name
($event is an event) compiles to:
    lua> ("
        if \$event.type ~= "Action" then
            at_1_fail(\$event, "Compile error: An event has to be an action.")
        end
        local stub = \$event:get_stub()
        local names = {}
        for i, arg in ipairs(\$event:get_args()) do
            names[i] = \(nomsu environment):compile(arg):text()
        end
        local params = table.concat(names, ", ")
        return LuaCode(stub:as_lua_id(), " = EVENT(", stub:as_lua(), ", function(", params, ") FIRE(",
            stub:as_lua(), #names > 0 and ", " or "", params, ") end);")
    ")
(after $events do $name $body) compiles to:
    lua> ("
        local events = \$events.type == "Table" and \$events or {\$events}
        if #events == 0 then at_1_fail(\$events, "Compile error: This needs at least one event.") end
        local lua = LuaCode()
        for i, event in ipairs(events) do
            local match = MATCH_EVENT(\(nomsu environment), event)
            if not match then
                at_1_fail(event, "Compile error: This needs an event, like (after ($person joined the game) do ...), or a list of them.")
            end
            local \$params = match.vars
            if i > 1 then lua:add("\\n") end
            lua:add("AFTER(", match.stub:as_lua(), ", ", \(nomsu environment):compile(\$name), ", ",
                match.guard(\(\(\$params -> \$body) as lua)), ");")
        end
        return lua
    ")
(for each time $event $body) compiles to:
    lua> ("
        local match = MATCH_EVENT(\(nomsu environment), \$event)
        if not match then
            at_1_fail(\$event, "Compile error: This needs an event, like (for each time ($person joined the game): ...).")
        end
        local lua = LuaCode("do\\n    local _occurrences = OCCURRENCES(", match.stub:as_lua(), ")\\n    for _i = 1, #_occurrences do")
        if #match.args > 0 then
            local values = {}
            for i in ipairs(match.args) do values[i] = "_occurrences[_i][" .. i .. "]" end
            lua:add("\\n        local ", table.concat(match.args, ", "), " = ", table.concat(values, ", "))
        end
        lua:add("\\n        if ", match.check or "true", " then")
        local vars = {}
        for i, var in ipairs(match.vars) do vars[i] = \(nomsu environment):compile(var):text() end
        if #vars > 0 then
            lua:add("\\n            local ", table.concat(vars, ", "), " = ", table.concat(match.bound, ", "))
        end
        -- (do next) and (do next $var) go to the end of the loop's body
        local labels = {"::continue::"}
        for i, var in ipairs(vars) do labels[i + 1] = "::continue_" .. var .. "::" end
        lua:add("\\n            ", \(nomsu environment):compile(\$body), "\\n        end\\n        ",
            table.concat(labels, " "), "\\n    end\\nend")
        lua:remove_free_vars(vars)
        return lua
    ")
(times $event when $condition) compiles to:
    lua> ("
        local match = MATCH_EVENT(\(nomsu environment), \$event)
        if not match then
            at_1_fail(\$event, "Compile error: This needs an event, like (times ($person joined the game)).")
        end
        local \$params = match.vars
        return LuaCode("COUNT_OCCURRENCES(", match.stub:as_lua(), ", ",
            match.guard(\(\(\$params -> \$condition) as lua), "false"), ")")
    ")
(times $event when $condition since $other) compiles to:
    lua> ("
        local match = MATCH_EVENT(\(nomsu environment), \$event)
        local other = MATCH_EVENT(\(nomsu environment), \$other)
        if not (match and other) then
            at_1_fail(match and \$other or \$event, "Compile error: This needs an event, like (times ($p was approved) since ($q was rejected)).")
        end
        local \$params = match.vars
        return LuaCode("COUNT_OCCURRENCES(", match.stub:as_lua(), ", ",
            match.guard(\(\(\$params -> \$condition) as lua), "false"), ", LAST_SEQUENCE(",
            other.stub:as_lua(), ", ", other.guard(LuaCode("function() return true end"), "false"), "))")
    ")
(times $event) parses as (times $event when (yes))
(times $event since $other) parses as (times $event when (yes) since $other)
(stop doing $name after $events) compiles to:
    lua> ("
        local events = \$events.type == "Table" and \$events or {\$events}
        if #events == 0 then at_1_fail(\$events, "Compile error: This needs at least one event.") end
        local lua = LuaCode()
        for i, event in ipairs(events) do
            local match = MATCH_EVENT(\(nomsu environment), event)
            if not match then
                at_1_fail(event, "Compile error: This needs an event, like (stop doing ... after ($person joined the game)), or a list of them.")
            end
            if i > 1 then lua:add("\\n") end
            lua:add("STOP_DOING(", match.stub:as_lua(), ", ", \(nomsu environment):compile(\$name), ");")
        end
        return lua
    ")
(when $person says $pattern $body) compiles to:
    lua> ("
        local stub = \$pattern:get_stub()
        local args, names, quoted = \$pattern:get_args(), {}, {}
        for i, arg in ipairs(args) do
            -- An argument that's a block of just a variable, like (propose: $code), is
            -- code, which the action gets as text
            local is_code = arg.type == "Block" and #arg == 1 and arg[1].type == "Var"
            if is_code then args[i] = arg[1] end
            names[i] = \(nomsu environment):compile(args[i]):text()
            quoted[i] = tostring(is_code)
        end
        local \$params = {\$person, unpack(args)}
        local names_text = table.concat(names, ", ")
        return LuaCode(stub:as_lua_id(), " = function(", names_text, ") send({type=",
            stub:as_lua(), ", args={n=", tostring(#names), ", ", names_text, "}}) end;\\n",
            "set_the_handler_for_1_to(", stub:as_lua(), ", ",
            \(\(\$params -> \$body) as lua), ");\\n",
            "PLAYER_ACTION(", stub:as_lua(), ", ", stub:as_lua_id(), ", {",
            table.concat(quoted, ", "), "});")
    ")
]]

-- The rules the game starts with, one per file named like rules/00-game.nom in the
-- directory above this file's, in the order of their numbers. Rules run in order, so
-- later rules (like ones that proposals add) can redefine anything that earlier rules
-- defined.
local initial_rules = {}
do
    local dir = string.match(debug.getinfo(1, "S").source, "^@(.*/)") or "./"
    local rules_dir = dir .. "../rules"
    local paths = {}
    for _, path in ipairs(assert(require("files").list(rules_dir), "Couldn't list " .. rules_dir)) do
        if string.match(path, "/%d%d%-[^/]*%.nom$") then
            table.insert(paths, path)
        end
    end
    table.sort(paths)
    for _, path in ipairs(paths) do
        local f = assert(io.open(path, "rb"))
        table.insert(initial_rules, f:read("a"))
        f:close()
    end
end

-- How code (like (after ...) or (for each time ...)) matches an event, like
-- ($player's points went from 0 to $new), as the event's stub, a Lua name for each of its
-- arguments (args), the variables in it (vars, which each get the argument named in bound),
-- and Lua code that's true when the other arguments match (check), or nil if they all do.
-- An argument that isn't a variable, like 0, has to be equal to it, and so does an argument
-- that's a variable used again, to what that variable got the first time. Returns nil if
-- it isn't an event.
local function match_event(env, event)
    if type(event) ~= "table" or event.type ~= "Action" then return nil end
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

local GENERIC_TITLES = {Error=true, Failure=true, ["Compile error"]=true, ["Parse error"]=true}

-- Nomsu's error messages show the code where the error happened. Just keep the message,
-- and whether the error was that the code couldn't be compiled.
local function short(err)
    if type(err) == "table" and err.limit then
        return "That went over the " .. tostring(err.limit) .. " limit."
    end
    err = string.gsub(tostring(err), "\027%[[%d;]*m", "")
    -- When Lua can't compile the code that Nomsu made, the message comes after that code,
    -- and starts with where the code came from, like "<anonymous file #3>[1:5]:2: "
    if string.match(err, "^Failed to compile generated code:") then
        local message = string.match(err, "\n\n[^\n]-:%d+: ([^\n]*)") or string.match(err, "\n\n([^\n]*)")
        return "Couldn't compile this code: " .. (message or "unknown error"), true
    end
    -- Otherwise the message is in a box under the code, indented two spaces and wrapped
    -- across lines, and it can be followed by a suggestion. When the Lua that Nomsu made
    -- won't load, the box shows that Lua, then what Lua says about it.
    local lua_says = string.match(err, "\n  Lua says: (.-)\n  Suggestion:")
    if lua_says then
        return "Couldn't compile this code: " .. string.match(string.gsub(lua_says, "%s+", " "), "^(.-) ?$"), true
    end
    local first_line = string.match(err, "[^\n]*")
    local words = {}
    for line in string.gmatch(err, "[^\n]+") do
        -- Lines of the code around the error, like "  7|    stop", are padded to line up
        local text = not string.match(line, "^%s*%d+|") and string.match(line, "^  (%S.-)%s*$")
        if text and string.match(text, "^Suggestion:") then break end
        if text then words[#words + 1] = text
        elseif #words > 0 then break end
    end
    local message = #words > 0 and table.concat(words, " ") or first_line
    -- (fail "Title: message") puts the title before where the error happened, like
    -- "Title at <anonymous file #3>:6,18", so keep titles that aren't Nomsu's usual ones
    local title = string.match(first_line, "^(.-) at .-:%d+,%d+$")
    if #words > 0 and title and not GENERIC_TITLES[title] then
        message = title .. ": " .. message
    end
    return message, string.find(first_line, "Parse error at", 1, true) ~= nil
        or string.find(first_line, "Compile error at", 1, true) ~= nil
end

-- Sandboxed code can only reach the outside world through its effects, which are given
-- for each run:
--   print: fn(text), called with what the code prints
--   message: fn(recipient, text, from, private), called with the messages that the code
--            sends to people, by ID: from is who said it, for chat, or nil if it's
--            from the game, and private is who that chat is just to, if it is
--            (the recipient, or who the recipient said it to)
--   send: fn(request), called with the requests that the code sends, returns the answer
--   try: fn(code), returns the problem with some code, or nil
local function ignore() end

-- The whole of an error, for the server's log, which (unlike what people see) keeps the
-- code where it happened
local function describe(err)
    if type(err) == "table" and err.limit then return "went over the " .. tostring(err.limit) .. " limit" end
    return tostring(err)
end

-- Effects that do nothing, and that can't try anything, for some reason
local function inert(why)
    return {print=ignore, message=ignore, send=ignore, try=function() error(why, 0) end}
end
local SILENT = inert("A copy of the game can't try enacting anything.")
-- What panels can do while they're worked out: nothing but look at the game
local VIEWING = inert("A panel can't try enacting anything.")

-- Running something from the game's history again gives the same results as the first time
local function replaying(entry)
    local tries = 0
    return {print=ignore, message=ignore, send=ignore, try=function()
        tries = tries + 1
        return entry.recorded[tries] or nil
    end}
end

local Sandbox = {}
Sandbox.__index = Sandbox

-- A person as text: their ID in an Egyptian cartouche, like "𓊆guest:alice𓊇"
local OPEN, CLOSE = "𓊆", "𓊇"
local function mention(id) return OPEN .. id .. CLOSE end

-- Lua visits a table's keys in an order that changes each time the server starts (and for
-- keys that are tables, from one sandbox to the next), so the rules loop over keys in this
-- order instead, or replaying the history could give a different game (I1): booleans,
-- numbers, text, people by ID, and then other keys, which can't be put in order.
local KEY_KINDS = {boolean=1, number=2, string=3}
local function ordered_pairs(people)
    local ids = people.ids
    local function kind(k) return KEY_KINDS[type(k)] or (ids[k] and 4) or 5 end
    local function less(a, b)
        local ka, kb = kind(a), kind(b)
        if ka ~= kb then return ka < kb end
        if ka == 1 then return not a and b end
        if ka == 4 then return ids[a] < ids[b] end
        if ka == 5 then return false end
        return a < b
    end
    return function(t)
        local mt = getmetatable(t)
        if type(mt) == "table" and rawget(mt, "__pairs") then return pairs(t) end
        local keys = {}
        for k in next, t do keys[#keys + 1] = k end
        table.sort(keys, less)
        local i = 0
        return function()
            -- Skipping keys that the loop removed, like pairs() does
            while true do
                i = i + 1
                local k = keys[i]
                if k == nil then return nil end
                local v = rawget(t, k)
                if v ~= nil then return k, v end
            end
        end, t, nil
    end
end

-- The people of a game, which its sandboxes share:
--   ids: each person's ID, by the person
--   objects: each person, by their ID
--   profiles: what the game knows about each person, like their username, by their ID
--             (see Game:set_profile)
local function new_people()
    -- Weak, so that people whom nothing refers to (like ones made up by someone's code) don't
    -- pile up: one that's made again is a new object, but nothing could tell it apart.
    local people = {ids=setmetatable({}, {__mode="k"}), objects=setmetatable({}, {__mode="v"}), profiles={}}
    people.meta = {
        __index=function(person, key)
            local id = people.ids[person]
            if key == "id" then return id end
            local profile = people.profiles[id]
            return profile and profile[key]
        end,
        __newindex=function() error("People can't be changed.", 2) end,
        __tostring=function(person) return mention(people.ids[person]) end,
        __lt=function(a, b) return people.ids[a] < people.ids[b] end,
        __metatable=false,
    }
    return people
end

-- Whether some value can be a person's ID
local function is_id(id)
    return type(id) == "string" and id ~= "" and #id <= MAX_FIELD and not string.find(id, OPEN, 1, true)
        and not string.find(id, CLOSE, 1, true)
end

-- The person with some ID, which is always the same object
function Sandbox:person(id)
    if not is_id(id) then
        error("A person's ID has to be some text, not " .. (type(id) == "string" and string.format("%q", id) or type(id)) .. ".", 0)
    end
    local people = self.people
    local person = people.objects[id]
    if not person then
        person = setmetatable({}, people.meta)
        people.objects[id], people.ids[person] = person, id
    end
    return person
end

-- The ID of the one person with some username, if there is one
function Sandbox:id_named(name)
    local found
    for id, profile in pairs(self.people.profiles) do
        if profile.username == name then
            if found then return nil end
            found = id
        end
    end
    return found
end

-- A copy of some value that's leaving a sandbox, with each person as their text, or an
-- error if it isn't plain data
function Sandbox:plain(value, seen, count)
    if type(value) ~= "table" then return nomsu.plain_copy(value) end
    local id = self.people.ids[value]
    if id then return mention(id) end
    if getmetatable(value) ~= nil then
        error("A sandbox value can only be a plain table (one with no metatable).", 0)
    end
    seen, count = seen or {}, count or {n=0}
    if seen[value] then error("A sandbox value can't contain a cycle.", 0) end
    seen[value] = true
    local copy = {}
    for k, v in pairs(value) do
        count.n = count.n + 1
        if count.n > MAX_COPY then error("Sandbox value is too big to copy.", 0) end
        copy[self:plain(k, seen, count)] = self:plain(v, seen, count)
    end
    seen[value] = nil
    return copy
end

-- A copy of some plain data that's coming into a sandbox, with each person's text as
-- the person
function Sandbox:from_plain(value)
    if type(value) == "string" then
        local id = string.match(value, "^" .. OPEN .. "(.+)" .. CLOSE .. "$")
        if is_id(id) then return self:person(id) end
        return value
    end
    if type(value) ~= "table" then return value end
    local copy = {}
    for k, v in pairs(value) do copy[self:from_plain(k)] = self:from_plain(v) end
    return copy
end

-- Some code with each @name of a person replaced by (person with ID "..."), so that it
-- means the same person even if they change their name
function Sandbox:pinned(tree)
    return tree:with(function(t)
        if t.type ~= "Action" or t:get_stub() ~= "@" then return end
        local name = t[2]
        if type(name) ~= "table" or name.type ~= "Action" or #name ~= 1 or type(name[1]) ~= "string" then return end
        local id = self:id_named(name[1])
        if not id then return end
        return SyntaxTree{type="Action", source=t.source, "person", "with", "ID",
            SyntaxTree{type="Text", source=t.source, id}}
    end)
end

-- The text of some code that's passed to an action, like the block in (propose: ...),
-- which is its statements, one per line
local function code_text(tree)
    local statements = tree.type == "Block" and tree or {tree}
    local lines = {}
    for i, statement in ipairs(statements) do lines[i] = tree_to_nomsu(statement):text() end
    return table.concat(lines, "\n")
end

-- Make a sandbox with the kernel's functions and the starting rules
function Sandbox.new()
    -- rule_numbers: which rule some code that was run is, by its text
    -- player_actions: the actions that players can use, by stub, as the functions that
    --                 (when $player says ...) defined here
    -- quoted: which arguments of those are code, like (propose: $code), as a list of
    --         booleans, by stub
    -- panels: what (show panel ...) defined, as a list of {name, fn}, in the order they
    --         were first defined
    -- viewers: the IDs of everyone who has come to the game, sorted, which this sandbox's
    --          history says (not who's online)
    -- views: what each viewer sees, worked out after each entry (see Sandbox:view)
    -- events: what ($event is an event) declared, by stub, as the list of what to do after
    --         it, as {name, fn}, in the order they were first added
    -- occurrences: the times each event happened, by stub, as lists of its arguments, with
    --              n (how many there are) and sequence (event_count when it happened)
    -- event_count: how many events have happened, of every kind
    local self = setmetatable({rules={table.unpack(initial_rules)}, rule_numbers={}, player_actions={},
        quoted={}, action_rules={}, origins={}, effects=SILENT, panels={}, viewers={}, views={},
        events={}, occurrences={}, event_count=0, people=new_people()}, Sandbox)
    -- Fails unless ($event is an event) declared the event with this stub
    local function check_is_event(stub)
        if not self.events[stub] then error("(" .. self:event_pattern(stub) .. ") isn't an event.", 0) end
    end
    -- The times an event has happened, which are lists of its arguments, and which grows as
    -- more happen
    local function occurrences_of(stub)
        check_is_event(stub)
        return self.occurrences[stub]
    end
    -- What to do about each type of request, which (when $player says ...) rules set
    local handlers = {}
    self.nomsu = nomsu.Runtime{
        print=function(text) self.effects.print(text) end,
        environment={
            pairs=ordered_pairs(self.people),
            send=function(request) self.effects.send(request) end,
            PERSON=function(id) return self:person(id) end,
            EVERYONE=function()
                local ids = {}
                for id in pairs(self.people.profiles) do ids[#ids + 1] = id end
                table.sort(ids)
                local list = {}
                for i, id in ipairs(ids) do list[i] = self:person(id) end
                return list
            end,
            SEND_MESSAGE=function(recipient, text, from, private)
                local ids = self.people.ids
                if private ~= nil and not ids[private] then
                    error("Messages can only be private to a person, not " .. type(private) .. ".", 0)
                end
                if not ids[recipient] then
                    error("Messages can only be sent to a person, not " .. type(recipient) .. ".", 0)
                end
                if from ~= nil and not ids[from] then
                    error("Messages can only be from a person, not " .. type(from) .. ".", 0)
                end
                self.effects.message(ids[recipient], tostring(text), ids[from], from and ids[private] or nil)
            end,
            enact=function(code) self:enact(code) end,
            try_enacting=function(code) return self:try_enacting(code) end,
            PLAYER_ACTION=function(stub, fn, quoted)
                if type(stub) ~= "string" or type(fn) ~= "function" or type(quoted) ~= "table" then
                    error("A player's action needs a stub, a function, and which arguments are code.", 0)
                end
                self.player_actions[stub] = fn
                self.quoted[stub] = quoted
            end,
            PANEL=function(name, fn)
                if type(name) ~= "string" or type(fn) ~= "function" then
                    error("A panel needs a name and a function.", 0)
                end
                for _, panel in ipairs(self.panels) do
                    if panel.name == name then
                        panel.fn = fn
                        return
                    end
                end
                self.panels[#self.panels + 1] = {name=name, fn=fn}
            end,
            REMOVE_PANEL=function(name)
                for i, panel in ipairs(self.panels) do
                    if panel.name == name then
                        table.remove(self.panels, i)
                        return
                    end
                end
            end,
            -- Declaring an event again keeps what's done after it, and the times it happened
            EVENT=function(stub, fn)
                self.events[stub] = self.events[stub] or {}
                self.occurrences[stub] = self.occurrences[stub] or {}
                return fn
            end,
            -- Each time an event happens, it's numbered (counting every event) and kept
            -- with its arguments (not copies of them), before what's done after it, so
            -- that's done after it has happened. Each listener runs even if one before it
            -- fails, since a failure can't be undone, and neither can what the event's
            -- rule did before firing it
            FIRE=function(stub, ...)
                self.event_count = self.event_count + 1
                local occurrences = self.occurrences[stub]
                occurrences[#occurrences + 1] = table.pack(...)
                occurrences[#occurrences].sequence = self.event_count
                for _, listener in ipairs({table.unpack(self.events[stub] or {})}) do
                    local ok, err = pcall(listener.fn, ...)
                    if not ok then
                        if type(err) == "table" and err.limit then error(err, 0) end
                        self:listener_failed(stub, listener, err)
                    end
                end
            end,
            AFTER=function(stub, name, fn)
                check_is_event(stub)
                local listeners = self.events[stub]
                if type(name) ~= "string" then error("What's done after an event needs a name.", 0) end
                for _, listener in ipairs(listeners) do
                    if listener.name == name then
                        listener.fn = fn
                        return
                    end
                end
                listeners[#listeners + 1] = {name=name, fn=fn}
            end,
            OCCURRENCES=occurrences_of,
            -- How many times an event has happened with arguments that `matches` is true for,
            -- after the event numbered `since` (if it's given)
            COUNT_OCCURRENCES=function(stub, matches, since)
                local occurrences, count = occurrences_of(stub), 0
                for i = 1, #occurrences do
                    local args = occurrences[i]
                    if args.sequence > (since or 0) and matches(table.unpack(args, 1, args.n)) then
                        count = count + 1
                    end
                end
                return count
            end,
            -- The number of the last time an event happened with arguments that `matches`
            -- is true for, or 0 if it hasn't
            LAST_SEQUENCE=function(stub, matches)
                local occurrences = occurrences_of(stub)
                for i = #occurrences, 1, -1 do
                    local args = occurrences[i]
                    if matches(table.unpack(args, 1, args.n)) then return args.sequence end
                end
                return 0
            end,
            MATCH_EVENT=match_event,
            STOP_DOING=function(stub, name)
                for i, listener in ipairs(self.events[stub] or {}) do
                    if listener.name == name then
                        table.remove(self.events[stub], i)
                        return
                    end
                end
                error("Nothing called \"" .. tostring(name) .. "\" is done after (" .. self:event_pattern(stub) .. ").", 0)
            end,
            VIEW_PANEL=function()
                local viewing = self.viewing
                if not viewing then error("Panels can only be worked out by the game.", 0) end
                return viewing.fn(viewing.viewer)
            end,
            set_the_handler_for_1_to=function(type, handler) handlers[type] = handler end,
            handle=function(event)
                local request = event.request
                local handler = type(request) == "table" and handlers[request.type]
                if not handler then
                    local kind = type(request) == "table" and tostring(request.type) or type(request)
                    local id = self.people.ids[event.person]
                    if id then self.effects.message(id, "Nothing handles \"" .. kind .. "\" requests.") end
                    return
                end
                local args = type(request.args) == "table" and request.args or {}
                return handler(event.person, table.unpack(args, 1, args.n or #args))
            end,
        },
        modules={kernel=kernel},
        limits=REPLAYED_LIMITS,
    }
    assert(self.nomsu:run("seed random with 1"))
    assert(self.nomsu:run("use \"kernel\""))
    self.nomsu:seal()
    for number, rule in ipairs(initial_rules) do
        self.rule_numbers[rule] = number
        assert(self:run(rule, SILENT))
    end
    return self
end

-- A sandbox for a person's code, with Nomsu (except for defining actions), the first
-- part of the kernel, and the
-- actions that players can use in the game's sandbox. Those send the same requests as
-- they do there, but nothing else of the game is here. origins maps each of them to the
-- function in the game's sandbox that it stands for, and action_rules are the compile
-- rules for those actions.
function Sandbox.for_player(game)
    local self = setmetatable({rules={}, rule_numbers={}, player_actions={}, quoted=game.quoted, action_rules={}, origins={}, game=game, effects=SILENT, people=game.people}, Sandbox)
    self.nomsu = nomsu.Runtime{
        print=function(text) self.effects.print(text) end,
        environment={PERSON=function(id) return self:person(id) end},
        modules={kernel=player_kernel},
        limits=LIVE_LIMITS,
    }
    assert(self.nomsu:run("use \"kernel\""))
    self.nomsu:seal()
    -- Players can only use actions, not define them
    local rules = self.nomsu.environment.COMPILE_RULES
    rules["1 means"], rules["1 all mean"] = nil, nil
    local runtime = self.nomsu.environment.RUNTIME_ENV
    for stub, fn in pairs(game.player_actions) do
        local n = debug.getinfo(fn, "u").nparams
        local action = function(...)
            return self.effects.send({type=stub, args={n=n, ...}})
        end
        -- Where it's used, an argument that's code is passed as its text, like
        -- propose("do nothing"), with people's names pinned to who they are now
        local id, quoted = Text.as_lua_id(stub), game.quoted[stub]
        local compile_rule = function(compiler, tree, ...)
            local call = LuaCode:from(tree.source, id, "(")
            for i, arg in ipairs({...}) do
                if i > 1 then call:add(", ") end
                call:add(quoted[i] and Text.as_lua(code_text(self:pinned(arg))) or compiler:compile(arg))
            end
            call:add(")")
            return call
        end
        rules[stub] = compile_rule
        self.action_rules[compile_rule] = true
        runtime[id] = action
        self.origins[action] = fn
    end
    return self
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
    -- Stubs have spaces around apostrophes, like "isn ' t", and code has them before its
    -- colon, which aren't typed
    return (string.gsub(string.gsub(pattern, " ' ", "'"), " : ", ": "))
end

-- How an event is used, like "$person joined the game"
function Sandbox:event_pattern(stub)
    local fn = rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(stub))
    if type(fn) == "function" then return action_pattern(stub, fn, 0) end
    return (string.gsub(stub, "%f[%w]%d+%f[%W]", "$"))
end

-- Something that's done after an event failed, which the person whose request it was is
-- told about, and which is printed for the server's log
function Sandbox:listener_failed(stub, listener, err)
    local what = "Doing \"" .. listener.name .. "\" after (" .. self:event_pattern(stub) .. ") failed: "
    self.effects.print(what .. describe(err) .. "\n")
    local event = self.nomsu.environment.RUNTIME_ENV.event
    local id = event and self.people.ids[event.person]
    if id then self.effects.message(id, what .. short(err)) end
end

-- Whether a function is the game's (defined by the kernel or the rules), rather than
-- part of Nomsu, which is written in Nomsu's directory or in C
local function is_the_games(fn)
    local source = debug.getinfo(fn, "S").source
    return string.sub(source, 1, 1) == "@" and string.sub(source, 2, #NOMSU_DIRECTORY + 1) ~= NOMSU_DIRECTORY
end

-- Whether an action is the game's, in this sandbox: one of the game's actions that
-- players can use, or one that the kernel or the rules define, rather than part of Nomsu
function Sandbox:is_the_games(stub)
    local env = self.nomsu.environment
    local fn = rawget(env.COMPILE_RULES, stub) or rawget(env.RUNTIME_ENV, Text.as_lua_id(stub))
    return type(fn) == "function" and (self.origins[fn] ~= nil or is_the_games(fn))
end

-- Whether what a player sent is code, rather than table talk. It's code if it has an
-- indented line (like a block's), starts with "do:", or uses a variable (like $x, but not $5) or any of
-- the game's actions (like (approve) or (print $text)), even if some of it doesn't parse,
-- so that mistakes in code are only shown to the player who made them. (Blocks don't make
-- it code, since smileys like ":P" are blocks, and neither do names like @alice, which
-- are in table talk like "thanks @alice".) Table talk can show code in a fenced block,
-- which starts with a line of ``` (or ```nomsu), so a line like that means it isn't code.
function Sandbox:is_code(text)
    text = string.match(text, "^%s*(.-)%s*$")
    if string.find("\n" .. text, "\n%s*```") then return false end
    if string.find(text, "\n[ \t]+%S") or string.match(text, "^do%s*:") then return true end
    local ok, tree = pcall(self.nomsu.environment._1_parsed, text)
    if not ok then return false end
    local function is_code(t)
        if type(t) ~= "table" then return false end
        if t.type == "Action" and t:get_stub() == "@" then return false end
        if t.type == "Var" and (type(t[1]) ~= "string" or string.match(t[1], "^[%a_]")) then return true end
        if t.type == "Action" and self:is_the_games(t:get_stub()) then return true end
        for _, child in ipairs(t) do
            if is_code(child) then return true end
        end
        return false
    end
    return is_code(tree)
end

-- The number of the rule that defines a function, if one does. Nomsu keeps the code that
-- it ran from each chunk, which is named like "<anonymous file #3>", and functions know
-- which chunk they're from.
function Sandbox:rule_of(fn)
    local chunk = string.match(debug.getinfo(fn, "S").source, "^@(.-)%[")
    return chunk and self.rule_numbers[self.nomsu.environment.SOURCES[chunk]]
end

-- Call visit(stub, fn, pattern, origin) for each action that can be used in this
-- sandbox, where fn is the function or compile rule for it, pattern is how it's used
-- (see action_pattern), and origin is the function in the game that a player's action
-- stands for. The kernel's internals, like PLAYER_ACTION, are left out.
function Sandbox:each_action(visit)
    local env = self.nomsu.environment
    local function add(stub, fn, skip)
        if type(stub) ~= "string" or type(fn) ~= "function" or stub == "" or string.match(stub, "^[%u_ ]+$")
                or self.action_rules[fn] then
            return
        end
        -- A player's action is described by the function it stands for in the game
        local origin = self.origins[fn]
        visit(stub, fn, action_pattern(stub, origin or fn, skip, origin and self.quoted[stub]), origin)
    end
    for name, fn in pairs(env.RUNTIME_ENV) do
        if type(name) == "string" then add(Text.from_lua_id(name), fn, 0) end
    end
    for stub, rule in pairs(env.COMPILE_RULES) do add(stub, rule, 2) end
end

-- The actions that can be used in this sandbox, sorted, as {pattern=text, game=boolean,
-- rule=number}, where pattern is how the action is used, like "greet $who nicely", game
-- is whether the kernel or the rules define it (otherwise it's part of Nomsu), and rule
-- is the number of the rule that defines it, if one does.
function Sandbox:actions()
    local found, seen = {}, {}
    self:each_action(function(stub, fn, pattern, origin)
        if seen[pattern] then return end
        seen[pattern] = true
        local rule = origin and self.game:rule_of(origin) or self:rule_of(fn)
        found[#found + 1] = {pattern=pattern, game=origin ~= nil or is_the_games(fn), rule=rule}
    end)
    table.sort(found, function(a, b) return a.pattern < b.pattern end)
    return found
end

-- The actions that defining ones define, like (greeting) in ((greeting) means "hi"), by
-- the stubs of those
local DEFINERS = {["1 means"]=true, ["1 all mean"]=true, ["1 compiles to"]=true, ["1 parses as"]=true,
    ["when 1 says"]=true, ["1 is an event"]=true}

-- The actions that a defining action defines: the first argument that's an action, or
-- the actions in it, like {(a), (b)} all mean ...
local function defined_by(definer)
    local found = {}
    for _, arg in ipairs(definer) do
        if type(arg) == "table" and arg.type == "Action" then return {arg} end
        if type(arg) == "table" and arg.type ~= "Var" then
            for _, item in ipairs(arg) do
                if type(item) == "table" and item.type == "Action" then found[#found + 1] = item end
            end
            break
        end
    end
    return found
end

-- Where some code defines actions, as a table of {start, stop} by stub, where start and
-- stop are the byte offsets of the action (from 0, with stop just past its end). If code
-- defines an action more than once, this is where it does last.
function Sandbox:definitions(code)
    local ok, tree = pcall(self.nomsu.environment._1_parsed, code)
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

-- Where some code (rule number `number`) has definitions that have been replaced since,
-- by later rules or later in it, or removed, as a list of {start, stop} byte offsets
-- (from 0, with stop just past the end), which include the comment just before one
-- (unless it's the first, which is the rule's title). A definition is an action's (see
-- DEFINERS), a panel's or what's done after an event, at the top level of the code, and
-- it's replaced when everything it defines is. Empty if the code can't be parsed.
function Sandbox:replaced(code, number)
    local env = self.nomsu.environment
    local ok, tree = pcall(env._1_parsed, code)
    if not ok or not tree then return {} end
    local function current_rule(stub)
        local fn = rawget(env.COMPILE_RULES, stub) or rawget(env.RUNTIME_ENV, Text.as_lua_id(stub))
        return type(fn) == "function" and self:rule_of(fn)
    end
    local function player_rule(stub)
        local fn = self.player_actions[stub]
        return type(fn) == "function" and self:rule_of(fn)
    end
    local function panel_rule(name)
        for _, panel in ipairs(self.panels) do
            if panel.name == name then return self:rule_of(panel.fn) end
        end
    end
    local function listener_rule(stub, name)
        for _, listener in ipairs(self.events[stub] or {}) do
            if listener.name == name then return self:rule_of(listener.fn) end
        end
    end
    -- What each statement defines, as keys like "action greet 1", "player action approve",
    -- "panel Scoreboard" and "listener 1 joined the game give starting point", with the rule that defines it now,
    -- and which statement defines each last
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
            elseif stub == "show panel 1 to" then
                -- Its name, if it's plain text
                local name = statement[3]
                if type(name) == "table" and name.type == "Text" and #name == 1 and type(name[1]) == "string" then
                    keys[1] = {"panel " .. name[1], panel_rule(name[1])}
                end
            elseif stub == "after 1 do" then
                -- Its events (one, or a list of them) and name, if the name is plain text
                local events, name = statement[2], statement[4]
                if type(name) == "table" and name.type == "Text" and #name == 1 and type(name[1]) == "string" then
                    for _, event in ipairs(type(events) == "table" and events.type == "Table" and events or {events}) do
                        if type(event) == "table" and event.type == "Action" then
                            local event_stub = event:get_stub()
                            keys[#keys + 1] = {"listener " .. event_stub .. " " .. name[1], listener_rule(event_stub, name[1])}
                        end
                    end
                end
            end
        end
        for _, key in ipairs(keys) do last[key[1]] = i end
        defines[i] = keys
    end
    local found = {}
    for i, keys in ipairs(defines) do
        local replaced = #keys > 0
        for _, key in ipairs(keys) do
            if last[key[1]] == i and key[2] == number then replaced = false end
        end
        if replaced then
            -- The rule's first comment is its title, so it stays
            local before = i > 2 and tree[i - 1]
            local start = (type(before) == "table" and before.type == "Comment" and before or tree[i]).source.start
            found[#found + 1] = {start - 1, tree[i].source.stop - 1}
        end
    end
    return found
end

-- Where some code (rule number `number`) uses actions that rules define, as a list of
-- {start, stop, rule, action_start, action_stop, defined_start, defined_stop}, one for
-- each of an action's words, where start and stop are the word's byte offsets (from 0,
-- with stop just past its end), rule is the number of the rule that defines the action
-- now, action_start and action_stop are where the action is, with its arguments, and
-- defined_start and defined_stop are where in that rule it does, if that's known (see
-- Sandbox:definitions), from `definitions`, which has them for each rule. Words in an
-- action's own definition aren't included. Empty if the code can't be parsed.
function Sandbox:rule_links(code, number, definitions)
    local env = self.nomsu.environment
    local ok, tree = pcall(env._1_parsed, code)
    if not ok or not tree then return {} end
    local links = {}
    local function walk(t)
        if type(t) ~= "table" then return end
        if t.type == "Action" then
            local stub = t:get_stub()
            local fn = rawget(env.COMPILE_RULES, stub) or rawget(env.RUNTIME_ENV, Text.as_lua_id(stub))
            local rule = type(fn) == "function" and self:rule_of(fn)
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
function Sandbox:with_calls_gathered(calls, fn)
    local env = self.nomsu.environment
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
-- the actions that running the code called (see Sandbox:with_calls_gathered). An action
-- counts as defined if this sandbox has it after the code ran, or if the code defines it
-- anywhere (like a local action). Nil if there's no problem.
function Sandbox:problem_with_calls(calls, code)
    local env, defined = self.nomsu.environment, self:definitions(code)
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
    self:each_action(function(stub, _, pattern)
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

function Sandbox:enact(code)
    if self.viewing then error("A panel can't enact anything.", 0) end
    -- Code that fails partway (or while compiling) has still done what it did before it
    -- failed, like defining actions, so it's one of the rules either way, or the rules
    -- wouldn't show everything that's in force
    local number = #self.rules + 1
    self.rule_numbers[code] = number
    local ok, err = self.nomsu:run(code)
    self.rules[number] = "### Rule " .. number .. ": enacted during the game"
        .. (ok and "" or ", but it failed partway") .. "\n" .. code
    if not ok then error(err, 0) end
end

function Sandbox:try_enacting(code)
    self.tries = self.tries + 1
    if self.tries > MAX_TRIES then error("That's too many tries at enacting.", 0) end
    return self.effects.try(code)
end

-- Run some code, and return whether it worked, and what it returned (see Sandbox:plain)
-- or the error. A sealed runtime would copy what it returns with nomsu.plain_copy, which
-- refuses people, since they have a metatable, so it's copied here instead.
-- HACK: this relies on Nomsu's Runtime:run only copying what code returns when it's sealed.
function Sandbox:run(code, effects)
    self.effects, self.tries = effects, 0
    local sealed = self.nomsu.sealed
    self.nomsu.sealed = false
    local ok, a, b = pcall(self.nomsu.run, self.nomsu, code)
    self.nomsu.sealed = sealed
    if not ok then return false, a end
    if not a then return a, b end
    return pcall(self.plain, self, b)
end

-- What one panel shows one person: {name, parts}, where parts is a list (empty if the
-- panel is hidden), or {name, error} if working it out failed
local PART_KINDS = {"text", "code", "table", "buttons"}
local function is_part(value)
    for _, kind in ipairs(PART_KINDS) do
        if value[kind] ~= nil then return true end
    end
    return false
end

function Sandbox:view_panel(panel, viewer)
    self.viewing = {fn=panel.fn, viewer=viewer}
    local ok, result = self:run("return (VIEW PANEL)", VIEWING)
    self.viewing = nil
    if ok and result ~= nil and type(result) ~= "table" then
        ok, result = false, "A panel can only show a part or a list of parts, not " .. type(result) .. "."
    elseif ok and result ~= nil and not is_part(result) then
        -- Anything else would be sent as a list of parts that isn't a list, which can't be shown
        for key in pairs(result) do
            if math.type(key) ~= "integer" or key < 1 or key > #result then
                ok, result = false, "A panel can only show a part (with .text, .code, .table or .buttons) or a list of parts."
                break
            end
        end
    end
    if ok then
        local serialized_ok, serialized = pcall(store.serialize, result)
        if not serialized_ok or #serialized > MAX_PANEL then
            ok, result = false, "What this panel shows can't be sent: " .. (serialized_ok and "it's too big" or serialized)
        end
    end
    if not ok then return {name=panel.name, error=(short(result))} end
    if result == nil then return {name=panel.name, parts={}} end
    return {name=panel.name, parts=is_part(result) and {result} or result}
end

-- Work out what every viewer sees. Panels run in the game's sandbox, and could change the
-- game, so this is part of handling every entry, live and in replays (I7). Panels are
-- copied first, in case one defines or removes panels.
function Sandbox:view()
    local panels = {table.unpack(self.panels)}
    for _, viewer in ipairs(self.viewers) do
        local view = {}
        for _, panel in ipairs(panels) do view[#view + 1] = self:view_panel(panel, self:person(viewer)) end
        self.views[viewer] = view
    end
end

-- The rules handle a person's request, and then panels are worked out for everyone who
-- has come to the game. Returns whether the rules handled it, and their answer (a plain
-- copy of what (handle $event) returns), or the error. An entry with a profile instead of
-- a request changes the person's profile (the first one is how they come to the game),
-- and the rules don't handle it.
function Sandbox:handle(entry, effects)
    if entry.profile then
        self.people.profiles[entry.person] = entry.profile
        if not self.views[entry.person] then
            self.views[entry.person] = {}
            self.viewers[#self.viewers + 1] = entry.person
            table.sort(self.viewers)
        end
        self:view()
        return true
    end
    local runtime = self.nomsu.environment.RUNTIME_ENV
    runtime.event = {person=self:person(entry.person), request=self:from_plain(entry.request)}
    local ok, result = self:run("return (handle $event)", effects)
    runtime.event = nil
    self:view()
    return ok, result
end

-- Replays the entries of the history at these indices, in order. Returns the errors that
-- happened, as {entry=number, err=error}
function Sandbox:replay(history, indices)
    local errors = {}
    for _, i in ipairs(indices) do
        local entry = history[i]
        -- An entry that can't be handled at all (like one from an older version of the
        -- game) is one of the errors, rather than stopping the replay
        local handled, ok, err = pcall(self.handle, self, entry, replaying(entry))
        if not handled then ok, err = false, ok end
        if not ok then errors[#errors + 1] = {entry=i, err=err} end
    end
    return errors
end

-- Which entries of the history (as indices, in order) make the game as it is after entry
-- `last`. A revert entry, {revert_to=N}, puts the game back as it was after entry N, except
-- that people's profiles stay as they are, so it stands for the entries that make the
-- game as it was after entry N, then the profile entries after N.
local function effective(history, last)
    local backward = {}
    local i = last
    while i >= 1 do
        local to = history[i].revert_to
        if to then
            -- An older game's entry can't send this backward forever
            to = math.max(0, math.min(math.tointeger(to) or 0, i - 1))
            for j = i - 1, to + 1, -1 do
                if history[j].profile then backward[#backward + 1] = j end
            end
            i = to
        else
            backward[#backward + 1] = i
            i = i - 1
        end
    end
    local indices = {}
    for k = #backward, 1, -1 do indices[#indices + 1] = backward[k] end
    return indices
end

local Game = {}
Game.__index = Game

-- Longest a trial's process can take, in seconds of real time, before it's killed. Its
-- code stops itself after LIVE_LIMITS, so this is only for a process that's stuck.
Game.trial_timeout = 10

local function now()
    local t = time.clock_gettime(time.CLOCK_MONOTONIC)
    return t.tv_sec + t.tv_nsec / 1e9
end

-- Try running some code in a copy of the game, and return the problem with it (or nil
-- if there isn't one), and whether it's a mistake in the code to fix: that it couldn't be
-- compiled, or that it calls an action that nothing defines.
-- The copy is a fork of this process, made while the game's sandbox is handling an
-- entry, so it's the game as it is then, partway through that entry. The child runs the
-- code, sends back {problem, uncompiled, description} over a pipe, and exits without
-- touching anything else it inherited (like the server's sockets). Making the copy is
-- the kernel's work, so it doesn't count against the limits of the running code.
function Game:trial(code)
    return Limits.run_unlimited(function()
        local r, w = unistd.pipe()
        local pid, why = nil, "couldn't make a pipe"
        if r then pid, why = unistd.fork() end
        if pid == 0 then
            unistd.close(r)
            pcall(function()
                local sandbox = self.sandbox
                sandbox.nomsu.limits = LIVE_LIMITS
                local result = {}
                local calls = {}
                local ok, err = sandbox:with_calls_gathered(calls, function()
                    return sandbox:run(code, SILENT)
                end)
                if not ok then
                    local problem, uncompiled = short(err)
                    result = {problem, uncompiled == true, describe(err)}
                else
                    -- Calling an action that isn't defined is a mistake to fix, like code
                    -- that doesn't compile
                    local problem = sandbox:problem_with_calls(calls, code)
                    if problem then result = {problem, true, problem} end
                end
                local text = store.serialize(result)
                local sent = 0
                while sent < #text do
                    local n = unistd.write(w, string.sub(text, sent + 1))
                    if not n then break end
                    sent = sent + n
                end
            end)
            unistd._exit(0)
        end
        if w then unistd.close(w) end
        -- Read what the child sends until it exits (which closes the pipe), or it's stuck
        local chunks = {}
        if pid then
            why = "the copy of the game didn't answer"
            local deadline = now() + self.trial_timeout
            while true do
                local left = deadline - now()
                local ready, _, code = nil, nil, nil
                if left > 0 then ready, _, code = poll.rpoll(r, math.ceil(left * 1000)) end
                if ready == 1 then
                    local chunk = unistd.read(r, 64 * 1024)
                    if not chunk or chunk == "" then break end
                    chunks[#chunks + 1] = chunk
                elseif ready ~= 0 and code ~= errno.EINTR then
                    -- Out of time, or poll failed
                    signal.kill(pid, signal.SIGKILL)
                    why = left > 0 and "couldn't wait for the copy of the game" or "the copy of the game took too long"
                    break
                end
            end
        end
        -- Closed before waiting, so a child that's still writing gets an error instead of waiting too
        if r then unistd.close(r) end
        if pid then wait.wait(pid) end
        local ok, result = pcall(store.deserialize, table.concat(chunks))
        if not ok or type(result) ~= "table" then
            self.log("trying some code failed: " .. tostring(why))
            return "Trying that in a copy of the game didn't work."
        end
        if result[1] then
            self.log("trying some code failed: " .. tostring(result[3]))
            return result[1], result[2]
        end
    end)
end

-- The messages that an entry sent, in order, as a list of {to, text, from, private} (see
-- the effects above). entry.said maps each recipient to a list of {text, from, private}
-- that was sent to them, where messages in a row from the same sender are joined into one.
-- (Games before private was a name have it as true, for chat just to the recipient.)
-- (Older games said only text from the game: to each recipient as text, or before that
-- to everyone, with entry.said as text, which is {to=nil, text}.)
local function messages(entry)
    if type(entry.said) == "string" then return {{text=entry.said}} end
    local recipients, list = {}, {}
    for to in pairs(entry.said or {}) do recipients[#recipients + 1] = to end
    table.sort(recipients)
    for _, to in ipairs(recipients) do
        local said = entry.said[to]
        if type(said) == "string" then said = {{text=said}} end
        for _, message in ipairs(said) do
            local private = message.private == true and to or message.private
            list[#list + 1] = {to=to, text=message.text, from=message.from, private=private}
        end
    end
    return list
end

-- Add something that happened to what the game knows about. This must not fail: the
-- game's sandbox has already handled the entry, so it has to be in the history too.
-- Requests can be any plain data, like a number, not just tables.
function Game:note(entry)
    table.insert(self.history, entry)
    local said = {}
    for _, message in ipairs(messages(entry)) do
        message.seq, message.time = #self.history, entry.time
        said[#said + 1] = message
        self.recent[#self.recent + 1] = message
        if #self.recent > MAX_RECENT then table.remove(self.recent, 1) end
    end
    return said
end

-- opts:
--   entries: what happened in earlier sessions (the entries passed to record)
--   tell: fn(recipient, message), called with each message that the game sends to a
--         person, as {to, text, from, private, seq, time}: from and private are as the
--         effects above get them, seq is its entry's position in the history, and time
--         is when that happened (os.time(), or nil in older games). The announcements in
--         self.recent are the same, with a recipient as `to`, or nil if they're for everyone.
--   record: fn(entry), called with each new entry, which must be saved to replay later
--   rules_changed: fn(rules), called with the list of rules when one is enacted
--   panels_changed: fn(person, panels), optional, called with what a person sees (see
--                   Game:panels) when it changes
--   log: fn(text), optional, called with the whole of each error, to help debug it, and
--        with what the game's sandbox prints
function Game.new(opts)
    local self = setmetatable({}, Game)
    self.history, self.recent = {}, {}
    self.tell, self.record, self.rules_changed = opts.tell, opts.record, opts.rules_changed
    self.panels_changed, self.log = opts.panels_changed or ignore, opts.log or ignore
    -- What each person was last shown, serialized, to tell when it changes
    self.shown = {}
    for _, entry in ipairs(opts.entries or {}) do self:note(entry) end
    self:rebuild()
    return self
end

-- Make the game's sandbox again, by replaying the history (see effective)
function Game:rebuild()
    self.sandbox = Sandbox.new()
    for _, failed in ipairs(self.sandbox:replay(self.history, effective(self.history, #self.history))) do
        self.log("replaying entry " .. failed.entry .. " failed: " .. describe(failed.err))
    end
end

-- Put the game back as it was after entry `to` of its history (its seq), like before a
-- rule that broke it was enacted, which the rules might not be able to fix (like one that
-- makes every proposal fail). This is the kernel's, not the rules', so broken rules can't
-- stop it. It's an entry of its own, so nothing is lost from the history, and a later
-- revert to before this one undoes it. What was announced since stays announced, and
-- everyone who has come to the game is told about it.
function Game:revert(person, to, reason)
    if math.type(to) ~= "integer" or to < 0 or to >= #self.history then
        error("The game can only be put back to an earlier entry of its history.", 0)
    end
    if reason ~= nil and (type(reason) ~= "string" or #reason > MAX_FIELD) then
        error("The reason for putting the game back has to be some text.", 0)
    end
    local text = mention(person) .. " put the game back as it was after entry " .. to
        .. (reason and ": " .. reason or ".")
    local said = {}
    for _, viewer in ipairs(self.sandbox.viewers) do said[viewer] = {{text=text}} end
    local entry = {person=person, revert_to=to, reason=reason, said=said, time=os.time()}
    local sent = self:note(entry)
    self.record(entry)
    self:rebuild()
    for _, message in ipairs(sent) do self.tell(message.to, message) end
    self.rules_changed(self.sandbox.rules)
    self:show_panels()
end

-- The game handles a request. Returns whether it did, and its answer or the problem
-- (as text), and whether some code that the rules tried enacting couldn't be compiled.
-- Handling it is the game's work, so if some person's code is running, it doesn't count
-- against that code's limits (and the game's sandbox gets its own).
function Game:answer(person, request)
    local ok, text = pcall(store.serialize, request)
    if not ok or #text > MAX_REQUEST then
        return false, "That request can't be sent: " .. (ok and "it's too big" or text), false
    end
    return Limits.run_unlimited(function()
        local printed, said, said_size = Buffer.new(), nil, 0
        local recorded, uncompiled = {}, false
        local entry = {person=person, request=request, recorded=recorded, time=os.time()}
        local rule_count = #self.sandbox.rules
        local run_ok, result = self.sandbox:handle(entry, {
            print=function(text) printed:write(text) end,
            message=function(recipient, text, from, private)
                said_size = said_size + #recipient + #text + #(from or "")
                if said_size > MAX_MESSAGES then return end
                said = said or {}
                said[recipient] = said[recipient] or {}
                local list = said[recipient]
                local last = list[#list]
                if last and last.from == from and last.private == private then
                    last.text = last.text .. "\n" .. text
                else
                    list[#list + 1] = {text=text, from=from, private=private}
                end
            end,
            send=ignore,
            try=function(code)
                local problem, problem_uncompiled = self:trial(code)
                uncompiled = uncompiled or problem_uncompiled
                table.insert(recorded, problem or false)
                return problem
            end,
        })
        entry.said = said
        local sent = self:note(entry)
        self.record(entry)
        for _, message in ipairs(sent) do self.tell(message.to, message) end
        local output = printed:flush()
        if output ~= "" then self.log("the game printed, handling " .. person .. "'s request: " .. output) end
        if #self.sandbox.rules ~= rule_count then self.rules_changed(self.sandbox.rules) end
        self:show_panels()
        if not run_ok then
            local kind = type(request) == "table" and tostring(request.type) or type(request)
            self.log("the game failed to handle " .. person .. "'s \"" .. kind .. "\" request: " .. describe(result))
            return false, "The game had an error: " .. short(result), uncompiled
        end
        if result ~= nil then
            local serialized_ok, serialized = pcall(store.serialize, result)
            if not serialized_ok or #serialized > MAX_ANSWER then
                return false, "The game's answer can't be sent: " .. (serialized_ok and "it's too big" or serialized), uncompiled
            end
        end
        return true, result, uncompiled
    end)
end

-- The game handles a request, like Game:answer, and reports problems with
-- reply(text, "error"). Returns whether some code that the rules tried enacting couldn't
-- be compiled.
function Game:handle(person, request, reply)
    local ok, problem, uncompiled = self:answer(person, request)
    if not ok then reply(problem, "error") end
    return uncompiled
end

-- Tell each person whose panels changed what they see now. Each panel was serialized
-- when it was worked out, so the whole view can be too.
function Game:show_panels()
    for person, view in pairs(self.sandbox.views) do
        local ok, text = pcall(store.serialize, view)
        if ok and text ~= self.shown[person] then
            self.shown[person] = text
            self.panels_changed(person, view)
        end
    end
end

-- What a person sees: the panels, in order, as a list of {name, parts} (where parts is a
-- list of tables like {text=...}, and is empty if the panel is hidden), or {name, error}
-- if working out the panel failed
function Game:panels(person)
    return self.sandbox.views[person] or {}
end

-- The rules in force, as a list of code, in the order they took effect
function Game:rules()
    return self.sandbox.rules
end

-- Where each rule uses actions that rules define, as a list for each rule (see
-- Sandbox:rule_links)
function Game:rule_links()
    local links = {}
    local definitions = {}
    for i, rule in ipairs(self.sandbox.rules) do definitions[i] = self.sandbox:definitions(rule) end
    for i, rule in ipairs(self.sandbox.rules) do
        links[i] = self.sandbox:rule_links(rule, i, definitions)
    end
    return links
end

-- Where each rule has definitions that have been replaced since, as a list for each rule
-- (see Sandbox:replaced)
function Game:replaced()
    local replaced = {}
    for i, rule in ipairs(self.sandbox.rules) do replaced[i] = self.sandbox:replaced(rule, i) end
    return replaced
end

-- The actions that people can use (see Sandbox:actions)
function Game:actions()
    return Sandbox.for_player(self.sandbox):actions()
end

-- The actions that the rules can use, like ones in a proposal (see Sandbox:actions)
function Game:rule_actions()
    return self.sandbox:actions()
end

-- What the game knows about each person, like their username, by their ID
function Game:profiles()
    return self.sandbox.people.profiles
end

-- Set what the game knows about a person, like their username, which the rules can read
-- as $person.username. It's a table of text, by text. Changing it is part of the history,
-- so replaying the history gives the same game.
function Game:set_profile(person, profile)
    local fields, copy = 0, {}
    for k, v in pairs(profile) do
        fields = fields + 1
        if type(k) ~= "string" or type(v) ~= "string" or #k > MAX_FIELD or #v > MAX_FIELD or fields > MAX_PROFILE then
            error("A person's profile has to be a few fields of text.", 0)
        end
        copy[k] = v
    end
    profile = copy
    local current = self.sandbox.people.profiles[person]
    if current and store.serialize(current) == store.serialize(profile) then return end
    local entry = {person=person, profile=profile, time=os.time()}
    self.sandbox:handle(entry)
    self:note(entry)
    self.record(entry)
    self:show_panels()
end

-- A person submits some code, which runs in a sandbox of their own (see
-- Sandbox.for_player) and reports back to them with reply(text, kind). The game handles each
-- request that the code sends when it's sent, and the code gets the answer, or fails
-- with the problem. Returns whether the code, or code that the game tried enacting for
-- it (like a proposal), couldn't be compiled, so the person can fix it.
-- If what they submit isn't code (see Sandbox:is_code), it's table talk, which the game
-- handles like (say $message), so people don't have to quote what they say, with each
-- @name of a person as that person's text. Code is shown back to them first, with
-- reply(code, "input"). Other people don't see it.
function Game:submit(person, code, reply)
    local sandbox = Sandbox.for_player(self.sandbox)
    if not sandbox:is_code(code) then
        local text = string.gsub(" " .. string.match(code, "^%s*(.-)%s*$"), "([^%w_%-])@([%w_%-]+)", function(before, name)
            local id = self.sandbox:id_named(name)
            return id and before .. mention(id)
        end)
        return self:handle(person, {type=CHAT, args={n=1, string.sub(text, 2)}}, reply)
    end
    reply(code, "input")
    local buf = Buffer.new()
    local requests, uncompiled = 0, false
    local ok, err = sandbox:run(code, {
        print=function(text) buf:write(text) end,
        send=function(request)
            if requests >= MAX_REQUESTS then error("That's too many requests at once.", 0) end
            requests = requests + 1
            local answered, result, request_uncompiled = self:answer(person, self.sandbox:plain(request))
            uncompiled = uncompiled or request_uncompiled
            if not answered then error(result, 0) end
            return self.sandbox:from_plain(result)
        end,
    })
    local output = buf:flush()
    if output ~= "" then reply(output, "result") end
    if not ok then
        self.log(person .. "'s code failed: " .. describe(err))
        local problem, problem_uncompiled = short(err)
        uncompiled = uncompiled or problem_uncompiled
        reply(problem, "error")
    end
    return uncompiled
end

return Game
