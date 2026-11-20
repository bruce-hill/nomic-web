-- The sandboxes that Nomsu code runs in: the game's, which runs its rules, and the ones
-- that people's code runs in (see Sandbox.for_player).
--
-- Almost everything about the game is defined by its rules, which are Nomsu code that
-- players can change. The kernel (kernel.nom, after player_kernel.nom, which is all that
-- people's sandboxes have) gives the rules a few things that can't be done in a sandbox,
-- with the help of the functions that Sandbox.new gives it:
-- People are everyone who has come to the game.
--   (print $text)          Show some text to whoever is watching this sandbox: the person
--                          whose code is running, or the server's log if it's the game's
--                          sandbox.
--   (Person $id)           The person with some ID, like "guest:alice", or with the text of
--                          one, like '(Person "guest:alice")'. Each person is one
--                          object, so people can be compared and used as keys, and
--                          $person.id, $person.username and the rest of their profile
--                          (see Game:set_profile) can be read but not changed. As text,
--                          a person is a reference (see references.lua), like
--                          '(Person "guest:alice")', which the page shows as their name.
--   (everyone)             Everyone who has come to the game, sorted by ID.
--   ($value is a person)   Whether some value is a person.
--   (system message $text), (chat message $text from $person),
--   (private message $text from $person)
--                          A message, to post: one from the game, someone's chat
--                          (table talk), or someone's chat that's just for some people,
--                          which shows differently. A message is plain data:
--                          {.text = $text}, with .from = $person for chat, and
--                          .private = (yes) for private chat.
--   (post $message to $people)
--                          Show a message in the chat of each of some people, or one
--                          person.
--   post to $people: ...   Show a message from the game that's a view (see below), which
--                          is worked out once, as it's posted, so everyone it's posted to
--                          sees the same widgets. Its text, which the rules read, is
--                          what its widgets say, without its buttons.
--   (Message $id)          A message in the chat, by its number, or by the text of one,
--                          like "(Message 42)", which was posted before what the game is
--                          handling, or nil if there isn't one (and an error if the text
--                          is a reference to something else). Each
--                          message is one object, like a person, and $message.id,
--                          .from (a person, or nil if it's from the game), .text, .time
--                          (like (now)) and .private can be read but not changed. As
--                          text, a message is a reference (see references.lua), like
--                          "(Message 42)", which the page shows as a quote of it. In
--                          people's sandboxes, which can't read messages, it's that text,
--                          so a request has the text, which the rules read with this.
--                          The game's data can't keep a message, so it keeps $message.id.
--   ($text as a reference to $name)
--                          The argument of a reference of some kind, like 15 for
--                          ("(Proposal 15)" as a reference to "Proposal"), or a list of
--                          them if it has more than one, or an error if it isn't one.
--                          Clickable actions are capitalized, like types, so they don't
--                          clash with variables, like $message, which Nomsu would give the
--                          same Lua name as an action named (message $id).
--   ($value is a message)  Whether some value is a message.
--   ($person was sent $message)
--                          Whether a message was posted to someone.
--   (add reaction $emoji from $person to $message),
--   (undo reaction $emoji from $person on $message)
--                          Show that someone reacted to a message, like with "👍", or
--                          stop showing it. (Undoing a reaction isn't putting the game
--                          back as it was.) Only the page shows reactions: the rules
--                          can't read them, so a rule that needs to know who reacted
--                          keeps that itself.
--   (hide $message because $reason), (unhide $message)
--                          Show why a message is hidden in place of its text, or show
--                          its text again. Its text is kept, and the rules can still
--                          read it.
--   (send $request)        Send a request (plain data) to the game, and return its answer.
--                          (The game's sandbox ignores what it sends.)
--   (enact $code)          Run some code (as text) in this sandbox, which makes it one of
--                          the rules. If it fails, it has done nothing.
--   (enact $code by $author)
--                          The same, for a rule that someone proposed, which the rules
--                          are shown with.
--   (try enacting $code)   Try running some code in the game, which is undone after,
--                          and return the problem with it (or nil if there isn't
--                          one), which can be that it calls an action that nothing
--                          defines.
--   (now)                  The time of what the game is handling, in seconds since 1970
--                          (or a timer's own time, as it goes off).
--   (schedule $action in $delay), (schedule $action every $interval)
--                          Do an action later, like (schedule (tick) every (5 minutes)),
--                          once, or again and again (at most once a minute). Its
--                          arguments are worked out now, and have to be data.
--   (cancel scheduled $action)
--                          Cancel the timers that do an action.
--   ($n seconds), ($n minutes), ($n hours), ($n days)
--                          A length of time, in seconds.
--   (Timestamp $seconds)   A time (like (now)) as text, which is a reference (see
--                          references.lua) that the page shows like "3 hours ago", and
--                          keeps up to date.
--   (how long $seconds is) A length of time as text, like "2 hours, 3 minutes".
--   when $person says (...action...): ...
--                          Define (...action...), which sends a request to the
--                          game and returns what the body returns for it, pass
--                          what to do about that request to (set the handler
--                          for $type to $handler), and let people use
--                          (...action...).
--                          An argument that's a block, like (when $person says (propose: $code): ...), is
--                          code: people give it a block (or other code), and $code is
--                          its text.
--   Views are what panels, menus and messages from the game show: code that adds widgets,
--   in order, which are:
--   (show $text), (show heading $text), (show code $code)
--                          Some text (which can have references, and *bold* and the
--                          rest that chat can have), a heading, or some Nomsu code.
--   (show header $cell ...), (show row $cell ...)
--                          A row of a table, of headings or of cells (as text). Rows
--                          in a row are one table, and a header starts another.
--   button $label: ...     A button that runs code as if the person who clicks it typed
--                          it, which is its body: calls of what players can say, with
--                          each argument worked out as it's shown and written as a
--                          literal, like (vote "approve" on (Proposal 15)) for
--                          (vote "approve" on (Proposal $id)). A call of something
--                          clickable stays a call. Buttons in a row are one bar.
--   (button $label fills $text)
--                          A button that puts some text in the person's editor.
--   (disabled button $label), (disabled button $label because $reason)
--                          A button that can't be clicked, which says why when it's
--                          hovered.
--   A view that adds nothing isn't shown. Widgets can be added by actions that a view
--   calls, so views can share them, but not outside a view.
--   panel $name for $viewer: ...
--                          Define a panel, which everyone who has come to the game sees,
--                          and which is a view, for each of them. Defining a panel with
--                          the name of one replaces it, in its place.
--   (remove panel $name)   Stop showing a panel.
--   ($call is clickable)   Make a call of an action, like (Proposal $n), clickable: the
--                          page shows a call of it with literal arguments, like
--                          (Proposal 15), as a pill wherever text has one, which opens
--                          its menu when it's clicked. In people's sandboxes, a call of
--                          it is its argument (or a list of them, if it has more than
--                          one), so a request has that, which the rules look up. People,
--                          messages and timestamps are clickable.
--   menu $name on $call for $viewer: ...
--                          Make a call clickable, and define a section of its menu,
--                          which is a view for someone, with the call's arguments, like
--                          a panel. The arguments of a person or a message are the
--                          person or the message, and only the people who were sent a
--                          message have its menu. Each section has a
--                          name, and defining one with the name of another for the
--                          same action replaces it, in its place.
--   (stop showing $name on $call)
--                          Stop showing a section of a call's menu, like
--                          (stop showing "Vote" on (Proposal $n)).
--   ($event is an event)   Define ($event), like ($player voted $vote), which does
--                          what rules say to do after it, in order. Declaring it again
--                          keeps those. An event has at most 8 arguments, and each one
--                          that's text is at most 1024 bytes (see events.lua).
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
--   (the last time $event) When an event last happened, like (now), or nil if it hasn't.
--   for each time $event: ..., for each time $event newest first: ...
--   (the number of times $event), (the number of times $event since $other)
--                          Do something for each time an event has happened (in order,
--                          or the newest first, including the one that's happening, if
--                          it is), or count the times (since the last time $other
--                          happened, if it has). The event is a pattern, like
--                          ($person submitted proposal (?) with ID ?$id): (?) matches
--                          any argument, ?$var captures one in $var (which is nil if
--                          nothing matches), and anything else, like $person or 0, has to
--                          be equal to it. Captured arguments are copies of what the event
--                          happened with, so changing them doesn't change the past.
--   (handle $event)        Do what the handler for $event.request says, with
--                          $event.person and the request's arguments. Rules can redefine
--                          this to change how every request is handled.
--                          (This is syntax, which sandboxed code can't define.)

require("nomsu_install")
local nomsu = require("nomsu")
local Text = require("text")
local LuaCode = require("code_obj").LuaCode
local tree_to_nomsu = require("nomsu_printer").tree_to_nomsu
local SyntaxTree = require("syntax_tree")
local store = require("store")
local analysis = require("rule_analysis")
local Limits = require("nomsu_limits")
local events = require("events")
local references = require("references")

local MAX_TRIES = 2           -- times that one run can use (try enacting)
local MAX_PANEL = 16 * 1024   -- bytes of what one panel shows to one person
local MAX_COPY = 1e6          -- values in one copy of what leaves a sandbox
local CODE_WIDTH = 80         -- columns that code passed to actions is formatted to fit
local MAX_FIELD = 1024        -- bytes of a person's ID, or one field of their profile
local MAX_REACTION = 64       -- bytes of a reaction to a message
local MESSAGE_COST = 100      -- instructions that reading a message counts as (see Sandbox:message)
local REPLAYED_LIMITS = {instructions=1e6, memory=256 * 1024}
local LIVE_LIMITS = {instructions=1e6, memory=256 * 1024, seconds=1}

local HERE = string.match(debug.getinfo(1, "S").source, "^@(.*/)") or "./"
local function read(path)
    local f = assert(io.open(path, "rb"))
    local text = f:read("a")
    f:close()
    return text
end

-- The kernel's syntax. People's sandboxes have only the first part.
local player_kernel = read(HERE .. "player_kernel.nom")
local kernel = player_kernel .. read(HERE .. "kernel.nom")

-- The rules the game starts with, one per file named like rules/00-game.nom in the
-- directory above this file's, in the order of their numbers. Rules run in order, so
-- later rules (like ones that proposals add) can redefine anything that earlier rules
-- defined.
local initial_rules = {}
do
    local rules_dir = HERE .. "../rules"
    local paths = {}
    for _, path in ipairs(assert(require("files").list(rules_dir), "Couldn't list " .. rules_dir)) do
        if string.match(path, "/%d%d%-[^/]*%.nom$") then
            table.insert(paths, path)
        end
    end
    table.sort(paths)
    for _, path in ipairs(paths) do table.insert(initial_rules, read(path)) end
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

-- How a query of the events (like (the last time ...)) matches them, like
-- ($person submitted proposal (?) with ID ?$id), where (?) matches any argument, ?$var
-- captures one, and anything else has to be equal to it. It's the event's stub, `call`
-- (Lua code for the stub, a mask with a character for each argument, and a table of the
-- values that arguments have to be equal to; see events.lua), `captures` (the Lua names
-- of the variables that captured arguments go in, by position), and `setter` (Lua code for
-- a function that's given the arguments and puts the captured ones in their variables,
-- or nil if none are). Returns nil if it isn't an event, or nil, the part that's wrong,
-- and why.
local function match_query(env, event)
    if type(event) ~= "table" or event.type ~= "Action" then return nil end
    local args = event:get_args()
    local mask, values, captures, vars, seen = {}, LuaCode("{n = ", tostring(#args)), {}, {}, {}
    for i, arg in ipairs(args) do
        local wildcard = arg.type == "Action" and arg:get_stub() == "?"
        local captured = wildcard and arg:get_args()[1]
        if wildcard and captured == nil then
            mask[i] = "_"
        elseif wildcard then
            if captured.type ~= "Var" or #arg:get_args() > 1 then
                return nil, arg, "Compile error: Only a variable can be captured, like ?$$id."
            end
            local var = env:compile(captured):text()
            if seen[var] then return nil, arg, "Compile error: A variable can only be captured once." end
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
-- variables, which are local to the loop. Returns nil, and what's wrong, like match_query.
local function each_time_loop(env, event, body, newest_first)
    local query, wrong, problem = match_query(env, event)
    if not query then return nil, wrong, problem end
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

local GENERIC_TITLES = {Error=true, Failure=true, ["Compile error"]=true, ["Parse error"]=true}

-- Nomsu's error messages show the code where the error happened. Just keep the message,
-- and whether the error was that the code couldn't be compiled.
local function short(err)
    if type(err) == "table" and err.limit then
        return "That went over the " .. tostring(err.limit) .. " limit."
    end
    err = string.gsub(tostring(err), "\027%[[%d;]*m", "")
    -- Nomsu raises parse errors from Lua, so they start with where, like "nomsu_compiler.lua:367: "
    err = string.gsub(err, "^[^\n]-%.lua:%d+: ", "")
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
--   message: fn(recipient, text, from, private, parts), called with the messages that the
--            code posts to people, by ID: from is who said it, for chat, or nil if it's
--            from the game, private is whether that chat is just for some people, and
--            parts are the widgets of a message from the game that's a view, or nil
--            (posting one message to many people gives each the same parts)
--   mark: fn(mark), called with what the code does to messages that were posted, as
--         {message, kind, person, value} (see the marks table in chat.lua)
--   send: fn(request), called with the requests that the code sends, returns the answer
--   try: fn(code, n), returns the problem with some code, or nil, for the run's nth try
--        (which is recorded with the entry, for replays)
--   checked: fn(n), optional, returns what the run's nth check that a rule works the same
--            after a restart found (see Sandbox:enact), as it was recorded with the entry:
--            the problem, or false, or nil if it wasn't recorded (then it's checked)
local function ignore() end

-- The whole of an error, for the server's log, which (unlike what people see) keeps the
-- code where it happened
local function describe(err)
    if type(err) == "table" and err.limit then return "went over the " .. tostring(err.limit) .. " limit" end
    return tostring(err)
end

-- Effects that do nothing, and that can't try anything, for some reason
local function inert(why)
    return {print=ignore, message=ignore, mark=ignore, send=ignore, try=function() error(why, 0) end}
end
local SILENT = inert("Code that's being tried can't try enacting anything.")
-- What panels can do while they're worked out: nothing but look at the game
local VIEWING = inert("A panel can't try enacting anything.")

-- Running something from the game's history again gives the same results as the first time
local function replaying(entry)
    return {print=ignore, message=ignore, mark=ignore, send=ignore,
        try=function(_, n) return entry.recorded[n] or nil end,
        checked=function(n) return entry.checked and entry.checked[n] end}
end

local Sandbox = {}
Sandbox.__index = Sandbox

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
        __tostring=function(person) return references.person(people.ids[person]) end,
        __lt=function(a, b) return people.ids[a] < people.ids[b] end,
        __metatable=false,
    }
    return people
end

-- Whether some value can be a person's ID, which has to fit in quotes (see references.lua)
local function is_id(id)
    return type(id) == "string" and id ~= "" and #id <= MAX_FIELD and references.is_quotable(id)
end

-- The person with some ID, which is always the same object
function Sandbox:person(id)
    if not is_id(id) then
        local given = type(id) == "string" and string.format("%q", id) or type(id)
        error("A person's ID has to be some text, not " .. given .. ".", 0)
    end
    local people = self.people
    local person = people.objects[id]
    if not person then
        person = setmetatable({}, people.meta)
        people.objects[id], people.ids[person] = person, id
    end
    return person
end

-- The message in the chat with some number, which is always the same object, or nil if
-- there isn't one that the rules can read now. Those are the ones that were posted before
-- the entry that's being handled (see Sandbox:handle), or before a panel or menu is worked
-- out, so a replay of the entry reads the same ones. Messages never change, so neither
-- does what the rules read of them. find_message(id) is how the game's sandbox finds a
-- message, as {id, seq, time, text, from, private} (see Chat:message), which the game
-- sets.
--
-- Reading one counts as MESSAGE_COST instructions, against the limits of the code that
-- reads it, and nothing else that's done here counts, since what's done depends on
-- whether the message was read before and is still kept (which depends on when Lua
-- collects garbage), so a replay counts the same.
function Sandbox:message(id)
    id = math.tointeger(id)
    if not self.find_message or not id or id < 1 or id > (self.last_message or 0) then return nil end
    local limits = self.nomsu.limits
    if limits and limits.instructions then limits.instructions = limits.instructions - MESSAGE_COST end
    return Limits.run_unlimited(function()
        local messages = self.messages
        local message = messages.objects[id]
        if not message then
            local row = self.find_message(id)
            if not row then return nil end
            message = setmetatable({}, messages.meta)
            messages.objects[id], messages.rows[message] = message, row
        end
        return message
    end)
end

-- A copy of some value that's leaving a sandbox, with each person as their text, or an
-- error if it isn't plain data
function Sandbox:plain(value, seen, count)
    if type(value) ~= "table" then return nomsu.plain_copy(value) end
    local id = self.people.ids[value]
    if id then return references.person(id) end
    local message = self.messages and self.messages.rows[value]
    if message then return references.message(message.id) end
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
        local id = references.person_id(value)
        if is_id(id) then return self:person(id) end
        return value
    end
    if type(value) ~= "table" then return value end
    local copy = {}
    for k, v in pairs(value) do copy[self:from_plain(k)] = self:from_plain(v) end
    return copy
end

-- Some plain data as Nomsu code (a syntax tree) that means it, like (yes), 15, "hi",
-- {1, .x = 2}, or a reference, for a person, a message, or text that's a reference, like
-- (Person "guest:alice") or (Proposal 15), or an error if it isn't plain data
function Sandbox:literal(value, seen)
    local kind = type(value)
    if value == nil or kind == "boolean" then
        return SyntaxTree{type="Action", value == nil and "nil" or value and "yes" or "no"}
    elseif kind == "number" then
        if value ~= value or value == math.huge or value == -math.huge then
            error("A button can't use " .. tostring(value) .. ".", 0)
        end
        return SyntaxTree{type="Number", value}
    elseif kind == "string" then
        if self:reference(value) then return self.nomsu.environment._1_parsed(value)[1] end
        return SyntaxTree{type="Text", value ~= "" and value or nil}
    end
    local id = self.people.ids[value]
    if id then return SyntaxTree{type="Action", "Person", SyntaxTree{type="Text", id}} end
    local message = self.messages.rows[value]
    if message then return SyntaxTree{type="Action", "Message", SyntaxTree{type="Number", message.id}} end
    if kind ~= "table" or getmetatable(value) ~= nil then error("A button can't use " .. kind .. ".", 0) end
    seen = seen or {}
    if seen[value] then error("A button can't use a table with a cycle.", 0) end
    seen[value] = true
    local items, count = SyntaxTree{type="Block"}, #value
    for i = 1, count do items[i] = self:literal(value[i], seen) end
    for k, v in pairs(value) do
        if type(k) == "string" then
            items[#items + 1] = SyntaxTree{type="Action", SyntaxTree{type="Text", k}, "=", self:literal(v, seen)}
        elseif not (math.type(k) == "integer" and k >= 1 and k <= count) then
            error("A button can only use a table whose keys are text, or a list.", 0)
        end
    end
    seen[value] = nil
    return SyntaxTree{type="Action", "table", items}
end

-- The text of some code that's passed to an action, like the block in (propose: ...),
-- which is its statements, one per line
local function code_text(tree)
    local statements = tree.type == "Block" and tree or {tree}
    local lines = {}
    for i, statement in ipairs(statements) do lines[i] = tree_to_nomsu(statement, CODE_WIDTH):text() end
    return table.concat(lines, "\n")
end

-- The widgets that views show (see the kernel's views, above), by kind, with their fields,
-- which are text ("text", or "text?" if it can be left out), lists of text ("cells"), or
-- yes or no ("yes or no?", which can be left out)
local WIDGETS = {
    text={text="text"}, heading={text="text"}, code={code="text"},
    header={cells="cells"}, row={cells="cells"},
    button={label="text", run="text?", fill="text?", disabled="yes or no?", reason="text?"},
}

-- A copy of a widget (see WIDGETS) with only its fields, or an error if it isn't one
local function widget(part)
    local fields = type(part) == "table" and WIDGETS[part.kind]
    if not fields then error("Only a widget, like (show $text), can be shown.", 0) end
    local copy = {kind=part.kind}
    for field, kind in pairs(fields) do
        local value = part[field]
        if kind == "cells" and type(value) == "table" then
            copy[field] = {}
            for i, cell in ipairs(value) do
                if type(cell) ~= "string" then error("A table's cells have to be text.", 0) end
                copy[field][i] = cell
            end
        elseif kind == "yes or no?" and (value == nil or type(value) == "boolean") then
            copy[field] = value or nil
        elseif (kind == "text" and type(value) == "string")
            or (kind == "text?" and (value == nil or type(value) == "string")) then
            copy[field] = value
        else
            local should = ({cells="a list of text", ["yes or no?"]="yes or no"})[kind] or "text"
            error("A widget's " .. field .. " has to be " .. should .. ", not " .. type(value) .. ".", 0)
        end
    end
    if part.kind == "button" then
        if copy.disabled and (copy.run or copy.fill) then
            error("A disabled button doesn't run code or fill the editor.", 0)
        elseif not copy.disabled and (copy.run ~= nil) == (copy.fill ~= nil) then
            error("A button either runs some code or fills the editor with some text.", 0)
        end
    end
    return copy
end

-- The text of a message from the game that's a view: what its text and headings say, and
-- its code, in a block of code like chat has
local function text_of(parts)
    local lines = {}
    for _, part in ipairs(parts) do
        if part.kind == "text" or part.kind == "heading" then lines[#lines + 1] = part.text end
        if part.kind == "code" then lines[#lines + 1] = "```nomsu\n" .. part.code .. "\n```" end
    end
    return table.concat(lines, "\n")
end

-- The Lua code for the code that a button runs (see (button $label $body) in kernel.nom),
-- from its body: calls (one, or a block of them), each of which is kept as a template, a
-- list of its words and arguments, where an argument is {hole = $n}, the nth value that's
-- worked out as the button is shown, or a template itself, for a call of something
-- clickable. BUTTON_CODE (see Sandbox.new) makes the code from the templates and values.
local function button_code(env, body, clickables)
    local fail = env.at_1_fail
    local values = {}
    local function template(call)
        local parts = {}
        for i, part in ipairs(call) do
            if type(part) == "string" then
                parts[i] = Text.as_lua(part)
            elseif part.type == "Action" and clickables[part:get_stub()] then
                parts[i] = template(part)
            elseif part.type == "Action" and type(part[1]) == "string" and string.match(part[1], "^%u")
                and #part:get_args() > 0 then
                -- Like (Proposal $id), which would be clickable, but isn't yet
                fail(part, "Compile error: A button can only use (" .. part:get_stub() .. ") once it's"
                    .. " clickable, like ((Proposal $n) is clickable), which has to come first.")
            elseif part.type == "Block" then
                fail(part, "Compile error: A button can't give code to an action, since it's written out"
                    .. " as it's shown.")
            else
                values[#values + 1] = env:compile(part)
                parts[i] = "{hole = " .. #values .. "}"
            end
        end
        return "{" .. table.concat(parts, ", ") .. "}"
    end
    local templates = {}
    for i, statement in ipairs(body.type == "Block" and body or {body}) do
        if statement.type ~= "Action" then
            fail(statement, "Compile error: A button runs calls of what players can say, like"
                .. " (vote \"approve\" on (Proposal $id)).")
        end
        templates[i] = template(statement)
    end
    local lua = LuaCode("BUTTON_CODE({", table.concat(templates, ", "), "}, {n = ", tostring(#values))
    for _, value in ipairs(values) do lua:add(", ", value) end
    lua:add("})")
    return lua
end

-- A time from the history (in milliseconds since 1970) as the rules see it, in seconds
local function seconds(ms)
    if math.type(ms) == "integer" and ms % 1000 == 0 then return ms // 1000 end
    return ms / 1000
end

-- How many instructions a query of the events counts as, against the limits of the code
-- that runs it, and each event that (for each time ...) visits. SQLite does the work,
-- which Nomsu can't count.
local QUERY_COST = 1000
local VISIT_COST = 100

-- What has a name in a list of {name, fn}, like panels, and where it is in the list
local function named(list, name)
    for i, item in ipairs(list) do
        if item.name == name then return item, i end
    end
end

-- Define something with a name in a list of {name, fn}, which replaces what has that name,
-- in its place, or goes at the end
local function define_named(list, name, fn)
    local item = named(list, name)
    if item then
        item.fn = fn
    else
        list[#list + 1] = {name=name, fn=fn}
    end
end

-- Stop defining what has a name in a list of {name, fn}, if anything does
local function remove_named(list, name)
    local _, i = named(list, name)
    if i then table.remove(list, i) end
end

-- A new sandbox for the game, with the starting rules, or else `rules` (a list of code, run
-- in order, which is how a checkpoint brings the rules back; see checkpoint.lua). Rules
-- that run while `time` is given read it as (now). With `rules`, one that fails doesn't
-- stop the others, and its problem is listed in self.problems. Events are recorded in
-- `event_log` (see events.lua), or a record of its own if it's not given. While the rules
-- run, events aren't recorded, and the rules see none, as when a checkpoint is restored.
function Sandbox.new(rules, time, event_log)
    -- rule_numbers: which rule some code that was run is, by its text
    -- player_actions: the actions that players can use, by stub, as the functions that
    --                 (when $player says ...) defined here
    -- quoted: which arguments of those are code, like (propose: $code), as a list of
    --         booleans, by stub
    -- panels: what (show panel ...) defined, as a list of {name, fn}, in the order they
    --         were first defined
    -- clickables: what ($call is clickable) made clickable, by the call's stub, as
    --             {pattern, sections}: pattern is the call with "$" for each argument,
    --             like "Proposal $", and sections are its menu, a list like panels
    -- messages: each message that the rules have read, by its number (objects), and
    --           what the chat has of each one, by the message (rows; see
    --           Sandbox:message), which are both weak, like people
    -- last_message: the number of the last message that the rules can read now
    -- viewers: the IDs of everyone who has come to the game, sorted, which this sandbox's
    --          history says (not who's online)
    -- events: what ($event is an event) declared, by stub, as the list of what to do after
    --         it, as {name, fn}, in the order they were first added
    -- event_log: the record of every event that happened (see events.lua)
    -- event_count: how many events have happened, of every kind, which is the number of
    --              the last one, and the last that the rules can see
    -- timers: the timers that are scheduled (see Sandbox:schedule), in the order they
    --         were scheduled
    -- timer_count: how many timers have been scheduled
    -- building: the widgets of each view that's being worked out (see Sandbox:collect),
    --           innermost last
    -- now: the time of the entry that's being handled, which the rules read as (now), or
    --      nil when none is
    local people = new_people()
    local clickables = {}
    local messages = {objects=setmetatable({}, {__mode="v"}), rows=setmetatable({}, {__mode="k"})}
    local self = setmetatable({rules={}, authors={}, rule_numbers={}, player_actions={},
        quoted={}, action_rules={}, origins={}, effects=SILENT, panels={}, clickables=clickables, messages=messages,
        viewers={},
        events={}, event_log=event_log or events.in_memory(), event_count=0, people=people, enacting=0,
        timers={}, timer_count=0, building={}}, Sandbox)
    -- Fails unless ($event is an event) declared the event with this stub
    local function check_is_event(stub)
        if not self.events[stub] then error("(" .. analysis.event_pattern(self, stub) .. ") isn't an event.", 0) end
    end
    local function id_of(value) return people.ids[value] end
    local function person_with_id(id) return self:person(id) end
    messages.meta = {
        __index=function(message, key)
            local row = messages.rows[message]
            if key == "id" then return row.id end
            if key == "from" then return row.from and self:person(row.from) end
            if key == "text" then return row.text end
            if key == "time" then return seconds(row.time) end
            if key == "private" then return row.private == true end
        end,
        __newindex=function() error("Messages can't be changed.", 2) end,
        __tostring=function(message) return references.message(messages.rows[message].id) end,
        __metatable=false,
    }
    -- What the chat has of a message, or an error, for what's done to it
    local function message_row(message, what)
        local row = messages.rows[message]
        if not row then error(what .. ", not " .. type(message) .. ".", 0) end
        return row
    end
    -- What's clickable with a stub, which is made clickable if it isn't
    local function clickable(stub, pattern)
        if type(stub) ~= "string" or type(pattern) ~= "string" then error("Only an action can be clickable.", 0) end
        clickables[stub] = clickables[stub] or {pattern=pattern, sections={}}
        return clickables[stub]
    end
    -- Queries of the events count against the limits of the code that runs them (see
    -- Sandbox:atomically), and see only the events that have happened by now (none while
    -- the rules run as the sandbox is made)
    local function query(stub, cost)
        check_is_event(stub)
        local limits = self.nomsu.limits
        if limits and limits.instructions then limits.instructions = limits.instructions - cost end
        return self.setting_up and 0 or self.event_count
    end
    -- Post a message, with the widgets of a view (see Sandbox:collect) if it's from the game
    -- and is one. Checks everything before posting anything, so a mistake posts nothing.
    local function post(message, recipients, parts)
        local ids = self.people.ids
        if type(message) ~= "table" or type(message.text) ~= "string" then
            error("Only a message, like (system message $text), can be posted, not "
                .. type(message) .. ".", 0)
        end
        if message.from ~= nil and not ids[message.from] then
            error("A message can only be from a person, not " .. type(message.from) .. ".", 0)
        end
        if message.private ~= nil and type(message.private) ~= "boolean" then
            error("Whether a message is private has to be yes or no.", 0)
        end
        if message.private and message.from == nil then
            error("Only a message from a person can be private.", 0)
        end
        if ids[recipients] then recipients = {recipients} end
        if type(recipients) ~= "table" then
            error("Messages can only be posted to a person or a list of people, not "
                .. type(recipients) .. ".", 0)
        end
        local to, seen = {}, {}
        for _, person in ipairs(recipients) do
            if not ids[person] then
                error("Messages can only be posted to people, not " .. type(person) .. ".", 0)
            end
            if not seen[person] then to[#to + 1], seen[person] = ids[person], true end
        end
        for _, id in ipairs(to) do
            self.effects.message(id, message.text, ids[message.from], message.private == true, parts)
        end
    end
    -- What to do about each type of request, which (when $player says ...) rules set
    local handlers = {}
    self.handlers = handlers
    self.nomsu = nomsu.Runtime{
        print=function(text) self.effects.print(text) end,
        -- What the kernel uses, but people and rules aren't meant to, is named in capitals,
        -- which keeps it out of the actions that people are shown (see analysis.each_action)
        environment={
            send=function(request) self.effects.send(request) end,
            PERSON=function(id) return self:person(self:referred(id, "Person")) end,
            EVERYONE=function()
                local ids = {}
                for id in pairs(self.people.profiles) do ids[#ids + 1] = id end
                table.sort(ids)
                local list = {}
                for i, id in ipairs(ids) do list[i] = self:person(id) end
                return list
            end,
            IS_PERSON=function(value) return self.people.ids[value] ~= nil end,
            TIMESTAMP=references.timestamp,
            MESSAGE=function(id)
                if messages.rows[id] then return id end
                return self:message(self:referred(id, "Message"))
            end,
            REFERENCE_ARGUMENTS=function(text, name)
                local stub, args = self:reference(text)
                if stub ~= name then
                    error("That isn't a reference to " .. tostring(name) .. ", like (" .. tostring(name) .. " ...).", 0)
                end
                if #args == 1 then return args[1] end
                return args
            end,
            IS_MESSAGE=function(value) return messages.rows[value] ~= nil end,
            WAS_SENT=function(person, message)
                local row = message_row(message, "Only a message can be sent to someone")
                local id = people.ids[person]
                if row.to == nil then return id ~= nil end
                for _, recipient in ipairs(row.to) do
                    if recipient == id then return true end
                end
                return false
            end,
            REACT=function(message, person, reaction, on)
                local row = message_row(message, "Only a message can be reacted to")
                local id = people.ids[person]
                if not id then error("Only a person can react to a message, not " .. type(person) .. ".", 0) end
                if type(reaction) ~= "string" or reaction == "" or #reaction > MAX_REACTION then
                    error("A reaction has to be some text, at most " .. MAX_REACTION .. " bytes.", 0)
                end
                self.effects.mark({message=row.id, kind=on and "react" or "unreact", person=id, value=reaction})
            end,
            HIDE=function(message, hidden, reason)
                local row = message_row(message, "Only a message can be hidden")
                if hidden and (type(reason) ~= "string" or #reason > MAX_FIELD) then
                    error("Why a message is hidden has to be some text.", 0)
                end
                self.effects.mark({message=row.id, kind=hidden and "hide" or "unhide", value=hidden and reason or nil})
            end,
            NOW=function()
                if not self.now then error("The time is only known while the game handles something.", 0) end
                return seconds(self.now)
            end,
            POST=function(message, recipients) post(message, recipients) end,
            -- A message from the game that's a view, from fn() (see Sandbox:collect),
            -- which posts nothing if the view adds nothing
            POST_VIEW=function(recipients, fn)
                local parts = self:collect(fn)
                if #parts == 0 then return end
                local ok, serialized = pcall(store.serialize, parts)
                if not ok or #serialized > MAX_PANEL then
                    error("This message can't be posted: " .. (ok and "it's too big" or serialized), 0)
                end
                post({text=text_of(parts)}, recipients, parts)
            end,
            ADD_PART=function(part)
                local building = self.building[#self.building]
                if not building then
                    error("Widgets, like (show $text), can only be shown in a panel, a menu or a message.", 0)
                end
                building[#building + 1] = widget(part)
            end,
            BUTTON_CODE=function(templates, values) return self:button_code(templates, values) end,
            -- The Lua code for what a button runs, while it's compiled (see button_code)
            BUTTON_CODE_FOR=function(body) return button_code(self.nomsu.environment, body, clickables) end,
            enact=function(code, author) self:enact(code, author) end,
            try_enacting=function(code) return self:try_enacting(code) end,
            PLAYER_ACTION=function(stub, fn, quoted)
                self:may_define("What players can say", fn)
                if type(stub) ~= "string" or type(fn) ~= "function" or type(quoted) ~= "table" then
                    error("A player's action needs a stub, a function, and which arguments are code.", 0)
                end
                self.player_actions[stub] = fn
                self.quoted[stub] = quoted
            end,
            PANEL=function(name, fn)
                self:may_define("Panels", fn)
                if type(name) ~= "string" or type(fn) ~= "function" then
                    error("A panel needs a name and a function.", 0)
                end
                define_named(self.panels, name, fn)
            end,
            REMOVE_PANEL=function(name)
                self:may_define("Panels")
                remove_named(self.panels, name)
            end,
            -- The stub and pattern of a call (a syntax tree) that's made clickable, as Lua
            -- code, while it's compiled. If it's being made clickable (`now`) by a rule
            -- that's being enacted, it's clickable at once, so the rest of the rule can use
            -- it, like a button that calls (vote "approve" on (Proposal $id)), which is
            -- compiled before the rule runs.
            CLICKABLE_CALL=function(call, now)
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
                if now and self.enacting > 0 then clickable(call:get_stub(), table.concat(parts, " ")) end
                return Text.as_lua(call:get_stub()) .. ", " .. Text.as_lua(table.concat(parts, " "))
            end,
            CLICKABLE=function(stub, pattern)
                self:may_define("What's clickable")
                clickable(stub, pattern)
            end,
            MENU=function(stub, pattern, name, fn)
                self:may_define("Menus", fn)
                if type(name) ~= "string" or type(fn) ~= "function" then
                    error("A section of a menu needs a name and a function.", 0)
                end
                define_named(clickable(stub, pattern).sections, name, fn)
            end,
            REMOVE_MENU=function(stub, _, name)
                self:may_define("Menus")
                if clickables[stub] then remove_named(clickables[stub].sections, name) end
            end,
            -- Declaring an event again keeps what's done after it, and the times it happened
            EVENT=function(stub, fn)
                if debug.getinfo(fn, "u").nparams > events.MAX_ARGUMENTS then
                    error("An event can have at most " .. events.MAX_ARGUMENTS .. " arguments.", 0)
                end
                self.events[stub] = self.events[stub] or {}
                return fn
            end,
            -- Each time an event happens, it's numbered (counting every event) and kept,
            -- with its arguments as they are and when it happened (see events.lua), before
            -- what's done after it, so that's done after it has happened. Each listener
            -- gets the arguments themselves, and runs even if one before it fails (but
            -- does nothing if it fails). While the rules run as the sandbox is made, it
            -- isn't kept, like a checkpoint that's restored, which has its record already.
            FIRE=function(stub, ...)
                if not self.setting_up then
                    self.event_log:add(self.event_count + 1, self.now, stub, id_of, select("#", ...), ...)
                    self.event_count = self.event_count + 1
                end
                -- Each listener does all that it does or, if it fails, nothing
                for _, listener in ipairs({table.unpack(self.events[stub] or {})}) do
                    local ok, err = pcall(self.atomically, self, listener.fn, ...)
                    if not ok then
                        if type(err) == "table" and err.limit then error(err, 0) end
                        self:listener_failed(stub, listener, err)
                    end
                end
            end,
            AFTER=function(stub, name, fn)
                self:may_define("What's done after an event", fn)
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
            -- The queries of the events, each given an event's stub, and a mask and values
            -- that its arguments match (see match_query and events.lua)
            -- When the last time an event happened (in seconds since 1970, like (now)), or
            -- nil if it hasn't, and set(...) is given its captured arguments (or nothing)
            LAST_TIME=function(stub, mask, values, set)
                local upto = query(stub, QUERY_COST)
                local found = table.pack(self.event_log:last(stub, mask, values, id_of, person_with_id, upto))
                if set then set(table.unpack(found, 3, 2 + #mask)) end
                return found[2] and seconds(found[2])
            end,
            -- The number of the last time an event happened, or 0 if it hasn't
            LAST_SEQUENCE=function(stub, mask, values)
                local upto = query(stub, QUERY_COST)
                return (self.event_log:last(stub, mask, values, id_of, person_with_id, upto)) or 0
            end,
            -- How many times an event has happened, after the event numbered `since` (if
            -- it's given)
            COUNT_TIMES=function(stub, mask, values, since)
                local upto = query(stub, QUERY_COST)
                return self.event_log:count(stub, mask, values, id_of, since or 0, upto)
            end,
            -- An iterator over the times an event has happened, in order (or the newest
            -- first), which gives each one's number and its captured arguments
            EACH_TIME=function(stub, mask, values, newest_first)
                local upto = query(stub, QUERY_COST)
                local next_time = self.event_log:each(stub, mask, values, id_of, person_with_id, upto, newest_first)
                return function()
                    query(stub, VISIT_COST)
                    return next_time()
                end
            end,
            MATCH_EVENT=match_event,
            MATCH_QUERY=match_query,
            EACH_TIME_LOOP=each_time_loop,
            SCHEDULE=function(stub, args, delay, interval) self:schedule(stub, args, delay, interval) end,
            CANCEL=function(stub) self:cancel(stub) end,
            RUN_TIMERS=function() self:run_timers() end,
            STOP_DOING=function(stub, name)
                self:may_define("What's done after an event")
                for i, listener in ipairs(self.events[stub] or {}) do
                    if listener.name == name then
                        table.remove(self.events[stub], i)
                        return
                    end
                end
                error("Nothing called \"" .. tostring(name) .. "\" is done after ("
                    .. analysis.event_pattern(self, stub) .. ").", 0)
            end,
            VIEW_PANEL=function()
                local viewing = self.viewing
                if not viewing then error("Panels can only be worked out by the game.", 0) end
                return self:collect(viewing.fn, viewing.viewer)
            end,
            set_the_handler_for_1_to=function(type, handler)
                self:may_define("What players can say", handler)
                handlers[type] = handler
            end,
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
    self.limits = REPLAYED_LIMITS
    -- Random numbers that rules use have to come out the same in every replay (I1)
    self.enacting = 1
    assert(self.nomsu:run("seed random with 1"))
    assert(self.nomsu:run("use \"kernel\""))
    self.nomsu:seal()
    -- What's in Nomsu's globals before the rules, which isn't the game's data
    self.kernel_globals = {}
    for name in next, self.nomsu.environment.RUNTIME_ENV do self.kernel_globals[name] = true end
    -- ($event, which is only there while an entry is handled, isn't the game's data either,
    -- and it can have messages in it, which can't be saved)
    self.kernel_globals.event = true
    -- rules: the text of each rule, as people see it; code: each one's code, as it was run;
    -- starting: how many of them the game started with (see checkpoint.restore for a game
    -- that's started again); authors: who proposed each of the others, by number, as IDs
    self.rules, self.problems, self.now = {table.unpack(rules or initial_rules)}, {}, time
    self.starting = #self.rules
    self.code, self.setting_up = {table.unpack(self.rules)}, true
    for number, rule in ipairs(self.rules) do
        self.rule_numbers[rule] = number
        local ok, err = self:run(rule, SILENT)
        if not ok then
            if not rules then error(err, 0) end
            self.problems[#self.problems + 1] = "rule " .. number .. ": " .. describe(err)
        end
    end
    self.enacting, self.now, self.setting_up = 0, nil, nil
    return self
end

-- A sandbox for a person's code, with Nomsu (except for defining actions), the first
-- part of the kernel, and the
-- actions that players can use in the game's sandbox. Those send the same requests as
-- they do there, but nothing else of the game is here. origins maps each of them to the
-- function in the game's sandbox that it stands for, and action_rules are the compile
-- rules for those actions.
function Sandbox.for_player(game)
    local self = setmetatable({rules={}, rule_numbers={}, player_actions={}, quoted=game.quoted, action_rules={},
        origins={}, game=game, effects=SILENT, people=game.people, enacting=0}, Sandbox)
    self.nomsu = nomsu.Runtime{
        print=function(text) self.effects.print(text) end,
        environment={PERSON=function(id) return self:person(id) end, MESSAGE=references.message,
            TIMESTAMP=references.timestamp},
        modules={kernel=player_kernel},
        limits=LIVE_LIMITS,
    }
    self.limits = LIVE_LIMITS
    assert(self.nomsu:run("use \"kernel\""))
    self.nomsu:seal()
    -- Players can only use actions, not define them
    local rules = self.nomsu.environment.COMPILE_RULES
    rules["1 means"] = nil
    local runtime = self.nomsu.environment.RUNTIME_ENV
    for stub, fn in pairs(game.player_actions) do
        local n = debug.getinfo(fn, "u").nparams
        local action = function(...)
            return self.effects.send({type=stub, args={n=n, ...}})
        end
        -- Where it's used, an argument that's code is passed as its text, like
        -- propose("do nothing")
        local id, quoted = Text.as_lua_id(stub), game.quoted[stub]
        local compile_rule = function(compiler, tree, ...)
            local call = LuaCode:from(tree.source, id, "(")
            for i, arg in ipairs({...}) do
                if i > 1 then call:add(", ") end
                call:add(quoted[i] and Text.as_lua(code_text(arg)) or compiler:compile(arg))
            end
            call:add(")")
            return call
        end
        rules[stub] = compile_rule
        self.action_rules[compile_rule] = true
        runtime[id] = action
        self.origins[action] = fn
    end
    -- A call of what the rules made clickable is its text, like "(Proposal 15)", which the
    -- rules read (see ($text as a reference to $name)). The kernel's are in its first part.
    for stub, clickable in pairs(game.clickables) do
        local id = Text.as_lua_id(stub)
        if not game.player_actions[stub] and rawget(runtime, id) == nil then
            runtime[id] = function(...) return references.call(clickable.pattern, {...}) end
        end
    end
    return self
end

-- Something that's done after an event failed, which the person whose request it was is
-- told about, and which is printed for the server's log
function Sandbox:listener_failed(stub, listener, err)
    local what = "Doing \"" .. listener.name .. "\" after (" .. analysis.event_pattern(self, stub) .. ") failed: "
    self.effects.print(what .. describe(err) .. "\n")
    local event = self.nomsu.environment.RUNTIME_ENV.event
    local id = event and self.people.ids[event.person]
    if id then self.effects.message(id, what .. short(err)) end
end

-- Whether what a player sent is code, rather than table talk. It's code if it has an
-- indented line (like a block's), starts with "do:", or uses a variable (like $x, but not $5) or any of
-- the game's actions (like (approve) or (print $text)), even if some of it doesn't parse,
-- so that mistakes in code are only shown to the player who made them. (Blocks don't make
-- it code, since smileys like ":P" are blocks, and neither do references, like
-- "see (Proposal 15)".)
-- Table talk can show code in a fenced block, which starts with a line of ``` (or
-- ```nomsu), so a line like that means it isn't code.
function Sandbox:is_code(text)
    text = string.match(text, "^%s*(.-)%s*$")
    if string.find("\n" .. text, "\n%s*```") then return false end
    if string.find(text, "\n[ \t]+%S") or string.match(text, "^do%s*:") then return true end
    local ok, tree = pcall(self.nomsu.environment._1_parsed, text)
    if not ok then return false end
    local function is_code(t)
        if type(t) ~= "table" then return false end
        -- (References don't make it code, like "see (Proposal 15)", unless they're what
        -- players can say, too)
        if self:literal_args(t) and not (self.game or self).player_actions[t:get_stub()] then return false end
        if t.type == "Var" and (type(t[1]) ~= "string" or string.match(t[1], "^[%a_]")) then return true end
        if t.type == "Action" and analysis.is_the_games(self, t:get_stub()) then return true end
        for _, child in ipairs(t) do
            if is_code(child) then return true end
        end
        return false
    end
    return is_code(tree)
end

-- Call fn(...) in a transaction (see vendor/lua/CHANGES-FROM-LUA.md), which the record of
-- events joins, so that if it fails, the events that happened in it are rolled back too
function Sandbox:transaction(fn, ...)
    return self.event_log:transaction(fn, ...)
end

-- Call fn(...) in a transaction (see Sandbox:transaction), so that if it fails,
-- it has done nothing, and raise its error then. Two things that it did are kept anyway:
--   - The work it did still counts against the run's limit on instructions. Nomsu counts
--     them in a table that's undone with everything else, so the limit is lowered by as
--     many as that gives back. (This is the run's own copy of the limits; see Sandbox:run.)
--   - What its tries found is still recorded, since a replay asks for them in order.
-- If it went over a limit, the error that stopped it goes on from here, and Nomsu's (try)
-- doesn't catch that kind of error. If the limit was lowered below what's been done,
-- Nomsu stops the code at its next check.
local UNDONE = {}
function Sandbox:atomically(fn, ...)
    local ok, err = pcall(self.transaction, self, function(...)
        local worked, problem = pcall(fn, ...)
        if not worked then
            -- (what's made here survives the rollback)
            error({UNDONE, problem, Limits.remaining_instructions(),
                self.tries, {table.unpack(self.tried, 1, self.tries)},
                self.checks, {table.unpack(self.checked, 1, self.checks)}}, 0)
        end
    end, ...)
    if ok then return end
    if type(err) ~= "table" or err[1] ~= UNDONE then error(err, 0) end
    local problem, remaining, tries, tried, checks, checked = err[2], err[3], err[4], err[5], err[6], err[7]
    local limits = self.nomsu.limits
    if limits and limits.instructions and remaining ~= math.huge then
        limits.instructions = limits.instructions - (Limits.remaining_instructions() - remaining)
    end
    self.tries, self.checks = tries, checks
    for i = 1, tries do self.tried[i] = tried[i] end
    for i = 1, checks do self.checked[i] = checked[i] end
    error(problem, 0)
end

-- Enact some code: run it, which makes it one of the rules. If it fails (or doesn't
-- compile), it has done nothing, and isn't one of the rules: the rules show everything
-- that's in force (I8). What called this gets the error, and carries on if it catches
-- it, so whatever led to the enactment (like the vote that approved it) still happened.
--
-- It also fails if running the rules again (as the server does when it starts from a
-- checkpoint) wouldn't define the same things (see checkpoint.restart_problem). That's
-- checked in a copy of the game that's made by running its rules again, outside the
-- limits of the running code, so it costs as much as starting the game.
--
-- `author` is who proposed it, if anyone did, which the rules are shown with.
function Sandbox:enact(code, author)
    if self.viewing then error("A panel can't enact anything.", 0) end
    local author_id = author ~= nil and self.people.ids[author]
    if author ~= nil and not author_id then error("A rule's author has to be a person.", 0) end
    self:atomically(function()
        local number = #self.rules + 1
        self.rule_numbers[code] = number
        self.enacting = self.enacting + 1
        local before = self:actions_now()
        local ran, problem = self.nomsu:run(code)
        if not ran then error(problem, 0) end
        self:check_new_actions(before)
        self.enacting = self.enacting - 1
        self.rules[number] = "# Rule " .. number .. ": enacted during the game\n" .. code
        self.code[number] = code
        self.authors[number] = author_id or nil
        -- (not while the rules run again, in a copy, which this would do again forever)
        if not self.setting_up then
            local restart = self:check_restart()
            if restart then error("This wouldn't work the same after the game restarts: " .. restart, 0) end
        end
    end)
end

-- Everything in the game that's defined (actions, what's done after events, panels, and
-- the rest) has to come from a rule, as it's enacted (or one of the starting rules), so
-- that running the rules again defines it all again (I11). A checkpoint of the game is
-- its rules and its data, and functions can't be kept in its data.
--
-- Nomsu code can only define an action (or anything else that's kept in its globals) at
-- the top level of the code that it runs, which is a rule. In a function, like what a
-- request runs, it's a local. So only the kernel's own functions for what's defined
-- (like panels) have to check, with this.
local DEFINE_ADVICE = " can only be defined by a rule, as it's enacted. To remember something "
    .. "from one request to the next, keep it in a table, like $game."
function Sandbox:may_define(what, fn)
    if self.enacting == 0 then error(what .. DEFINE_ADVICE, 0) end
    if fn ~= nil then self:check_captures(what, fn) end
end

-- A definition can't capture a local variable that holds data, like ($x -> ...) inside a
-- (with ...) block, or a listener's argument. Running the rules again (as a restart from
-- a checkpoint does) would give it other values, which comparing the definitions can't
-- tell (see checkpoint.restart_problem). Data that a definition needs goes in a variable
-- of the game, which checkpoints keep. Functions that it captures (like the one that
-- checks an event's arguments, for what's done after it) are checked the same way.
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

-- The functions in Nomsu's globals (its actions), by name, to check the ones that some
-- code defines (see Sandbox:check_new_actions)
function Sandbox:actions_now()
    local actions = {}
    for name, value in next, self.nomsu.environment.RUNTIME_ENV do
        if type(value) == "function" then actions[name] = value end
    end
    return actions
end

-- Fails if an action that was defined since actions_now() gave `before` captures data
function Sandbox:check_new_actions(before)
    for name, value in next, self.nomsu.environment.RUNTIME_ENV do
        if type(value) == "function" and before[name] ~= value then
            self:check_captures("(" .. analysis.event_pattern(self, Text.from_lua_id(name)) .. ")", value)
        end
    end
end

function Sandbox.check_captures(_, what, fn)
    if type(fn) ~= "function" or debug.getinfo(fn, "S").what ~= "Lua" then return end
    local name = captured_data(fn, {})
    if name then
        error(what .. " can't use the local variable $" .. Text.from_lua_id(name) .. " from outside itself, "
            .. "since it would have another value after the game restarts. Keep it in a variable of the game, "
            .. "like $game, instead.", 0)
    end
end

-- Check that running the rules again would define the same things (see Sandbox:enact),
-- and return the problem, or nil. What each check in a run found is kept in self.checked,
-- and recorded with its entry, so that a replay doesn't have to check again (which costs
-- as much as starting the game), but finds the same.
function Sandbox:check_restart()
    self.checks = self.checks + 1
    local recorded = self.effects.checked and self.effects.checked(self.checks)
    local problem
    if recorded ~= nil then
        problem = recorded or nil
    else
        problem = Limits.run_unlimited(require("checkpoint").restart_problem, self, self.now)
    end
    self.checked[self.checks] = problem or false
    return problem
end

-- What a run's tries found is kept in self.tried, and recorded with its entry for
-- replays (see Sandbox:handle and replaying)
function Sandbox:try_enacting(code)
    self.tries = self.tries + 1
    if self.tries > MAX_TRIES then error("That's too many tries at enacting.", 0) end
    local problem = self.effects.try(code, self.tries)
    self.tried[self.tries] = problem or false
    return problem
end

-- Run some code, and return whether it worked, and what it returned (see Sandbox:plain)
-- or the error. A sealed runtime would copy what it returns with nomsu.plain_copy, which
-- refuses people, since they have a metatable, so it's copied here instead.
-- HACK: this relies on Nomsu's Runtime:run only copying what code returns when it's sealed.
function Sandbox:run(code, effects)
    self.effects, self.tries, self.tried, self.checks, self.checked = effects, 0, {}, 0, {}
    -- Each run gets its own copy of the limits, which Sandbox:atomically can lower
    if self.limits then
        local limits = {}
        for k, v in pairs(self.limits) do limits[k] = v end
        self.nomsu.limits = limits
    end
    local sealed = self.nomsu.sealed
    self.nomsu.sealed = false
    local ok, a, b = pcall(self.nomsu.run, self.nomsu, code)
    self.nomsu.sealed = sealed
    if not ok then return false, a end
    if not a then return a, b end
    return pcall(self.plain, self, b)
end

-- The widgets that a view adds (see WIDGETS) as fn(...) runs, as a list, in order. Views
-- can be worked out while another is, like a message that a menu would post.
function Sandbox:collect(fn, ...)
    local parts = {}
    table.insert(self.building, parts)
    local ok, err = pcall(fn, ...)
    table.remove(self.building)
    if not ok then error(err, 0) end
    return parts
end

-- The code that a button runs (see button_code), from its templates and the values of
-- their holes, each written as a literal (see Sandbox:literal), one call per line. Each
-- call has to be of something that players can say.
function Sandbox:button_code(templates, values)
    local game = self.game or self
    local function tree(template)
        local call = {type="Action"}
        for i, part in ipairs(template) do
            if type(part) == "string" then call[i] = part
            elseif part.hole then call[i] = self:literal(values[part.hole])
            else call[i] = tree(part) end
        end
        return SyntaxTree(call)
    end
    local lines = {}
    for i, template in ipairs(templates) do
        local call = tree(template)
        if not game.player_actions[call.stub] then
            error("A button can only do what players can say, and (" .. call.stub .. ") isn't that.", 0)
        end
        lines[i] = code_text(call)
    end
    return table.concat(lines, "\n")
end

-- What one panel shows one person: {name, parts}, where parts is the list of its widgets
-- (empty if the panel is hidden), or {name, error} if working it out failed
function Sandbox:view_panel(panel, viewer)
    self.viewing = {fn=panel.fn, viewer=viewer}
    local ok, result = self:run("return (VIEW PANEL)", VIEWING)
    self.viewing = nil
    if ok then
        local serialized_ok, serialized = pcall(store.serialize, result)
        if not serialized_ok or #serialized > MAX_PANEL then
            local why = serialized_ok and "it's too big" or serialized
            ok, result = false, "What this panel shows can't be sent: " .. why
        end
    end
    if not ok then return {name=panel.name, error=(short(result))} end
    return {name=panel.name, parts=result}
end

-- What some people see (by their IDs): each one's view (see Sandbox:view_panel), by ID.
-- Panels run in the game's sandbox, in a transaction that's always rolled back, so
-- nothing a panel does lasts (I7), but what they return does, since it's made in the
-- transaction (see vendor/lua/CHANGES-FROM-LUA.md). They're worked out as if at `time`
-- (which they read as (now)), and not as part of any entry, so replaying the history
-- doesn't work them out. They can read the messages up to number `last_message`.
local VIEWED = {}
-- What fn() returns, worked out as panels are, in a transaction that's always rolled back
function Sandbox:worked_out(time, last_message, fn)
    local ok, err = pcall(self.transaction, self, function()
        self.now, self.last_message = time, last_message
        error({VIEWED, fn()}, 0)
    end)
    assert(not ok)
    if type(err) ~= "table" or err[1] ~= VIEWED then error(err, 0) end
    return err[2]
end

function Sandbox:view(ids, time, last_message)
    return self:worked_out(time, last_message, function()
        local views = {}
        for _, id in ipairs(ids) do
            local view = {}
            for _, panel in ipairs(self.panels) do view[#view + 1] = self:view_panel(panel, self:person(id)) end
            views[id] = view
        end
        return views
    end)
end

-- What a reference of the kind `stub` (like "Message") refers to, if `value` is the text
-- of one, like "(Message 42)", which is its argument, or else `value` itself. It fails if
-- `value` is a reference of another kind.
function Sandbox:referred(value, stub)
    if type(value) ~= "string" or not string.match(value, "^%(.*%)$") then return value end
    local found, args = self:reference(value)
    if not found then return value end
    if found ~= stub then error("That's " .. value .. ", not a " .. string.lower(stub) .. ".", 0) end
    return args[1]
end

-- A reference (see references.lua) in some text that's just that: a call of an action
-- that's clickable, with arguments that are numbers or quoted text, as its stub and a
-- list of its arguments, or nil
function Sandbox:reference(text)
    local ok, tree = pcall(self.nomsu.environment._1_parsed, text)
    if not ok or type(tree) ~= "table" or tree.type ~= "File" or #tree ~= 1 then return nil end
    local args = self:literal_args(tree[1])
    if args then return tree[1]:get_stub(), args end
end

-- The arguments of a call (a syntax tree) of an action that's clickable, if each one is
-- a number or quoted text, as a list, or nil (see Sandbox:reference)
function Sandbox:literal_args(call)
    local clickables = (self.game or self).clickables
    if type(call) ~= "table" or call.type ~= "Action" or not clickables[call:get_stub()] then return nil end
    local args = {}
    for _, arg in ipairs(call:get_args()) do
        if arg.type == "Number" and tonumber(arg[1]) then
            args[#args + 1] = tonumber(arg[1])
        elseif arg.type == "Text" and #arg == 1 and references.is_quotable(arg[1]) then
            args[#args + 1] = arg[1]
        elseif arg.type == "Text" and #arg == 0 then
            args[#args + 1] = ""
        else
            return nil
        end
    end
    return args
end

-- The menu that someone (by their ID) sees when they click a reference, by its stub and
-- arguments (see Sandbox:reference), as a list of the sections that show something,
-- each like a panel (see Sandbox:view_panel). It's worked out like panels (see
-- Sandbox:view), so nothing it does lasts. A person's or a message's menu gets the
-- person or the message. It fails if there's no such message.
function Sandbox:menu(stub, args, viewer, time, last_message)
    return self:worked_out(time, last_message, function()
        local clickable = self.clickables[stub]
        if not clickable then error("That isn't clickable.", 0) end
        local targets = {table.unpack(args)}
        if stub == "Message" then
            targets[1] = self:message(args[1])
            if not targets[1] then error("There's no message " .. tostring(args[1]) .. ".", 0) end
        elseif stub == "Person" then
            targets[1] = self:person(args[1])
        end
        local sections = {}
        for _, section in ipairs(clickable.sections) do
            local function fn(v)
                local given = {table.unpack(targets, 1, #args)}
                given[#args + 1] = v
                return section.fn(table.unpack(given, 1, #args + 1))
            end
            local shown = self:view_panel({name=section.name, fn=fn}, self:person(viewer))
            if shown.error or #shown.parts > 0 then sections[#sections + 1] = shown end
        end
        return sections
    end)
end

-- What's clickable (see Sandbox.new), as a list of {stub, pattern, rule}, sorted by stub,
-- where rule is the rule that defines the first section of its menu, if one does
function Sandbox:clickable_list()
    local list = {}
    for stub, clickable in next, self.clickables do
        local first = clickable.sections[1]
        list[#list + 1] = {stub=stub, pattern=clickable.pattern, rule=first and analysis.rule_of(self, first.fn)}
    end
    table.sort(list, function(a, b) return a.stub < b.stub end)
    return list
end

-- Timers: an action (which rules define) that's done later, once or again and again, with
-- arguments that were given when it was scheduled. Each one is
-- {action=its stub, args, due (the time it's next done), interval (or nil, if it's done
-- once), number (in the order they were scheduled)}. They're part of the game's data.
local MIN_INTERVAL = 60        -- seconds between the times a timer is done, at least
local MAX_TIMER_RUNS = 1000   -- times timers can be done in one alarm entry
local MISSED_AFTER = 600000   -- milliseconds after which a timer that's behind skips ahead

-- A length of time in seconds, as a whole number of milliseconds, or nil if it isn't a
-- length of time that a timer can wait
local function milliseconds(length)
    if type(length) ~= "number" or length ~= length or length < 0 then return nil end
    return math.tointeger(math.floor(length * 1000 + 0.5))
end

-- Schedule an action to be done in `delay` seconds (or, if it's nil, in `interval`
-- seconds), and then every `interval` seconds if that's given. Timers keep their times in
-- milliseconds, like the history.
function Sandbox:schedule(stub, args, delay, interval)
    if delay == nil then delay = interval end
    if not self.now then error("Timers can only be scheduled while the game handles something.", 0) end
    local fn = rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(stub))
    if type(fn) ~= "function" then
        error("Only an action that's defined can be scheduled, and (" .. analysis.event_pattern(self, stub)
            .. ") isn't.", 0)
    end
    local wait = milliseconds(delay)
    if not wait then
        error("How long to wait before a timer goes off has to be a number of seconds, at least 0.", 0)
    end
    if interval ~= nil and (not milliseconds(interval) or interval < MIN_INTERVAL) then
        error("A timer can go off again at most once a minute.", 0)
    end
    self.timer_count = self.timer_count + 1
    self.timers[#self.timers + 1] = {action=stub, args=args, due=self.now + wait,
        interval=interval and milliseconds(interval), number=self.timer_count}
end

-- Cancel every timer that does an action
function Sandbox:cancel(stub)
    for i = #self.timers, 1, -1 do
        if self.timers[i].action == stub then table.remove(self.timers, i) end
    end
end

-- When the next timer is due, or nil if none is scheduled
function Sandbox:next_due()
    local due
    for _, timer in ipairs(self.timers) do
        if not due or timer.due < due then due = timer.due end
    end
    return due
end

-- Do every timer that's due by now, in order of when they're due (and then of when they
-- were scheduled), as if each was done at its own time, which it reads as (now). A timer
-- that goes off again is due its interval later, so one that's a little behind catches
-- up. One that's more than MISSED_AFTER (ten minutes) behind, like after the server was
-- down, is done once, and then it's due its interval after now. Each one does all it does or, if it
-- fails, nothing, like what's done after an event, and the others are still done.
function Sandbox:run_timers()
    local now = self.now
    local ids = self.people.ids
    -- A copy of some data, with people as they are, which shares tables like it
    local function copy(value, copies)
        if type(value) ~= "table" or ids[value] then return value end
        if copies[value] then return copies[value] end
        local result = {}
        copies[value] = result
        for k, v in next, value do result[copy(k, copies)] = copy(v, copies) end
        return result
    end
    for _ = 1, MAX_TIMER_RUNS do
        local next_timer, index
        for i, timer in ipairs(self.timers) do
            if timer.due <= now and (not next_timer or timer.due < next_timer.due
                    or (timer.due == next_timer.due and timer.number < next_timer.number)) then
                next_timer, index = timer, i
            end
        end
        if not next_timer then break end
        local due = next_timer.due
        if next_timer.interval then
            next_timer.due = due + next_timer.interval
            if next_timer.due <= now - MISSED_AFTER then next_timer.due = now + next_timer.interval end
        else
            table.remove(self.timers, index)
        end
        self.now = due
        local fn = rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(next_timer.action))
        local ok, err = pcall(self.atomically, self, function()
            if type(fn) ~= "function" then error("It isn't defined any more.", 0) end
            -- A copy, so what the action does to its arguments isn't done to the next time's
            local args = copy(next_timer.args, {})
            fn(table.unpack(args, 1, args.n))
        end)
        self.now = now
        if not ok then
            if type(err) == "table" and err.limit then error(err, 0) end
            self.effects.print("Doing (" .. analysis.event_pattern(self, next_timer.action) .. ") on time failed: "
                .. describe(err) .. "\n")
        end
    end
end

-- Fails unless the game's data can be saved (see store.serialize_state): $game, and the
-- other variables that rules made at their top level. Something that can't, like a
-- function, couldn't be kept in a checkpoint of the game.
function Sandbox:check_state()
    local ids = self.people.ids
    local function id_of(value) return ids[value] end
    for name, value in next, self.nomsu.environment.RUNTIME_ENV do
        if not self.kernel_globals[name] and type(value) ~= "function" then
            store.check_state(value, id_of, "$" .. Text.from_lua_id(name))
        end
    end
    for _, timer in ipairs(self.timers) do
        store.check_state(timer.args, id_of, "what (" .. analysis.event_pattern(self, timer.action)
            .. ") was scheduled with")
    end
end

-- The rules handle a person's request. Returns whether the rules handled it, and their answer (a plain
-- copy of what (handle $event) returns), or the error. An entry with a profile instead of
-- a request changes the person's profile (the first one is how they come to the game),
-- and the rules don't handle it.
--
-- The rules handle it in a transaction (see vendor/lua/CHANGES-FROM-LUA.md): if they
-- fail, the sandbox is as it was before, as if the request was never made, and panels
-- aren't worked out again. That undoes what the effects did to anything outside the
-- sandbox that's made of Lua values too, like the messages they collected. For what has
-- to get out of a failed entry (like what the code printed), effects.failed() is called
-- before it's undone, and what that returns (which has to be new, or it's undone as
-- well) is returned third. What the tries found, if it worked, is self.handled_tries, and
-- what the checks that rules work the same after a restart found is self.handled_checks.
local FAILED = {}
function Sandbox:handle(entry, effects)
    if entry.profile then
        if not self.people.profiles[entry.person] then
            self.viewers[#self.viewers + 1] = entry.person
            table.sort(self.viewers)
        end
        self.people.profiles[entry.person] = entry.profile
        return true
    end
    local runtime = self.nomsu.environment.RUNTIME_ENV
    -- The rules can read the messages that were posted before the entry, which it keeps
    -- (see Sandbox:message)
    self.last_message = entry.last_message or 0
    if not entry.alarm then
        runtime.event = {person=self:person(entry.person), request=self:from_plain(entry.request)}
    end
    -- The rules read this as (now), for as long as the entry is handled: it's the only
    -- time they can tell, so replaying the entry gives them the same one
    self.now = entry.time
    local ok, result = pcall(self.transaction, self, function()
        local ran, answer = self:run(entry.alarm and "RUN TIMERS" or "return (handle $event)", effects)
        if ran then
            -- What the request did is undone if the game's data can't be saved after it
            local savable, problem = pcall(self.check_state, self)
            if not savable then ran, answer = false, "The game's data can't be saved after this: " .. problem end
        end
        if not ran then error({FAILED, answer, effects and effects.failed and effects.failed()}, 0) end
        self.handled_tries, self.handled_checks = self.tried, self.checked
        return answer
    end)
    local salvaged
    if not ok then
        -- Anything else is an error of the kernel's own, which is undone the same way
        if type(result) == "table" and result[1] == FAILED then result, salvaged = result[2], result[3] end
    end
    runtime.event = nil
    self.now, self.last_message = nil, nil
    return ok, result, salvaged
end

-- Replays the entries of the history at these indices, in order. Returns the errors that
-- happened, as {entry=number, err=error}
function Sandbox:replay(history, indices)
    local errors = {}
    for _, i in ipairs(indices) do
        local entry = history[i]
        -- An entry that failed did nothing (see Sandbox:handle), so there's nothing to
        -- replay, and what its tries found wasn't kept
        if not entry.failed then
            -- An entry that can't be handled at all (like one from an older version of the
            -- game) is one of the errors, rather than stopping the replay
            local handled, ok, err = pcall(self.handle, self, entry, replaying(entry))
            if not handled then ok, err = false, ok end
            if not ok then errors[#errors + 1] = {entry=i, err=err} end
        end
    end
    return errors
end

-- For the game, and the trials of code in copies of it
Sandbox.SILENT, Sandbox.LIVE_LIMITS, Sandbox.MAX_FIELD = SILENT, LIVE_LIMITS, MAX_FIELD
Sandbox.short, Sandbox.describe = short, describe
Sandbox.KERNEL = kernel

return Sandbox
