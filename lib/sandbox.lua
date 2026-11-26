-- The game's sandbox, where the game's rules run as Nomsu code. The sandboxes that people's
-- code runs in are built on this sandbox (see player_sandbox.lua).
--
-- The rules define almost everything about the game. The rules are Nomsu code that players
-- can change. The kernel gives the rules a few powers that sandboxed code doesn't have
-- otherwise. kernel_md lists those powers. The kernel is kernel.nom and the functions that
-- Sandbox.new gives it.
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
local macros = require("kernel_macros")
local views = require("views")
local timers = require("timers")
local stdlib = require("stdlib")
local hmac = require("openssl.hmac")
local short, describe, for_log = errors.short, errors.describe, errors.for_log
local NomsuCode, LuaCode, Source = code_obj.NomsuCode, code_obj.LuaCode, code_obj.Source
local enhance_error = require("error_handling").enhance_error

-- Call fn in the limits of a Nomsu runtime, like the runtime's run method runs code. If
-- the runtime is already running code, fn counts against that code's limits. Return whether
-- fn worked, and then fn's result or the error.
local function run_in_limits(runtime, fn)
    return Limits.run_limited(runtime.limits, function() return xpcall(fn, enhance_error) end)
end

local MAX_TRIES = 2           -- the most uses of (try enacting) in one run (see Sandbox:try_enacting)
local MAX_PANEL = 16 * 1024   -- the most bytes in one panel's contents for one person
local MAX_REPLIES = 8         -- views that handling one request can send back to its sender
local MAX_COPY = 1e6          -- the most values in one copy of a value that leaves a sandbox
local MAX_FIELD = 1024        -- the most bytes in a person's ID or in one field of a profile
local MAX_REFERENCE = 4096    -- the most bytes in a reference, like (Person "guest:alice")
local SUMMARY_LENGTH = 48     -- the most codepoints in a summary of code for a title
local MESSAGE_COST = 100      -- the instructions that reading one message costs (see Sandbox:message)
local REPLAYED_LIMITS = {instructions=1e6, memory=256 * 1024}

-- The events that the kernel reads or records, by stub, with their numbers of arguments.
-- The rules define most of them, with their own checks. A rule can't define one of them
-- with another number of arguments, since the kernel reads the arguments by position.
local KERNEL_SHAPED = {["1 proposed"]=2, ["1 defined the 2 3 as"]=4, ["1 with 2 was scheduled for 3 every"]=4,
    ["1 was cancelled"]=1, ["1 was hidden"]=2, ["1 was shown again"]=1, ["1 sent 2 to 3 in"]=4,
    ["proposal 1 was enacted"]=1, ["1 went off at"]=2, ["1 set their profile to"]=2}
-- The events that only the kernel records, so only the kernel defines them (see
-- kernel.nom)
local KERNEL_ONLY = {["proposal 1 was enacted"]=true, ["1 went off at"]=true, ["1 set their profile to"]=true}
-- The stubs of the events that the kernel reads (see KERNEL_SHAPED)
local PROPOSED, ENACTED, DEFINED = "1 proposed", "proposal 1 was enacted", "1 defined the 2 3 as"
local HIDDEN, SHOWN, PROFILED = "1 was hidden", "1 was shown again", "1 set their profile to"
-- The rules' action that says whether a definition is protected, and its number of
-- arguments (see Sandbox:unprotected_listener)
local PROTECTED, PROTECTED_ARGUMENTS = "the 1 2 is protected", 2
local LIVE_LIMITS = {instructions=1e6, memory=256 * 1024, seconds=1}

-- A copy of a report, with a copy of each table in it. So code that changes the copy can't
-- change the kernel's report. People and tables with a metatable stay the same, so rules
-- can still compare people. `people` is the sandbox's people (see Sandbox.new).
local function report_copy(value, people)
    if type(value) ~= "table" or getmetatable(value) or people.ids[value] then return value end
    local c = {}
    for k, v in next, value do c[k] = report_copy(v, people) end
    return c
end

local HERE = string.match(debug.getinfo(1, "S").source, "^@(.*/)") or "./"
local function read(path)
    local f = assert(io.open(path, "rb"))
    local text = f:read("a")
    f:close()
    return text
end

-- The kernel's Nomsu code
local kernel_code = read(HERE .. "kernel.nom")

-- The starting rules in a directory, like rules/, in the order of their numbers. Each
-- starting rule has its own file, like rules/01-talking.nom. Rules run in order. So a
-- later rule, like a rule that a proposal adds, can redefine anything that an earlier
-- rule defined.
local function starting_rules(dir)
    local paths = {}
    for _, path in ipairs(assert(require("files").list(dir), "Couldn't list " .. dir)) do
        if string.match(path, "/%d%d%-[^/]*%.nom$") then
            table.insert(paths, path)
        end
    end
    table.sort(paths)
    local rules = {}
    for _, path in ipairs(paths) do table.insert(rules, read(path)) end
    return rules
end

-- The starting rules in the rules/ directory above this file's directory
local default_rules = starting_rules(HERE .. "../rules")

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
--            reference that the message's thread is about, like "(Proposal 7)", or nil for
--            the general chat.
--   mark: fn(mark). The sandbox calls `mark` with each change that the code makes to a
--         posted message. The mark format is {message, kind, value} (see the marks table
--         in chat.lua).
--   reply: fn(reply). The sandbox calls `reply` with each view that the rules send back
--          to the person whose request the sandbox is handling. The reply format is
--          {title, parts}. `parts` is the view's widgets. A reply isn't a message, so it
--          isn't kept in the chat.
--   send: fn(request). The sandbox calls `send` with each request that the code sends.
--         `send` returns the answer.
--   try: fn(prop, n). `try` returns the problem with enacting the proposal for the run's
--        nth try, or nil if there's no problem. The entry records each try's result for
--        replays.
--   checked: fn(n). This effect is optional. A restart check tests that the rules would
--            define the same things after a restart (see Sandbox:enact_proposal).
--            `checked` returns the result of the run's nth restart check, as the entry
--            recorded it. The result is the problem, or false if there was no problem.
--            `checked` returns nil if the entry didn't record a result. Then the sandbox
--            runs the check.
local function ignore() end

-- Effects that do nothing. The `try` effect fails with the error `why`.
local function inert(why)
    return {print=ignore, message=ignore, mark=ignore, reply=ignore, send=ignore, try=function() error(why, 0) end}
end
local SILENT = inert("Code that's being tried can't try enacting anything.")
-- The effects of a panel while the game computes it. A panel can only look at the game.
local VIEWING = inert("A panel can't try enacting anything.")

-- The effects for a replay of an entry from the game's history. A replay gives the same
-- results as the first run.
local function replaying(entry)
    return {print=ignore, message=ignore, mark=ignore, reply=ignore, send=ignore,
        try=function(_, n) return entry.recorded[n] or nil end,
        checked=function(n) return entry.checked and entry.checked[n] end}
end

local Sandbox = {}
Sandbox.__index = Sandbox
Sandbox.starting_rules = starting_rules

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
        local given = type(id) ~= "string" and type(id)
            or #id > MAX_FIELD and "text that's longer than " .. MAX_FIELD .. " bytes"
            or string.format("%q", id)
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

-- Wrap Nomsu's run(env, code) so that Nomsu code compiles with a budget of its own, a
-- copy of the run's limits. So the run's instruction count is the same when the compiled
-- code comes from the cache (I1). While `self.compiling` is set, the compiled code comes
-- from the cache when the cache has it. `self.compiling` is the node of the code that ran
-- last. The cache relies on Sandbox.new running the same code in the same order every
-- time. Then the code that ran before and the clickable calls decide how the next code
-- compiles. clickable_call adds the calls that compiling makes clickable to
-- `self.recording`. `clickable` makes a call clickable again when the compiled code comes
-- from the cache.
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
-- sandbox runs the code of the enactments that the log's database keeps, in order (see
-- enactment_log.lua). Each top-level statement of the code runs as a rule of its own (see
-- Sandbox:plan). The game starts again this way (see Game:rebuild), and Sandbox.start
-- starts a new game this way. Rules that run while `time` is given read `time` as (now). A
-- rule that fails doesn't stop the other rules, and self.problems lists the failed rule's
-- problem. While the rules run in Sandbox.new, the sandbox doesn't record events, and the
-- rules see no events. Each rule reads the messages that its enactment could read. find_message
-- finds the messages (see Sandbox:message). So each rule does the same as it did when it
-- was enacted.
function Sandbox.new(event_log, find_message, time)
    -- rule_numbers: each rule's number, by the text of the rule's code
    -- rules: each rule, by number. The format is {versions}. `versions` lists the rule's
    --        versions in the order they were enacted. The version format is {code, keys,
    --        kind, enactment}. `keys` is the sorted list of the keys that the code defines
    --        (see analysis.split).
    --        `kind` is "definition", "removal", "note", "lasting" or "once" (see
    --        Sandbox:run_rule).
    --        `enactment` is the number of the enactment that the version is from.
    -- owners: the number of the rule that defines each key now, by key
    -- enactment_rules: the rules of each enactment, by the enactment's number, as a list
    --                  of {number, version}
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
    -- events: the events that ($event is an event with checks ...) defined, by stub. Each
    --         event has a list of the listeners that run after the event, in the order
    --         they were first added. Each listener is {key, label, fn} (see
    --         macros.listener_key).
    -- event_checks: the checks of each event, by stub. The format is {fn, rule}. `rule` is
    --               the number of the rule that defines the event (see Sandbox:guard).
    -- event_names: the name of each event that has one, by the event's stub. The format is
    --              {stub, pattern}, like {"Proposal", "Proposal $"}.
    -- named_events: the stub of each event with a name, by the name's stub
    -- listener_stack: the keys of the listeners whose actions are running, innermost last.
    --                 A key is the event's stub and the listener's key, like
    --                 "1 voted 2 on: decide <- 3" (see kernel_fire).
    -- timing: how many timers' actions are running (see timers.run)
    -- proposal: the proposal whose code is running, or nil (see Sandbox:enact_proposal)
    -- dry_run: the dry run that's running, or nil (see Sandbox:dry_run_of)
    -- statement_defines: whether each statement defines something, by the statement's
    --                    text (see Sandbox:run_rule)
    -- event_log: the record of every event that happened (see events.lua). The database of
    --            the record also keeps the proposals, the rules, the timers and
    --            people's profiles.
    -- event_count: how many events of every kind have happened. This count is the number
    --              of the last event, and the rules can see events up to this number.
    -- building: the widgets of each view that the sandbox is computing, innermost last
    --           (see Sandbox:collect)
    -- now: the time of the entry that the sandbox is handling, or nil when it isn't
    --      handling an entry. The rules read this time as (now).
    local self
    local known = new_people(function(id) return self:profile(id) end)
    local clickables = {}
    local messages = {objects=setmetatable({}, {__mode="v"}), rows=setmetatable({}, {__mode="k"})}
    self = setmetatable({rule_numbers={}, rules={}, owners={}, enactment_rules={}, player_actions={},
        quoted={}, action_rules={}, origins={}, effects=SILENT, panels={}, clickables=clickables, messages=messages,
        events={}, event_checks={}, event_names={}, named_events={}, listener_stack={}, timing=0,
        statement_defines={},
        event_log=event_log, event_count=event_log:latest(), people=known, enacting=0,
        building={}, find_message=find_message}, Sandbox)
    -- Fails unless ($event is an event) declared the event with this stub
    local function check_is_event(stub)
        if not self.events[stub] then error("(" .. analysis.event_pattern(self, stub) .. ") isn't an event.", 0) end
    end
    local function id_of(value) return known.ids[value] end
    -- An event's argument as the event log keeps it. A message is kept as its reference,
    -- like "(Message 12)". (Message 12) gives the message again.
    local function kept(value)
        local row = messages.rows[value]
        if row then return references.message(row.id) end
        return value
    end
    -- A query's values with each message as its reference (see kept)
    local function kept_values(values)
        local copy = {n=values.n}
        for i, value in next, values do copy[i] = kept(value) end
        return copy
    end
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
    -- Note that the running enactment changes a definition that isn't an action, like a
    -- panel. The definition as code is `before`, then the label of the action `stub` if
    -- `stub` is non-nil, and then `after`. An example is 'panel "Scoreboard"' (see
    -- Sandbox:finish_enactment). The label is the kernel's work, so it doesn't count against
    -- the code's limits.
    local function changed_definition(before, stub, after, key)
        if key and self.statement_changes then self.statement_changes[key] = true end
        if not (self.enactment and self.enactment.before) then return end
        local label = stub and Limits.run_unlimited(self.label, self, stub) or ""
        self.enactment.definitions[before .. label .. (after or "")] = true
    end
    -- The clickable entry for a stub. If the stub isn't clickable yet, this function makes
    -- it clickable.
    local function clickable(stub, pattern)
        if type(stub) ~= "string" or type(pattern) ~= "string" then error("Only an action can be clickable.", 0) end
        if not clickables[stub] then
            clickables[stub] = {pattern=pattern, sections={}}
            changed_definition("", stub, " is clickable", "clickable " .. stub)
        end
        return clickables[stub]
    end
    -- Charge some instructions against the limits of the code that's running
    local function charge(cost)
        local limits = self.nomsu.limits
        if limits and limits.instructions then limits.instructions = limits.instructions - cost end
    end
    -- Charge a query of the events against the limits of the code that runs it (see
    -- Sandbox:atomically). The result is the number of the last event that the query can
    -- see. A query sees only the events that have happened by now. While the rules run in
    -- Sandbox.new, a query sees no events.
    local function query(stub, cost)
        check_is_event(stub)
        charge(cost)
        return self.setting_up and 0 or self.event_count
    end
    -- Everyone who has come to the game, sorted by ID, as people
    local function runtime_everyone()
        local list = {}
        for i, id in ipairs(self:everyone_ids()) do list[i] = self:person(id) end
        return list
    end
    -- Post a message. `parts` is the widgets of a view (see Sandbox:collect), and it's
    -- non-nil only for a message from the game that's a view. `thread` is the reference
    -- that the message's thread is about, like "(Proposal 7)", or nil for the general chat.
    -- If `thread` is nil, a person's message goes in the thread that they sent the request
    -- from (see Sandbox:handle). This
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
        -- Only a reference with a title has a thread (see Game:has_thread). Game:submit checks
        -- the title of a person's thread before the entry. Working out a title here would
        -- run the rules inside the rules, so a thread that the rules name only has to be a
        -- reference.
        if thread ~= nil and not self:reference(thread) then
            error("A thread has to be about something clickable, like (Proposal 7), not " .. tostring(thread) .. ".", 0)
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
    -- Make an event happen, and return the handle of the time that it happened. First,
    -- the kernel runs the event's checks (see Sandbox:guard). The event log keeps the
    -- event before any listener runs, so the listeners run after the event has happened.
    -- The log keeps the event's number, ordinal, time and arguments (see events.lua). The
    -- number counts events of every kind. The handle is the event's name with the
    -- ordinal, like "(Proposal 7)", or "(Event 12)" with the number for an event without
    -- a name. Each listener gets the original arguments. Each listener runs atomically,
    -- so a listener that fails does nothing. Each listener runs even if an earlier
    -- listener failed. While the rules run in Sandbox.new, the log doesn't keep events,
    -- because the log already has the events that happened when the rules were enacted.
    -- Then there's no handle.
    local function fire(stub, ...)
        check_is_event(stub)
        self:guard(stub, ...)
        local handle
        if not self.setting_up then
            local sequence = self.event_count + 1
            local ordinal = self.event_names[stub] and self.event_log:next_ordinal(stub) or sequence
            local stored = table.pack(...)
            for i = 1, stored.n do stored[i] = kept(stored[i]) end
            self.event_log:add(sequence, self.entry_number, self.now, stub, ordinal, id_of, stored.n,
                table.unpack(stored, 1, stored.n))
            self.event_count = sequence
            handle = self:handle_of(stub, sequence, ordinal)
            if self.dry_run then
                local text = Limits.run_unlimited(self.event_text, self, stub, stored)
                table.insert(self.dry_run.events, {handle=handle, text=text})
            end
            if stub == HIDDEN or stub == SHOWN then self:mark_hiding(stub, ...) end
        end
        -- Each listener calls its action by the action's stub, with the event's arguments in
        -- the listener's positions. The action runs as the listener's rule, in the place of
        -- the action, and not as the code that made the event happen (see Sandbox:guard).
        local args = table.pack(...)
        local function run(listener)
            local fn = rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(listener.action))
            if type(fn) ~= "function" then error("(" .. listener.label .. ") isn't an action.", 0) end
            if not listener.rule then error("(" .. listener.label .. ") isn't done by any rule.", 0) end
            local mapped = {}
            for i, position in ipairs(listener.positions) do mapped[i] = args[position] end
            self:running(listener.rule, listener.action)
            table.insert(self.listener_stack, stub .. ": " .. listener.key)
            local done = table.pack(pcall(fn, table.unpack(mapped, 1, #listener.positions)))
            table.remove(self.listener_stack)
            self:finished()
            if not done[1] then error(done[2], 0) end
        end
        for _, listener in ipairs({table.unpack(self.events[stub] or {})}) do
            local ok, err = pcall(self.atomically, self, run, listener)
            if not ok then
                if type(err) == "table" and err.limit then error(err, 0) end
                self:listener_failed(stub, listener, err)
            end
        end
        return handle
    end
    -- The handler for each type of request. Rules set the handlers with (when $player says
    -- ...).
    local handlers = {}
    self.handlers = handlers
    -- The kernel's widgets go in the view that the sandbox is computing (see
    -- Sandbox:collect)
    local function add_part(part)
        local building = self.building[#self.building]
        if not building then
            error("Widgets, like (show $text), can only be shown in a panel, a menu or a message.", 0)
        end
        building[#building + 1] = views.widget(part)
    end
    -- Each value as text, the way Nomsu writes "$value"
    local function texts(...)
        local list = {}
        for i, value in ipairs({...}) do list[i] = Text(value) end
        return list
    end
    -- The actions that the kernel gives the rules, by stub (see kernel_md). Each action's
    -- pattern comes from the stub and the names of the function's parameters, like
    -- (post $message to $people).
    local actions = {
        -- The text that the rules print goes to the server's log
        ["print"]=function(...) self.effects.print(Text(...) .. "\n") end,
        -- Code refers to people by their IDs, never by their names. People's names can
        -- change. The page lets people type @alice for (Person "guest:alice").
        ["Person"]=function(id) return self:person(self:referred(id, "Person")) end,
        ["everyone"]=runtime_everyone,
        ["1 is a person"]=function(value) return self.people.ids[value] ~= nil end,
        -- A time as text that the page shows like "3 hours ago" and keeps up to date. The
        -- time is in seconds since 1970, like (now). For example, "Proposed $(Timestamp
        -- $when)".
        ["Timestamp"]=references.timestamp,
        -- A rule, by its number, as text that the page shows as a link to the rule, like
        -- "$(Rule 6)"
        ["Rule"]=references.rule,
        ["now"]=function()
            if not self.now then error("The time is only known while the game handles something.", 0) end
            return seconds(self.now)
        end,
        ["Message"]=function(id)
            if messages.rows[id] then return id end
            return self:message(self:referred(id, "Message"))
        end,
        ["1 is a message"]=function(value) return messages.rows[value] ~= nil end,
        -- When an event happened, in seconds since 1970, by the handle of the time (see
        -- kernel_fire)
        ["the time of"]=function(handle)
            charge(QUERY_COST)
            local sequence, _, when = self:occurrence(handle)
            if not sequence then error("That isn't a time that an event happened, like (Event 12).", 0) end
            return seconds(when)
        end,
        ["1 as a reference to"]=function(text, name)
            local stub, args = self:reference(text)
            if stub ~= name then
                error("That isn't a reference to " .. tostring(name) .. ", like (" .. tostring(name) .. " ...).", 0)
            end
            if #args == 1 then return args[1] end
            return args
        end,
        ["1 was sent"]=function(person, message)
            local row = message_row(message, "Only a message can be sent to someone")
            -- Everyone can read a thread (see post)
            if row.thread and not row.private then return true end
            local id = known.ids[person]
            for _, recipient in ipairs(row.to) do
                if recipient == id then return true end
            end
            return false
        end,
        ["post 1 to"]=function(message, people) post(message, people, nil, nil) end,
        ["post 1 to 2 in"]=function(message, people, thread) post(message, people, nil, thread) end,
        ["show"]=function(text) add_part({kind="text", text=Text(text)}) end,
        ["show heading"]=function(text) add_part({kind="heading", text=Text(text)}) end,
        ["show code"]=function(code) add_part({kind="code", code=Text(code)}) end,
        ["show rule"]=function(number) add_part({kind="rule", number=number}) end,
        ["show header"]=function(...) add_part({kind="header", cells=texts(...)}) end,
        ["show row"]=function(...) add_part({kind="row", cells=texts(...)}) end,
        ["show changes"]=function(code)
            if type(code) ~= "string" then error("Only code (as text) can be shown as changes.", 0) end
            for _, part in ipairs(self:changes(code)) do add_part(part) end
        end,
        ["button 1 fills"]=function(label, text) add_part({kind="button", label=Text(label), fill=Text(text)}) end,
        ["disabled button"]=function(label) add_part({kind="button", label=Text(label), disabled=true}) end,
        ["disabled button 1 because"]=function(label, reason)
            add_part({kind="button", label=Text(label), disabled=true, reason=Text(reason)})
        end,
        ["remove panel"]=function(name)
            self:may_define("Panels")
            if named(self.panels, name) then
                changed_definition('panel "' .. name .. '"', nil, nil, "panel " .. name)
            end
            remove_named(self.panels, name)
        end,
        -- Cancel a timer, by its handle, and ask whether a timer is still scheduled (see
        -- timers.lua)
        ["cancel"]=function(timer) self:cancel(timer) end,
        ["1 is pending"]=function(timer) return self:is_pending(timer) end,
        -- Enact a proposal's code (see Sandbox:enact_proposal)
        ["enact the proposal"]=function(prop) self:enact_proposal(prop) end,
        -- What enacting a proposal would do now, as a report (see Sandbox:dry_run_of).
        -- Nothing that the proposal's code does lasts.
        ["the effects of enacting the proposal"]=function(prop)
            return report_copy(self:dry_run_of(prop), self.people)
        end,
        -- The problem with enacting a proposal now, or nil (see Sandbox:try_enacting)
        ["try enacting the proposal"]=function(prop) return self:try_enacting(prop) end,
        -- The proposal whose code is running, or nil. A dry run sets it too.
        ["the proposal being enacted"]=function() return self.proposal end,
        -- An action as people write it, like "censor $message $why", from its stub
        ["the action pattern for"]=function(stub) return analysis.event_pattern(self, stub) end,
        -- Call an action by its stub, with a list of arguments
        ["call the action 1 with"]=function(stub, args)
            local fn = type(stub) == "string" and rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(stub))
            if type(fn) ~= "function" then error("(" .. tostring(stub) .. ") isn't an action.", 0) end
            args = type(args) == "table" and args or {}
            return fn(table.unpack(args, 1, args.n or #args))
        end,
        -- Some definitions and everything that they call, directly or not, as a sorted list
        -- of keys like "action decide 1" (see Sandbox:reach)
        ["everything that 1 calls"]=function(keys) return self:reach(keys) end,
        -- The actions that a rule's code calls, as a sorted list of stubs. A rule is a
        -- number or a reference, like (Rule 6).
        ["the calls in rule"]=function(rule)
            local number = tonumber(rule) or tonumber(string.match(tostring(rule), "^%(Rule (%d+)%)$"))
            local found, list = {}, {}
            -- The calls are cached only sometimes, so parsing them can't count against the
            -- limits of the running code (I1)
            local calls_in = Limits.run_unlimited(self.calls_in, self, number and self:rule_code(number) or "")
            for _, calls in next, calls_in do
                for called in next, calls do found[called] = true end
            end
            for called in next, found do list[#list + 1] = called end
            table.sort(list)
            return list
        end,
        -- The calls in some code, by the stub of each action that the code defines. The
        -- code's own calls are under "". Each entry is a sorted list of stubs.
        ["the calls in code"]=function(code)
            local result = {}
            for defined, calls in next, self:calls_in(Text(code)) do
                local list = {}
                for called in next, calls do list[#list + 1] = called end
                table.sort(list)
                result[defined] = list
            end
            return result
        end,
        ["handle"]=function(event)
            -- The rules can only handle the request that the sandbox is handling, from the
            -- person who sent the request. Otherwise a rule could make up a request, like a
            -- request from someone else.
            if event == nil or event ~= self.nomsu.environment.RUNTIME_ENV.event then
                error("Only the request that's being handled can be handled.", 0)
            end
            -- The rules can change $event, so the kernel uses its own copy of the request
            event = self.handling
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
    }
    -- The functions that the Lua code of the kernel's macros calls, by name. Each function
    -- is a global with "kernel_" before its name, like kernel_fire. In Nomsu, kernel_fire
    -- is the action (kernel fire $stub $...). No variable has that Lua name. Replacing one
    -- of these functions is changing an action, so the change needs authority like any
    -- other.
    local internals = {
        -- Post a message from the game that's a view. fn() adds the view's widgets (see
        -- Sandbox:collect). If the view has no widgets, this function posts nothing.
        post_view=function(recipients, fn, thread)
            local parts = self:collect(fn)
            if #parts == 0 then return end
            local ok, serialized = pcall(store.serialize, parts)
            if not ok or #serialized > MAX_PANEL then
                error("This message can't be posted: " .. (ok and "it's too big" or serialized), 0)
            end
            post({text=views.text_of(parts)}, recipients, parts, thread)
        end,
        -- Send a view with a title back to the person whose request the game is handling.
        -- fn() adds the view's widgets (see Sandbox:collect). If the view has no widgets,
        -- this function sends nothing. The sandbox checks the limits itself, so a replay
        -- fails in the same places as the first run (I1). A replay doesn't run the code
        -- that the first run tried (see Sandbox:try_enacting). So a reply from code that's
        -- being tried doesn't count, and goes nowhere.
        reply_view=function(title, fn)
            if self.effects == SILENT then return end
            local handling = self.handling
            if not handling then error("Only the rules that handle a request can reply to the request.", 0) end
            if type(title) ~= "string" then error("A reply's title has to be text.", 0) end
            local parts = self:collect(fn)
            if #parts == 0 then return end
            local reply = {title=title, parts=parts}
            local ok, serialized = pcall(store.serialize, reply)
            if not ok or #serialized > MAX_PANEL then
                error("This reply can't be sent: " .. (ok and "it's too big" or serialized), 0)
            end
            if handling.replies >= MAX_REPLIES then
                error("That's too many replies to one request (the limit is " .. MAX_REPLIES .. ").", 0)
            end
            handling.replies = handling.replies + 1
            self.effects.reply(reply)
        end,
        add_part=add_part,
        button_code=function(templates, values) return views.button_code(self, templates, values) end,
        -- Send a request (plain data) to the game, and return the game's answer. A player's
        -- action sends a request (see (when $person says ...)). In the game's own
        -- sandbox, sending a request does nothing.
        send=function(request) self.effects.send(request) end,
        -- The handler for a type of request (see (when $person says ...))
        set_handler=function(type, handler)
            self:may_define("What players can say", handler)
            handlers[type] = self:attributed(handler, analysis.rule_of(self, handler), type)
        end,
        player_action=function(stub, fn, quoted)
            self:may_define("What players can say", fn)
            if type(stub) ~= "string" or type(fn) ~= "function" or type(quoted) ~= "table" then
                error("A player's action needs a stub, a function, and which arguments are code.", 0)
            end
            self.player_actions[stub] = fn
            self.quoted[stub] = quoted
        end,
        panel=function(name, fn)
            self:may_define("Panels", fn)
            if type(name) ~= "string" or type(fn) ~= "function" then
                error("A panel needs a name and a function.", 0)
            end
            define_named(self.panels, name, fn)
            changed_definition('panel "' .. name .. '"', nil, nil, "panel " .. name)
        end,
        -- A call of a clickable action gives the call's text, like "(Proposal 15)", unless
        -- something defines the action. People's sandboxes work the same way. So the rules
        -- can write a reference as a call, like (post $message to $people in (Proposal
        -- 15)).
        clickable=function(stub, pattern)
            self:may_define("What's clickable")
            clickable(stub, pattern)
            -- The kernel makes its own clickable actions before the sandbox exists, and
            -- defines those actions itself.
            local runtime, id = self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(stub)
            if runtime and rawget(runtime, id) == nil then
                runtime[id] = function(...) return references.call(pattern, {...}) end
            end
        end,
        menu=function(stub, pattern, name, fn)
            self:may_define("Menus", fn)
            if type(name) ~= "string" or type(fn) ~= "function" then
                error("A section of a menu needs a name and a function.", 0)
            end
            define_named(clickable(stub, pattern).sections, name, fn)
            changed_definition('menu "' .. name .. '" on ', stub, nil, "menu " .. stub .. ": " .. name)
        end,
        title_of=function(stub, pattern, fn)
            self:may_define("Titles", fn)
            clickable(stub, pattern).title = fn
            changed_definition("title of ", stub, nil, "title " .. stub)
        end,
        remove_menu=function(stub, _, name)
            self:may_define("Menus")
            if clickables[stub] and named(clickables[stub].sections, name) then
                changed_definition('menu "' .. name .. '" on ', stub, nil, "menu " .. stub .. ": " .. name)
                remove_named(clickables[stub].sections, name)
            end
        end,
        -- Define an event with its checks (see (... is an event with checks ...)).
        -- `checks` is nil only for the kernel's own events. `name` and `pattern` are the
        -- stub and pattern of the event's name, like "Proposal" and "Proposal $", or nil.
        -- Defining an event again replaces its checks, and keeps its listeners and the
        -- times it happened. An event keeps its name, since the handles of its times use
        -- the name.
        event=function(stub, fn, checks, name, pattern)
            self:may_define("Events", checks)
            local count = debug.getinfo(fn, "u").nparams
            if count > events.MAX_ARGUMENTS then
                error("An event can have at most " .. events.MAX_ARGUMENTS .. " arguments.", 0)
            end
            if KERNEL_ONLY[stub] and not self.loading_kernel then
                error("Only the kernel defines (" .. analysis.event_pattern(self, stub) .. "), since only the "
                    .. "kernel records it.", 0)
            end
            if KERNEL_SHAPED[stub] and count ~= KERNEL_SHAPED[stub] then
                error("The kernel reads (" .. string.gsub(stub, "%f[%w]%d+%f[%W]", "$") .. ") with "
                    .. KERNEL_SHAPED[stub] .. " arguments, so the event has to have " .. KERNEL_SHAPED[stub]
                    .. " arguments.", 0)
            end
            local old_name = self.event_names[stub]
            if self.events[stub] and (old_name and old_name.stub) ~= name then
                error("An event keeps the name that it was first defined with.", 0)
            end
            if name and self.named_events[name] and self.named_events[name] ~= stub then
                error("Another event is already called (" .. pattern .. ").", 0)
            end
            if name and not old_name then
                self.event_names[stub], self.named_events[name] = {stub=name, pattern=pattern}, stub
                clickable(name, pattern)
                local runtime, id = self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(name)
                if rawget(runtime, id) == nil then
                    runtime[id] = function(...) return references.call(pattern, {...}) end
                end
            end
            self.events[stub] = self.events[stub] or {}
            self.event_checks[stub] = checks and {fn=checks, rule=analysis.rule_of(self, checks)} or nil
            return fn
        end,
        fire=fire,
        -- Do an action after an event, with the event's arguments in some positions (see
        -- macros.listener_of). The listener is plain data, and the kernel calls the action
        -- by its stub (see fire). The listener's rule is the rule whose code declares it.
        -- Doing the same action with the same arguments after the same event again
        -- replaces the listener.
        after=function(stub, action, positions, label)
            self:may_define("What's done after an event")
            check_is_event(stub)
            if type(action) ~= "string" or type(positions) ~= "table" or type(label) ~= "string" then
                error("What's done after an event needs an action, positions and a label.", 0)
            end
            local key = action .. " <- " .. table.concat(positions, " ")
            local rule = analysis.rule_of(self, debug.getinfo(2, "f").func)
            local listeners = self.events[stub]
            changed_definition("after ", stub, " do (" .. label .. ")", "listener " .. stub .. ": " .. key)
            for _, listener in ipairs(listeners) do
                if listener.key == key then
                    listener.label, listener.rule = label, rule
                    return
                end
            end
            listeners[#listeners + 1] = {key=key, action=action, positions=positions, label=label, rule=rule}
        end,
        stop_doing=function(stub, action, positions, label)
            local key = action .. " <- " .. table.concat(positions, " ")
            self:may_define("What's done after an event")
            for i, listener in ipairs(self.events[stub] or {}) do
                if listener.key == key then
                    table.remove(self.events[stub], i)
                    changed_definition("after ", stub, " do (" .. listener.label .. ")",
                        "listener " .. stub .. ": " .. key)
                    return
                end
            end
            error("(" .. tostring(label) .. ") isn't done after (" .. analysis.event_pattern(self, stub) .. ").", 0)
        end,
        -- The queries of the events. Each query gets an event's stub, a mask and values.
        -- The event's arguments have to match the mask and values (see events.lua and
        -- kernel_macros.lua).
        -- The handle of the last time that an event happened (see kernel_fire), or nil if
        -- the event hasn't happened. Only the times after the event numbered `after`
        -- count. If `set` is given, set(...) gets the captured arguments of the last
        -- time, or nils if the event hasn't happened.
        last_time=function(stub, mask, values, set, after)
            values = kept_values(values)
            local upto = query(stub, QUERY_COST)
            local found = table.pack(self.event_log:last(stub, mask, values, id_of, person_with_id, after or 0, upto))
            if set then set(table.unpack(found, 3, 2 + #mask)) end
            return found[1] and self:handle_of(stub, found[1], found[2])
        end,
        -- The number of the last time an event happened, or 0 if it hasn't
        last_sequence=function(stub, mask, values)
            values = kept_values(values)
            local upto = query(stub, QUERY_COST)
            return (self.event_log:last(stub, mask, values, id_of, person_with_id, 0, upto)) or 0
        end,
        -- The greatest of some event numbers (see macros.since_query)
        latest=function(...)
            local latest = 0
            for i = 1, select("#", ...) do latest = math.max(latest, (select(i, ...))) end
            return latest
        end,
        -- Whether a handle is a time that an event happened, with arguments that match.
        -- If `set` is given, set(...) gets the captured arguments, or nils if the handle
        -- doesn't match.
        is_the_time=function(handle, stub, mask, values, set)
            values = kept_values(values)
            local upto = query(stub, QUERY_COST)
            local sequence, found_stub = self:occurrence(handle)
            local found = {}
            if sequence and found_stub == stub and sequence <= upto then
                found = table.pack(self.event_log:last(stub, mask, values, id_of, person_with_id, sequence - 1,
                    sequence))
            end
            if set then set(table.unpack(found, 3, 2 + #mask)) end
            return found[1] ~= nil
        end,
        -- How many times an event has happened. If `since` is given, the count includes
        -- only events after the event numbered `since`.
        count_times=function(stub, mask, values, since)
            values = kept_values(values)
            local upto = query(stub, QUERY_COST)
            return self.event_log:count(stub, mask, values, id_of, since or 0, upto)
        end,
        -- An iterator over the times an event has happened, oldest first or newest first.
        -- The iterator gives each time's handle and captured arguments.
        each_time=function(stub, mask, values, newest_first)
            values = kept_values(values)
            local upto = query(stub, QUERY_COST)
            local next_time = self.event_log:each(stub, mask, values, id_of, person_with_id, upto, newest_first)
            return function()
                query(stub, VISIT_COST)
                local found = table.pack(next_time())
                if found[1] == nil then return nil end
                return self:handle_of(stub, found[1], found[2]), table.unpack(found, 3, found.n)
            end
        end,
        -- The person whose request matches a pattern, and whether a person's request does
        -- (see Sandbox:saying)
        saying=function(stub, mask, values) return self:saying(stub, mask, values) end,
        is_saying=function(person, stub, mask, values)
            return person ~= nil and self:saying(stub, mask, values) == person
        end,
        -- Run an action, and then undo everything that it did (see Sandbox:undone)
        undone=function(fn) return self:undone(fn) end,
        -- The reason for an action in code that isn't in a definition, like a proposal's
        -- one-time code (see (because $reason))
        because=function(reason) return {text=reason, proposal=self.proposal} end,
        -- Stop an event because a subject lacks something (see ($subject lacks $reason)).
        -- `source` is the place in the code, for the error.
        lacks=function(source, subject, reason)
            local dry_run = self.dry_run
            if dry_run and subject == dry_run.prop then
                if self:unprotected_listener() then
                    error("Only a protected listener can say that a proposal lacks something.", 0)
                end
                local text = Text(reason)
                if not dry_run.seen[text] then
                    dry_run.seen[text] = true
                    table.insert(dry_run.lacks, text)
                end
                return
            end
            local message
            if self.handling and subject == self.handling.person then
                message = "You lack " .. Text(reason) .. "."
            else
                message = Text(subject) .. " lacks " .. Text(reason) .. "."
            end
            self.nomsu.environment.RUNTIME_ENV.at_1_fail(source, "Denied: " .. message)
        end,
        schedule=function(stub, args, delay, interval) return self:schedule(stub, args, delay, interval) end,
        -- The sandbox runs these functions as the rules' code (see Sandbox:handle and
        -- Sandbox:view_panel).
        run_timers=function() self:run_timers() end,
        view_panel=function()
            local viewing = self.viewing
            if not viewing then error("Panels can only be worked out by the game.", 0) end
            return self:collect(viewing.fn, viewing.viewer)
        end,
        view_title=function()
            local viewing = self.viewing
            if not viewing then error("Titles can only be worked out by the game.", 0) end
            return viewing.fn()
        end,
    }
    -- The functions that the kernel's macros call as Nomsu compiles code (see kernel.nom).
    -- Each function takes syntax trees and gives Lua code, or fails with a compile error.
    local compile_helpers = {
        -- A reference to the rule of the definition that contains a syntax tree, or nil if
        -- the tree isn't in a definition, like a proposal's one-time code (see
        -- Sandbox:run_rule)
        definition_rule_of=function(tree)
            local text = self.nomsu.environment.SOURCES[tree.source.filename]
            local number = self.rule_numbers[text]
            return number and self.statement_defines[text] and references.rule(number) or nil
        end,
        -- The Lua code that a button runs (see views.button_lua)
        button_code_for=function(body) return views.button_lua(self.nomsu.environment, body, clickables) end,
        -- The stub and pattern of a call that's made clickable, as Lua code. `call` is a
        -- syntax tree. If `now` is set and a rule is being enacted, the call is clickable at
        -- once. Then the rest of the rule can use the clickable call. For example, a button
        -- can call (vote yes on (Proposal $id)), and the button is compiled before the rule
        -- runs.
        clickable_call=function(call, now)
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
        -- The Lua code for the kernel's macros (see kernel_macros.lua)
        events_in=macros.events_in,
        listener_of=function(event, call, when)
            return macros.listener_of(self.nomsu.environment, event, call, when)
        end,
        -- While code is tried, the actions that the code names count as calls. So the trial
        -- reports a name that isn't an action (see analysis.with_calls_gathered).
        stubs_of=function(block)
            return macros.stubs_of(self.nomsu.environment, block, "an action, like (actions: censor $message $why)",
                self.named)
        end,
        stub_of=function(tree, example)
            return macros.stub_of(self.nomsu.environment, tree, example or "an action, like (censor $message $why)",
                self.named)
        end,
        match_query=macros.match_query,
        since_query=macros.since_query,
        times_loop=macros.times_loop,
        check_state_predicate=macros.check_state_predicate,
        saying_query=function(pattern) return macros.saying_query(self.nomsu.environment, pattern) end,
    }
    -- The Lua code that defines an event (see (... is an event with checks ...)). `name`
    -- is the event's name, like (Proposal $n), or nil. `checks` is the Lua code of the
    -- function that runs the checks. Only the kernel defines events without checks.
    compile_helpers.event_lua = function(event, name, checks)
        local env = self.nomsu.environment
        if type(event) ~= "table" or event.type ~= "Action" then
            env.at_1_fail(event, "Compile error: An event has to be an action.")
        end
        if checks == nil and not self.loading_kernel then
            env.at_1_fail(event, "Compile error: An event needs checks, like `with checks: do nothing`.")
        end
        local names = {}
        for i, arg in ipairs(event:get_args()) do
            if arg.type ~= "Var" then
                env.at_1_fail(arg, "Compile error: Each of an event's arguments has to be a variable.")
            end
            names[i] = env:compile(arg):text()
        end
        local stub, params = event:get_stub(), table.concat(names, ", ")
        local quoted = Text.as_lua(stub)
        local lua = LuaCode(Text.as_lua_id(stub), " = kernel_event(", quoted, ", function(", params,
            ") return kernel_fire(", quoted, #names > 0 and ", " or "", params, ") end, ")
        lua:add(checks or "nil")
        if name ~= nil then
            local args = type(name) == "table" and name.type == "Action" and name:get_args() or {}
            if #args ~= 1 or args[1].type ~= "Var" then
                env.at_1_fail(name, "Compile error: An event's name has one variable for the number, "
                    .. "like (Proposal $n).")
            end
            lua:add(", ", compile_helpers.clickable_call(name, true))
        end
        lua:add(");")
        return lua
    end
    local environment = {}
    for name, fn in pairs(internals) do environment["kernel_" .. name] = fn end
    for stub, fn in pairs(actions) do environment[Text.as_lua_id(stub)] = fn end
    for stub, fn in pairs(stdlib) do environment[Text.as_lua_id(stub)] = fn end
    self.fire = fire
    self.nomsu = nomsu.Runtime{
        print=function(text) self.effects.print(text) end,
        environment=environment,
        modules={kernel=kernel_code},
        limits=REPLAYED_LIMITS,
    }
    -- The compile-time helpers go on the root, and not in the runtime's environment. A
    -- sealed sandbox compiles code with everything on the root, but the rules' runtime only
    -- gets the runtime's environment (see make_sandbox in Nomsu). So the rules can't call
    -- the helpers.
    for name, fn in pairs(compile_helpers) do self.nomsu.root[name] = fn end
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
    self.nomsu.limits, self.loading_kernel = nil, true
    assert(self.nomsu:run("use \"kernel\""))
    self.nomsu.limits, self.loading_kernel = REPLAYED_LIMITS, nil
    self.nomsu:seal()
    -- The rules can't exit, and they can't ask for the server's input. Asking for input
    -- would stop the game while the server waits.
    local runtime = self.nomsu.environment.RUNTIME_ENV
    runtime.ask = nil
    runtime.exit = nil
    runtime.quit = nil
    -- The starting rules define the players' (say $message) in place of Nomsu's (say), which
    -- writes to the server's output
    runtime.say = nil
    runtime.say_1_inline = nil
    -- (try $action if it fails with $msg $fallback) gives the rules an error as only its
    -- message, like "Too late!". The rules can keep the message, like in an event.
    -- Nomsu's whole error text names chunks of code by the order that they ran in, and a
    -- replay runs fewer chunks, so the whole text would differ in a replay (I1). An error
    -- that isn't text, like going over a limit, stays as it is.
    runtime.enhance_error = function(err)
        if type(err) ~= "string" then return enhance_error(err) end
        return Limits.run_unlimited(short, err)
    end
    -- An error or a yield inside a coroutine would leave a rule on the stack of the rules
    -- whose code is running (see Sandbox:attributed). Then other code would run as that
    -- rule. So the rules can't use coroutines.
    for _, name in ipairs({"yield", "resume", "coroutine_status_of", "coroutine_wrap", "coroutine_from",
            "coroutine_values"}) do
        runtime[name] = nil
    end
    -- The globals that the rules can't replace, with their values (see
    -- Sandbox:check_variables). These are the kernel's internals, Nomsu's own actions and
    -- Lua's functions. Compiled macros call some of them by another name, like kernel_fire
    -- and at_1_fail for (fail $msg). The call graph only sees the macro's stub, so
    -- replacing one of these globals would change the constitution unseen. Rules can
    -- redefine the kernel's actions and the stdlib's actions, since the call graph sees the
    -- calls of those actions.
    self.base = {}
    for name, value in next, runtime do self.base[name] = value end
    for stub in pairs(actions) do self.base[Text.as_lua_id(stub)] = nil end
    for stub in pairs(stdlib) do self.base[Text.as_lua_id(stub)] = nil end
    -- `rule_stack` lists the rules whose code is running, with the innermost last (see
    -- Sandbox:calling_rule). `wrapped` has the original function of each of the kernel's
    -- wrappers (see Sandbox:attributed). `calls` has the calls in each chunk of code, by
    -- the chunk's text (see analysis.calls_by_definition).
    self.rule_stack, self.wrapped, self.calls = {}, setmetatable({}, {__mode="k"}), {}
    -- The functions in Nomsu's globals that Sandbox:wrap_actions has looked at.
    self.looked_at = setmetatable({}, {__mode="k"})
    -- `definition_stack` goes with `rule_stack`. `definition_stack` says which
    -- definition's code is running. Each entry is an action's stub, a request type for a
    -- request's handler, or false (see Sandbox:attributed).
    self.definition_stack = {}
    local enactments = self.event_log.enactments:all()
    if #enactments == 0 then error("The game's database has no rules.", 0) end
    self.problems, self.now, self.setting_up = {}, time, true
    -- The rules' random numbers are the same each time that the rules run again
    self.nomsu.environment.RANDOM.seed(1)
    for number, enactment in ipairs(enactments) do
        self.last_message = enactment.last_message
        for _, planned in ipairs(self:plan(enactment.code)) do
            local ok, err = self:run(function() self:run_rule(planned, number) end, SILENT)
            if not ok then self.problems[#self.problems + 1] = "rule " .. planned.number .. ": " .. describe(err) end
        end
    end
    for name, value in pairs(self.base) do
        if rawget(self.nomsu.environment.RUNTIME_ENV, name) ~= value then
            self.problems[#self.problems + 1] = self:base_problem(name)
        end
    end
    -- The rules' actions are wrapped like the actions of a rule that's enacted later (see
    -- Sandbox:enact_proposal). So the kernel knows which definition's code is running (see
    -- Sandbox:guard).
    self:wrap_actions()
    self.enacting, self.now, self.setting_up, self.last_message = 0, nil, nil, nil
    self.compiling = nil
    return self
end

-- A sandbox for a new game. The game's database forgets its enactments, and keeps the
-- starting rules instead (see Sandbox.new). `rules` is a list of the starting rules' code
-- (see Sandbox.starting_rules). The default is the starting rules in rules/*.nom. A
-- starting rule that fails is the kernel's error. Then the kernel records the starting
-- rules' definitions (see Sandbox:record_definitions).
function Sandbox.start(event_log, find_message, rules)
    event_log.enactments:forget_all()
    rules = rules or default_rules
    for number, code in ipairs(rules) do event_log.enactments:add(number, nil, code, nil, nil, 0) end
    local sandbox = Sandbox.new(event_log, find_message)
    if #sandbox.problems > 0 then error("A starting rule failed: " .. sandbox.problems[1], 0) end
    local ok, err = sandbox:run(function()
        for _, code in ipairs(rules) do
            for _, statement in ipairs(analysis.split(sandbox, code) or {}) do sandbox:record_definitions(statement) end
        end
    end, SILENT)
    if not ok then error("Recording the starting rules failed: " .. describe(err), 0) end
    return sandbox
end

-- The start of the text that reports a listener's failure, like 'Doing (check the outcome
-- of $prop) after ($person voted $vote on $prop) failed: '
function Sandbox:failed_step(stub, listener)
    return "Doing (" .. listener.label .. ") after (" .. analysis.event_pattern(self, stub) .. ") failed: "
end

-- Report that a listener for an event failed. The report is printed for the server's log,
-- and the person who sent the request gets a message about the failure.
function Sandbox:listener_failed(stub, listener, err)
    local what = self:failed_step(stub, listener)
    self.effects.print(what .. for_log(err) .. "\n")
    local id = self.handling and self.people.ids[self.handling.person]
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

-- Call fn(), and then undo everything that fn did, like a rolled-back transaction (see
-- Sandbox:atomically). Return fn's result as plain data (see Sandbox:plain). If fn fails,
-- this function raises fn's error after the rollback. Like Sandbox:atomically, the
-- rollback keeps fn's instructions counted and keeps the results of fn's tries and
-- restart checks.
local KEPT_RESULT = {}
function Sandbox:undone(fn)
    local ok, err = pcall(self.transaction, self, function()
        local worked, result = pcall(fn)
        if worked then worked, result = pcall(self.plain, self, result) end
        error({KEPT_RESULT, worked, result, Limits.remaining_instructions(),
            self.tries, {table.unpack(self.tried, 1, self.tries)},
            self.checks, {table.unpack(self.checked, 1, self.checks)}}, 0)
    end)
    assert(not ok)
    if type(err) ~= "table" or err[1] ~= KEPT_RESULT then error(err, 0) end
    local worked, result, remaining, tries, tried, checks, checked = table.unpack(err, 2, 8)
    local limits = self.nomsu.limits
    if limits and limits.instructions and remaining ~= math.huge then
        limits.instructions = limits.instructions - (Limits.remaining_instructions() - remaining)
    end
    self.tries, self.checks = tries, checks
    for i = 1, tries do self.tried[i] = tried[i] end
    for i = 1, checks do self.checked[i] = checked[i] end
    if not worked then error(result, 0) end
    return self:from_plain(result)
end

-- Enact a proposal's code. The kernel reads the proposal's author and code from the
-- proposal's event, ($author proposed $code). Enacting runs the code and makes each of the
-- code's top-level statements a rule (see Sandbox:plan). While the code runs, the proposal
-- is the proposal being enacted. Then the kernel records (proposal $prop was enacted). If
-- the code fails or doesn't compile, it has done nothing, and none of its statements are
-- rules. So the rules show everything that's in force (I8). The caller gets the error. If
-- the caller catches the error, it carries on, and the steps that led to the enactment
-- still count, like the vote that approved the code. The proposal stays open.
--
-- Enacting also fails if running the rules again wouldn't define the same things (see
-- Sandbox:restart_problem). The server runs the rules again when it starts. The check runs
-- the rules again in a copy of the game, outside the limits of the running code. So the
-- check costs as much as starting the game.
function Sandbox:enact_proposal(prop)
    if self.viewing then error("A panel can't enact anything.", 0) end
    if self.setting_up then error("A rule can't enact anything while the rules run again.", 0) end
    if not self.entry_number then error("Proposals can only be enacted while the game handles an entry.", 0) end
    -- Code that's being enacted or tried can't enact other code. Otherwise a proposal's code
    -- could enact the proposal, and the trial of that enactment would try the code again.
    if self.enactment or self.proposal then
        error("Nothing can be enacted while other code is being enacted or tried.", 0)
    end
    local author, code = self:proposal_of(prop)
    if self:was_enacted(prop) then error(tostring(prop) .. " has already been enacted.", 0) end
    self:atomically(function()
        self.proposal = prop
        local enacted, err = self:run_as_enactment(code, function(fn) return run_in_limits(self.nomsu, fn) end,
            function()
                self:check_new_actions()
                self:check_variables()
            end)
        if not enacted then error(err, 0) end
        self:wrap_actions()
        self.enacting = self.enacting - 1
        self.event_log.enactments:add(self:enactment_count() + 1, self.entry_number, code,
            self.people.ids[author] or nil, tostring(prop), self.last_message or 0)
        local restart = self:check_restart()
        if restart then error("This wouldn't work the same after the game restarts: " .. restart, 0) end
        self:record_own(ENACTED, prop)
        self.proposal = nil
    end)
end

-- Record one of the events that only the kernel records (see KERNEL_ONLY). Rules can't make
-- those events happen.
function Sandbox:record_own(stub, ...)
    self.recording_own = true
    local ok, err = pcall(self.fire, stub, ...)
    self.recording_own = nil
    if not ok then error(err, 0) end
end

-- The author and the code of a proposal, from the proposal's event (see KERNEL_SHAPED). This
-- function fails if `prop` isn't the handle of a proposal that the rules can see.
function Sandbox:proposal_of(prop)
    local sequence, stub = self:occurrence(prop)
    if not sequence or stub ~= PROPOSED then error(tostring(prop) .. " isn't a proposal.", 0) end
    local author, code = self.event_log:arguments(sequence, function(id) return self:person(id) end)
    if type(code) ~= "string" then error(tostring(prop) .. " has no code.", 0) end
    return author, code
end

-- Whether the kernel has enacted a proposal
function Sandbox:was_enacted(prop)
    local upto = self.setting_up and 0 or self.event_count
    local function id_of(value) return self.people.ids[value] end
    return self.event_log:last(ENACTED, "=", {n=1, prop}, id_of, nil, 0, upto) ~= nil
end

-- Write the chat's marks for a message that was hidden or shown again (see kernel_fire).
-- `why` is the reason, as text or as the result of (because $reason). A reason from
-- (because $reason) shows the rule or the proposal that hid the message, like "spam
-- (Rule 10)".
function Sandbox:mark_hiding(stub, message, why)
    local row = self.messages.rows[message]
    local id = row and row.id or tonumber(string.match(tostring(message), "^%(Message (%d+)%)$"))
    if not id then return end
    if stub == SHOWN then
        self.effects.mark({message=id, kind="uncensor"})
        return
    end
    if type(why) == "table" and type(why.text) == "string" then
        why = why.text .. " " .. tostring(why.rule or why.proposal or "")
    end
    why = type(why) == "string" and string.sub(why, 1, MAX_FIELD) or ""
    self.effects.mark({message=id, kind="censor", value=why})
end

-- An event as code, like '(Person "carol") became a moderator', for a dry run's report
-- (see Sandbox:dry_run_of). `args` is the event's arguments as the event log keeps them.
-- Long text and text that isn't a reference are cut short.
function Sandbox:event_text(stub, args)
    local function value_text(value)
        local id = self.people.ids[value]
        if id then return references.person(id) end
        if type(value) == "string" then
            if self:reference(value) then return value end
            local line = self.summary(value)
            return '"' .. string.gsub(line, '["$\n]', "") .. '"'
        end
        if type(value) == "boolean" then return value and "(yes)" or "(no)" end
        if value == nil then return "(nil)" end
        if type(value) == "table" then return "{...}" end
        return tostring(value)
    end
    local used = 0
    local text = string.gsub(stub, "%f[%w]%d+%f[%W]", function(n)
        used = math.max(used, tonumber(n))
        return value_text(args[tonumber(n)])
    end)
    for i = used + 1, args.n or #args do text = text .. " " .. value_text(args[i]) end
    return (string.gsub(string.gsub(text, " ' ?", "'"), " : ", ": "))
end

-- The key of a listener whose action is running and that isn't protected, or nil. The kernel
-- asks the rules' (the "listener" $key is protected) about each listener on the stack (see
-- Sandbox:dry_run_of). A listener isn't protected if the answer isn't true, or if asking
-- fails.
function Sandbox:unprotected_listener()
    local protected = rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(PROTECTED))
    for _, key in ipairs(self.listener_stack) do
        local ok, answer = pcall(protected, "listener", key)
        if not (ok and answer == true) then return key end
    end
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
            local what = "after " .. stub .. " " .. i .. " " .. listener.key
            defined[what] = listener.label .. " " .. tostring(listener.rule)
        end
    end
    for stub, checks in next, self.event_checks do add("checks " .. stub, checks.fn) end
    for stub, name in next, self.event_names do defined["name " .. stub] = name.pattern end
    for kind, handler in next, self.handlers do add("handler " .. kind, handler) end
    for stub, fn in next, self.player_actions do add("player action " .. stub, fn) end
    return defined
end

-- An action as people write it, like "(censor $message $why)", from the action's stub, like
-- "censor"
function Sandbox:label(stub)
    return "(" .. analysis.event_pattern(self, stub) .. ")"
end

-- A person's profile, or nil if the person hasn't come to the game. A person's profile is
-- the profile in their last ($person set their profile to $profile) event. While the rules
-- run again (see Sandbox.new), nobody has a profile. So a rule that runs again defines the
-- same things whoever has come to the game since.
function Sandbox:profile(id)
    if self.setting_up or type(id) ~= "string" then return nil end
    return self.event_log:latest_second(PROFILED, id, self.event_count, function(other) return self:person(other) end)
end

-- The IDs of everyone who has come to the game, in the order that they came. It doesn't
-- say who's online. While the rules run again, the list is empty, like Sandbox:profile.
function Sandbox:everyone_ids()
    if self.setting_up then return {} end
    return self.event_log:firsts(PROFILED, self.event_count)
end

-- The number of people who have come to the game
function Sandbox:everyone_count()
    return #self:everyone_ids()
end

-- Everyone's profile, by their ID
function Sandbox:profiles()
    local profiles = {}
    for _, id in ipairs(self:everyone_ids()) do profiles[id] = self:profile(id) end
    return profiles
end

-- The number of rules, including the rules that aren't in force any more. Rules are
-- numbered from 1, and a number is never used again.
function Sandbox:rule_count()
    return #self.rules
end

-- The number of enactments (see enactment_log.lua)
function Sandbox:enactment_count()
    return self.event_log.enactments:count()
end

-- The code of the rule with a number, as the rule's latest version, or nil if there's no
-- such rule
function Sandbox:rule_code(number)
    local rule = self.rules[number]
    return rule and rule.versions[#rule.versions].code
end

-- The code of every rule's latest version, in order of the rules' numbers
function Sandbox:rule_texts()
    local texts = {}
    for number = 1, #self.rules do texts[number] = self:rule_code(number) end
    return texts
end

-- Whether the rule with a number is in force. A note is always in force. A statement that
-- ran once isn't, and neither is a statement that removed a definition. A definition is
-- in force while the rule defines any of its keys. A lasting statement without keys, like
-- (schedule ... every ...), is in force for good.
function Sandbox:rule_in_force(number)
    local rule = self.rules[number]
    if not rule then return false end
    local version = rule.versions[#rule.versions]
    if version.kind == "note" then return true end
    if version.kind == "once" or version.kind == "removal" then return false end
    if #version.keys == 0 then return true end
    for _, key in ipairs(version.keys) do
        if self.owners[key] == number then return true end
    end
    return false
end

-- The rules that some code would become if it were enacted now, in the order of the code's
-- statements. The format is {text, keys, comment, lasting, number}, like analysis.split.
-- `number` is the rule's number. A statement amends a rule in force if the statement
-- defines the same keys as the rule's latest version. Then the rule keeps its number and
-- gets a new version. Otherwise, the statement is a new rule with the next number. The new
-- rule replaces the definitions of the keys that it shares with other rules. Code that
-- can't be parsed is one new rule, and running it fails.
function Sandbox:plan(code)
    local statements = analysis.split(self, code)
    if not statements then return {{text=code, keys={}, number=#self.rules + 1}} end
    local owners, keys_of, last = {}, {}, #self.rules
    local function same(a, b)
        if #a ~= #b then return false end
        for i = 1, #a do
            if a[i] ~= b[i] then return false end
        end
        return true
    end
    for _, statement in ipairs(statements) do
        local candidate = statement.keys[1] and (owners[statement.keys[1]] or self.owners[statement.keys[1]])
        local rule = candidate and self.rules[candidate]
        local keys = keys_of[candidate] or rule and rule.versions[#rule.versions].keys
        if keys and same(keys, statement.keys) then
            statement.number = candidate
        else
            last = last + 1
            statement.number = last
        end
        keys_of[statement.number] = statement.keys
        for _, key in ipairs(statement.keys) do owners[key] = statement.number end
    end
    return statements
end

-- Run a statement as a new version of its rule. `planned` is the statement, as
-- Sandbox:plan gives it, and `enactment` is the number of the statement's enactment. The
-- version's kind is "note" for a comment, "removal" for a statement that removes a
-- definition, "definition" for another statement with keys, and "lasting" for a statement
-- that keeps acting (see analysis.split). A removal amends the rule
-- of the definition that it removes, if that rule defines only what's removed.
-- Otherwise, the statement ran once, and the kind is "once". The statement runs in the
-- running code's limits, and its errors pass through.
local version_closer = {__close=function(running)
    local sandbox, version = running.sandbox, running.sandbox.version
    sandbox:finished()
    sandbox.version = running.outer
    if version.kind == "once" and running.lasting then version.kind = "lasting" end
    local enactment = sandbox.enactment
    if version.kind == "once" and enactment then enactment.once[references.rule(running.number)] = true end
end}
function Sandbox:run_rule(planned, enactment)
    local number = planned.number
    local rule = self.rules[number] or {versions={}}
    self.rules[number] = rule
    local version = {code=planned.text, keys=planned.keys, enactment=enactment,
        kind=planned.comment and "note" or planned.removes and "removal" or #planned.keys > 0 and "definition"
            or "once"}
    rule.versions[#rule.versions + 1] = version
    local list = self.enactment_rules[enactment] or {}
    self.enactment_rules[enactment] = list
    list[#list + 1] = {number, #rule.versions}
    for _, key in ipairs(planned.keys) do self.owners[key] = number end
    self.rule_numbers[planned.text] = number
    self.statement_defines[planned.text] = #planned.keys > 0
    local _ <close> = setmetatable({sandbox=self, outer=self.version, number=number, lasting=planned.lasting},
        version_closer)
    self.version = version
    self:running(number)
    if self.setting_up then
        self.nomsu.environment:run(planned.text)
        return
    end
    if planned.several then error("A statement can define only one thing.", 0) end
    self:record_definitions(planned)
    -- The statement runs in a transaction of its own, so the kernel can see what it changed
    -- (see Sandbox:statement_changes)
    self:transaction(function()
        self.statement_changes = {}
        self.nomsu.environment:run(planned.text)
        local allowed = {}
        for _, key in ipairs(planned.keys) do allowed[key] = true end
        for key in next, self:changed_definitions() do
            if not allowed[key] and not self:implied_by(key, allowed) then
                self.statement_changes = nil
                error("This statement defined something that its syntax didn't show.", 0)
            end
        end
        self.statement_changes = nil
    end)
end

-- Record that a statement adds, changes or removes a definition, before the statement
-- runs. The event is ($definer defined the $kind $name as $code). The kernel records it
-- only if the rules define the event (see KERNEL_SHAPED). `$definer` is the proposal being
-- enacted, or nil for the starting rules. `$code` is the statement's code with the comment
-- before it, or nil for a removal. A statement defines one thing. Variants of one action,
-- like (give $n {points, point}), give one event each. The starting rules have no definer,
-- and the kernel records their events without their checks (see Sandbox.start).
function Sandbox:record_definitions(planned)
    if not self.events[DEFINED] then return end
    for _, key in ipairs(planned.keys) do
        local kind, name = string.match(key, "^(%S+) (.*)$")
        local code = not planned.removes and planned.text or nil
        self.unchecked = self.proposal == nil
        local ok, err = pcall(self.fire, DEFINED, self.proposal, kind, name, code)
        self.unchecked = nil
        if not ok then error(err, 0) end
    end
end

-- The keys of the definitions that the running statement changed (see Sandbox:run_rule
-- and analysis.split). The statement runs in its own transaction, so the transaction's
-- writes are the statement's changes (see changedkeys in vendor/lua/CHANGES-FROM-LUA.md).
-- The kernel's functions for other definitions, like panels, note their keys in
-- `statement_changes`.
function Sandbox:changed_definitions()
    local changed = {}
    for key in next, self.statement_changes or {} do changed[key] = true end
    local env = self.nomsu.environment
    for _, name in ipairs(changedkeys(env.RUNTIME_ENV)) do
        -- A variable that holds data isn't a definition (see Sandbox:check_variables)
        local value = rawget(env.RUNTIME_ENV, name)
        if value == nil or type(value) == "function" then
            local stub = Text.from_lua_id(name)
            local kind = self.events[stub] and "event" or self.player_actions[stub] and "handler" or "action"
            changed[kind .. " " .. stub] = true
        end
    end
    for _, stub in ipairs(changedkeys(env.COMPILE_RULES)) do changed["action " .. stub] = true end
    for _, kept in ipairs({self.events, self.event_checks, self.event_names}) do
        for _, stub in ipairs(changedkeys(kept)) do changed["event " .. stub] = true end
    end
    for _, kept in ipairs({self.handlers, self.player_actions, self.quoted}) do
        for _, stub in ipairs(changedkeys(kept)) do changed["handler " .. stub] = true end
    end
    return changed
end

-- Whether a change that a statement made goes with one of the statement's own
-- definitions. An event's name is clickable and is an action. A menu or a title makes its
-- call clickable, and something clickable is an action.
function Sandbox:implied_by(key, allowed)
    local kind, name = string.match(key, "^(%S+) (.*)$")
    if kind ~= "clickable" and kind ~= "action" then return false end
    for other in next, allowed do
        local other_kind, other_name = string.match(other, "^(%S+) (.*)$")
        local event_name = other_kind == "event" and self.event_names[other_name]
        if event_name and event_name.stub == name then return true end
        if kind == "clickable" and (other_kind == "menu" or other_kind == "title")
            and string.match(other_name, "^(.-): ") == name or other_name == name and other_kind == "title" then
            return true
        end
        if kind == "action" and other_kind == "clickable" and other_name == name then return true end
    end
    return false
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
-- calls that the trial worked out. So each trial would work out the same calls again. The
-- game works the calls out once, outside any transaction, after it runs the rules. An
-- enactment keeps the calls of its own code.
function Sandbox:work_out_calls()
    Limits.run_unlimited(function()
        for number = 1, self:rule_count() do self:calls_in(self:rule_code(number) or "") end
    end)
end

-- The current calls of an action's definition, as a set of stubs. The calls come from the
-- Nomsu code that defines the action, like a rule or the kernel. A function written in
-- Lua has no calls here. An event's calls are the calls in the event's checks (see
-- analysis.calls_by_definition). A request's handler has the calls of the request's stub.
function Sandbox:calls_of(stub)
    local calls = {}
    local fn = self.player_actions[stub] or rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(stub))
    if type(fn) ~= "function" then return calls end
    fn = self.wrapped[fn] or fn
    local chunk = string.match(debug.getinfo(fn, "S").source, "^@(.-)%[")
    local code = chunk and self.nomsu.environment.SOURCES[chunk]
    if type(code) ~= "string" then return calls end
    for called in next, self:calls_in(code)[stub] or {} do calls[called] = true end
    return calls
end

-- The keys of the definitions that a definition calls, as a set. A key is a kind and a
-- name, like "action decide 1" or "handler vote yes on" (see analysis.split). A call of
-- a stub reaches the action or the event that defines the stub now. A listener calls its
-- action. Panels, menus, titles and clickable actions call nothing here.
function Sandbox:calls_of_key(key)
    local kind, name = string.match(key, "^(%S+) (.*)$")
    local stubs = {}
    if kind == "action" or kind == "event" or kind == "handler" then
        stubs = self:calls_of(name)
    elseif kind == "listener" then
        local event, listener_key = string.match(name, "^(.-): (.*)$")
        for _, listener in ipairs(event and self.events[event] or {}) do
            if listener.key == listener_key then stubs[listener.action] = true end
        end
    end
    local keys = {}
    for stub in next, stubs do keys[(self.events[stub] and "event " or "action ") .. stub] = true end
    return keys
end

-- Some definitions and everything that they call, directly or not, as a sorted list of
-- keys (see Sandbox:calls_of_key). `roots` is a list of keys, or one key. The result
-- includes the roots. This work is the kernel's, so it doesn't count against the limits.
function Sandbox:reach(roots)
    return Limits.run_unlimited(function()
        local reached, queue, list = {}, {}, {}
        for _, key in ipairs(type(roots) == "table" and roots or {roots}) do queue[#queue + 1] = key end
        while #queue > 0 do
            local key = table.remove(queue)
            if type(key) == "string" and string.find(key, " ") and not reached[key] then
                reached[key] = true
                list[#list + 1] = key
                for called in next, self:calls_of_key(key) do queue[#queue + 1] = called end
            end
        end
        table.sort(list)
        return list
    end)
end

-- Wrap each action that a rule defines (see Sandbox:attributed). Events aren't wrapped,
-- because the kernel's code runs events (see kernel_fire). Player actions aren't wrapped
-- either, because a player action only sends a request.
function Sandbox:wrap_actions()
    local runtime = self.nomsu.environment.RUNTIME_ENV
    for name, fn in next, runtime do
        if type(fn) == "function" and not self.wrapped[fn] and not self.looked_at[fn] then
            self.looked_at[fn] = true
            local stub, rule = Text.from_lua_id(name), analysis.rule_of(self, fn)
            if rule and not self.events[stub] and self.player_actions[stub] ~= fn then
                runtime[name] = self:attributed(fn, rule, stub)
            end
        end
    end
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
-- request type for a request's handler.
local popper = {__close=function(running)
    table.remove(running.sandbox.rule_stack)
    table.remove(running.sandbox.definition_stack)
end}
function Sandbox:attributed(fn, number, defines)
    -- The kernel's own functions don't belong to a rule, so this function doesn't wrap them.
    if number == nil then return fn end
    local wrapper = function(...)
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

-- Run an event's checks, before the event happens (see kernel_fire). The checks run as the
-- rule that defines the event, in the place of the event's stub. So the calls that the
-- checks make are checked too. The checks stop the event by failing. Checks don't run
-- while the rules run again, or for the starting rules' definitions (see
-- Sandbox:record_definitions).
function Sandbox:guard(stub, ...)
    -- The kernel's permission covers only this event, and not the events of its listeners
    local own = self.recording_own
    self.recording_own = nil
    if self.setting_up then return end
    if KERNEL_ONLY[stub] and not own then
        error("Only the kernel records (" .. analysis.event_pattern(self, stub) .. ").", 0)
    end
    if self.unchecked then return end
    local checks = self.event_checks[stub]
    if not checks then return end
    self:running(checks.rule or false, stub)
    local ok, err = pcall(checks.fn, ...)
    self:finished()
    if not ok then error(err, 0) end
end

-- The handle of the time that an event happened, from the event's stub, sequence number
-- and ordinal (see kernel_fire)
function Sandbox:handle_of(stub, sequence, ordinal)
    local name = self.event_names[stub]
    if name then return references.call(name.pattern, {ordinal}) end
    return references.event(sequence)
end

-- The sequence number, stub and time of the time that a handle refers to (see
-- kernel_fire), or nil if the handle isn't the handle of a time that the rules can see.
-- The time is in milliseconds since 1970.
function Sandbox:occurrence(handle)
    local name, args = self:reference(handle)
    if not name then return nil end
    local sequence
    if name == "Event" then
        sequence = math.tointeger(args[1])
    elseif self.named_events[name] then
        sequence = self.event_log:by_ordinal(self.named_events[name], args[1])
    end
    local upto = self.setting_up and 0 or self.event_count
    if not sequence or sequence < 1 or sequence > upto then return nil end
    local stub, _, time = self.event_log:by_sequence(sequence)
    if not stub or (name == "Event") ~= (self.event_names[stub] == nil) then return nil end
    return sequence, stub, time
end

-- The person who sent the request that the game is handling, if the request matches a
-- pattern (see (the person who is saying $pattern)). `stub` is the request's type. `mask`
-- and `values` are like a query's (see macros.saying_query). The result is nil in an
-- action after an event, in a timer, and while a proposal is being enacted, since the code
-- that's running then isn't the request's handler.
function Sandbox:saying(stub, mask, values)
    local handling = self.handling
    if not handling or #self.listener_stack > 0 or self.timing > 0 or self.proposal then return nil end
    local request = handling.request
    if type(request) ~= "table" or request.type ~= stub then return nil end
    local args = type(request.args) == "table" and request.args or {}
    local quoted = self.quoted[stub] or {}
    for i = 1, #mask do
        if string.sub(mask, i, i) == "=" then
            local wanted, given = values[i], args[i]
            if quoted[i] then wanted, given = tostring(wanted), tostring(given) end
            if wanted ~= given then return nil end
        end
    end
    return handling.person
end

-- A key for the parts of the game that the effects of enacting code can depend on (see
-- Sandbox:dry_run_of). The parts are the entry, the events, the rules, the people, the
-- time, and the messages that the rules can read.
function Sandbox:state_key()
    return table.concat({tostring(self.entry_number), self.event_count, self:enactment_count(),
        self:everyone_count(), tostring(self.now), self.last_message or 0}, " ")
end

-- The dry run of a proposal: what enacting the proposal would do now. The report format is
-- {lacks, events}, or {problem} if the code fails. `lacks` lists the reasons that the
-- proposal lacks, in order, without duplicates (see ($subject lacks $reason)). The
-- proposal's own lacks count as met, so the dry run takes the path that the real run
-- takes once the proposal has what it lacks. `events` lists the events that the dry run
-- recorded, in order, as {handle, text} (see Sandbox:event_text). The dry run runs the
-- code with the proposal being enacted, and then records (proposal $prop was enacted).
--
-- The code runs in a transaction that's always rolled back, so nothing the code does
-- lasts. The code's limits don't depend on time, so a replay computes the same answer.
-- The code's work doesn't count against the limits of the code that asks, either. The
-- sandbox keeps each proposal's report while the game stays the same (see
-- Sandbox:state_key). A dry run can't start while code is being enacted or tried, or
-- during another dry run.
function Sandbox:dry_run_of(prop)
    local key, kept = self:state_key(), self.dry_runs
    if kept and kept.key == key and kept.reports[prop] then return kept.reports[prop] end
    if self.enactment or self.proposal then
        error("A dry run can't start while code is being enacted or tried.", 0)
    end
    local report = Limits.run_unlimited(function()
        local _, result = self:rolled_back(function()
            self.limits = REPLAYED_LIMITS
            local ok, problem = self:run(function()
                local _, code = self:proposal_of(prop)
                if self:was_enacted(prop) then error(tostring(prop) .. " has already been enacted.", 0) end
                -- The dry run's own code isn't run by the listeners that asked for it
                self.dry_run, self.proposal = {prop=prop, lacks={}, seen={}, events={}}, prop
                self.listener_stack = {}
                local enacted, err = self:run_as_enactment(code, function(fn) return run_in_limits(self.nomsu, fn) end)
                if not enacted then error(err, 0) end
                self:record_own(ENACTED, prop)
            end, SILENT)
            if not ok then return {problem=short(problem)} end
            return {lacks=self.dry_run.lacks, events=self.dry_run.events}
        end)
        return result
    end)
    if not (self.dry_runs and self.dry_runs.key == key) then self.dry_runs = {key=key, reports={}} end
    self.dry_runs.reports[prop] = report
    return report
end

-- Run some code as the next enactment would run it, and return the code's report (see
-- Sandbox:finish_enactment). Each of the code's statements runs as a rule (see
-- Sandbox:plan). If the code fails, return nil and the error. run(fn) calls fn, and
-- returns whether fn worked and then fn's error. fn runs all of the statements. checks()
-- makes more checks after the code has run, and fails with the problem.
-- Sandbox:enact_proposal, Sandbox:dry_run_of and trial.lua run code this way.
function Sandbox:run_as_enactment(code, run, checks)
    local plan, number = self:plan(code), self:enactment_count() + 1
    self.enacting = self.enacting + 1
    local enactment = self:start_enactment(plan)
    local ran, problem = run(function()
        for _, planned in ipairs(plan) do self:run_rule(planned, number) end
    end)
    if ran then ran, problem = pcall(self.finish_enactment, self, enactment) end
    if ran and checks then ran, problem = pcall(checks) end
    if not ran then
        self.enactment = enactment.outer
        return nil, problem
    end
    return enactment.report
end

-- Call fn(...) in a transaction that's always rolled back (see Sandbox:transaction), so
-- nothing that fn does lasts. Return the instructions that were left when fn finished,
-- and then fn's results. The results leave the transaction in an error, so they survive
-- the rollback. If fn fails, this function raises fn's error.
local KEPT = {}
function Sandbox:rolled_back(fn, ...)
    local ok, err = pcall(self.transaction, self, function(...)
        local results = table.pack(fn(...))
        error({KEPT, Limits.remaining_instructions(), results}, 0)
    end, ...)
    assert(not ok)
    if type(err) ~= "table" or err[1] ~= KEPT then error(err, 0) end
    return err[2], table.unpack(err[3], 1, err[3].n)
end

-- Start noting what some code does as it's enacted or tried (see Sandbox:guard). `plan`
-- has the rules that the code will be (see Sandbox:plan). `rules` has the rules' numbers as
-- a set, and `order` has the rules' references in the order of the code's statements,
-- each one once.
function Sandbox:start_enactment(plan)
    local rules, order = {}, {}
    for _, planned in ipairs(plan) do
        if not rules[planned.number] then order[#order + 1] = references.rule(planned.number) end
        rules[planned.number] = true
    end
    local enactment = {rules=rules, order=order, definitions={}, once={}, outer=self.enactment}
    if not self.setting_up then enactment.before = true end
    self.enactment = enactment
    return enactment
end

-- Finish noting what some code does after it has run (see Sandbox:start_enactment). The
-- enactment's report is {rules, once, changed, definitions, patterns}. `rules` has the
-- references of the rules that the code will be, like {"(Rule 12)", "(Rule 13)"}, in the
-- order of the code's statements. `once` has the references of the rules whose statements
-- only run once, in the same order. `changed` has the stubs of the actions that the code
-- changed. `definitions` has the other definitions that the code changed, like 'panel
-- "Scoreboard"'. `patterns` has the pattern of each action that the code changed, as the
-- action is after the code runs, like "hide $message". This work is the kernel's, so it
-- doesn't count against the code's limits.
function Sandbox:finish_enactment(enactment)
    self.enactment = enactment.outer
    if self.setting_up then return end
    Limits.run_unlimited(function()
        local changed, definitions = {}, {}
        for stub in next, self:changed_stubs() do changed[#changed + 1] = stub end
        table.sort(changed)
        for what in next, enactment.definitions do definitions[#definitions + 1] = what end
        table.sort(definitions)
        local patterns = {}
        for _, stub in ipairs(changed) do patterns[stub] = analysis.event_pattern(self, stub) end
        local once = {}
        for _, rule in ipairs(enactment.order) do
            if enactment.once[rule] then once[#once + 1] = rule end
        end
        enactment.report = {rules=enactment.order, once=once, changed=changed, definitions=definitions,
            patterns=patterns}
    end)
end

-- The stubs of the actions that the running enactment changed, as a set. Each caller of
-- Sandbox:start_enactment opens a transaction just before it starts the enactment, like
-- Sandbox:enact_proposal. So the innermost transaction's writes are the code's changes (see
-- changedkeys in vendor/lua/CHANGES-FROM-LUA.md). An action is changed when its function
-- in Nomsu's globals changes, or when the kernel's record of the action changes, like the
-- action's handler or an event's checks.
function Sandbox:changed_stubs()
    local changed = {}
    -- A variable has the same name in Nomsu's globals as an action with one word, like
    -- $handle and (handle $event). So replacing an action with data, like $handle = 5,
    -- changes the action too.
    for _, name in ipairs(changedkeys(self.nomsu.environment.RUNTIME_ENV)) do
        changed[Text.from_lua_id(name)] = true
    end
    for _, kept in ipairs({self.events, self.event_checks, self.handlers, self.player_actions}) do
        for _, stub in ipairs(changedkeys(kept)) do changed[stub] = true end
    end
    return changed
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

-- Fail if an action that the innermost transaction defined captures data (see changedkeys
-- in vendor/lua/CHANGES-FROM-LUA.md). The code that defines the actions runs in that
-- transaction (see Sandbox:enact_proposal).
function Sandbox:check_new_actions()
    local runtime = self.nomsu.environment.RUNTIME_ENV
    for _, name in ipairs(changedkeys(runtime)) do
        local value = rawget(runtime, name)
        if type(value) == "function" then
            self:check_captures("(" .. analysis.event_pattern(self, Text.from_lua_id(name)) .. ")", value)
        end
        if Text.from_lua_id(name) == PROTECTED and type(value) == "function"
            and debug.getinfo(self.wrapped[value] or value, "u").nparams ~= PROTECTED_ARGUMENTS then
            error("The kernel calls (the $kind $name is protected) with 2 arguments, so the action has to have "
                .. "2 arguments.", 0)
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

-- Check that running the rules again would define the same things (see Sandbox:enact_proposal).
-- Return the problem, or nil if there's no problem. self.checked keeps the result of each
-- check in a run, and the entry records the results. So a replay finds the same results
-- without running the checks again. Each check costs as much as starting the game.
function Sandbox:check_restart()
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

-- Try enacting a proposal, and return the problem, or nil if there's no problem (see
-- trial.lua). self.tried keeps the result of each try in a run. The entry records the
-- results for replays (see Sandbox:handle). A run can try MAX_TRIES times.
function Sandbox:try_enacting(prop)
    if self.enactment or self.proposal then
        error("Code that's being enacted or tried can't try enacting anything.", 0)
    end
    self.tries = self.tries + 1
    if self.tries > MAX_TRIES then error("That's too many tries at enacting.", 0) end
    local problem = self.effects.try(prop, self.tries)
    self.tried[self.tries] = problem or false
    return problem
end

-- A short summary of some code, for a title (see views.summary), like "(winning points)
-- means 100"
function Sandbox.summary(code)
    return views.summary(code, SUMMARY_LENGTH)
end

-- The changes that some code, like a proposal, would make to the rules if it were enacted
-- now. The changes are the widgets that (show changes $code) shows. Each statement in the
-- code gives one change (see Sandbox:plan). The change format is {kind="change", code,
-- old, rule, amends, once}. `code` is the statement and the text between it and the
-- previous statement. `old` is the code of the rules that the statement would replace, or
-- nil. `rule` is the number of the first of those rules. `amends` is true if the statement
-- would be a new version of that rule. `once` is true for a statement that would only run
-- once, as the code is enacted (see analysis.split). Code that can't be parsed gives
-- one change that replaces nothing.
function Sandbox:changes(code)
    local statements = analysis.split(self, code)
    if not statements or #statements == 0 then return {{kind="change", code=code}} end
    local plan, changes, stop = self:plan(code), {}, 0
    for i, statement in ipairs(statements) do
        local change = {kind="change", code=string.sub(code, stop + 1, statement[2])}
        local number, old, seen = plan[i].number, {}, {}
        change.once = not statement.comment and #statement.keys == 0 and not statement.lasting or nil
        if self.rules[number] then
            change.rule, change.amends, seen[number] = number, true, true
            old[1] = self:rule_code(number)
        end
        for _, key in ipairs(statement.keys) do
            local owner = self.owners[key]
            if owner and not seen[owner] then
                seen[owner] = true
                change.rule = change.rule or owner
                old[#old + 1] = self:rule_code(owner)
            end
        end
        if #old > 0 then change.old = table.concat(old, "\n\n") end
        changes[#changes + 1], stop = change, statement[2]
    end
    return changes
end

-- Run some code. The code is text, or a function that runs code, like a function that runs
-- an enactment's statements (see Sandbox:run_as_enactment). Return whether the code worked,
-- and then its result or the error. The result is a plain copy (see Sandbox:plain). A
-- sealed runtime would copy the result with nomsu.plain_copy. nomsu.plain_copy refuses
-- people, because people have a metatable. So this function unseals the runtime and copies
-- the result itself.
-- HACK: this function relies on Nomsu's Runtime:run copying the result only when the
-- runtime is sealed.
function Sandbox:run(code, effects)
    self.effects, self.tries, self.tried, self.checks, self.checked = effects, 0, {}, 0, {}
    -- Each run gets its own copy of the limits. Sandbox:atomically can lower the copy.
    if self.limits then
        local limits = {}
        for k, v in pairs(self.limits) do limits[k] = v end
        self.nomsu.limits = limits
    end
    local sealed = self.nomsu.sealed
    self.nomsu.sealed = false
    local ok, a, b
    if type(code) == "function" then
        ok, a, b = pcall(run_in_limits, self.nomsu, code)
    else
        ok, a, b = pcall(self.nomsu.run, self.nomsu, code)
    end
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
    local ok, result = self:run("return (kernel view panel)", VIEWING)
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
-- a number or quoted text. The reference has as many arguments as the action's pattern.
-- The result is nil if the text isn't a reference. Parsing doesn't count against the
-- limits, so text that's too long isn't a reference.
function Sandbox:reference(text)
    if type(text) ~= "string" or #text > MAX_REFERENCE then return nil end
    local ok, tree = pcall(self.nomsu.environment._1_parsed, text)
    if not ok or type(tree) ~= "table" or tree.type ~= "File" or #tree ~= 1 then return nil end
    local args = self:literal_args(tree[1])
    if not args then return nil end
    local stub = tree[1]:get_stub()
    local _, arity = string.gsub(self.clickables[stub].pattern, "%$", "")
    if #args == arity then return stub, args end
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
                local ok, title = self:run("return (kernel view title)", VIEWING)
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
-- in events (see I12). A rule remembers something by making an event happen. Each change to
-- Nomsu's globals is checked in the transaction that makes it (see changedkeys in
-- vendor/lua/CHANGES-FROM-LUA.md). So this check only looks at the globals that the
-- innermost transaction changed, and every other global already passed the check. A
-- changed global has to hold a function, or nothing. A variable has the same name in
-- Nomsu's globals as an action with one word, like $handle and (handle $event). So this
-- check also stops a rule from replacing an action with data.
function Sandbox:check_variables()
    local runtime = self.nomsu.environment.RUNTIME_ENV
    for _, name in ipairs(changedkeys(runtime)) do
        local value = rawget(runtime, name)
        if self.base[name] ~= nil and value ~= self.base[name] then error(self:base_problem(name), 0) end
        if value ~= nil and type(value) ~= "function" then
            error("Rules can't keep data in variables, like $" .. Text.from_lua_id(name) .. ". To remember "
                .. "something, make an event happen, and ask about it with (the last time ...).", 0)
        end
    end
end

-- The problem with a rule that replaces one of the kernel's internals, one of Nomsu's own
-- actions or one of Lua's functions (see self.base)
function Sandbox:base_problem(name)
    local pattern = analysis.event_pattern(self, Text.from_lua_id(name))
    return "Rules can't redefine (" .. pattern .. "), since the kernel or Nomsu needs it. "
        .. "Give the action another name."
end

-- Have the rules handle an entry from the history. `number` is the entry's number in the
-- history. Return whether the rules handled the entry, and then the answer or the error.
-- The answer is a plain copy of the result of (handle $event). An entry with a profile
-- instead of a request records ($person set their profile to $profile), and the rules
-- don't handle the entry.
-- A person's first profile is how they come to the game. An alarm entry runs the timers
-- that are due.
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
    local runtime = self.nomsu.environment.RUNTIME_ENV
    -- No rule's code is running before the entry, even after a failure that left a rule on
    -- the stacks (see Sandbox:running)
    self.rule_stack, self.definition_stack, self.listener_stack, self.timing = {}, {}, {}, 0
    if entry.profile then
        -- The kernel records the profile as an event. A failure is the kernel's own error.
        self.now, self.entry_number, self.last_message = entry.time, number, entry.last_message or 0
        local ok, err = self:run(function() self:record_own(PROFILED, self:person(entry.person), entry.profile) end,
            effects or SILENT)
        self.now, self.entry_number, self.last_message = nil, nil, nil
        if not ok then error(err, 0) end
        return true
    end
    -- The rules can read the messages that were posted before the entry. The entry keeps
    -- the number of the last of those messages (see Sandbox:message).
    self.last_message = entry.last_message or 0
    if not entry.alarm then
        -- The kernel keeps its own copy of the entry's person and request in
        -- self.handling. The rules can change $event, but (handle $event) and (the sender
        -- of the code $code) use the kernel's copy.
        local person = self:person(entry.person)
        self.handling = {person=person, request=self:from_plain(entry.request), replies=0}
        runtime.event = {person=person, request=self:from_plain(entry.request)}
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
        local code = entry.alarm and "kernel run timers" or "return (handle $event)"
        local ran, answer = self:run(code, effects)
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
    runtime.event, self.handling = nil, nil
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
Sandbox.schedule, Sandbox.cancel, Sandbox.is_pending, Sandbox.next_due, Sandbox.run_timers =
    timers.schedule, timers.cancel, timers.is_pending, timers.next_due, timers.run

-- Values that the game, people's sandboxes, and trials of code use
Sandbox.SILENT, Sandbox.LIVE_LIMITS, Sandbox.MAX_FIELD = SILENT, LIVE_LIMITS, MAX_FIELD
Sandbox.KERNEL = kernel_code

return Sandbox
