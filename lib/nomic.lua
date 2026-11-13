-- A game of Nomic, played with Nomsu.
--
-- Almost everything about the game is defined by its rules, which are Nomsu code that
-- players can change. This file is only a small kernel, which gives the rules a few
-- things that can't be done in a sandbox:
--   (print $text)          Show some text to whoever is watching this sandbox: the player
--                          whose code is running, or the server's log if it's the game's
--                          sandbox.
--   (send to $recipient $message)
--                          Send a message from the game to one player, by name.
--   (send to $recipient $message from $player)
--   (privately send to $recipient $message from $player)
--                          Send a player's chat message (table talk) to one player,
--                          which shows as said by $player. Sent privately, it's just to
--                          them, and $player sees it too.
--   (send $request)        Send a request (plain data) to the game, and return its answer.
--                          (The game's sandbox ignores what it sends.)
--   (enact $code)          Run some code (as text) in this sandbox.
--   (try enacting $code)   Try running some code in a copy of the game, and return the
--                          problem with it (or nil if there isn't one).
--   propose: ...           Turn the code in the block into text, and pass it to
--                          (submit proposal $code).
--   secret: ...            Run the code in the block, which other players don't see:
--                          they see the code with the block left out, and nothing it
--                          prints, or the problem if it fails.
--   when $player says (...action...): ...
--   when $player asks for (...action...): ...
--                          Define (...action...), which sends a request to the
--                          game and returns what the body returns for it, pass
--                          what to do about that request to (set the handler
--                          for $type to $handler), and let players use
--                          (...action...). Actions defined with (asks for) are
--                          questions, which the list of actions marks as such.
--                          With "secretly" after the action, like
--                          (when $player says (tell $who $what) secretly: ...), it's
--                          always secret where players use it, like in a secret block,
--                          and other players don't see it at all: the statement that
--                          uses it is left out of the code they see, and if that's all
--                          the code, they see nothing of it.
--   show panel $name to $viewer: ...
--                          Define a panel, which every player who has joined sees, and
--                          which shows what the body returns for them: nil hides it, or
--                          it's a part, or a list of parts, each of which is one of
--                          {.text = $text}, {.code = $code},
--                          {.table = {.columns = {...}, .rows = {{...}, ...}}}, and
--                          {.buttons = {{.label = $label, .run = $code}, ...}}, where
--                          a button runs code as if the player typed it (or with .fill
--                          instead of .run, puts it in their editor). Defining a panel
--                          with the name of one replaces it, in its place.
--   (remove panel $name)   Stop showing a panel.
--   (handle $event)        Do what the handler for $event.request says, with
--                          $event.player and the request's arguments. Rules can redefine
--                          this to change how every request is handled.
--                          (This and propose are syntax, which sandboxed code can't
--                          define.)
--
-- The game has a persistent sandbox, which runs everything that happens in the game,
-- once. Code that a player submits runs in a sandbox of their own, which has none of the
-- game in it: only Nomsu, (print $text), propose, and the actions that
-- (when $player says ...) rules define, which send requests. The game handles each
-- request with (handle $event) when it's sent, and the action returns what that returns
-- (as plain data), like a score. That is the only way to affect the game, or to learn
-- about it (other than its rules, which are public). What a player sends that isn't code
-- (see Sandbox:is_code), like "nice proposal!", is table talk, which the game handles as
-- a request to (say $message).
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
local LuaCode = require("code_obj").LuaCode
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
local MAX_RECENT = 100        -- announcements shown to players when they connect
local MAX_MESSAGES = 64 * 1024 -- bytes of messages that handling one request can send
local MAX_PANEL = 16 * 1024   -- bytes of what one panel shows to one player
local CHAT = "say"            -- the type of request that table talk is sent as, like (say $message)
local REPLAYED_LIMITS = {instructions=1e6, memory=256 * 1024}
local LIVE_LIMITS = {instructions=1e6, memory=256 * 1024, seconds=1}

-- The kernel's syntax. Players' sandboxes have only the first part.
local player_kernel = [[
#!/usr/bin/env nomsu -V8.0.0
(print (*extra arguments*)) means:
    say (*extra arguments*)
(propose $code) compiles to:
    $statements = ($code if ($code.type == "Block") else {$code})
    $text = (("\($ as nomsu)" for $ in $statements) joined with "\n")
    return (Lua "submit_proposal(\($text, as lua))")
(@ $name) compiles to:
    unless (($name.type == "Action") and ((#$name) == 1) and ($name.1 is text)):
        at $name fail ("
            Compile error: "@" needs a player's name after it.
            Hint: Write it like: @alice
        ")
    $text = ("Text" tree from $name.source with $name.1)
    return (\(player named \$text) as lua)
(secret $body) compiles to:
    $lua = ($body as lua)
    $lua.is_scope = (yes)
    return Lua ("
        SECRET(1)
        do
            \$lua
        end -- secret
        SECRET(-1)
    ")
]]
local kernel = player_kernel .. [[
(send to $recipient $message) means:
    SEND MESSAGE $recipient "\$message"
(send to $recipient $message from $player) means:
    SEND MESSAGE $recipient "\$message" $player
(privately send to $recipient $message from $player) means:
    SEND MESSAGE $recipient "\$message" $player $recipient
    if ($player != $recipient):
        SEND MESSAGE $player "\$message" $player $recipient
(show panel $name to $viewer $body) compiles to:
    return (Lua "PANEL(\($name as lua expr), \(\($viewer -> \$body) as lua))")
(remove panel $name) means:
    REMOVE PANEL $name
{
    when $player says $pattern $body,
    when $player asks for $pattern $body,
    when $player says $pattern secretly $body,
    when $player asks for $pattern secretly $body,
} all compile to:
    lua> ("
        local stub = \$pattern:get_stub()
        local \$params = {\$player, unpack(\$pattern:get_args())}
        local names = {}
        for i, arg in ipairs(\$pattern:get_args()) do
            names[i] = \(nomsu environment):compile(arg):text()
        end
        local names_text = table.concat(names, ", ")
        local how = \(this tree):get_stub()
        local asks = how == "when 1 asks for" or how == "when 1 asks for 2 secretly"
        local secret = how == "when 1 says 2 secretly" or how == "when 1 asks for 2 secretly"
        return LuaCode(stub:as_lua_id(), " = function(", names_text, ") send({type=",
            stub:as_lua(), ", args={n=", tostring(#names), ", ", names_text, "}}) end;\\n",
            "set_the_handler_for_1_to(", stub:as_lua(), ", ",
            \(\(\$params -> \$body) as lua), ");\\n",
            "PLAYER_ACTION(", stub:as_lua(), ", ", stub:as_lua_id(), ", ", tostring(asks), ", ",
            tostring(secret), ");")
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
--            sends to players: from is the player who said it, for chat, or nil if it's
--            from the game, and private is the player that chat is just to, if it is
--            (the recipient, or who the recipient said it to)
--   send: fn(request), called with the requests that the code sends, returns the answer
--   try: fn(code), returns the problem with some code, or nil
local function ignore() end

-- The whole of an error, for the server's log, which (unlike what players see) keeps the
-- code where it happened
local function describe(err)
    if type(err) == "table" and err.limit then return "went over the " .. tostring(err.limit) .. " limit" end
    return tostring(err)
end

local SILENT = {print=ignore, message=ignore, send=ignore, try=function()
    error("A copy of the game can't try enacting anything.", 0)
end}

-- What panels can do while they're worked out: nothing but look at the game
local VIEWING = {print=ignore, message=ignore, send=ignore, try=function()
    error("A panel can't try enacting anything.", 0)
end}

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

-- Make a sandbox with the kernel's functions and the starting rules
function Sandbox.new()
    -- rule_numbers: which rule some code that was run is, by its text
    -- player_actions: the actions that players can use, by stub, as the functions that
    --                 (when $player says ...) defined here
    -- questions: which of those (when $player asks for ...) defined, by stub
    -- secrets: which of those were defined (... secretly), by stub
    -- panels: what (show panel ...) defined, as a list of {name, fn}, in the order they
    --         were first defined
    -- viewers: who has joined, sorted, which this sandbox's history says (not who's online)
    -- views: what each viewer sees, worked out after each entry (see Sandbox:view)
    local self = setmetatable({rules={table.unpack(initial_rules)}, rule_numbers={}, player_actions={},
        questions={}, secrets={}, secret_rules={}, origins={}, effects=SILENT, panels={}, viewers={}, views={}}, Sandbox)
    -- What to do about each type of request, which (when $player says ...) rules set
    local handlers = {}
    self.nomsu = nomsu.Runtime{
        print=function(text) self.effects.print(text) end,
        environment={
            send=function(request) self.effects.send(request) end,
            SEND_MESSAGE=function(recipient, text, from, private)
                if private ~= nil and type(private) ~= "string" then
                    error("Messages can only be private to a player's name, not " .. type(private) .. ".", 0)
                end
                if type(recipient) ~= "string" then
                    error("Messages can only be sent to a player's name, not " .. type(recipient) .. ".", 0)
                end
                if from ~= nil and type(from) ~= "string" then
                    error("Messages can only be from a player's name, not " .. type(from) .. ".", 0)
                end
                self.effects.message(recipient, tostring(text), from, from and private or nil)
            end,
            enact=function(code) self:enact(code) end,
            try_enacting=function(code) return self:try_enacting(code) end,
            PLAYER_ACTION=function(stub, fn, asks, secret)
                if type(stub) ~= "string" or type(fn) ~= "function" then
                    error("A player's action needs a stub and a function.", 0)
                end
                self.player_actions[stub] = fn
                self.questions[stub] = asks or nil
                self.secrets[stub] = secret or nil
            end,
            -- Secret blocks only matter where players run code
            SECRET=ignore,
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
                    self.effects.message(event.player, "Nothing handles \"" .. kind .. "\" requests.")
                    return
                end
                local args = type(request.args) == "table" and request.args or {}
                return handler(event.player, table.unpack(args, 1, args.n or #args))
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

-- A sandbox for a player's code, with Nomsu (except for defining actions), the first
-- part of the kernel, and the
-- actions that players can use in the game's sandbox. Those send the same requests as
-- they do there, but nothing else of the game is here. origins maps each of them to the
-- function in the game's sandbox that it stands for. secret is how many secret blocks
-- and secret actions the code is in (see Sandbox:redact), and secret_rules are the
-- compile rules that make secret actions secret.
function Sandbox.for_player(game)
    local self = setmetatable({rules={}, rule_numbers={}, player_actions={}, questions=game.questions,
        secrets=game.secrets, secret_rules={}, origins={}, game=game, effects=SILENT, secret=0}, Sandbox)
    local function secret(n) self.secret = math.max(0, self.secret + n) end
    self.nomsu = nomsu.Runtime{
        print=function(text) self.effects.print(text) end,
        environment={SECRET=secret, SECRET_CALL=function(fn)
            secret(1)
            local results = table.pack(fn())
            secret(-1)
            return table.unpack(results, 1, results.n)
        end},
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
        -- A secret action's arguments are secret too, so where it's used, it's worked
        -- out in a secret, like SECRET_CALL(function() return tell(...) end)
        if game.secrets[stub] then
            local id = Text.as_lua_id(stub)
            local compile_rule = function(compiler, tree, ...)
                local lua = LuaCode:from(tree.source, "SECRET_CALL(function() return ", id, "(")
                for i, arg in ipairs({...}) do
                    if i > 1 then lua:add(", ") end
                    lua:add(compiler:compile(arg))
                end
                lua:add(") end)")
                return lua
            end
            rules[stub] = compile_rule
            self.secret_rules[compile_rule] = true
        end
        runtime[Text.as_lua_id(stub)] = action
        self.origins[action] = fn
    end
    return self
end

-- How an action that's defined by some function is used, like "greet $who nicely", from
-- its stub ("greet 1 nicely") and the names of the function's parameters. Compile rules
-- get two other arguments before the action's.
local function action_pattern(stub, fn, skip)
    local names, info = {}, debug.getinfo(fn, "u")
    for i = skip + 1, info.nparams do
        local name = Text.from_lua_id(debug.getlocal(fn, i))
        names[#names + 1] = string.find(name, " ") and "$(" .. name .. ")" or "$" .. name
    end
    if info.isvararg then names[#names + 1] = "$..." end
    -- A stub leaves out the arguments at the end, so they go after its last word
    local used = 0
    local pattern = string.gsub(stub, "%f[%w]%d+%f[%W]", function(n)
        used = math.max(used, tonumber(n))
        return names[tonumber(n)] or "$"
    end)
    for i = used + 1, #names do pattern = pattern .. " " .. names[i] end
    -- Stubs have spaces around apostrophes, like "isn ' t", which aren't typed
    return (string.gsub(pattern, " ' ", "'"))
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

-- What other players see of some code: the code with each secret block left out, like
-- "secret: ...redacted...", and each statement that uses a secret action left out
-- entirely (or the statement around it, if it's the only one in its block). Returns nil
-- if there's nothing to see, or if the code can't be parsed (even in part), since then
-- what's secret isn't known, and whether anything was left out.
local REDACTED = "...redacted..."
function Sandbox:redact(code)
    local ok, tree = pcall(self.nomsu.environment._1_parsed, code)
    if not ok or not tree then return nil end
    -- What to replace, as {start, stop, text} (stop is just past the end)
    local cuts = {}
    local unparsed = false
    -- statement is the one that t is in, which is left out if t uses a secret action
    local function walk(t, hidden, statement)
        if type(t) ~= "table" then return end
        if t.type == "Error" then unparsed = true end
        if not hidden and t.type == "Action" and self.secrets[t:get_stub()] then
            hidden = true
            local start, stop = statement.source.start, statement.source.stop
            -- The statement's line goes too
            local before = string.match(string.sub(code, 1, start - 1), "\n[ \t]*$")
            if before then start = start - #before
            else stop = stop + #string.match(string.sub(code, stop), "^[ \t]*\n?") end
            cuts[#cuts + 1] = {start, stop, ""}
        elseif not hidden and t.type == "Action" and t:get_stub() == "secret" then
            hidden = true
            -- Everything from the first argument (and its parenthesis) to the end. A
            -- block's source starts with its ":".
            for _, arg in ipairs(t) do
                if type(arg) == "table" then
                    local start = arg.source.start
                    if string.sub(code, start - 1, start - 1) == "(" then start = start - 1 end
                    local colon = string.sub(code, start, start) == ":" and ": " or ""
                    cuts[#cuts + 1] = {start, t.source.stop, colon .. REDACTED}
                    break
                end
            end
        end
        local statements = t.type == "File" or t.type == "Block"
        for _, child in ipairs(t) do
            walk(child, hidden, (statements and (#t > 1 or not statement)) and child or statement)
        end
    end
    local whole = tree.type ~= "File" and tree.type ~= "Block"
    walk(tree, false, whole and tree or nil)
    if unparsed then return nil end
    -- A statement that's left out can have a secret block in it
    table.sort(cuts, function(a, b) return a[1] < b[1] or (a[1] == b[1] and a[2] > b[2]) end)
    local parts, pos = {}, 1
    for _, cut in ipairs(cuts) do
        if cut[1] >= pos then
            parts[#parts + 1] = string.sub(code, pos, cut[1] - 1)
            parts[#parts + 1] = cut[3]
            pos = cut[2]
        elseif cut[2] > pos then
            pos = cut[2]
        end
    end
    parts[#parts + 1] = string.sub(code, pos)
    local shared = string.match(table.concat(parts), "^%s*(.-)%s*$")
    if shared == "" then return nil, true end
    return shared, #cuts > 0
end

-- The number of the rule that defines a function, if one does. Nomsu keeps the code that
-- it ran from each chunk, which is named like "<anonymous file #3>", and functions know
-- which chunk they're from.
function Sandbox:rule_of(fn)
    local chunk = string.match(debug.getinfo(fn, "S").source, "^@(.-)%[")
    return chunk and self.rule_numbers[self.nomsu.environment.SOURCES[chunk]]
end

-- The actions that can be used in this sandbox, sorted, as {pattern=text, game=boolean,
-- rule=number, asks=boolean}, where pattern is how the action is used, like "greet $who
-- nicely", game is whether the kernel or the rules define it (otherwise it's part of
-- Nomsu), rule is the number of the rule that defines it, if one does, and asks is
-- whether it's a question that (when $player asks for ...) defined.
function Sandbox:actions()
    local env, found, seen = self.nomsu.environment, {}, {}
    local function add(stub, fn, skip)
        if type(stub) ~= "string" or type(fn) ~= "function" or stub == "" or string.match(stub, "^[%u_ ]+$")
                or self.secret_rules[fn] then
            return
        end
        -- A player's action is described by the function it stands for in the game
        local origin = self.origins[fn]
        local pattern = action_pattern(stub, origin or fn, skip)
        if seen[pattern] then return end
        seen[pattern] = true
        local rule = origin and self.game:rule_of(origin) or self:rule_of(fn)
        found[#found + 1] = {pattern=pattern, game=origin ~= nil or is_the_games(fn), rule=rule,
            asks=self.questions[stub]}
    end
    for name, fn in pairs(env.RUNTIME_ENV) do
        if type(name) == "string" then add(Text.from_lua_id(name), fn, 0) end
    end
    for stub, rule in pairs(env.COMPILE_RULES) do add(stub, rule, 2) end
    table.sort(found, function(a, b) return a.pattern < b.pattern end)
    return found
end

-- The actions that defining ones define, like (greeting) in ((greeting) means "hi"), by
-- the stubs of those
local DEFINERS = {["1 means"]=true, ["1 all mean"]=true, ["1 compiles to"]=true, ["1 parses as"]=true,
    ["when 1 says"]=true, ["when 1 asks for"]=true, ["when 1 says 2 secretly"]=true,
    ["when 1 asks for 2 secretly"]=true}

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
-- DEFINERS) or a panel's, at the top level of the code, and it's replaced when
-- everything it defines is. Empty if the code can't be parsed.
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
    -- What each statement defines, as keys like "action greet 1", "player action approve"
    -- and "panel Scoreboard", with the rule that defines it now,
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

function Sandbox:enact(code)
    if self.viewing then error("A panel can't enact anything.", 0) end
    local ok, err = self.nomsu:run(code)
    if not ok then error(err, 0) end
    local number = #self.rules + 1
    self.rules[number] = "### Rule " .. number .. ": enacted during the game\n" .. code
    self.rule_numbers[code] = number
end

function Sandbox:try_enacting(code)
    self.tries = self.tries + 1
    if self.tries > MAX_TRIES then error("That's too many tries at enacting.", 0) end
    return self.effects.try(code)
end

function Sandbox:run(code, effects)
    self.effects, self.tries = effects, 0
    local ok, a, b = pcall(self.nomsu.run, self.nomsu, code)
    if not ok then return false, a end
    return a, b
end

-- What one panel shows one player: {name, parts}, where parts is a list (empty if the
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
        for _, panel in ipairs(panels) do view[#view + 1] = self:view_panel(panel, viewer) end
        self.views[viewer] = view
    end
end

-- The rules handle a player's request, and then panels are worked out for everyone who
-- has joined (including the player, if that's what this was). Returns whether the rules
-- handled it, and their answer (a plain copy of what (handle $event) returns, which a
-- sealed runtime's run makes), or the error.
function Sandbox:handle(entry, effects)
    local runtime = self.nomsu.environment.RUNTIME_ENV
    runtime.event = {player=entry.player, request=nomsu.plain_copy(entry.request)}
    local ok, result = self:run("return (handle $event)", effects)
    runtime.event = nil
    local request = entry.request
    if type(request) == "table" and request.type == "join the game" and not self.views[entry.player] then
        self.views[entry.player] = {}
        self.viewers[#self.viewers + 1] = entry.player
        table.sort(self.viewers)
    end
    self:view()
    return ok, result
end

-- Returns the errors that happened, as {entry=number, err=error}
function Sandbox:replay(history)
    local errors = {}
    for i, entry in ipairs(history) do
        local ok, err = self:handle(entry, replaying(entry))
        if not ok then errors[#errors + 1] = {entry=i, err=err} end
    end
    return errors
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
-- if there isn't one), and whether the problem is that it couldn't be compiled.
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
                local ok, err = sandbox:run(code, SILENT)
                if not ok then
                    local problem, uncompiled = short(err)
                    result = {problem, uncompiled == true, describe(err)}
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
    local request = entry.request
    if type(request) == "table" and request.type == "join the game" then self.joined[entry.player] = true end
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
--         player, as {to, text, from, private, seq, time}: from and private are as the
--         effects above get them, seq is its entry's position in the history, and time
--         is when that happened (os.time(), or nil in older games). The announcements in
--         self.recent are the same, with a recipient as `to`, or nil if they're for everyone.
--   record: fn(entry), called with each new entry, which must be saved to replay later
--   rules_changed: fn(rules), called with the list of rules when one is enacted
--   panels_changed: fn(player, panels), optional, called with what a player sees (see
--                   Game:panels) when it changes
--   log: fn(text), optional, called with the whole of each error, to help debug it, and
--        with what the game's sandbox prints
function Game.new(opts)
    local self = setmetatable({}, Game)
    self.history, self.recent, self.joined = {}, {}, {}
    self.tell, self.record, self.rules_changed = opts.tell, opts.record, opts.rules_changed
    self.panels_changed, self.log = opts.panels_changed or ignore, opts.log or ignore
    -- What each player was last shown, serialized, to tell when it changes
    self.shown = {}
    for _, entry in ipairs(opts.entries or {}) do self:note(entry) end
    self.sandbox = Sandbox.new()
    for _, failed in ipairs(self.sandbox:replay(self.history)) do
        self.log("replaying entry " .. failed.entry .. " failed: " .. describe(failed.err))
    end
    return self
end

-- The game handles a request. Returns whether it did, and its answer or the problem
-- (as text), and whether some code that the rules tried enacting couldn't be compiled.
-- Handling it is the game's work, so if some player's code is running, it doesn't count
-- against that code's limits (and the game's sandbox gets its own).
function Game:answer(player, request)
    local ok, text = pcall(store.serialize, request)
    if not ok or #text > MAX_REQUEST then
        return false, "That request can't be sent: " .. (ok and "it's too big" or text), false
    end
    return Limits.run_unlimited(function()
        local printed, said, said_size = Buffer.new(), nil, 0
        local recorded, uncompiled = {}, false
        local entry = {player=player, request=request, recorded=recorded, time=os.time()}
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
        if output ~= "" then self.log("the game printed, handling " .. player .. "'s request: " .. output) end
        if #self.sandbox.rules ~= rule_count then self.rules_changed(self.sandbox.rules) end
        self:show_panels()
        if not run_ok then
            local kind = type(request) == "table" and tostring(request.type) or type(request)
            self.log("the game failed to handle " .. player .. "'s \"" .. kind .. "\" request: " .. describe(result))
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
function Game:handle(player, request, reply)
    local ok, problem, uncompiled = self:answer(player, request)
    if not ok then reply(problem, "error") end
    return uncompiled
end

-- Tell each player whose panels changed what they see now. Each panel was serialized
-- when it was worked out, so the whole view can be too.
function Game:show_panels()
    for player, view in pairs(self.sandbox.views) do
        local ok, text = pcall(store.serialize, view)
        if ok and text ~= self.shown[player] then
            self.shown[player] = text
            self.panels_changed(player, view)
        end
    end
end

-- What a player sees: the panels, in order, as a list of {name, parts} (where parts is a
-- list of tables like {text=...}, and is empty if the panel is hidden), or {name, error}
-- if working out the panel failed
function Game:panels(player)
    return self.sandbox.views[player] or {}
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

-- The actions that players can use (see Sandbox:actions)
function Game:actions()
    return Sandbox.for_player(self.sandbox):actions()
end

-- The actions that the rules can use, like ones in a proposal (see Sandbox:actions)
function Game:rule_actions()
    return self.sandbox:actions()
end

-- The names of everyone who has joined the game, in alphabetical order
function Game:players()
    local names = {}
    for name in pairs(self.joined) do names[#names + 1] = name end
    table.sort(names)
    return names
end

-- A player joins the game, if they haven't already
function Game:join(player, reply)
    if self.joined[player] then return end
    self:handle(player, {type="join the game", args={}}, reply)
end

-- A player submits some code, which runs in a sandbox of their own (see
-- Sandbox.for_player) and reports back with reply(text, kind, shared), where shared is
-- what other players see of it (nil if they don't see it). The game handles each
-- request that the code sends when it's sent, and the code gets the answer, or fails
-- with the problem. Returns whether the code, or code that the game tried enacting for
-- it (like a proposal), couldn't be compiled, so the player can fix it.
-- If what they submit isn't code (see Sandbox:is_code), it's table talk, which the game
-- handles like (say $message), so players don't have to quote what they say. Code is
-- shown back to them first, with reply(code, "input", shared), and other players see it
-- with what's secret left out (see Sandbox:redact), and what it printed outside of
-- secrets. If it fails in a secret, or it has secrets and couldn't be compiled (which
-- could say what's in them), they don't see the problem.
function Game:submit(player, code, reply)
    local sandbox = Sandbox.for_player(self.sandbox)
    if not sandbox:is_code(code) then
        return self:handle(player, {type=CHAT, args={n=1, string.match(code, "^%s*(.-)%s*$")}}, reply)
    end
    local shared, has_secrets = sandbox:redact(code)
    reply(code, "input", shared)
    local buf, public = Buffer.new(), Buffer.new()
    local requests, uncompiled = 0, false
    local ok, err = sandbox:run(code, {
        print=function(text)
            buf:write(text)
            if sandbox.secret == 0 then public:write(text) end
        end,
        send=function(request)
            if requests >= MAX_REQUESTS then error("That's too many requests at once.", 0) end
            requests = requests + 1
            local answered, result, request_uncompiled = self:answer(player, nomsu.plain_copy(request))
            uncompiled = uncompiled or request_uncompiled
            if not answered then error(result, 0) end
            return result
        end,
    })
    local output, public_output = buf:flush(), public:flush()
    if output ~= "" then reply(output, "result", shared and public_output ~= "" and public_output or nil) end
    if not ok then
        self.log(player .. "'s code failed: " .. describe(err))
        local problem, problem_uncompiled = short(err)
        uncompiled = uncompiled or problem_uncompiled
        local secret = sandbox.secret > 0 or (has_secrets and problem_uncompiled)
        reply(problem, "error", shared and not secret and problem or nil)
    end
    return uncompiled
end

return Game
