-- The game's sandbox, where the game's rules run as Nomsu code. The sandboxes that people's
-- code runs in are built on this sandbox (see player_sandbox.lua).
--
-- The rules define almost everything about the game. The rules are Nomsu code that players
-- can change. The kernel gives the rules a few powers that sandboxed code doesn't have
-- otherwise. KERNEL.md lists those powers. The kernel is player_kernel.nom followed by
-- kernel.nom, and people's sandboxes have only player_kernel.nom. The kernel uses the
-- functions that Sandbox.new gives it.
require("nomsu_install")
local nomsu = require("nomsu")
local Text = require("text")
local store = require("store")
local analysis = require("rule_analysis")
local Limits = require("nomsu_limits")
local code_obj = require("code_obj")
local events = require("events")
local references = require("references")
local errors = require("errors")
local syntax = require("kernel_syntax")
local views = require("views")
local timers = require("timers")
local hmac = require("openssl.hmac")
local short, describe = errors.short, errors.describe
local NomsuCode, LuaCode, Source = code_obj.NomsuCode, code_obj.LuaCode, code_obj.Source

local MAX_TRIES = 2           -- the most uses of (try enacting) in one run (see Sandbox:try_enacting)
local MAX_PANEL = 16 * 1024   -- the most bytes in one panel's contents for one person
local MAX_COPY = 1e6          -- the most values in one copy of a value that leaves a sandbox
local MAX_FIELD = 1024        -- the most bytes in a person's ID or in one field of a profile
local SUMMARY_LENGTH = 48     -- the most characters in a summary of code for a title
local MESSAGE_COST = 100      -- the instructions that reading one message costs (see Sandbox:message)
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

-- The starting rules in the order of their numbers. Each starting rule has its own file,
-- like rules/01-announcements.nom, in the directory above this file's directory. Rules run
-- in order. So a later rule, like a rule that a proposal adds, can redefine anything that
-- an earlier rule defined.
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

-- Sandboxed code can reach the outside world only through its effects. Each run gets a
-- table of effects:
--   print: fn(text). The sandbox calls `print` with the text that the code prints.
--   message: fn(recipient, text, from, private, parts, thread). The sandbox calls
--            `message` once for each recipient of each message that the code posts.
--            `recipient` and `from` are IDs. `from` is the speaker of a chat message. It's
--            nil for a message from the game. `private` is whether a chat message is only
--            for some people. `parts` is the widgets of a view. `parts` is non-nil only
--            for messages from the game that are views. When one message goes to many
--            people, every recipient gets the same `parts` table. `thread` is the
--            message's thread, like "(Thread 3)", or nil for the general chat.
--   mark: fn(mark). The sandbox calls `mark` with each change that the code makes to a
--         posted message. The mark format is {message, kind, value} (see the marks table
--         in chat.lua).
--   send: fn(request). The sandbox calls `send` with each request that the code sends.
--         `send` returns the answer.
--   try: fn(code, n). `try` returns the problem with the code for the run's nth try, or
--        nil if there's no problem. The entry records each try's result for replays.
--   checked: fn(n). This effect is optional. A restart check tests that the rules would
--            define the same things after a restart (see Sandbox:enact). `checked`
--            returns the result of the run's nth restart check, as the entry recorded it.
--            The result is the problem, or false if there was no problem. `checked`
--            returns nil if the entry didn't record a result. Then the sandbox runs the
--            check.
local function ignore() end

-- Effects that do nothing. The `try` effect fails with the error `why`.
local function inert(why)
    return {print=ignore, message=ignore, mark=ignore, send=ignore, try=function() error(why, 0) end}
end
local SILENT = inert("Code that's being tried can't try enacting anything.")
-- The effects of a panel while the game computes it. A panel can only look at the game.
local VIEWING = inert("A panel can't try enacting anything.")

-- The effects for a replay of an entry from the game's history. A replay gives the same
-- results as the first run.
local function replaying(entry)
    return {print=ignore, message=ignore, mark=ignore, send=ignore,
        try=function(_, n) return entry.recorded[n] or nil end,
        checked=function(n) return entry.checked and entry.checked[n] end}
end

local Sandbox = {}
Sandbox.__index = Sandbox

-- The people of a game. All of the game's sandboxes share this table. The fields are:
--   ids: each person's ID, by the person
--   objects: each person, by the person's ID
-- A person's fields come from their profile, like their username. profile_of(id) gives
-- the profile of the person with an ID, or nil (see Game:set_profile).
local function new_people(profile_of)
    -- `ids` and `objects` are weak tables. So people whom nothing refers to don't pile up,
    -- like people that someone's code makes up. A person who is made again is a new object,
    -- but no code can tell the new object from the old one.
    local people = {ids=setmetatable({}, {__mode="k"}), objects=setmetatable({}, {__mode="v"})}
    people.meta = {
        __index=function(person, key)
            local id = people.ids[person]
            if key == "id" then return id end
            local profile = profile_of(id)
            return profile and profile[key]
        end,
        __newindex=function() error("People can't be changed.", 2) end,
        __tostring=function(person) return references.person(people.ids[person]) end,
        __lt=function(a, b) return people.ids[a] < people.ids[b] end,
        __metatable=false,
    }
    return people
end

-- Whether a value can be a person's ID. An ID has to fit in quotes (see references.lua).
local function is_id(id)
    return type(id) == "string" and id ~= "" and #id <= MAX_FIELD and references.is_quotable(id)
end

-- The person with an ID. Each ID always gives the same object.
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

-- The chat message with a number, or nil if the rules can't read that message now. Each
-- number always gives the same object. The rules can read the messages that were posted
-- before the entry that the sandbox is handling (see Sandbox:handle). While the game
-- computes a panel or a menu, the rules can read the messages that were posted before
-- then. So a replay of an entry reads the same messages. Messages never change, so the
-- rules always read the same contents. The game sets find_message(id), and the game's
-- sandbox uses find_message to find a message. The row format is {id, seq, time, text,
-- from, private} (see Chat:message).
--
-- Reading a message costs MESSAGE_COST instructions against the limits of the code that
-- reads it. Nothing else in this function counts against the limits. The rest of the work
-- depends on whether Lua still keeps the message from an earlier read, and that depends on
-- when Lua collects garbage. So a replay counts the same instructions.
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

-- A copy of a value that's leaving a sandbox. The copy has each person as their reference
-- text and each message as its reference text. This function fails if the value isn't plain
-- data.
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
        if count.n > MAX_COPY then error("That value is too big to send.", 0) end
        copy[self:plain(k, seen, count)] = self:plain(v, seen, count)
    end
    seen[value] = nil
    return copy
end

-- A copy of plain data that's coming into a sandbox. The copy has each person's reference
-- text as the person.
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

-- A time from the history in seconds, as the rules see it. The history's times are in
-- milliseconds since 1970.
local function seconds(ms)
    if math.type(ms) == "integer" and ms % 1000 == 0 then return ms // 1000 end
    return ms / 1000
end

-- The instructions that a query of the events costs against the limits of the code that
-- runs the query. QUERY_COST is the cost of each query. VISIT_COST is the cost of each
-- event that (for each time ...) visits. SQLite does the work, and Nomsu can't count
-- SQLite's work.
local QUERY_COST = 1000
local VISIT_COST = 100

-- The error that carries a hypothetical's result out of the hypothetical's transaction (see
-- HYPOTHETICALLY)
local SUPPOSED = {}

-- The item with a name in a list of {name, fn}, like the panels, and its index
local function named(list, name)
    for i, item in ipairs(list) do
        if item.name == name then return item, i end
    end
end

-- Define an item with a name in a list of {name, fn}. If an item already has the name, the
-- new function replaces the old one in the same place. Otherwise, the new item goes at the
-- end.
local function define_named(list, name, fn)
    local item = named(list, name)
    if item then
        item.fn = fn
    else
        list[#list + 1] = {name=name, fn=fn}
    end
end

-- Remove the item with a name from a list of {name, fn}, if an item has the name
local function remove_named(list, name)
    local _, i = named(list, name)
    if i then table.remove(list, i) end
end

-- The Lua code that Sandbox.new compiled, shared by every sandbox in this process. Each
-- node is the code that Sandbox.new ran after the code of the node's parent. The node
-- format is {children, lua, filename, start, stop, clickables, map}. `children` has the
-- next nodes, by the stubs of the clickable calls and then the text of the Nomsu code.
-- Buttons compile differently for clickable calls (see views.button_lua). `lua` is the
-- compiled code without the line that names the file. The compiled code names `filename`
-- in its errors' locations, so the sandbox puts the new code's file name in its place.
-- `start` and `stop` are the compiled code's source positions. `clickables` has the
-- {stub, pattern} of each call that compiling the code made clickable. `map` is the
-- code's source map, or nil until a sandbox uses the node again. The tree is emptied when
-- it has MAX_COMPILED nodes.
local MAX_COMPILED = 1000
local compiled, compiled_count = {children={}}, 0

-- Wrap Nomsu's run(env, code) so that Nomsu code compiles with a budget of its own, a copy
-- of the run's limits. So the run's instruction count is the same when the compiled code
-- comes from the cache (I1). While `self.compiling` is set, the compiled code comes from
-- the cache when the cache has it. `self.compiling` is the node of the code that ran last.
-- The cache relies on Sandbox.new running the same code in the same order every time. Then
-- the code that ran before and the clickable calls decide how the next code compiles. CLICKABLE_CALL adds the
-- calls that compiling makes clickable to `self.recording`. `clickable` makes a call
-- clickable again when the compiled code comes from the cache.
local function compiling_run(self, run, clickable, clickables)
    local function compile(env, code)
        local tree = env._1_parsed(code)
        if tree == nil then return true, nil end
        local lua = env:compile_file(tree)
        lua:declare_locals()
        return true, lua
    end
    return function(env, code)
        if not NomsuCode:is_instance(code) then return run(env, code) end
        local filename, text = code.source.filename, code:text()
        local header = "-- File: " .. filename:gsub("\n.*", "...") .. "\n"
        local parent, key = self.compiling, nil
        if parent then
            local stubs = {}
            for stub in pairs(clickables) do stubs[#stubs + 1] = stub end
            table.sort(stubs)
            key = table.concat(stubs, "\0") .. "\0\0" .. text
        end
        local node = parent and parent.children[key]
        if node and node.lua then
            self.compiling = node
            for _, call in ipairs(node.clickables) do clickable(call[1], call[2]) end
            local lua_text = node.lua
            if filename ~= node.filename then
                lua_text = lua_text:gsub(node.filename:gsub("%p", "%%%0"), (filename:gsub("%%", "%%%%")))
            end
            local lua = LuaCode:from(Source(filename, node.start, node.stop), header .. lua_text)
            if node.maps then node.map, node.maps = node.maps[node.chunk], nil end
            env.SOURCE_MAP[tostring(lua.source)] = node.map
            return run(env, lua)
        end
        -- Code that compiling runs, like a module that (use ...) loads, goes after this
        -- code in the cache.
        if parent then
            if compiled_count >= MAX_COMPILED then compiled, compiled_count = {children={}}, 0 end
            node, compiled_count = {children={}, clickables={}}, compiled_count + 1
            parent.children[key] = node
        end
        local limits
        if self.nomsu.limits then
            limits = {}
            for k, v in pairs(self.nomsu.limits) do limits[k] = v end
        end
        local recording = self.recording
        self.compiling, self.recording = node, node and node.clickables
        local ok, finished, lua = pcall(Limits.run_unlimited, Limits.run_limited, limits, compile, env, code)
        self.recording = recording
        if not (ok and finished) then
            if parent then parent.children[key], self.compiling = nil, nil end
            error(finished or lua, 0)
        end
        if lua == nil then return nil end
        if node then
            node.lua, node.filename, node.start, node.stop = lua:text(), filename, lua.source.start, lua.source.stop
        end
        lua:prepend(header)
        if node then node.maps, node.chunk = env.SOURCE_MAP, tostring(lua.source) end
        return run(env, lua)
    end
end

-- A sandbox for the game. The sandbox records events in `event_log` (see events.lua). The
-- sandbox runs the rules that the log's database keeps, in order (see rule_log.lua). The
-- game starts again this way (see Game:rebuild), and Sandbox.start starts a new game this
-- way. Rules that run while `time` is given read `time` as (now). A rule
-- that fails doesn't stop the other rules, and self.problems lists the failed rule's
-- problem. While the rules run in Sandbox.new, the sandbox doesn't record events,
-- and the rules see no events. Each rule reads the messages that it could read when it was
-- enacted. find_message finds the messages (see Sandbox:message). So each rule does the
-- same as it did when it was enacted.
function Sandbox.new(event_log, find_message, time)
    -- rule_numbers: each rule's number, by the text of the rule's code
    -- player_actions: the actions that players can use, by stub. Each action is the
    --                 function that (when $player says ...) defined.
    -- quoted: which arguments of each player action are code, like (propose: $code), by
    --         stub. Each entry is a list of booleans.
    -- panels: the panels that (panel $name for $viewer: ...) defined, in the order they
    --         were first defined. Each panel is {name, fn}.
    -- clickables: the calls that ($call is clickable) made clickable, by the call's stub.
    --             The format is {pattern, sections}. `pattern` is the call with "$" for
    --             each argument, like "Proposal $". `sections` is the call's menu, in the
    --             same format as `panels`.
    -- messages: `objects` has each message that the rules have read, by number. `rows`
    --           has each message's row from the chat, by the message (see
    --           Sandbox:message). Both tables are weak, like the tables in `people`.
    -- last_message: the number of the last message that the rules can read now
    -- events: the events that ($event is an event) declared, by stub. Each event has a list
    --         of the listeners that run after the event, in the order they were first
    --         added. Each listener is {name, fn}.
    -- event_log: the record of every event that happened (see events.lua). The database of
    --            the record also keeps the proposals, the rules, the threads, the timers
    --            and people's profiles.
    -- event_count: how many events of every kind have happened. This count is the number
    --              of the last event, and the rules can see events up to this number.
    -- building: the widgets of each view that the sandbox is computing, innermost last
    --           (see Sandbox:collect)
    -- now: the time of the entry that the sandbox is handling, or nil when it isn't
    --      handling an entry. The rules read this time as (now).
    local self
    local people = new_people(function(id) return self:profile(id) end)
    local clickables = {}
    local messages = {objects=setmetatable({}, {__mode="v"}), rows=setmetatable({}, {__mode="k"})}
    self = setmetatable({rule_numbers={}, player_actions={},
        quoted={}, action_rules={}, origins={}, effects=SILENT, panels={}, clickables=clickables, messages=messages,
        events={}, event_log=event_log, event_count=event_log:latest(), people=people, enacting=0,
        building={}, find_message=find_message}, Sandbox)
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
            if key == "thread" then return row.thread end
        end,
        __newindex=function() error("Messages can't be changed.", 2) end,
        __tostring=function(message) return references.message(messages.rows[message].id) end,
        __metatable=false,
    }
    -- A message's row from the chat. If `message` isn't a message, this function fails
    -- with an error that starts with `what`.
    local function message_row(message, what)
        local row = messages.rows[message]
        if not row then error(what .. ", not " .. type(message) .. ".", 0) end
        return row
    end
    -- Note that the running enactment changes a definition that's part of (anything else),
    -- like a panel (see Sandbox:changed_stubs)
    local function changed_anything_else() self:declared("anything else") end
    -- The clickable entry for a stub. If the stub isn't clickable yet, this function makes
    -- it clickable.
    local function clickable(stub, pattern)
        if type(stub) ~= "string" or type(pattern) ~= "string" then error("Only an action can be clickable.", 0) end
        if not clickables[stub] then
            clickables[stub] = {pattern=pattern, sections={}}
            changed_anything_else()
        end
        return clickables[stub]
    end
    -- Charge a query of the events against the limits of the code that runs it (see
    -- Sandbox:atomically). The result is the number of the last event that the query can
    -- see. A query sees only the events that have happened by now. While the rules run in
    -- Sandbox.new, a query sees no events.
    local function query(stub, cost)
        check_is_event(stub)
        local limits = self.nomsu.limits
        if limits and limits.instructions then limits.instructions = limits.instructions - cost end
        return self.setting_up and 0 or self.event_count
    end
    -- Whether some value is the text of a reference, like "(Proposal 7)"
    local function is_reference(value)
        return type(value) == "string" and #value <= MAX_FIELD and string.match(value, "^%(.+%)$") ~= nil
    end
    -- How a requirement looks in messages. Nomsu gives a requirement's source without the
    -- outer parentheses, so this function puts them back. "a majority" becomes "(a
    -- majority)", and "(a) or (b)" stays the same.
    local function requirement_text(text)
        return string.sub(text, 1, 1) == "(" and text or "(" .. text .. ")"
    end
    -- The proposal that a reference like "(Proposal 3)" names (see (a new proposal of $code)
    -- in kernel.nom), and the proposal's number. The proposal's format is the format of
    -- ProposalLog:get. If the reference doesn't name a proposal, this function fails. If
    -- `maybe` is set, this function returns nil instead.
    local function proposal_of(ref, maybe)
        local n = type(ref) == "string" and math.tointeger(tonumber(string.match(ref, "^%(Proposal (%d+)%)$")))
        local proposal = n and self.event_log.proposals:get(n)
        if not proposal and not maybe then error("That isn't a proposal: " .. tostring(ref), 0) end
        return proposal, n
    end
    -- Everyone who has come to the game, sorted by ID, as people
    local function runtime_everyone()
        local list = {}
        for i, id in ipairs(self:everyone_ids()) do list[i] = self:person(id) end
        return list
    end
    -- Post a message. `parts` is the widgets of a view (see Sandbox:collect), and it's
    -- non-nil only for a message from the game that's a view. `thread` is a thread, like
    -- "(Thread 3)", or nil for the general chat. If `thread` is nil, a person's message
    -- goes in the thread that they sent the request from (see Sandbox:handle). This
    -- function checks everything before posting anything, so a mistake posts nothing.
    local function post(message, recipients, parts, thread)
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
        if thread == nil and message.from ~= nil then thread = self.thread end
        if thread ~= nil and not self:thread_number(thread) then
            error("A message can only be posted in a thread, like (Thread 3), not " .. tostring(thread) .. ".", 0)
        end
        -- A thread is for everyone, so a non-private message in a thread goes to everyone.
        -- People who come to the game later can read the message too (see Chat:recent).
        if thread ~= nil and not message.private then recipients = runtime_everyone() end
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
            self.effects.message(id, message.text, ids[message.from], message.private == true, parts, thread)
        end
    end
    -- Make an event happen. The event log keeps the event before any listener runs, so the
    -- listeners run after the event has happened. The log keeps the event's number, time
    -- and arguments (see events.lua). The number counts events of every kind. Each listener
    -- gets the original arguments. Each listener runs atomically, so a listener that fails
    -- does nothing. If `strict` is set, a listener's failure is this function's error, and
    -- the later listeners don't run. Otherwise, each listener runs even if an earlier
    -- listener failed. While the rules run in Sandbox.new, the log doesn't keep events,
    -- because the log already has the events that happened when the rules were enacted.
    local function fire(strict, stub, ...)
        self:check_call(stub)
        -- An event that can only happen in some actions has to happen in those actions'
        -- code.
        local places = self.only_in[stub]
        if places and not self.setting_up and not places[self.definition_stack[#self.definition_stack]] then
            local names = {}
            for place in next, places do names[#names + 1] = self:label(place) end
            table.sort(names)
            error(self:label(stub) .. " can only happen in " .. table.concat(names, " or ") .. ".", 0)
        end
        if not self.setting_up then
            self.event_log:add(self.event_count + 1, self.entry_number, self.now, stub, id_of,
                select("#", ...), ...)
            self.event_count = self.event_count + 1
        end
        for _, listener in ipairs({table.unpack(self.events[stub] or {})}) do
            local ok, err = pcall(self.atomically, self, listener.fn, ...)
            if not ok then
                if type(err) == "table" and err.limit then error(err, 0) end
                if strict then error(self:failed_step(stub, listener) .. short(err), 0) end
                self:listener_failed(stub, listener, err)
            end
        end
    end
    -- The handler for each type of request. Rules set the handlers with (when $player says
    -- ...).
    local handlers = {}
    self.handlers = handlers
    self.nomsu = nomsu.Runtime{
        print=function(text) self.effects.print(text) end,
        -- Functions that only the kernel is meant to use have names in capitals. The list
        -- of actions that people see leaves those names out (see analysis.each_action).
        environment={
            send=function(request) self.effects.send(request) end,
            PERSON=function(id) return self:person(self:referred(id, "Person")) end,
            EVERYONE=runtime_everyone,
            IS_PERSON=function(value) return self.people.ids[value] ~= nil end,
            TIMESTAMP=references.timestamp,
            RULE=references.rule,
            -- A reference to the rule that contains a syntax tree, while the tree is
            -- compiled (see analysis.rule_of). If the tree isn't in a rule, this function
            -- fails with a compile error that says `what` can only be used in a rule.
            RULE_OF=function(tree, what)
                local env = self.nomsu.environment
                local number = self.rule_numbers[env.SOURCES[tree.source.filename]]
                if not number then
                    env.at_1_fail(tree, "Compile error: " .. what .. " can only be used in a rule.")
                end
                return references.rule(number)
            end,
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
                -- Everyone can read a thread (see post)
                if row.thread and not row.private then return true end
                local id = people.ids[person]
                for _, recipient in ipairs(row.to) do
                    if recipient == id then return true end
                end
                return false
            end,
            -- Censor or uncensor a message. `why` is the reason, as text or as the result
            -- of (because $reason). A reason from (because $reason) shows the rule that
            -- censored the message, like "spam (Rule 14)".
            CENSOR=function(message, censored, why)
                self:check_call(censored and "censor" or "uncensor")
                local row = message_row(message, "Only a message can be censored")
                if type(why) == "table" and type(why.text) == "string" and type(why.rule) == "string" then
                    why = why.text .. " " .. why.rule
                end
                if censored and (type(why) ~= "string" or #why > MAX_FIELD) then
                    error("The reason for censoring a message has to be text, at most " .. MAX_FIELD .. " bytes.", 0)
                end
                if not censored then why = nil end
                self.effects.mark({message=row.id, kind=censored and "censor" or "uncensor", value=why})
            end,
            NOW=function()
                if not self.now then error("The time is only known while the game handles something.", 0) end
                return seconds(self.now)
            end,
            POST=function(message, recipients, thread) post(message, recipients, nil, thread) end,
            NEW_THREAD=function(title, topic)
                if topic ~= nil and not is_reference(topic) then
                    error("A thread's topic has to be a reference, like (Proposal 7).", 0)
                end
                if type(title) ~= "string" or #title > MAX_FIELD then
                    error("A thread's title has to be text, at most " .. MAX_FIELD .. " bytes.", 0)
                end
                if not self.entry_number then
                    error("Threads can only be started while the game handles an entry.", 0)
                end
                -- The thread starts after the messages that the entry can read. The page
                -- sorts threads by their latest messages. Until someone posts in the
                -- thread, the thread's start takes the place of the thread's latest message
                -- (see Game:threads).
                local n = self.event_log.threads:add(self.entry_number, self.last_message or 0, topic, title)
                return references.call("Thread $", {n})
            end,
            SUMMARY=function(code)
                if type(code) ~= "string" then error("Only code, as text, can be summarized.", 0) end
                return Sandbox.summary(code)
            end,
            -- Post a message from the game that's a view. fn() adds the view's widgets (see
            -- Sandbox:collect). If the view has no widgets, this function posts nothing.
            POST_VIEW=function(recipients, fn, thread)
                local parts = self:collect(fn)
                if #parts == 0 then return end
                local ok, serialized = pcall(store.serialize, parts)
                if not ok or #serialized > MAX_PANEL then
                    error("This message can't be posted: " .. (ok and "it's too big" or serialized), 0)
                end
                post({text=views.text_of(parts)}, recipients, parts, thread)
            end,
            ADD_PART=function(part)
                local building = self.building[#self.building]
                if not building then
                    error("Widgets, like (show $text), can only be shown in a panel, a menu or a message.", 0)
                end
                building[#building + 1] = views.widget(part)
            end,
            SHOW_CHANGES=function(code)
                local building = self.building[#self.building]
                if not building then
                    error("Widgets, like (show $text), can only be shown in a panel, a menu or a message.", 0)
                end
                if type(code) ~= "string" then error("Only code (as text) can be shown as changes.", 0) end
                for _, part in ipairs(self:changes(code)) do building[#building + 1] = views.widget(part) end
            end,
            BUTTON_CODE=function(templates, values) return views.button_code(self, templates, values) end,
            -- The Lua code that a button runs, while the button is compiled (see
            -- views.button_lua)
            BUTTON_CODE_FOR=function(body) return views.button_lua(self.nomsu.environment, body, clickables) end,
            -- Enacting a proposal enacts its code with the mandates that its yes voters earn.
            -- Enacting a proposal also closes it. A closed proposal can't be enacted. The
            -- proposal is closed while its code runs, so the code can't enact the proposal
            -- again. If enacting fails, the proposal is open again. Code that isn't a
            -- proposal earns no mandates and has no author. After each enactment of a
            -- proposal, the run can try each open proposal's code once more (see
            -- Sandbox:try_enacting).
            enact=function(code)
                local proposal, n = proposal_of(code, true)
                if not proposal then return self:enact(code, nil, nil) end
                if proposal.closed_in_entry then error(code .. " isn't open.", 0) end
                local earned = self:earned(self:yes_voters(code), code)
                self:close_proposal(n)
                local ok, err = pcall(self.enact, self, proposal.code, proposal.author and self:person(proposal.author),
                    earned)
                if not ok then
                    self.event_log.proposals:set_closed(n, nil)
                    error(err, 0)
                end
                self.allowed_tries = self.allowed_tries + self.event_log.proposals:open_count()
            end,
            -- Authority (see "Authority" in KERNEL.md)
            MANDATE=function(stub, fn)
                self:may_define("Mandates", fn)
                self.mandates[stub] = fn
                -- Outside the mandate's own definition, a mandate tells whether the rule
                -- being checked holds the mandate.
                self.nomsu.environment.RUNTIME_ENV[Text.as_lua_id(stub)] = function()
                    if not self.checking then
                        error("(" .. stub .. ") is a mandate, which only a requirement can ask about.", 0)
                    end
                    return self.checking[stub] == true
                end
            end,
            NEEDS=function(stub, text, fn)
                self:may_define("What something needs", fn)
                self.requirements[stub] = {fn=fn, text=requirement_text(text)}
                self:declared(stub)
            end,
            CHANGING_NEEDS=function(stubs, text, fn)
                self:may_define("What changing something needs", fn)
                for _, stub in ipairs(stubs) do
                    self.changing[stub] = {fn=fn, text=requirement_text(text)}
                    self:declared(stub)
                end
            end,
            AUTHORIZE=function(text, stubs, fn)
                -- When the rules run again, each rule keeps the mandates that the database
                -- kept for it (see rule_log.lua).
                if self.setting_up then return end
                local enactment = self.enactment
                if not enactment or self:calling_rule() ~= enactment.number then
                    error("(authorize with ...) can only be at the top level of a rule, as it's enacted.", 0)
                end
                table.insert(enactment.needs, {requirement={fn=fn, text=requirement_text(text)}, why="to hold it"})
                enactment.authorized = enactment.authorized or {}
                for _, stub in ipairs(stubs) do
                    if self.mandates[stub] then enactment.authorized[stub] = true end
                end
            end,
            INCLUDES=function(auth, included)
                self:may_define("What a mandate includes")
                self.includes[auth] = self.includes[auth] or {}
                for _, stub in ipairs(self.includes[auth]) do
                    if stub == included then return end
                end
                table.insert(self.includes[auth], included)
                changed_anything_else()
            end,
            ONLY_IN=function(stub, stubs)
                self:may_define("Where an event can happen")
                -- Changing where an event can happen counts as changing the event. The
                -- change also counts as changing each action that's named, before or after.
                for place in next, self.only_in[stub] or {} do self:declared(place) end
                self.only_in[stub] = {}
                for _, place in ipairs(stubs) do
                    self.only_in[stub][place] = true
                    self:declared(place)
                end
                self:declared(stub)
            end,
            CONSTITUTION=function(stubs)
                self:may_define("The constitution")
                for _, stub in ipairs(stubs) do self.constitution[stub] = true end
                self:declared("the constitution")
            end,
            NEW_PROPOSAL=function(code)
                if type(code) ~= "string" then error("A proposal is for some code, as text.", 0) end
                if not self.entry_number then
                    error("Proposals can only be made while the game handles an entry.", 0)
                end
                -- The person who sent the request is the proposal's author, but only if the
                -- request has this code as an argument that's code.
                local author
                local event = self.nomsu.environment.RUNTIME_ENV.event
                local request = event and event.request
                local quoted = type(request) == "table" and self.quoted[request.type]
                for i, is_code in ipairs(quoted or {}) do
                    if is_code and type(request.args) == "table" and request.args[i] == code then
                        author = self.people.ids[event.person]
                        break
                    end
                end
                local n = self.event_log.proposals:add(self.entry_number, self.now, author, code)
                return references.call("Proposal $", {n})
            end,
            IS_PROPOSAL=function(value) return proposal_of(value, true) ~= nil end,
            PROPOSAL_CODE=function(ref) return proposal_of(ref).code end,
            PROPOSAL_AUTHOR=function(ref)
                local author = proposal_of(ref).author
                return author and self:person(author)
            end,
            PROPOSAL_TIME=function(ref) return seconds(proposal_of(ref).made_at) end,
            PROPOSAL_IS_OPEN=function(ref) return proposal_of(ref).closed_in_entry == nil end,
            CLOSE_PROPOSAL=function(ref)
                local proposal, n = proposal_of(ref)
                if not proposal.closed_in_entry then self:close_proposal(n) end
            end,
            -- Whether the proposal's yes voters would earn everything that its code needs
            -- now (see Sandbox:needs_of). `others` are people who are counted as yes voters
            -- too.
            WOULD_PASS=function(ref, others)
                local proposal = proposal_of(ref)
                if proposal.closed_in_entry then return false end
                -- If the proposal's code fails now, the kernel can't compute the code's
                -- needs. Then the code needs the requirement of (anything else). Enacting
                -- the proposal will report the failure.
                local enactment = self:needs_of(proposal.code)
                local default = self.requirements["anything else"]
                if not enactment then
                    enactment = {needs={default and {requirement=default}}}
                end
                local voters, seen = {}, {}
                for _, person in ipairs(self:yes_voters(ref)) do voters[#voters + 1], seen[person] = person, true end
                for _, person in ipairs(type(others) == "table" and others or {}) do
                    if self.people.ids[person] and not seen[person] then
                        voters[#voters + 1], seen[person] = person, true
                    end
                end
                local earned = self:earned(voters, ref)
                for _, need in ipairs(enactment.needs) do
                    if not self:satisfies(need.requirement, earned) then return false end
                end
                return true
            end,
            -- The current needs for enacting the proposal's code, as lines of text. Each
            -- need is one line, like "Needs (majority approval), to change (winning
            -- points)." Warnings about the mandates that the code asks for come after the
            -- needs.
            WHAT_IT_NEEDS=function(ref)
                local proposal = proposal_of(ref)
                local enactment, problem = self:needs_of(proposal.code)
                if not enactment then return {"It can't be enacted now: " .. short(problem)} end
                local list = {}
                for _, need in ipairs(enactment.needs) do
                    list[#list + 1] = "Needs " .. need.requirement.text .. ", " .. need.why .. "."
                end
                for _, warning in ipairs(self:authority_warnings(proposal.code, enactment.authorized or {})) do
                    list[#list + 1] = "⚠️ " .. warning
                end
                return list
            end,
            try_enacting=function(code) return self:try_enacting(code) end,
            -- Hypotheticals (see (hypothetically $body) in kernel.nom). fn() runs in a
            -- transaction that's always rolled back. The result leaves the transaction as a
            -- plain copy (see Sandbox:plain). Sandbox:atomically keeps the count of tries
            -- and restart checks, so a hypothetical's tries count against the run's limit.
            HYPOTHETICALLY=function(fn)
                if not self.checking_game then
                    error("Only a check of the game can ask about hypotheticals (see (check the game)).", 0)
                end
                local ok, err = pcall(self.atomically, self, function()
                    self.supposing = true
                    error({SUPPOSED, self:plain((fn()))}, 0)
                end)
                assert(not ok)
                if type(err) == "table" and err[1] == SUPPOSED then return self:from_plain(err[2]) end
                error(err, 0)
            end,
            -- The rules handle a request in a hypothetical, as if a person sent it (see
            -- (suppose $person says $request) in kernel.nom). The request goes through
            -- (handle $event) like the request of an entry (see Sandbox:handle). The
            -- request has limits of its own, like an entry's request. The request's work
            -- doesn't count against the limits of the code that supposes the request, but
            -- the time that the request takes does. The result is the problem as text, or
            -- nil if the rules handled the request. If the rules fail, the request does
            -- nothing. This function returns the problem instead of failing, because
            -- catching a failure in the rules costs much more.
            SUPPOSE=function(person, request)
                if not self.supposing then
                    error("Only a hypothetical can suppose that someone says something, like "
                        .. "(hypothetically: suppose $p says (vote yes on $prop)).", 0)
                end
                if not people.ids[person] then
                    error("Only a person can be supposed to say something, not " .. type(person) .. ".", 0)
                end
                local runtime = self.nomsu.environment.RUNTIME_ENV
                local outer, thread, limits = runtime.event, self.thread, self.nomsu.limits
                local own = {}
                for k, v in pairs(self.limits or {}) do own[k] = v end
                local ok, err = pcall(self.atomically, self, function()
                    runtime.event = {person=person, request=self:from_plain(self:plain(request))}
                    self.thread, self.nomsu.limits = nil, own
                    local handle = runtime[Text.as_lua_id("handle")]
                    local finished, result = Limits.run_unlimited(Limits.run_limited, own, function(event)
                        handle(event)
                        return true
                    end, runtime.event)
                    if not finished then error(result, 0) end
                end)
                runtime.event, self.thread, self.nomsu.limits = outer, thread, limits
                -- A request that goes over its limits fails like any other request
                if not ok then return short(err) end
                return nil
            end,
            -- The Lua code for a request in (suppose $person says $request), while the
            -- request is compiled. `tree` is a call of an action that players can say. The
            -- request is like the request that the action sends (see (when $person says
            -- ...)). Each argument that's code becomes the code's text, as in a person's
            -- sandbox (see PlayerSandbox.new).
            SUPPOSED_REQUEST=function(tree)
                local env = self.nomsu.environment
                local stub = type(tree) == "table" and tree.type == "Action" and tree:get_stub()
                local quoted = stub and self.player_actions[stub] and self.quoted[stub]
                if not quoted then
                    env.at_1_fail(tree, "Compile error: Only an action that players can say can be supposed, "
                        .. "like (vote yes on $prop).")
                end
                local args = tree:get_args()
                local lua = LuaCode:from(tree.source, "{type=", Text.as_lua(stub), ", args={n=", tostring(#args))
                for i, arg in ipairs(args) do
                    lua:add(", ")
                    local code = quoted[i] and Limits.run_unlimited(views.code_text, arg)
                    lua:add(code and Text.as_lua(code) or env:compile(arg))
                end
                lua:add("}}")
                return lua
            end,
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
                changed_anything_else()
            end,
            REMOVE_PANEL=function(name)
                self:may_define("Panels")
                if named(self.panels, name) then changed_anything_else() end
                remove_named(self.panels, name)
            end,
            -- The stub and pattern of a call that's made clickable, as Lua code, while
            -- the call is compiled. `call` is a syntax tree. If `now` is set and a rule is
            -- being enacted, the call is clickable at once. Then the rest of the rule can
            -- use the clickable call. For example, a button can call (vote yes on (Proposal
            -- $id)), and the button is compiled before the rule runs.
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
                if now and self.enacting > 0 then
                    clickable(call:get_stub(), table.concat(parts, " "))
                    if self.recording then table.insert(self.recording, {call:get_stub(), table.concat(parts, " ")}) end
                end
                return Text.as_lua(call:get_stub()) .. ", " .. Text.as_lua(table.concat(parts, " "))
            end,
            -- A call of a clickable action gives the call's text, like "(Proposal 15)",
            -- unless something defines the action. People's sandboxes work the same way. So
            -- the rules can write a reference as a call, like (post $message to $people in
            -- (Proposal 15)).
            CLICKABLE=function(stub, pattern)
                self:may_define("What's clickable")
                clickable(stub, pattern)
                -- The kernel makes its own clickable actions before the sandbox exists, and
                -- defines those actions itself.
                local runtime, id = self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(stub)
                if runtime and rawget(runtime, id) == nil then
                    runtime[id] = function(...) return references.call(pattern, {...}) end
                end
            end,
            MENU=function(stub, pattern, name, fn)
                self:may_define("Menus", fn)
                if type(name) ~= "string" or type(fn) ~= "function" then
                    error("A section of a menu needs a name and a function.", 0)
                end
                define_named(clickable(stub, pattern).sections, name, fn)
                changed_anything_else()
            end,
            TITLE_OF=function(stub, pattern, fn)
                self:may_define("Titles", fn)
                clickable(stub, pattern).title = fn
                changed_anything_else()
            end,
            REMOVE_MENU=function(stub, _, name)
                self:may_define("Menus")
                if clickables[stub] and named(clickables[stub].sections, name) then
                    changed_anything_else()
                    remove_named(clickables[stub].sections, name)
                end
            end,
            -- Declaring an event again keeps its listeners and the times it happened.
            EVENT=function(stub, fn)
                if debug.getinfo(fn, "u").nparams > events.MAX_ARGUMENTS then
                    error("An event can have at most " .. events.MAX_ARGUMENTS .. " arguments.", 0)
                end
                self.events[stub] = self.events[stub] or {}
                return fn
            end,
            FIRE=function(stub, ...) fire(false, stub, ...) end,
            -- Make an event happen strictly (see (strictly $event) in kernel.nom)
            FIRE_STRICTLY=function(stub, ...)
                check_is_event(stub)
                fire(true, stub, ...)
            end,
            AFTER=function(stub, name, fn)
                self:may_define("What's done after an event", fn)
                check_is_event(stub)
                fn = self:attributed(fn, analysis.rule_of(self, fn))
                local listeners = self.events[stub]
                if type(name) ~= "string" then error("What's done after an event needs a name.", 0) end
                changed_anything_else()
                for _, listener in ipairs(listeners) do
                    if listener.name == name then
                        listener.fn = fn
                        return
                    end
                end
                listeners[#listeners + 1] = {name=name, fn=fn}
            end,
            -- The queries of the events. Each query gets an event's stub, a mask and
            -- values. The event's arguments have to match the mask and values (see
            -- events.lua and kernel_syntax.lua).
            -- The last time that an event happened, in seconds since 1970 like (now), or
            -- nil if the event hasn't happened. If `set` is given, set(...) gets the
            -- captured arguments of the last event, or nils if the event hasn't happened.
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
            -- How many times an event has happened. If `since` is given, the count includes
            -- only events after the event numbered `since`.
            COUNT_TIMES=function(stub, mask, values, since)
                local upto = query(stub, QUERY_COST)
                return self.event_log:count(stub, mask, values, id_of, since or 0, upto)
            end,
            -- An iterator over the times an event has happened, oldest first or newest
            -- first. The iterator gives each event's number and captured arguments.
            EACH_TIME=function(stub, mask, values, newest_first)
                local upto = query(stub, QUERY_COST)
                local next_time = self.event_log:each(stub, mask, values, id_of, person_with_id, upto, newest_first)
                return function()
                    query(stub, VISIT_COST)
                    return next_time()
                end
            end,
            -- The Lua code for the kernel's syntax of events and timers (see
            -- kernel_syntax.lua)
            EVENTS_IN=syntax.events_in,
            STUB_OF=function(tree)
                return syntax.stub_of(self.nomsu.environment, tree, "an action, like (censor $message $why)")
            end,
            STUBS_OF=function(tree)
                return syntax.stubs_of(self.nomsu.environment, tree, "an action, like (censor $message $why)")
            end,
            SOURCE_OF=function(tree) return syntax.source_of(self.nomsu.environment, tree) end,
            CALLS_IN=syntax.calls_in,
            MATCH_QUERY=syntax.match_query,
            EACH_TIME_LOOP=syntax.each_time_loop,
            SCHEDULE_LUA=syntax.schedule,
            CANCEL_LUA=syntax.cancel,
            MANDATE_LUA=syntax.mandate,
            SCHEDULE=function(stub, args, delay, interval) self:schedule(stub, args, delay, interval) end,
            CANCEL=function(stub) self:cancel(stub) end,
            RUN_TIMERS=function() self:run_timers() end,
            STOP_DOING=function(stub, name)
                self:may_define("What's done after an event")
                for i, listener in ipairs(self.events[stub] or {}) do
                    if listener.name == name then
                        table.remove(self.events[stub], i)
                        changed_anything_else()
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
            VIEW_TITLE=function()
                local viewing = self.viewing
                if not viewing then error("Titles can only be worked out by the game.", 0) end
                return viewing.fn()
            end,
            set_the_handler_for_1_to=function(type, handler)
                self:may_define("What players can say", handler)
                handlers[type] = self:attributed(handler, analysis.rule_of(self, handler), type)
            end,
            handle=function(event)
                -- The rules can only handle the request that the sandbox is handling, from
                -- the person who sent the request. Otherwise a rule could make up a
                -- request, like a request from someone else.
                if event ~= self.nomsu.environment.RUNTIME_ENV.event then
                    error("Only the request that's being handled can be handled.", 0)
                end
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
    local root = self.nomsu.root
    root.run = compiling_run(self, root.run, clickable, clickables)
    self.nomsu.environment.run = root.run
    self.compiling = compiled
    -- Random numbers that rules use have to come out the same in every replay (I1)
    self.enacting = 1
    assert(self.nomsu:run("seed random with 1"))
    -- The kernel is the game's own code, so the limits don't apply to it. Loading the
    -- kernel does the same work every time.
    self.nomsu.limits = nil
    assert(self.nomsu:run("use \"kernel\""))
    self.nomsu.limits = REPLAYED_LIMITS
    self.nomsu:seal()
    -- The rules can't exit, and they can't ask for the server's input. Asking for input
    -- would stop the game while the server waits.
    local runtime = self.nomsu.environment.RUNTIME_ENV
    runtime.ask = nil
    runtime.exit = nil
    runtime.quit = nil
    -- The values in Nomsu's globals before the rules run, by name. These values aren't the
    -- game's data (see Sandbox:check_variables).
    self.kernel_globals = {}
    for name, value in next, self.nomsu.environment.RUNTIME_ENV do self.kernel_globals[name] = value end
    -- The rules' decisions about authority (see "Authority" in KERNEL.md). `mandates` has
    -- the test of each mandate. The kernel calls a test with a proposal's yes voters and the
    -- proposal. `requirements` has the requirement for calling each action. `changing` has
    -- the requirement for changing each action. The requirement format is {fn, text}.
    -- `constitution` is the set of actions that the constitution lists. `includes` has the
    -- mandates that each mandate includes. The mandates that each rule holds are in the
    -- database (see rule_log.lua).
    self.mandates, self.requirements, self.changing, self.constitution = {}, {}, {}, {}
    self.includes = {}
    -- `rule_stack` lists the rules whose code is running, with the innermost last (see
    -- Sandbox:calling_rule). `wrapped` has the original function of each of the kernel's
    -- wrappers (see Sandbox:attributed). `calls` has the calls in each chunk of code, by
    -- the chunk's text (see analysis.calls_by_definition).
    self.rule_stack, self.wrapped, self.calls = {}, setmetatable({}, {__mode="k"}), {}
    -- The functions in Nomsu's globals that Sandbox:wrap_actions has looked at.
    self.looked_at = setmetatable({}, {__mode="k"})
    -- `definition_stack` goes with `rule_stack`. `definition_stack` says which
    -- definition's code is running. Each entry is an action's stub, a request type for a
    -- request's handler, or false (see Sandbox:attributed). `only_in` has the set of
    -- actions that each event can happen in (see ONLY_IN).
    self.definition_stack, self.only_in = {}, {}
    local rules = self.event_log.rules:all()
    if #rules == 0 then error("The game's database has no rules.", 0) end
    self.problems, self.now, self.setting_up = {}, time, true
    -- The rules' random numbers are the same each time that the rules run again
    self.nomsu.environment.RANDOM.seed(1)
    for number, rule in ipairs(rules) do
        self.rule_numbers[rule.code] = number
        self.last_message = rule.last_message
        local ok, err = self:run(rule.code, SILENT)
        if not ok then self.problems[#self.problems + 1] = "rule " .. number .. ": " .. describe(err) end
    end
    -- The rules' actions are wrapped like the actions of a rule that's enacted later (see
    -- Sandbox:enact). So the kernel knows which definition's code is running (see ONLY_IN).
    self:wrap_actions()
    self.enacting, self.now, self.setting_up, self.last_message = 0, nil, nil, nil
    self.compiling = nil
    return self
end

-- A sandbox for a new game. The game's database forgets its rules, and keeps the starting
-- rules in rules/*.nom instead (see Sandbox.new). A starting rule that fails is the
-- kernel's error.
function Sandbox.start(event_log, find_message)
    event_log.rules:forget_all()
    for number, code in ipairs(initial_rules) do event_log.rules:add(number, nil, code, nil, 0) end
    local sandbox = Sandbox.new(event_log, find_message)
    if #sandbox.problems > 0 then error("A starting rule failed: " .. sandbox.problems[1], 0) end
    return sandbox
end

-- The start of the text that reports a listener's failure, like 'Doing "decide" after
-- ($person voted $vote on $prop) failed: '
function Sandbox:failed_step(stub, listener)
    return "Doing \"" .. listener.name .. "\" after (" .. analysis.event_pattern(self, stub) .. ") failed: "
end

-- Report that a listener for an event failed. The report is printed for the server's log,
-- and the person who sent the request gets a message about the failure.
function Sandbox:listener_failed(stub, listener, err)
    local what = self:failed_step(stub, listener)
    self.effects.print(what .. describe(err) .. "\n")
    local event = self.nomsu.environment.RUNTIME_ENV.event
    local id = event and self.people.ids[event.person]
    if id then self.effects.message(id, what .. short(err)) end
end

-- Call fn(...) in a transaction (see vendor/lua/CHANGES-FROM-LUA.md). The event log joins
-- the transaction. So if fn fails, the rollback also removes the events that fn caused.
function Sandbox:transaction(fn, ...)
    return self.event_log:transaction(fn, ...)
end

-- Call fn(...) in a transaction (see Sandbox:transaction). If fn fails, the rollback undoes
-- all of fn's work, and this function raises fn's error. The rollback keeps two things:
--   - fn's work still counts against the run's limit on instructions. Nomsu counts
--     instructions in a table, and the rollback undoes that table too. So this function
--     lowers the limit by the number of instructions that the rollback gave back. The
--     limit is the run's own copy of the limits (see Sandbox:run).
--   - The results of fn's tries and restart checks stay recorded, because a replay asks
--     for the results in order.
-- If fn went over a limit, the limit's error passes through this function. Nomsu's (try)
-- doesn't catch that kind of error. If the lowered limit is below the instructions that the
-- run has used, Nomsu stops the code at its next check.
local UNDONE = {}
function Sandbox:atomically(fn, ...)
    local ok, err = pcall(self.transaction, self, function(...)
        local worked, problem = pcall(fn, ...)
        if not worked then
            -- This error table is made inside the transaction, so it survives the rollback.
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

-- Enact some code. Enacting runs the code and makes it one of the rules. If the code fails
-- or doesn't compile, it has done nothing and isn't a rule. So the rules show everything
-- that's in force (I8). The caller gets the error. If the caller catches the error, it
-- carries on, and the steps that led to the enactment still count, like the vote that
-- approved the code.
--
-- Enacting also fails if running the rules again wouldn't define the same things (see
-- Sandbox:restart_problem). The server runs the rules again when it starts. The check runs
-- the rules again in a copy of the game, outside the limits of the running code. So the
-- check costs as much as starting the game.
--
-- `author` is the person who proposed the code, if anyone did. The rules are shown with
-- their authors. `earned` is the set of mandates that the code's proposal earned.
function Sandbox:enact(code, author, earned)
    if self.viewing then error("A panel can't enact anything.", 0) end
    if self.setting_up then error("A rule can't enact anything while the rules run again.", 0) end
    if not self.entry_number then error("Rules can only be enacted while the game handles an entry.", 0) end
    local author_id = author ~= nil and self.people.ids[author]
    if author ~= nil and not author_id then error("A rule's author has to be a person.", 0) end
    self:atomically(function()
        local number = self:rule_count() + 1
        self.rule_numbers[code] = number
        self.enacting = self.enacting + 1
        local before = self:actions_now()
        local enactment = self:start_enactment(number)
        self:running(number)
        local ran, problem = self.nomsu:run(code)
        self:finished()
        if not ran then error(problem, 0) end
        self:check_new_actions(before)
        self:check_variables()
        self:finish_enactment(enactment, code)
        for _, need in ipairs(enactment.needs) do
            if not self:satisfies(need.requirement, earned or {}) then
                error("Enacting this needs " .. need.requirement.text .. ", " .. need.why .. ".", 0)
            end
        end
        self:wrap_actions()
        self.enacting = self.enacting - 1
        self.event_log.rules:add(number, self.entry_number, code, author_id or nil, self.last_message or 0)
        self.event_log.rules:hold(number, self:held_mandates(enactment.authorized or {}, earned or {}))
        local restart = self:check_restart()
        if restart then error("This wouldn't work the same after the game restarts: " .. restart, 0) end
    end)
end

-- The set of mandates that a rule holds. The rule holds each mandate that it asked for
-- (`authorized`) and its proposal earned (`earned`). The rule also holds the mandates that
-- those mandates include. If `earned` is nil, the proposal earned every mandate.
function Sandbox:held_mandates(authorized, earned)
    local held = {}
    local function hold(stub)
        if held[stub] or (earned and not earned[stub]) then return end
        held[stub] = true
        for _, included in ipairs(self.includes[stub] or {}) do hold(included) end
    end
    for stub in next, authorized do hold(stub) end
    return held
end

-- The source of the code for each definition in a sandbox. Each key names a definition,
-- like "action wave", "panel 1 Scoreboard" or "menu message 1 Reply". Two sandboxes that
-- define the same things with the same code give the same table (see
-- Sandbox:restart_problem). Nomsu names a function's source like
-- "@<anonymous file #12>[280:349]". The numbers in brackets give the function's place in a
-- rule. The number after "#" counts up in each process, so the table leaves that number
-- out. The table can't compare compiled code, because Nomsu sometimes compiles the same
-- rule to different bytecode.
function Sandbox:definitions()
    local defined = {}
    local function add(what, fn)
        if type(fn) ~= "function" then return end
        fn = self.wrapped[fn] or fn
        local info = debug.getinfo(fn, "Su")
        defined[what] = string.gsub(info.source, "<anonymous file #%d+>", "<anonymous file>")
            .. " " .. info.linedefined .. "-" .. info.lastlinedefined .. " " .. info.nparams .. " " .. info.nups
    end
    for name, value in next, self.nomsu.environment.RUNTIME_ENV do
        add("action " .. Text.from_lua_id(name), value)
    end
    for i, panel in ipairs(self.panels) do add("panel " .. i .. " " .. panel.name, panel.fn) end
    for stub, clickable in next, self.clickables or {} do
        defined["clickable " .. stub] = clickable.pattern
        add("title " .. stub, clickable.title)
        for i, section in ipairs(clickable.sections) do
            add("menu " .. stub .. " " .. i .. " " .. section.name, section.fn)
        end
    end
    for stub, listeners in next, self.events do
        defined["event " .. stub] = "declared"
        for i, listener in ipairs(listeners) do
            add("after " .. stub .. " " .. i .. " " .. listener.name, listener.fn)
        end
    end
    for kind, handler in next, self.handlers do add("handler " .. kind, handler) end
    for stub, fn in next, self.player_actions do add("player action " .. stub, fn) end
    for stub, fn in next, self.mandates do add("mandate " .. stub, fn) end
    for stub, requirement in next, self.requirements do add("needs " .. stub, requirement.fn) end
    for stub, requirement in next, self.changing do add("changing " .. stub, requirement.fn) end
    for stub in next, self.constitution do defined["constitution " .. stub] = "listed" end
    for auth, list in next, self.includes do defined["includes " .. auth] = table.concat(list, ", ") end
    for stub, places in next, self.only_in do
        local list = {}
        for place in next, places do list[#list + 1] = place end
        table.sort(list)
        defined["happens in " .. stub] = table.concat(list, ", ")
    end
    return defined
end

-- Authority (see "Authority" in KERNEL.md, and AUTHORITY.md)

local function copy(t)
    local c = {}
    for k, v in next, t do c[k] = v end
    return c
end

-- The requirement for changing an action, from the requirements before the enactment (see
-- Sandbox:start_enactment). Changing an action that's part of the constitution needs the
-- requirement for changing the constitution (see Sandbox:constitutional). Changing any
-- other action needs its own requirement for changing. If it has none, changing it needs
-- the requirement for changing anything else.
local function changing_requirement(was, stub)
    if was.constitutional[stub] then return was.changing["the constitution"] end
    return was.changing[stub] or was.changing["anything else"]
end

-- A requirement that's met when all of some mandates are held.
local function all_of(sandbox, mandates, text)
    return {text=text, fn=function()
        for name in next, mandates do
            if not sandbox.checking[name] then return false end
        end
        return true
    end}
end

-- Some mandates, as text, like "(a majority) and (a moderator's approval)", or "nothing"
local function held_text(held)
    local names = {}
    for stub, holds in next, held do
        if holds then names[#names + 1] = "(" .. stub .. ")" end
    end
    table.sort(names)
    return #names > 0 and table.concat(names, " and ") or "nothing"
end

-- An action as people write it, like "(censor $message $why)", from the action's stub, like
-- "censor"
function Sandbox:label(stub)
    return "(" .. analysis.event_pattern(self, stub) .. ")"
end

-- Whether some mandates meet a requirement (see NEEDS). The mandates might be a rule's
-- mandates or the mandates that a proposal earned. While the requirement runs, each
-- mandate says whether it's one of the given mandates.
function Sandbox:satisfies(requirement, held)
    local outer = self.checking
    self.checking = held
    local ok, result = pcall(requirement.fn)
    self.checking = outer
    return ok and result == true
end

-- The mandates that some yes voters earn on a proposal. `voters` is a list of people, and
-- `proposal` is the proposal's reference. Each mandate's test gets its own copy of the
-- list.
function Sandbox:earned(voters, proposal)
    local earned = {}
    for stub, fn in next, self.mandates do
        local ok, result = pcall(fn, {table.unpack(voters)}, proposal)
        earned[stub] = ok and result == true or nil
    end
    return earned
end

-- A person's profile, or nil if the person hasn't come to the game (see profile_log.lua).
-- While the rules run again (see Sandbox.new), nobody has a profile. So a rule that runs
-- again defines the same things whoever has come to the game since.
function Sandbox:profile(id)
    if self.setting_up then return nil end
    return self.event_log.profiles:get(id)
end

-- The sorted IDs of everyone who has come to the game. It doesn't say who's online. While
-- the rules run again, the list is empty, like Sandbox:profile.
function Sandbox:everyone_ids()
    if self.setting_up then return {} end
    return self.event_log.profiles:ids()
end

-- The number of people who have come to the game
function Sandbox:everyone_count()
    if self.setting_up then return 0 end
    return self.event_log.profiles:count()
end

-- The number of rules in force
function Sandbox:rule_count()
    return self.event_log.rules:count()
end

-- The code of the rule with a number, as the code ran, or nil if there's no such rule
function Sandbox:rule_code(number)
    local rule = self.event_log.rules:get(number)
    return rule and rule.code
end

-- A rule as people see it. A rule that an entry enacted starts with a line that says so.
local function rule_as_shown(number, rule)
    if rule.enacted_in_entry == nil then return rule.code end
    return "# Rule " .. number .. ": enacted during the game\n" .. rule.code
end

-- The text of the rule with a number as people see it, or nil if there's no such rule
function Sandbox:rule_text(number)
    local rule = self.event_log.rules:get(number)
    return rule and rule_as_shown(number, rule)
end

-- The text of every rule as people see it, in order
function Sandbox:rule_texts()
    local texts = {}
    for number, rule in ipairs(self.event_log.rules:all()) do texts[number] = rule_as_shown(number, rule) end
    return texts
end

-- Close the proposal with number `n` in the entry that the sandbox is handling
function Sandbox:close_proposal(n)
    if not self.entry_number then error("Proposals can only be closed while the game handles an entry.", 0) end
    self.event_log.proposals:set_closed(n, self.entry_number)
end

-- The people who voted yes on a proposal, from the rules' action (the yes voters on $prop).
-- The kernel keeps only the people in the action's result, once each. Without the action,
-- nobody voted yes.
function Sandbox:yes_voters(proposal)
    local fn = rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id("the yes voters on"))
    if type(fn) ~= "function" then return {} end
    local result, voters, seen = fn(proposal), {}, {}
    for _, person in ipairs(type(result) == "table" and result or {}) do
        if self.people.ids[person] and not seen[person] then voters[#voters + 1], seen[person] = person, true end
    end
    return voters
end

-- The calls of each definition in some code (see analysis.calls_by_definition). The
-- sandbox keeps the answer, by the code's text.
function Sandbox:calls_in(code)
    local calls = self.calls[code]
    if not calls then
        calls = analysis.calls_by_definition(self, code)
        self.calls[code] = calls
    end
    return calls
end

-- Work out the calls that each enactment needs, and keep them (see Sandbox:calls_in). A
-- trial runs in a transaction that's always rolled back, and the rollback also forgets the
-- calls that the trial worked out. So a check of the game would work out the same calls
-- again for each hypothetical vote. The game works the calls out once, outside any
-- transaction, after it runs the rules. An enactment keeps the calls of its own code.
function Sandbox:work_out_calls()
    Limits.run_unlimited(function()
        self:constitutional()
        self:protected()
    end)
end

-- The current calls of an action's definition, as a set of stubs. The key is the action's
-- stub. For the function that calls a mandate's test, the key is "mandate " and the
-- mandate's name. The calls come from the Nomsu code that defines the action, like a rule
-- or the kernel. A function written in Lua has no calls here.
function Sandbox:calls_of(key)
    local mandate = string.match(key, "^mandate (.*)$")
    local fn = mandate and self.mandates[mandate]
        or self.player_actions[key] or rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(key))
    if type(fn) ~= "function" then return {} end
    fn = self.wrapped[fn] or fn
    local chunk = string.match(debug.getinfo(fn, "S").source, "^@(.-)%[")
    local code = chunk and self.nomsu.environment.SOURCES[chunk]
    if type(code) ~= "string" then return {} end
    return self:calls_in(code)[key] or {}
end

-- Some actions and everything that they call, directly or not, as a set of stubs.
function Sandbox:reach(roots)
    local reached, queue = {}, {}
    for key in next, roots do queue[#queue + 1] = key end
    while #queue > 0 do
        local key = table.remove(queue)
        if not reached[key] then
            reached[key] = true
            for called in next, self:calls_of(key) do queue[#queue + 1] = called end
        end
    end
    return reached
end

-- The parts of the constitution, as a set of stubs (see (the constitution has $actions) in
-- kernel.nom). The constitution includes the actions that it lists, each mandate, the
-- requirement of (anything else), and the constitution's own declarations. Everything that
-- the listed actions and the mandates call is part of the constitution too. So changing
-- anything that the constitution depends on counts as changing the constitution.
function Sandbox:constitutional()
    local roots = {}
    for stub in next, self.constitution do roots[stub] = true end
    for stub in next, self.mandates do roots[stub], roots["mandate " .. stub] = true, true end
    local reached = self:reach(roots)
    reached["anything else"], reached["the constitution"] = true, true
    return reached
end

-- The actions that the code of each rule with mandates depends on (see Sandbox:reach). The
-- entry format is {mandates, rules}. `rules` lists the rules that depend on the action.
-- `mandates` is the set of mandates that those rules hold. Changing the action needs all of
-- those mandates. So a rule's code can't do more than the rule's mandates allow (I20).
function Sandbox:protected()
    local protected = {}
    for number, held in next, self.event_log.rules:all_held() do
        if next(held) then
            local roots = {}
            for _, calls in next, self:calls_in(self:rule_code(number) or "") do
                for called in next, calls do roots[called] = true end
            end
            for key in next, self:reach(roots) do
                local by = protected[key] or {mandates={}, rules={}}
                protected[key] = by
                for name in next, held do by.mandates[name] = true end
                table.insert(by.rules, number)
            end
        end
    end
    return protected
end

-- Wrap each action that a rule defines (see Sandbox:attributed). Events aren't wrapped,
-- because the kernel's code runs events (see FIRE). Player actions aren't wrapped either,
-- because a player action only sends a request.
function Sandbox:wrap_actions()
    local runtime = self.nomsu.environment.RUNTIME_ENV
    for name, fn in next, runtime do
        if type(fn) == "function" and not self.wrapped[fn] and not self.looked_at[fn] then
            self.looked_at[fn] = true
            local stub, rule = Text.from_lua_id(name), analysis.rule_of(self, fn)
            if rule and not self.events[stub] and self.player_actions[stub] ~= fn then
                runtime[name] = self:attributed(fn, rule, stub, true)
            end
        end
    end
end

-- Note that the running enactment changes an action's requirements. Changing the
-- constitution's declarations counts as changing the constitution.
function Sandbox:declared(stub)
    if self.enactment then table.insert(self.enactment.declared, stub) end
end

-- The number of the rule whose code is running, if a rule's code is running. The kernel
-- wraps each function that a rule defines to keep track (see Sandbox:attributed). The
-- kernel also keeps track of a rule's own code as the rule is enacted. Lua's stack can't
-- tell which rule's code is running, since a tail call like (return (censor ...)) leaves
-- out the caller.
function Sandbox:calling_rule()
    return self.rule_stack[#self.rule_stack]
end

-- Wrap a function that rule `number` defines. While the function runs, the kernel knows
-- which rule's code is running (see Sandbox:calling_rule). The kernel also knows which
-- definition's code is running, from `defines`. `defines` is an action's stub, or a
-- request type for a request's handler (see ONLY_IN). If `guarded` is set, the wrapper
-- checks the action's requirement before the function runs (see Sandbox:check_call). The
-- kernel's own functions do the same check (see CENSOR).
local popper = {__close=function(running)
    table.remove(running.sandbox.rule_stack)
    table.remove(running.sandbox.definition_stack)
end}
function Sandbox:attributed(fn, number, defines, guarded)
    -- The kernel's own functions don't belong to a rule, so this function doesn't wrap them.
    if number == nil then return fn end
    local wrapper = function(...)
        if guarded then self:check_call(defines) end
        self:running(number, defines)
        local _ <close> = setmetatable({sandbox=self}, popper)
        return fn(...)
    end
    self.wrapped[wrapper] = fn
    return wrapper
end

-- Some code of rule `number` starts to run. `defines` says which definition the code is in
-- (see Sandbox:attributed). `defines` is false for a rule's own code as the rule is
-- enacted.
function Sandbox:running(number, defines)
    table.insert(self.rule_stack, number)
    table.insert(self.definition_stack, defines or false)
end

-- Some code of a rule finishes running (see Sandbox:running).
function Sandbox:finished()
    table.remove(self.rule_stack)
    table.remove(self.definition_stack)
end

-- Check a guarded action's requirement (see NEEDS) as it's called. The check is against the
-- mandates of the rule whose code calls it. This function doesn't check code that's being
-- enacted or tried. Instead, the enactment notes the call, and Sandbox:enact checks the
-- call's requirement after the code has run.
function Sandbox:check_call(stub)
    local requirement = self.requirements[stub]
    if not requirement or self.setting_up then return end
    local rule, enactment = self:calling_rule(), self.enactment
    if enactment and rule == enactment.number then
        table.insert(enactment.needs, {requirement=requirement, why="to do " .. self:label(stub)})
        return
    end
    local held = rule and self.event_log.rules:held(rule) or {}
    if not self:satisfies(requirement, held) then
        error((rule and "(Rule " .. rule .. ")" or "This") .. " can't do " .. self:label(stub) .. ": it holds "
            .. held_text(held) .. ", and that needs " .. requirement.text .. ".", 0)
    end
end

-- Whether some code only calls guarded actions with written-out arguments, like censor
-- (Message 123) (because "spam"). The requirements come from `was` (see
-- Sandbox:start_enactment). Arguments like these can't hide anything. So the code needs
-- only the requirements of the actions that it calls.
function Sandbox:only_guarded_calls(code, was)
    local ok, tree = pcall(self.nomsu.environment._1_parsed, code)
    if not ok or type(tree) ~= "table" then return false end
    local function written_out(t)
        if type(t) ~= "table" then return false end
        if t.type == "Number" then return true end
        if t.type == "Text" then
            for _, part in ipairs(t) do
                if type(part) ~= "string" then return false end
            end
            return true
        end
        if t.type ~= "Action" or not (self.clickables[t:get_stub()] or t:get_stub() == "because") then return false end
        for _, arg in ipairs(t:get_args()) do
            if not written_out(arg) then return false end
        end
        return true
    end
    local calls = 0
    for _, statement in ipairs(tree) do
        if type(statement) ~= "table" or statement.type ~= "Comment" then
            local guarded = type(statement) == "table" and statement.type == "Action"
                and was.requirements[statement:get_stub()]
            if not guarded then return false end
            for _, arg in ipairs(statement:get_args()) do
                if not written_out(arg) then return false end
            end
            calls = calls + 1
        end
    end
    return calls > 0
end

-- A key for the parts of the game that code's needs can depend on (see Sandbox:needs_of).
-- The parts are the events, the rules, the proposals, the threads, the people, the time,
-- and the messages that the rules can read.
function Sandbox:state_key()
    return table.concat({self.event_count, self:rule_count(), self.event_log.proposals:count(),
        self.event_log.threads:count(), self:everyone_count(),
        tostring(self.now), self.last_message or 0}, " ")
end

-- The current needs for enacting some code (see Sandbox:start_enactment). This function
-- returns the enactment. The enactment has the code's needs and the mandates that the code
-- asks for. If the code fails, this function returns nil and the problem. The code runs in
-- a transaction that's always rolled back, so nothing the code does lasts. The code's
-- limits don't depend on time, so a replay computes the same answer. The code's work
-- doesn't count against the limits of the code that asks, either. The sandbox keeps the
-- answer while the game stays the same (see Sandbox:state_key). A trial of the same code
-- keeps its answer the same way (see trial.lua). Replays don't try code, so they compute
-- the answer here.
local NEEDED = {}
function Sandbox:needs_of(code)
    local key, kept = self:state_key(), self.needs_kept
    if kept and kept.code == code and kept.key == key then return kept.enactment, kept.problem end
    local enactment, problem = self:work_out_needs(code)
    self.needs_kept = {code=code, key=key, enactment=enactment, problem=problem}
    return enactment, problem
end

function Sandbox:work_out_needs(code)
    return Limits.run_unlimited(function()
        local ok, err = pcall(self.transaction, self, function()
            self.limits = REPLAYED_LIMITS
            local number = self:rule_count() + 1
            self.rule_numbers[code] = number
            self.enacting = self.enacting + 1
            local enactment = self:start_enactment(number)
            self:running(number)
            local ran, problem = self:run(code, SILENT)
            self:finished()
            if ran then ran, problem = pcall(self.finish_enactment, self, enactment, code) end
            error({NEEDED, ran and enactment or nil, not ran and problem or nil}, 0)
        end)
        assert(not ok)
        if type(err) == "table" and err[1] == NEEDED then return err[2], err[3] end
        error(err, 0)
    end)
end

-- Warnings about the mandates that some code asks for. `authorized` is a set of mandate
-- names. A definition in the code might call an action that needs a mandate that the rule
-- wouldn't hold. Then the call would fail. The code might also ask for mandates that
-- nothing in the code needs. Unneeded mandates only make the code's callees harder to
-- change (see I20).
function Sandbox:authority_warnings(code, authorized)
    local held, warnings, guarded = {}, {}, false
    local function hold(stub)
        if held[stub] then return end
        held[stub] = true
        for _, included in ipairs(self.includes[stub] or {}) do hold(included) end
    end
    for stub in next, authorized do hold(stub) end
    local definitions = {}
    for defined in next, self:calls_in(code) do
        if defined ~= "" then definitions[#definitions + 1] = defined end
    end
    table.sort(definitions)
    for _, defined in ipairs(definitions) do
        local calls = {}
        for called in next, self:calls_in(code)[defined] do calls[#calls + 1] = called end
        table.sort(calls)
        for _, called in ipairs(calls) do
            local requirement = self.requirements[called]
            if requirement then
                guarded = true
                if not self:satisfies(requirement, held) then
                    warnings[#warnings + 1] = self:label(defined) .. " calls " .. self:label(called) .. ", which needs "
                        .. requirement.text .. ". This rule wouldn't hold that, so the call would fail. To let it, "
                        .. "add `authorize with " .. requirement.text .. "`."
                end
            end
        end
    end
    if next(authorized) and not guarded then
        warnings[#warnings + 1] = "It asks for " .. held_text(authorized) .. ", but calls nothing that needs it."
    end
    return warnings
end

-- Start noting the needs of some code as it's enacted or tried (see Sandbox:check_call).
-- `number` is the number that the code's rule will have. The notes use the requirements
-- from before the code runs. So a rule can't lower a requirement and then rely on the lower
-- one. This work is the kernel's, so it doesn't count against the code's limits. The
-- sandbox keeps the calls of each chunk of code, so this work costs less when it runs
-- again. Counting the cost would make replays differ.
function Sandbox:start_enactment(number)
    local enactment = {number=number, needs={}, declared={}, outer=self.enactment}
    if not self.setting_up then
        Limits.run_unlimited(function()
            enactment.was = {requirements=copy(self.requirements), changing=copy(self.changing),
                constitutional=self:constitutional(), protected=self:protected()}
        end)
    end
    self.enactment = enactment
    return enactment
end

-- Finish noting the needs of some code after it has run (see Sandbox:start_enactment).
function Sandbox:finish_enactment(enactment, code)
    self.enactment = enactment.outer
    if self.setting_up then return end
    Limits.run_unlimited(self.note_changes, self, enactment, code)
end

-- The stubs of the actions that the running enactment changed, as a set. Each caller of
-- Sandbox:start_enactment opens a transaction just before it starts the enactment, like
-- Sandbox:enact. So the innermost transaction's writes are the code's changes (see
-- changedkeys in vendor/lua/CHANGES-FROM-LUA.md). An action is changed when its function in Nomsu's
-- globals changes, or when the kernel's record of the action changes, like its
-- requirement. A change to the constitution's list changes (the constitution). The
-- kernel's functions that define panels, menus, titles, steps after events and what
-- mandates include note their changes themselves (see Sandbox:declared).
function Sandbox:changed_stubs(enactment)
    local changed = {}
    -- A variable has the same name in Nomsu's globals as an action with one word, like
    -- $handle and (handle $event). So replacing an action with data, like $handle = 5,
    -- changes the action too.
    for _, name in ipairs(changedkeys(self.nomsu.environment.RUNTIME_ENV)) do
        changed[Text.from_lua_id(name)] = true
    end
    for _, kept in ipairs({self.events, self.handlers, self.player_actions, self.mandates, self.requirements,
            self.changing}) do
        for _, stub in ipairs(changedkeys(kept)) do changed[stub] = true end
    end
    if #changedkeys(self.constitution) > 0 then changed["the constitution"] = true end
    for _, stub in ipairs(enactment.declared) do changed[stub] = true end
    return changed
end

-- Note the requirement for changing each action that some code changed. For each changed
-- action that a rule with mandates depends on, also note those mandates (see
-- Sandbox:protected). Also note the requirement of (anything else), unless the code only
-- calls guarded actions (see Sandbox:only_guarded_calls).
function Sandbox:note_changes(enactment, code)
    local was, changed = enactment.was, self:changed_stubs(enactment)
    local stubs = {}
    for stub in next, changed do stubs[#stubs + 1] = stub end
    table.sort(stubs)
    for _, stub in ipairs(stubs) do
        local requirement = changing_requirement(was, stub)
        if requirement then
            table.insert(enactment.needs, {requirement=requirement, why="to change " .. self:label(stub)})
        end
        local protected = was.protected[stub]
        if protected then
            local rules = {}
            for i, number in ipairs(protected.rules) do rules[i] = "(Rule " .. number .. ")" end
            table.insert(enactment.needs, {requirement=all_of(self, protected.mandates, held_text(protected.mandates)),
                why="to change " .. self:label(stub) .. ", which the code of " .. table.concat(rules, " and ")
                    .. " uses"})
        end
    end
    local default = was.requirements["anything else"]
    if default and not self:only_guarded_calls(code, was) then
        local why = "since it does more than call actions that need something"
        table.insert(enactment.needs, {requirement=default, why=why})
    end
end

-- Every definition in the game has to come from a rule as it's enacted, or from a starting
-- rule. Definitions include actions, listeners, panels and the rest. Then running the rules
-- again defines everything again (I11). The game's database keeps the game's rules and
-- data, and the data can't hold functions.
--
-- Nomsu code can only define a global, like an action, at the top level of the code that
-- Nomsu runs. That code is a rule. A definition inside a function, like a request's
-- handler, defines a local. So only the kernel's own functions for definitions, like
-- panels, have to call this check.
local DEFINE_ADVICE = " can only be defined by a rule, as it's enacted. To remember something "
    .. "from one request to the next, make an event happen, and ask about it with (the last time ...)."
function Sandbox:may_define(what, fn)
    if self.enacting == 0 then error(what .. DEFINE_ADVICE, 0) end
    if fn ~= nil then self:check_captures(what, fn) end
end

-- A definition can't capture a local variable that holds data. Examples are ($x -> ...)
-- inside a (with ...) block, and a listener's argument. A restart runs the rules again, and
-- the variable could get other values then. Comparing the definitions can't detect the
-- new values (see Sandbox:restart_problem). Data that a definition needs goes in events,
-- and the database keeps the events.
-- This function also checks each function that the definition captures, like a listener's
-- function that checks an event's arguments.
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

-- The functions in Nomsu's globals, by name. These functions are the actions.
-- Sandbox:check_new_actions uses this table to find the actions that some code defines.
function Sandbox:actions_now()
    local actions = {}
    for name, value in next, self.nomsu.environment.RUNTIME_ENV do
        if type(value) == "function" then actions[name] = value end
    end
    return actions
end

-- Fail if an action captures data and was defined after actions_now() returned `before`
function Sandbox:check_new_actions(before)
    for name, value in next, self.nomsu.environment.RUNTIME_ENV do
        if type(value) == "function" and before[name] ~= value then
            self:check_captures("(" .. analysis.event_pattern(self, Text.from_lua_id(name)) .. ")", value)
        end
    end
end

-- This check skips functions that this file makes, like the function for a clickable call
-- that gives the call's text. This file makes those functions the same way when the rules
-- run again.
local THIS_FILE = debug.getinfo(1, "S").source
function Sandbox.check_captures(_, what, fn)
    if type(fn) ~= "function" then return end
    local info = debug.getinfo(fn, "S")
    if info.what ~= "Lua" or info.source == THIS_FILE then return end
    local name = captured_data(fn, {})
    if name then
        error(what .. " can't use the local variable $" .. Text.from_lua_id(name) .. " from outside itself, "
            .. "since it would have another value after the game restarts. Keep it in an event instead, "
            .. "and ask about it with (the last time ...).", 0)
    end
end

-- Check that running the rules again would define the same things (see Sandbox:enact).
-- Return the problem, or nil if there's no problem. self.checked keeps the result of each
-- check in a run, and the entry records the results. So a replay finds the same results
-- without running the checks again. Each check costs as much as starting the game.
function Sandbox:check_restart()
    -- Nothing in a hypothetical lasts, so an enactment in a hypothetical never has to work
    -- after a restart
    if self.supposing then return nil end
    self.checks = self.checks + 1
    local recorded = self.effects.checked and self.effects.checked(self.checks)
    local problem
    if recorded ~= nil then
        problem = recorded or nil
    else
        problem = Limits.run_unlimited(self.restart_problem, self)
    end
    self.checked[self.checks] = problem or false
    return problem
end

-- Nil if running the sandbox's rules again defines the same things that the sandbox has
-- now. Otherwise, the difference as text (see I8 in STATE_MACHINES.md). A rule might
-- choose the rule's definitions based on the game's data, or a rule might fail without
-- the game's data. Such a rule could define something else when the server starts again,
-- because starting runs the rules from the start (see Sandbox.new).
function Sandbox:restart_problem()
    local restored = Sandbox.new(self.event_log, self.find_message, self.now)
    if #restored.problems > 0 then return restored.problems[1] end
    local a, b = self:definitions(), restored:definitions()
    for what, code in next, a do
        if b[what] ~= code then return what .. " wouldn't be defined the same way" end
    end
    for what in next, b do
        if a[what] == nil then return what .. " would be defined, but isn't now" end
    end
    return nil
end

-- Try enacting some code, and return the problem, or nil if there's no problem.
-- self.tried keeps the result of each try in a run. The entry records the results for
-- replays (see Sandbox:handle). A run can try code MAX_TRIES times. Each enactment of a
-- proposal in the run allows one more try for each proposal that's still open. Rule 5
-- relies on those tries, since rule 5 tries each open proposal's code after each
-- enactment.
function Sandbox:try_enacting(code)
    self.tries = self.tries + 1
    if self.tries > self.allowed_tries then error("That's too many tries at enacting.", 0) end
    local problem = self.effects.try(code, self.tries)
    self.tried[self.tries] = problem or false
    return problem
end

-- A short summary of some code, for a title (see views.summary), like "(winning points)
-- means 100"
function Sandbox.summary(code)
    return views.summary(code, SUMMARY_LENGTH)
end

-- The number of a thread from the thread's reference, like 3 for "(Thread 3)" (see (new
-- thread $title) in kernel.nom). The result is nil if the reference isn't a thread.
function Sandbox:thread_number(thread)
    local n = type(thread) == "string" and math.tointeger(tonumber(string.match(thread, "^%(Thread (%d+)%)$")))
    return n and n >= 1 and n <= self.event_log.threads:count() and n or nil
end

-- The changes that some code, like a proposal, would make to the rules if it were enacted
-- now. The changes are the widgets that (show changes $code) shows. Each statement in the
-- code gives one change (see analysis.statements). The change format is {kind="change",
-- code, old, rule}. `code` is the statement and the text between it and the previous
-- statement. `old` is the text in the rules that the statement would replace, or nil.
-- `rule` is the first rule that contains part of `old`. Code that can't be parsed gives one
-- change that replaces nothing.
function Sandbox:changes(code)
    local statements = analysis.statements(self, code, self:rule_count() + 1)
    if #statements == 0 then return {{kind="change", code=code}} end
    local rules, texts = {}, {}
    -- The text of each definition in force in a rule that defines any of the keys
    local function replaced(number, keys)
        texts[number] = texts[number] or self:rule_text(number)
        rules[number] = rules[number] or analysis.statements(self, texts[number], number)
        local wanted, found = {}, {}
        for _, key in ipairs(keys) do wanted[key] = true end
        for _, statement in ipairs(rules[number]) do
            local matches = false
            for _, key in ipairs(statement.in_force and statement.defines or {}) do
                matches = matches or wanted[key]
            end
            if matches then found[#found + 1] = string.sub(texts[number], statement[1] + 1, statement[2]) end
        end
        return found
    end
    local changes = {}
    for _, statement in ipairs(statements) do
        local change = {kind="change", code=statement.sep .. string.sub(code, statement[1] + 1, statement[2])}
        local old = {}
        for _, number in ipairs(statement.replaces or {}) do
            for _, text in ipairs(replaced(number, statement.defines)) do old[#old + 1] = text end
            change.rule = change.rule or (#old > 0 and number or nil)
        end
        if #old > 0 then change.old = table.concat(old, "\n\n") end
        changes[#changes + 1] = change
    end
    return changes
end

-- Run some code. Return whether the code worked, and then its result or the error. The
-- result is a plain copy (see Sandbox:plain). `tries` is the most uses of (try enacting) in
-- the run, and the default is MAX_TRIES. A sealed runtime would copy the result with
-- nomsu.plain_copy. nomsu.plain_copy refuses people, because people have a metatable. So
-- this function unseals the runtime and copies the result itself.
-- HACK: this function relies on Nomsu's Runtime:run copying the result only when the
-- runtime is sealed.
function Sandbox:run(code, effects, tries)
    self.effects, self.tries, self.tried, self.checks, self.checked = effects, 0, {}, 0, {}
    self.allowed_tries = tries or MAX_TRIES
    -- Each run gets its own copy of the limits. Sandbox:atomically can lower the copy.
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

-- The list of widgets that a view adds as fn(...) runs, in order (see WIDGETS in
-- views.lua). The sandbox can compute a view while it computes another view. For example, a
-- menu can post a message that's a view.
function Sandbox:collect(fn, ...)
    local parts = {}
    table.insert(self.building, parts)
    local ok, err = pcall(fn, ...)
    table.remove(self.building)
    if not ok then error(err, 0) end
    return parts
end

-- One panel's contents for one person. The format is {name, parts}, or {name, error} if
-- the panel failed. `parts` is the list of the panel's widgets. `parts` is empty if the
-- panel is hidden.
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
    if not ok then return {name=panel.name, error=short(result)} end
    return {name=panel.name, parts=result}
end

-- The panels that some people see, by ID. `ids` lists the people's IDs. Each person's view
-- is a list of panels (see Sandbox:view_panel). Panels run in the game's sandbox in a
-- transaction that's always rolled back. So nothing that a panel does lasts (I7). A panel's
-- result does last, because it's made in the transaction (see
-- vendor/lua/CHANGES-FROM-LUA.md). Panels read `time` as (now). Panels aren't part of any
-- entry, so a replay of the history doesn't compute panels. Panels can read the messages up
-- to number `last_message`.
local VIEWED = {}
-- The result of fn(). fn runs the same way that panels run, in a transaction that's always
-- rolled back.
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
        local shown = {}
        for _, id in ipairs(ids) do
            local view = {}
            for _, panel in ipairs(self.panels) do view[#view + 1] = self:view_panel(panel, self:person(id)) end
            shown[id] = view
        end
        return shown
    end)
end

-- The argument of a reference of the kind `stub`, like "Message". If `value` is the text
-- of such a reference, like "(Message 42)", the result is the reference's argument, like
-- 42. Otherwise the result is `value` itself. This function fails if `value` is a
-- reference of another kind.
function Sandbox:referred(value, stub)
    if type(value) ~= "string" or not string.match(value, "^%(.*%)$") then return value end
    local found, args = self:reference(value)
    if not found then return value end
    if found ~= stub then error("That's " .. value .. ", not a " .. string.lower(stub) .. ".", 0) end
    return args[1]
end

-- The stub and the list of arguments of a reference (see references.lua). The text has to
-- be only the reference. A reference is a call of a clickable action, and each argument is
-- a number or quoted text. The result is nil if the text isn't a reference.
function Sandbox:reference(text)
    local ok, tree = pcall(self.nomsu.environment._1_parsed, text)
    if not ok or type(tree) ~= "table" or tree.type ~= "File" or #tree ~= 1 then return nil end
    local args = self:literal_args(tree[1])
    if args then return tree[1]:get_stub(), args end
end

-- The list of arguments of a call of a clickable action (see Sandbox:reference). `call` is
-- a syntax tree. The result is nil unless each argument is a number or quoted text.
function Sandbox:literal_args(call)
    local clickables = self.clickables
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

-- The menu that a person sees when they click a reference. `viewer` is the person's ID.
-- `stub` and `args` are the reference's stub and arguments (see Sandbox:reference). The
-- menu is a list of the sections that show something. Each section has the same format as a
-- panel (see Sandbox:view_panel). The sandbox computes the menu the same way as panels, so
-- nothing that the menu does lasts (see Sandbox:view). A person's menu gets the person, and
-- a message's menu gets the message. This function fails if the message doesn't exist.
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

-- The titles of some references, by the references' text (see (title of $call $body) in
-- kernel.nom). The sandbox computes titles the same way as panels, so nothing that the
-- rules do then lasts (see Sandbox:view). A reference has no title if nothing titles it. A
-- reference also has no title if the title fails or isn't text.
function Sandbox:titles(references_list, time, last_message)
    return self:worked_out(time, last_message, function()
        local titles = {}
        for _, reference in ipairs(references_list) do
            local stub, args = self:reference(reference)
            local clickable = stub and self.clickables[stub]
            if clickable and clickable.title then
                self.viewing = {fn=function() return clickable.title(table.unpack(args)) end}
                local ok, title = self:run("return (VIEW TITLE)", VIEWING)
                self.viewing = nil
                if ok and type(title) == "string" and #title <= MAX_FIELD then titles[reference] = title end
            end
        end
        return titles
    end)
end

-- The clickable actions, sorted by stub (see Sandbox.new). The entry format is {stub,
-- pattern, rule}. `rule` is the rule that defines the first section of the action's menu,
-- or nil if no rule does.
function Sandbox:clickable_list()
    local list = {}
    for stub, clickable in next, self.clickables do
        local first = clickable.sections[1]
        list[#list + 1] = {stub=stub, pattern=clickable.pattern, rule=first and analysis.rule_of(self, first.fn)}
    end
    table.sort(list, function(a, b) return a.stub < b.stub end)
    return list
end

-- Fail if a rule has made a variable that holds data, like $scores. The game keeps its data
-- in events (see I12). A rule remembers something by making an event happen. A global that
-- holds data is the kernel's own value of the global, or $event. $event exists only while
-- the sandbox handles an entry, and $event can hold messages, which can't be saved. A
-- variable has the same name in Nomsu's globals as an action with one word, like $handle
-- and (handle $event). So this check also stops a rule from replacing an action with data.
function Sandbox:check_variables()
    for name, value in next, self.nomsu.environment.RUNTIME_ENV do
        if type(value) ~= "function" and name ~= "event" and not rawequal(value, self.kernel_globals[name]) then
            error("Rules can't keep data in variables, like $" .. Text.from_lua_id(name) .. ". To remember "
                .. "something, make an event happen, and ask about it with (the last time ...).", 0)
        end
    end
end

-- Have the rules handle an entry from the history. `number` is the entry's number in the
-- history. The proposals keep the numbers of the entries that made and closed them (see
-- proposals.lua). Return whether the rules handled the entry, and then the answer or the
-- error. The answer is a plain copy of the result of (handle $event). An entry with a
-- profile instead of a request changes the person's profile, and the rules don't handle
-- the entry. A person's first profile is how they come
-- to the game. An alarm entry runs the timers that are due.
--
-- The rules handle the entry in a transaction (see vendor/lua/CHANGES-FROM-LUA.md). If the
-- rules fail, the rollback puts the sandbox back as it was, as if nobody made the request,
-- and the game doesn't compute the panels again. The rollback also undoes the effects'
-- changes to Lua values outside the sandbox, like the messages that the effects collected.
-- Some data has to get out of a failed entry, like the text that the code printed. So this
-- function calls effects.failed() before the rollback, and returns the result third. The
-- result has to be a new table, or the rollback undoes it too. If the entry worked,
-- self.handled_tries has the results of the tries, and self.handled_checks has the results
-- of the restart checks (see Sandbox:check_restart).
local FAILED = {}
function Sandbox:handle(entry, effects, number)
    if entry.profile then
        self.event_log.profiles:set(entry.person, number, entry.profile)
        return true
    end
    local runtime = self.nomsu.environment.RUNTIME_ENV
    -- The rules can read the messages that were posted before the entry. The entry keeps
    -- the number of the last of those messages (see Sandbox:message).
    self.last_message = entry.last_message or 0
    if not entry.alarm then
        runtime.event = {person=self:person(entry.person), request=self:from_plain(entry.request)}
    end
    -- While the sandbox handles the entry, the rules read its time as (now). The rules
    -- can't read any other time, so a replay of the entry gives the rules the same time.
    -- People's messages go in the thread that the entry was sent from (see post).
    self.now, self.thread, self.entry_number = entry.time, entry.thread, number
    -- Each entry's random numbers come from the game's secret and the entry's number (see
    -- game_info.lua). So a replay of the entry gives the same random numbers.
    local seed = hmac.new(self.event_log.info:get("secret"), "sha256"):final(tostring(number))
    self.nomsu.environment.RANDOM.seed(string.unpack(">I4", seed))
    local ok, result = pcall(self.transaction, self, function()
        local ran, answer = self:run(entry.alarm and "RUN TIMERS" or "return (handle $event)", effects)
        if ran then
            -- If a rule kept data in a variable, the rollback undoes the request
            local kept, problem = pcall(self.check_variables, self)
            if not kept then ran, answer = false, problem end
        end
        if not ran then error({FAILED, answer, effects and effects.failed and effects.failed()}, 0) end
        self.handled_tries, self.handled_checks = self.tried, self.checked
        return answer
    end)
    local salvaged
    if not ok then
        -- Any other error is the kernel's own error. The rollback undoes the entry the same
        -- way.
        if type(result) == "table" and result[1] == FAILED then result, salvaged = result[2], result[3] end
    end
    runtime.event = nil
    self.now, self.last_message, self.thread, self.entry_number = nil, nil, nil, nil
    return ok, result, salvaged
end

-- Replay the entries of the history at some indices, in order. Return the errors that
-- happened. The error format is {entry=number, err=error}.
function Sandbox:replay(history, indices)
    local failures = {}
    for _, i in ipairs(indices) do
        local entry = history[i]
        -- An entry that failed did nothing (see Sandbox:handle), so there's nothing to
        -- replay. The history also didn't keep the results of the failed entry's tries.
        if not entry.failed then
            -- If the sandbox can't handle an entry at all, the entry's error goes in the
            -- list and the replay continues. The game never saves an entry that the
            -- sandbox can't handle (see Game:handle_entry). So this failure only happens
            -- when the game replays the history after the code changes (see Game.new).
            local handled, ok, err = pcall(self.handle, self, entry, replaying(entry), i)
            if not handled then ok, err = false, ok end
            if not ok then failures[#failures + 1] = {entry=i, err=err} end
        end
    end
    return failures
end

-- Timers (see timers.lua)
Sandbox.schedule, Sandbox.cancel, Sandbox.next_due, Sandbox.run_timers =
    timers.schedule, timers.cancel, timers.next_due, timers.run

-- Values that the game, people's sandboxes, and trials of code use
Sandbox.SILENT, Sandbox.LIVE_LIMITS, Sandbox.MAX_FIELD = SILENT, LIVE_LIMITS, MAX_FIELD
Sandbox.KERNEL, Sandbox.PLAYER_KERNEL = kernel, player_kernel

return Sandbox
