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
local MAX_SCANNED = 1000      -- the most messages that the kernel looks at for one person's chat
local MAX_KEPT_TITLES = 10000 -- the most titles that the sandbox keeps (see Sandbox:titles)
local REPLAYED_LIMITS = {instructions=1e6, memory=256 * 1024}

-- The events that the kernel reads or records, by stub, with their numbers of arguments.
-- The rules define most of them, with their own checks. A rule can't define one of them
-- with another number of arguments, since the kernel reads the arguments by position.
local KERNEL_SHAPED = {["1 proposed"]=2, ["1 defined the 2 3 as"]=4, ["1 with 2 was scheduled for 3 every"]=4,
    ["1 was cancelled"]=1, ["1 was hidden 2 by"]=3, ["1 was shown again"]=1, ["1 sent 2 to 3 in"]=4,
    ["proposal 1 was enacted"]=1, ["1 went off at"]=2, ["1 set their profile to"]=2, ["1 reacted 2 to"]=3,
    ["1 took back 2 from"]=3, ["1 was notified 2 about"]=3, ["1 read notifications up to"]=2,
    ["1 reported 2 with evidence"]=3}
-- The events that only the kernel records, so only the kernel defines them (see
-- kernel.nom)
local KERNEL_ONLY = {["proposal 1 was enacted"]=true, ["1 went off at"]=true, ["1 set their profile to"]=true}
-- The events that only the kernel records, but that the rules define with their own checks.
-- The kernel runs the checks before it records the event, like any event's checks.
local KERNEL_RECORDED = {["1 reported 2 with evidence"]=true}
-- The stubs of the events that the kernel reads (see KERNEL_SHAPED)
local PROPOSED, ENACTED, DEFINED = "1 proposed", "proposal 1 was enacted", "1 defined the 2 3 as"
local PROFILED, SENT = "1 set their profile to", "1 sent 2 to 3 in"
-- The event that the kernel records for a report of direct messages (see Game:dm_report)
local REPORTED = "1 reported 2 with evidence"
-- The events after which people might see older messages differently: hiding a message,
-- showing it again, and changing a definition, like the rules' (what $player sees of
-- $message) (see Sandbox:changed_what_people_see)
local SEEING = {"1 was hidden 2 by", "1 was shown again", DEFINED}
-- The rules' action that says what a person sees of a message (see Sandbox:seen)
local SEES = "what 1 sees of"
-- The rules' actions that say whether a person may message another person, and whether a
-- person can read the evidence of a report (see Sandbox:permits)
local MAY_MESSAGE, CAN_READ_EVIDENCE = "1 may message", "1 can read the evidence of"
-- The rules' action that lists the reactions that a person sees on a message (see
-- Sandbox:reactions_seen), and the most reactions that a message shows
local REACTIONS, MAX_REACTIONS = "the reactions 1 sees on", 20
-- The events that change the reactions on a message (see Sandbox:reacted_messages)
local REACTED, TOOK_BACK = "1 reacted 2 to", "1 took back 2 from"
-- The events that notify a person and mark notifications read (see Sandbox:notifications)
local NOTIFIED, READ_UPTO = "1 was notified 2 about", "1 read notifications up to"
-- The most posts that a feed shows (see Sandbox:view_feed)
local MAX_FEED = 200
-- The rules' action that says whether a definition is protected, and its number of
-- arguments (see Sandbox:unprotected_listener)
local PROTECTED, PROTECTED_ARGUMENTS = "the 1 2 is protected", 2
-- The stubs of the kernel's own references (see references.lua). Only the definition event
-- can be called (Rule $n), and no event can have another of these names.
local KERNEL_REFERENCES = {Person=true, Timestamp=true, Rule=true, Event=true}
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
-- starting rule has its own file, like rules/01-messages.nom. Rules run in order. So a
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
--   notice: fn(recipient, text). The sandbox calls `notice` with a notice from the kernel
--           to one person, like a failure of a listener. A notice isn't a message, so it
--           isn't kept.
--   reply: fn(reply). The sandbox calls `reply` with each view that the rules send back
--          to the person whose request the sandbox is handling. The reply format is
--          {title, parts}. `parts` is the view's widgets. A reply isn't a message, so it
--          isn't kept in the chat.
--   send: fn(request). The sandbox calls `send` with each request that the code sends.
--         `send` returns the answer.
--   try: fn(prop, n). `try` returns the problem with enacting the proposal for the run's
--        nth try, or nil if there's no problem. The entry records each try's result for
--        replays.
local function ignore() end

-- Effects that do nothing. The `try` effect fails with the error `why`.
local function inert(why)
    return {print=ignore, notice=ignore, reply=ignore, send=ignore, try=function() error(why, 0) end}
end
local SILENT = inert("Code that's being tried can't try enacting anything.")
-- The effects of a panel while the game computes it. A panel can only look at the game.
local VIEWING = inert("A panel can't try enacting anything.")

-- The effects for a replay of an entry from the game's history. A replay gives the same
-- results as the first run.
local function replaying(entry)
    return {print=ignore, notice=ignore, reply=ignore, send=ignore,
        try=function(_, n) return entry.recorded[n] or nil end}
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

-- A copy of a value that's leaving a sandbox. The copy has each person as their reference
-- text. This function fails if the value isn't plain data.
function Sandbox:plain(value, seen, count)
    if type(value) ~= "table" then return nomsu.plain_copy(value) end
    local id = self.people.ids[value]
    if id then return references.person(id) end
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

-- Add the reads of some code to the reads of the code that runs it (see
-- Sandbox:noting_reads)
local function merge_reads(into, reads)
    for stub in pairs(reads.stubs) do into.stubs[stub] = true end
    into.every = into.every or reads.every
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
-- code comes from the cache (the replay invariant). While `self.compiling` is set, the
-- compiled code comes from the cache when the cache has it. `self.compiling` is the node
-- of the code that ran last. The cache relies on Sandbox.new running the same code in the
-- same order every time. Then the code that ran before and the clickable calls decide how
-- the next code compiles. clickable_call adds the calls that compiling makes clickable to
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
            key = table.concat(stubs, "\0") .. "\0\0" .. tostring(self.current_rule) .. "\0" .. text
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
-- sandbox runs the code of the definition events that the log keeps, in order (see
-- Sandbox:load_definitions). The game starts again this way (see Game:rebuild).
-- `starting` is a list of the starting rules' code, or nil. For a new game, the kernel
-- records the starting rules' definition events first (see Sandbox.start). While the
-- rules run, `time` is the sandbox's time (see `now` below). A rule that fails doesn't
-- stop the other rules, and self.problems lists the failed rule's problem. While the
-- rules run in Sandbox.new, the sandbox doesn't record events, and the rules see no
-- events and nobody's profile. So each rule defines the same things as when it was
-- enacted.
function Sandbox.new(event_log, time, starting)
    -- rule_numbers: each rule's number, by the text of the rule's code
    -- rules: each rule, by number. A rule is a definition event, ($definer defined the
    --        $kind $name as $code), called (Rule $n). The format is {key, code, definer,
    --        time}. `key` is the kind and the name, like "action wave" (see
    --        analysis.split). `code` is nil for a removal. `definer` is the proposal that
    --        made the definition, or nil for a starting rule. `time` is the event's time in
    --        milliseconds, or nil for a starting rule.
    -- owners: the number of the rule that defined each key last, by key
    -- current_rule: the number of the rule whose statement the kernel is running, or nil
    -- player_actions: the actions that players can use, by stub. Each action is the
    --                 function that (when $player says ...) defined.
    -- quoted: which arguments of each player action are code, like (propose: $code), by
    --         stub. Each entry is a list of booleans.
    -- feeds: the feeds that (feed $name for $viewer: ...) defined, in the order they were
    --        first defined, in the same format as `panels`.
    -- panels: the panels that (panel $name for $viewer: ...) defined, in the order they
    --         were first defined. Each panel is {name, fn}.
    -- clickables: the calls that ($call is clickable) made clickable, by the call's stub.
    --             The format is {pattern, sections}. `pattern` is the call with "$" for
    --             each argument, like "Proposal $". `sections` is the call's menu, in the
    --             same format as `panels`.
    -- events: the events that ($event is an event with checks ...) defined, by stub. Each
    --         event has a list of the listeners that run after the event, in the order
    --         they were first added. Each listener is {key, label, fn} (see
    --         macros.listener_key).
    -- event_checks: the function that checks each event, by stub (see Sandbox:guard)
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
    --      handling an entry. The events that happen then have this time. The rules can't
    --      read it, except as the time of an event (see (the time of $handle)).
    -- reads: what the running view has read so far, or nil (see Sandbox:noting_reads)
    -- views_kept: the views that the sandbox keeps (see Sandbox:kept_views)
    local self
    local known = new_people(function(id) return self:profile(id) end)
    local clickables = {}
    self = setmetatable({rule_numbers={}, rules={}, owners={}, player_actions={},
        quoted={}, action_rules={}, origins={}, effects=SILENT, panels={}, feeds={}, clickables=clickables,
        events={}, event_checks={}, event_names={}, named_events={}, listener_stack={}, timing=0,
        statement_defines={},
        event_log=event_log, event_count=event_log:latest(), people=known, enacting=0,
        building={}}, Sandbox)
    -- Fails unless ($event is an event) declared the event with this stub
    local function check_is_event(stub)
        if not self.events[stub] then error("(" .. analysis.event_pattern(self, stub) .. ") isn't an event.", 0) end
    end
    local function id_of(value) return known.ids[value] end
    local function person_with_id(id) return self:person(id) end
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
        if stub == SENT then self:check_message(...) end
        self:guard(stub, ...)
        local handle
        if not self.setting_up then
            local sequence = self.event_count + 1
            local ordinal = self.event_names[stub] and self.event_log:next_ordinal(stub) or sequence
            local stored = table.pack(...)
            self.event_log:add(sequence, self.entry_number, self.now, stub, ordinal, id_of, stored.n, ...)
            self.event_count = sequence
            handle = self:handle_of(stub, sequence, ordinal)
            if self.dry_run then
                local text = Limits.run_unlimited(self.event_text, self, stub, stored)
                table.insert(self.dry_run.events, {handle=handle, text=text})
            end
        end
        -- Each listener calls its action by the action's stub, with the event's arguments in
        -- the listener's positions. The listener is on the stack of listeners while the
        -- action runs (see Sandbox:unprotected_listener).
        local args = table.pack(...)
        local function run(listener)
            local fn = rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(listener.action))
            if type(fn) ~= "function" then error("(" .. listener.label .. ") isn't an action.", 0) end
            if not listener.rule then error("(" .. listener.label .. ") isn't done by any rule.", 0) end
            local mapped = {}
            for i, position in ipairs(listener.positions) do mapped[i] = args[position] end
            table.insert(self.listener_stack, stub .. ": " .. listener.key)
            local done = table.pack(pcall(fn, table.unpack(mapped, 1, #listener.positions)))
            table.remove(self.listener_stack)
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
        -- time is in seconds since 1970, like (the time of $handle). For example,
        -- "Proposed $(Timestamp $when)".
        ["Timestamp"]=references.timestamp,
        -- A rule, by its number, as text that the page shows as a link to the rule, like
        -- "$(Rule 6)"
        ["Rule"]=references.rule,
        -- A time that an unnamed event happened, by the event's number, like "(Event 12)"
        ["Event"]=references.event,
        -- The thread that the person whose request the game is handling sent it from, or
        -- nil for a request from the home page
        ["the thread of the request"]=function() return self.thread end,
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
        ["show"]=function(text) add_part({kind="text", text=Text(text)}) end,
        ["show heading"]=function(text) add_part({kind="heading", text=Text(text)}) end,
        ["show code"]=function(code) add_part({kind="code", code=Text(code)}) end,
        ["show rule"]=function(number) add_part({kind="rule", number=number}) end,
        ["show header"]=function(...) add_part({kind="header", cells=texts(...)}) end,
        ["show row"]=function(...) add_part({kind="row", cells=texts(...)}) end,
        ["show bar 1 at 2 of"]=function(label, count, total)
            add_part({kind="bar", label=Text(label), count=count, total=total})
        end,
        ["show bar 1 at 2 of 3 as"]=function(label, count, total, meaning)
            add_part({kind="bar", label=Text(label), count=count, total=total, meaning=Text(meaning)})
        end,
        ["show changes"]=function(code)
            if type(code) ~= "string" then error("Only code (as text) can be shown as changes.", 0) end
            for _, part in ipairs(self:changes(code)) do add_part(part) end
        end,
        ["button 1 fills"]=function(label, text) add_part({kind="button", label=Text(label), fill=Text(text)}) end,
        ["button 1 opens the proposal editor"]=function(label)
            add_part({kind="button", label=Text(label), opens="proposal editor"})
        end,
        ["button 1 opens the proposal editor with"]=function(label, draft)
            if type(draft) ~= "table" then
                error("A proposal editor's draft is a table, like {.title, .description, .code}.", 0)
            end
            local function text(value) return value ~= nil and Text(value) or nil end
            add_part({kind="button", label=Text(label), opens="proposal editor", proposal_title=text(draft.title),
                proposal_description=text(draft.description), proposal_code=text(draft.code)})
        end,
        ["disabled button"]=function(label) add_part({kind="button", label=Text(label), disabled=true}) end,
        ["disabled button 1 because"]=function(label, reason)
            add_part({kind="button", label=Text(label), disabled=true, reason=Text(reason)})
        end,
        ["remove feed"]=function(name)
            self:may_define("Feeds")
            if named(self.feeds, name) then
                changed_definition('feed "' .. name .. '"', nil, nil, "feed " .. name)
            end
            remove_named(self.feeds, name)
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
            -- The calls are cached only sometimes, so parsing them can't count against
            -- the limits of the running code (the replay invariant)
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
                if id then self.effects.notice(id, "Nothing handles \"" .. kind .. "\" requests.") end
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
        -- Send a message from the game that's a view, to "everyone" or a list of people.
        -- fn() adds the view's widgets (see Sandbox:collect). The message is the rules' event
        -- ($sender sent $content to $audience in $thread), with no sender, and with the
        -- view as {parts} for the content. If the view has no widgets, this function sends
        -- nothing.
        post_view=function(audience, fn, thread)
            local parts = self:collect(fn)
            if #parts == 0 then return end
            local ok, serialized = pcall(store.serialize, parts)
            if not ok or #serialized > MAX_PANEL then
                error("This message can't be posted: " .. (ok and "it's too big" or serialized), 0)
            end
            return self.fire(SENT, nil, {parts=parts}, audience, thread)
        end,
        -- What a person sees of the message that the game is working out (see Sandbox:seen)
        view_message=function()
            local viewing = self.viewing
            if not viewing then error("Messages can only be worked out by the game.", 0) end
            return viewing.fn(viewing.viewer, viewing.message)
        end,
        -- Send a view with a title back to the person whose request the game is handling.
        -- fn() adds the view's widgets (see Sandbox:collect). If the view has no widgets,
        -- this function sends nothing. The sandbox checks the limits itself, so a replay
        -- fails in the same places as the first run (the replay invariant). A replay
        -- doesn't run the code that the first run tried (see Sandbox:try_enacting). So a
        -- reply from code that's being tried doesn't count, and goes nowhere.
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
        -- Show a collapsed section with a summary. fn() adds the section's widgets (see
        -- (show details $summary $body)).
        show_details=function(summary, fn)
            add_part({kind="details", summary=Text(summary), parts=self:collect(fn)})
        end,
        button_code=function(templates, values) return views.button_code(self, templates, values) end,
        -- Send a request (plain data) to the game, and return the game's answer. A player's
        -- action sends a request (see (when $person says ...)). In the game's own
        -- sandbox, sending a request does nothing.
        send=function(request) self.effects.send(request) end,
        -- The handler for a type of request (see (when $person says ...))
        set_handler=function(type, handler)
            self:may_define("What players can say", handler)
            handlers[type] = handler
        end,
        player_action=function(stub, fn, quoted)
            self:may_define("What players can say", fn)
            if type(stub) ~= "string" or type(fn) ~= "function" or type(quoted) ~= "table" then
                error("A player's action needs a stub, a function, and which arguments are code.", 0)
            end
            self.player_actions[stub] = fn
            self.quoted[stub] = quoted
        end,
        feed=function(name, fn)
            self:may_define("Feeds", fn)
            if type(name) ~= "string" or type(fn) ~= "function" then
                error("A feed needs a name and a function.", 0)
            end
            define_named(self.feeds, name, fn)
            changed_definition('feed "' .. name .. '"', nil, nil, "feed " .. name)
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
            if stub == DEFINED and name ~= "Rule" then
                error("The kernel numbers the rules by (" .. string.gsub(stub, "%f[%w]%d+%f[%W]", "$")
                    .. "), so the event has to be called (Rule $n).", 0)
            end
            if KERNEL_REFERENCES[name] and not (stub == DEFINED and name == "Rule") then
                error("The kernel's references already use (" .. name .. " $n), so pick another name.", 0)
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
            self.event_checks[stub] = checks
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
            local upto = query(stub, QUERY_COST)
            local found = table.pack(self.event_log:last(stub, mask, values, id_of, person_with_id, after or 0, upto))
            if set then set(table.unpack(found, 3, 2 + #mask)) end
            return found[1] and self:handle_of(stub, found[1], found[2])
        end,
        -- The number of the last time an event happened, or 0 if it hasn't
        last_sequence=function(stub, mask, values)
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
            local upto = query(stub, QUERY_COST)
            return self.event_log:count(stub, mask, values, id_of, since or 0, upto)
        end,
        -- An iterator over the times an event has happened, oldest first or newest first.
        -- The iterator gives each time's handle and captured arguments.
        each_time=function(stub, mask, values, newest_first)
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
        schedule_after=function(stub, args, delay, start) return self:schedule_after(stub, args, delay, start) end,
        -- The sandbox runs these functions as the rules' code (see Sandbox:handle and
        -- Sandbox:view_panel).
        run_timers=function() self:run_timers() end,
        view_panel=function()
            local viewing = self.viewing
            if not viewing then error("Panels can only be worked out by the game.", 0) end
            return self:collect(viewing.fn, viewing.viewer)
        end,
        view_feed=function()
            local viewing = self.viewing
            if not viewing then error("Feeds can only be worked out by the game.", 0) end
            return viewing.fn(viewing.viewer)
        end,
        view_title=function()
            local viewing = self.viewing
            if not viewing then error("Titles can only be worked out by the game.", 0) end
            return viewing.fn()
        end,
        view_permission=function()
            local viewing = self.viewing
            if not viewing then error("Permissions can only be worked out by the game.", 0) end
            return viewing.fn()
        end,
    }
    -- The functions that the kernel's macros call as Nomsu compiles code (see kernel.nom).
    -- Each function takes syntax trees and gives Lua code, or fails with a compile error.
    local compile_helpers = {
        -- A reference to the rule of the definition that contains a syntax tree, or nil if
        -- the tree isn't in a definition, like a proposal's one-time code (see
        -- Sandbox:run_rule). The rule is the definition's event.
        definition_rule_of=function(tree)
            local text = self.nomsu.environment.SOURCES[tree.source.filename]
            if not self.statement_defines[text] or not self.current_rule then return nil end
            return references.rule(self.current_rule)
        end,
        -- The proposal whose code Nomsu is compiling, or nil (see (this proposal)). The
        -- kernel compiles a proposal's code while the proposal is being enacted or tried.
        proposal_being_compiled=function() return self.proposal end,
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
    -- Random numbers that rules use have to come out the same in every replay (the replay
    -- invariant)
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
    -- replay runs fewer chunks, so the whole text would differ in a replay (the replay
    -- invariant). An error that isn't text, like going over a limit, stays as it is.
    runtime.enhance_error = function(err)
        if type(err) ~= "string" then return enhance_error(err) end
        return Limits.run_unlimited(short, err)
    end
    -- An error or a yield inside a coroutine would leave a listener on the stack of the
    -- listeners that are running (see fire). Then other code would run as that listener.
    -- So the rules can't use coroutines.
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
    -- `calls` has the calls in each chunk of code, by the chunk's text (see
    -- analysis.calls_by_definition).
    self.calls = {}
    self.problems, self.now, self.setting_up = {}, time, true
    -- The rules' random numbers are the same each time that the rules run again
    self.nomsu.environment.RANDOM.seed(1)
    if starting then self:record_starting_rules(starting) end
    self:load_definitions()
    for name, value in pairs(self.base) do
        if rawget(self.nomsu.environment.RUNTIME_ENV, name) ~= value then
            self.problems[#self.problems + 1] = self:base_problem(name)
        end
    end
    self.enacting, self.now, self.setting_up = 0, nil, nil
    self.compiling = nil
    return self
end

-- A sandbox for a new game. `rules` is a list of the starting rules' code (see
-- Sandbox.starting_rules). The default is the starting rules in rules/*.nom. The kernel
-- records the starting rules' definition events, and then runs their code like a restart
-- (see Sandbox.new). So each definition's code compiles with its rule. A starting rule that
-- fails is the kernel's error. The starting rules have to define the definition event.
function Sandbox.start(event_log, rules)
    local sandbox = Sandbox.new(event_log, nil, rules or default_rules)
    if #sandbox.problems > 0 then error("A starting rule failed: " .. sandbox.problems[1], 0) end
    if not sandbox.events[DEFINED] then
        error("The starting rules have to define ($definer defined the $kind $name as $code), "
            .. "called (Rule $n).", 0)
    end
    return sandbox
end

-- Record the definition events of the starting rules (see Sandbox.start), as if the kernel
-- made them happen, with no definer, no entry and no time. The starting rules aren't
-- running yet, so the definition event isn't defined, and its checks and listeners don't
-- run. The events are called (Rule $n), so their handles number the rules from 1. A
-- starting rule can only define things, since only definitions run again (see
-- Sandbox:load_definitions). Each variant of an action has an event, like any statement.
function Sandbox:record_starting_rules(rules)
    local function id_of(value) return self.people.ids[value] end
    for _, code in ipairs(rules) do
        local statements = analysis.split(self, code)
        if not statements then error("A starting rule can't be parsed: " .. code, 0) end
        for _, statement in ipairs(statements) do
            if not statement.comment and #statement.keys == 0 then
                error("A starting rule can only define things, so this statement can't be a starting rule: "
                    .. statement.text, 0)
            end
            for _, key in ipairs(statement.keys) do
                local kind, name = string.match(key, "^(%S+) (.*)$")
                local sequence = self.event_count + 1
                self.event_log:add(sequence, nil, nil, DEFINED, self.event_log:next_ordinal(DEFINED), id_of, 4,
                    nil, kind, name, not statement.removes and statement.text or nil)
                self.event_count = sequence
            end
        end
    end
end

-- Run the code of each definition event, in order, like the rules were defined in the
-- first place. So each definition's code compiles with the macros of its time. A removal
-- removes its definition (see Sandbox:remove_definition). Variants of one action have an
-- event each with the same code, and the code runs once. The rules see no events and
-- nobody's profile while they run again, so they define the same things as before. A
-- definition that fails goes in self.problems.
function Sandbox:load_definitions()
    local function person(id) return self:person(id) end
    local function id_of(value) return self.people.ids[value] end
    local next_time = self.event_log:each(DEFINED, "????", {n=4}, id_of, person, self.event_log:latest(), false)
    local last_code, last_definer
    while true do
        local sequence, number, definer, kind, name, code = next_time()
        if not sequence then break end
        local _, _, time = self.event_log:by_sequence(sequence)
        self:note_rule(number, kind, name, code, definer, time)
        if code == nil then
            self:remove_definition(kind, name)
        elseif code ~= last_code or definer ~= last_definer then
            self.rule_numbers[code], self.statement_defines[code], self.current_rule = number, true, number
            local ok, err = self:run(function() self.nomsu.environment:run(code) end, SILENT)
            self.current_rule = nil
            if not ok then self.problems[#self.problems + 1] = "rule " .. number .. ": " .. describe(err) end
        end
        last_code, last_definer = code, definer
    end
end

-- Note a rule (see self.rules). A rule is the latest one for its key.
function Sandbox:note_rule(number, kind, name, code, definer, time)
    local key = kind .. " " .. name
    self.rules[number] = {key=key, code=code, definer=definer, time=time}
    self.owners[key] = number
end

-- Remove a definition, like a statement that removes it (see analysis.split). Only panels,
-- sections of menus and listeners can be removed.
function Sandbox:remove_definition(kind, name)
    if kind == "panel" then
        remove_named(self.panels, name)
    elseif kind == "feed" then
        remove_named(self.feeds, name)
    elseif kind == "menu" then
        local stub, section = string.match(name, "^(.-): (.*)$")
        local clickable = stub and self.clickables[stub]
        if clickable then remove_named(clickable.sections, section) end
    elseif kind == "listener" then
        local event, key = string.match(name, "^(.-): (.*)$")
        for i, listener in ipairs(event and self.events[event] or {}) do
            if listener.key == key then
                table.remove(self.events[event], i)
                break
            end
        end
    end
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
    if id then self.effects.notice(id, what .. short(err)) end
end

-- Call fn(...) in a transaction (see vendor/lua/CHANGES-FROM-LUA.md). The event log joins
-- the transaction. So if fn fails, the rollback also removes the events that fn caused.
function Sandbox:transaction(fn, ...)
    return self.event_log:transaction(fn, ...)
end

-- Call fn(...) in a transaction (see Sandbox:transaction). If fn fails, the rollback undoes
-- all of fn's work, and this function raises fn's error. The rollback keeps three things:
--   - fn's work still counts against the run's limit on instructions. Nomsu counts
--     instructions in a table, and the rollback undoes that table too. So this function
--     lowers the limit by the number of instructions that the rollback gave back. The
--     limit is the run's own copy of the limits (see Sandbox:run).
--   - The results of fn's tries stay recorded, because a replay asks for the results in
--     order.
--   - In a dry run, the proposal's lacks stay recorded. In the real run, each lack is a
--     denial, so the dry run's report has to list it (see Sandbox:dry_run_of).
-- If fn went over a limit, the limit's error passes through this function. Nomsu's (try)
-- doesn't catch that kind of error. If the lowered limit is below the instructions that the
-- run has used, Nomsu stops the code at its next check.
local UNDONE = {}
function Sandbox:atomically(fn, ...)
    local ok, err = pcall(self.transaction, self, function(...)
        local worked, problem = pcall(fn, ...)
        if not worked then
            -- This error table is made inside the transaction, so it survives the rollback.
            error({UNDONE, problem, self:kept_by_rollback()}, 0)
        end
    end, ...)
    if ok then return end
    if type(err) ~= "table" or err[1] ~= UNDONE then error(err, 0) end
    self:keep_after_rollback(err[3])
    error(err[2], 0)
end

-- The work that a rollback keeps, from inside the transaction (see Sandbox:atomically). The
-- format is {remaining, tries, tried, lacks}. `lacks` is non-nil only in a dry run.
function Sandbox:kept_by_rollback()
    local lacks = self.dry_run and {table.unpack(self.dry_run.lacks)}
    return {Limits.remaining_instructions(), self.tries, {table.unpack(self.tried, 1, self.tries)}, lacks}
end

-- Put back the work that a rollback keeps (see Sandbox:kept_by_rollback)
function Sandbox:keep_after_rollback(kept)
    local remaining, tries, tried, lacks = table.unpack(kept, 1, 4)
    local limits = self.nomsu.limits
    if limits and limits.instructions and remaining ~= math.huge then
        limits.instructions = limits.instructions - (Limits.remaining_instructions() - remaining)
    end
    self.tries = tries
    for i = 1, tries do self.tried[i] = tried[i] end
    local dry_run = self.dry_run
    for _, text in ipairs(lacks or {}) do
        if not dry_run.seen[text] then
            dry_run.seen[text] = true
            table.insert(dry_run.lacks, text)
        end
    end
end

-- Call fn(), and then undo everything that fn did, like a rolled-back transaction (see
-- Sandbox:atomically). Return fn's result as plain data (see Sandbox:plain). If fn fails,
-- this function raises fn's error after the rollback. Like Sandbox:atomically, the
-- rollback keeps fn's instructions counted, the results of fn's tries, and a dry run's
-- lacks.
local KEPT_RESULT = {}
function Sandbox:undone(fn)
    local ok, err = pcall(self.transaction, self, function()
        local worked, result = pcall(fn)
        if worked then worked, result = pcall(self.plain, self, result) end
        error({KEPT_RESULT, worked, result, self:kept_by_rollback()}, 0)
    end)
    assert(not ok)
    if type(err) ~= "table" or err[1] ~= KEPT_RESULT then error(err, 0) end
    local worked, result = err[2], err[3]
    self:keep_after_rollback(err[4])
    if not worked then error(result, 0) end
    return self:from_plain(result)
end

-- Enact a proposal's code. The kernel reads the proposal's author and code from the
-- proposal's event, ($author proposed $code). Enacting runs the code and makes each of
-- the code's top-level statements a rule (see Sandbox:plan). While the code runs, the
-- proposal is the proposal being enacted. Then the kernel records (proposal $prop was
-- enacted). If the code fails or doesn't compile, it has done nothing, and none of its
-- statements are rules. So the rules show everything that's in force (the
-- definitions-are-rules invariant). The caller gets the error. If the caller catches the
-- error, it carries on, and the steps that led to the enactment still count, like the
-- vote that approved the code. The proposal stays open.
function Sandbox:enact_proposal(prop)
    if self.viewing then error("A panel can't enact anything.", 0) end
    if self.setting_up then error("A rule can't enact anything while the rules run again.", 0) end
    if not self.entry_number then error("Proposals can only be enacted while the game handles an entry.", 0) end
    -- Code that's being enacted or tried can't enact other code. Otherwise a proposal's code
    -- could enact the proposal, and the trial of that enactment would try the code again.
    if self.enactment or self.proposal then
        error("Nothing can be enacted while other code is being enacted or tried.", 0)
    end
    local _, code = self:proposal_of(prop)
    if self:was_enacted(prop) then error(tostring(prop) .. " has already been enacted.", 0) end
    self:atomically(function()
        self.proposal = prop
        local enacted, err = self:run_as_enactment(code, function(fn) return run_in_limits(self.nomsu, fn) end,
            function()
                self:check_new_actions()
                self:check_variables()
            end)
        if not enacted then error(err, 0) end
        self.enacting = self.enacting - 1
        self:record_own(ENACTED, prop)
        self.proposal = nil
    end)
end

-- Record one of the events that only the kernel records (see KERNEL_ONLY). Rules can't make
-- those events happen.
function Sandbox:record_own(stub, ...)
    self.recording_own = true
    local ok, result = pcall(self.fire, stub, ...)
    self.recording_own = nil
    if not ok then error(result, 0) end
    return result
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
-- numbered from 1 (see self.rules).
function Sandbox:rule_count()
    return #self.rules
end

-- The code of the rule with a number, or nil if there's no such rule or the rule is a
-- removal
function Sandbox:rule_code(number)
    local rule = self.rules[number]
    return rule and rule.code
end

-- The code of every rule, in order of the rules' numbers. A removal's code is "".
function Sandbox:rule_texts()
    local texts = {}
    for number = 1, #self.rules do texts[number] = self:rule_code(number) or "" end
    return texts
end

-- Whether the rule with a number is in force. A rule is in force while it's the latest
-- definition of its key, unless it's a removal.
function Sandbox:rule_in_force(number)
    local rule = self.rules[number]
    return rule ~= nil and rule.code ~= nil and self.owners[rule.key] == number
end

-- The statements of some code, in order (see analysis.split). Code that can't be parsed
-- is one statement that defines nothing, and running it fails.
function Sandbox:plan(code)
    return analysis.split(self, code) or {{text=code, keys={}}}
end

-- Run a statement. A statement that defines something is a rule. The kernel records the
-- statement's definition events first, so the statement's rule is known as it compiles
-- (see Sandbox:record_definitions). The statement runs in the running code's limits, and
-- its errors pass through.
local rule_closer = {__close=function(running) running.sandbox.current_rule = running.outer end}
function Sandbox:run_rule(planned)
    self.statement_defines[planned.text] = #planned.keys > 0
    if planned.several then error("A statement can define only one thing.", 0) end
    local number = self:record_definitions(planned)
    if number then self.rule_numbers[planned.text] = number end
    local _ <close> = setmetatable({sandbox=self, outer=self.current_rule}, rule_closer)
    self.current_rule = number
    -- The statement runs in a transaction of its own, so the kernel can see what it changed
    -- (see Sandbox:changed_definitions)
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
-- runs, and return the number of the statement's first rule. The event is ($definer defined
-- the $kind $name as $code), called (Rule $n). Each event is a rule (see self.rules). The
-- kernel records it only if the rules define the event (see KERNEL_SHAPED), and only the
-- kernel records it. `$definer` is the proposal being
-- enacted, or nil for the starting rules. `$code` is the statement's code with the comment
-- before it, or nil for a removal. A statement defines one thing. Variants of one action,
-- like (give $n {points, point}), give one event each. The starting rules have no definer,
-- and the kernel records their events without their checks (see Sandbox.start).
function Sandbox:record_definitions(planned)
    if not self.events[DEFINED] then return nil end
    local first
    for _, key in ipairs(planned.keys) do
        local kind, name = string.match(key, "^(%S+) (.*)$")
        local code = not planned.removes and planned.text or nil
        local rule = self:record_own(DEFINED, self.proposal, kind, name, code)
        local number = tonumber(string.match(tostring(rule), "^%(Rule (%d+)%)$"))
        if number then self:note_rule(number, kind, name, code, self.proposal, self.now) end
        first = first or number
    end
    return first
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

-- Run an event's checks, before the event happens (see kernel_fire). The call graph counts
-- the checks' calls as the event's calls (see analysis.calls_by_definition). The checks
-- stop the event by failing. Checks don't run
-- while the rules run again. The starting rules' definition events are recorded without
-- the definition event (see Sandbox:record_starting_rules).
function Sandbox:guard(stub, ...)
    -- The kernel's permission covers only this event, and not the events of its listeners
    local own = self.recording_own
    self.recording_own = nil
    if self.setting_up then return end
    if (KERNEL_ONLY[stub] or KERNEL_RECORDED[stub] or stub == DEFINED) and not own then
        error("Only the kernel records (" .. analysis.event_pattern(self, stub) .. ").", 0)
    end
    local checks = self.event_checks[stub]
    if checks then checks(...) end
end

-- Fail unless a message's arguments are what the page can show (see Sandbox:seen). The
-- sender is a person or nil, and the content is text, a person or a view, as {parts}. The audience
-- is "everyone" or a list of people. The thread is nil or a reference, like (Proposal 7).
-- Only a reference with a title has a thread (see Game:has_thread). Game:submit checks the
-- title of a person's thread before the entry. Working out a title here would run the
-- rules inside the rules, so a thread that the rules name only has to be a reference.
function Sandbox:check_message(sender, content, audience, thread)
    local ids = self.people.ids
    if sender ~= nil and not ids[sender] then
        error("A message can only be from a person, not " .. type(sender) .. ".", 0)
    end
    -- (Table talk that's only a person's reference comes to the rules as the person)
    if type(content) ~= "string" and not ids[content]
        and not (type(content) == "table" and type(content.parts) == "table") then
        error("A message's content has to be text or a view, not " .. type(content) .. ".", 0)
    end
    if audience ~= "everyone" then
        local ok = type(audience) == "table" and not ids[audience]
        for _, person in ipairs(ok and audience or {}) do
            if not ids[person] then ok = false end
        end
        if not ok then error('A message has to be for "everyone" or a list of people.', 0) end
    end
    if thread == nil then error("Every message goes in a thread, like (Post 7).", 0) end
    if not self:reference(thread) then
        error("A thread has to be about something clickable, like (Post 7), not " .. tostring(thread) .. ".", 0)
    end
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
    -- An event without a name that hasn't happened yet can be any kind of event
    if self.reads and name == "Event" and sequence and sequence > upto then self.reads.every = true end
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
-- Sandbox:dry_run_of). The parts are the entry, the events and the time.
function Sandbox:state_key()
    return table.concat({tostring(self.entry_number), self.event_count, tostring(self.now)}, " ")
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
    if self.enactment or self.proposal then
        error("A dry run can't start while code is being enacted or tried.", 0)
    end
    local key, kept = self:state_key(), self.dry_runs
    if kept and kept.key == key and kept.reports[prop] then
        -- Code that gets a kept report depends on what the dry run read
        if self.reads then merge_reads(self.reads, kept.reads[prop]) end
        return kept.reports[prop]
    end
    local reads, report = self:noting_reads(Limits.run_unlimited, function()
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
                -- The listeners run after the enactment, like in Sandbox:enact_proposal
                self.enacting = self.enacting - 1
                self:record_own(ENACTED, prop)
            end, SILENT)
            if not ok then return {problem=short(problem)} end
            return {lacks=self.dry_run.lacks, events=self.dry_run.events}
        end)
        return result
    end)
    if not (self.dry_runs and self.dry_runs.key == key) then self.dry_runs = {key=key, reports={}, reads={}} end
    self.dry_runs.reports[prop], self.dry_runs.reads[prop] = report, reads
    return report
end

-- Run some code as the next enactment would run it, and return the code's report (see
-- Sandbox:finish_enactment). Each of the code's statements runs as a rule (see
-- Sandbox:plan). If the code fails, return nil and the error. run(fn) calls fn, and
-- returns whether fn worked and then fn's error. fn runs all of the statements. checks()
-- makes more checks after the code has run, and fails with the problem.
-- Sandbox:enact_proposal, Sandbox:dry_run_of and trial.lua run code this way.
function Sandbox:run_as_enactment(code, run, checks)
    local plan = self:plan(code)
    self.enacting = self.enacting + 1
    local enactment = self:start_enactment()
    local ran, problem = run(function()
        for _, planned in ipairs(plan) do self:run_rule(planned) end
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

-- Start noting what some code does as it's enacted or tried (see
-- Sandbox:finish_enactment)
function Sandbox:start_enactment()
    local enactment = {definitions={}, outer=self.enactment}
    if not self.setting_up then enactment.before = true end
    self.enactment = enactment
    return enactment
end

-- Finish noting what some code does after it has run (see Sandbox:start_enactment). The
-- enactment's report is {changed, definitions, patterns}. `changed` has the stubs of the
-- actions that the code changed. `definitions` has the other definitions that the code
-- changed, like 'panel "Scoreboard"'. `patterns` has the pattern of each action that the
-- code changed, as the action is after the code runs, like "hide $message". This work is
-- the kernel's, so it doesn't count against the code's limits.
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
        enactment.report = {changed=changed, definitions=definitions, patterns=patterns}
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

-- Every definition in the game has to come from a rule as it's enacted, or from a
-- starting rule. Definitions include actions, listeners, panels and the rest. Then
-- running the rules again defines everything again (the definition-events invariant). The
-- game's database keeps the game's rules and data, and the data can't hold functions.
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
-- new values. Data that a definition needs goes in events, and the database keeps the
-- events.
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
            and debug.getinfo(value, "u").nparams ~= PROTECTED_ARGUMENTS then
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
-- would be a new version of that rule, since it defines the same thing. `once` is true for
-- a statement that would only run once, as the code is enacted (see analysis.split). Code
-- that can't be parsed gives one change that replaces nothing.
function Sandbox:changes(code)
    local statements = analysis.split(self, code)
    if not statements or #statements == 0 then return {{kind="change", code=code}} end
    local changes, stop = {}, 0
    for _, statement in ipairs(statements) do
        local change = {kind="change", code=string.sub(code, stop + 1, statement[2])}
        local old, seen = {}, {}
        change.once = not statement.comment and #statement.keys == 0 and not statement.lasting or nil
        for _, key in ipairs(statement.keys) do
            local owner = self.owners[key]
            local text = owner and self:rule_code(owner)
            if text and not seen[text] then
                seen[text] = true
                change.rule, change.amends = change.rule or owner, true
                old[#old + 1] = text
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
    self.effects, self.tries, self.tried = effects, 0, {}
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

-- The panels that some people see, by ID. `ids` lists the people's IDs. Each person's
-- view is a list of panels (see Sandbox:view_panel). Panels run in the game's sandbox in
-- a transaction that's always rolled back. So nothing that a panel does lasts (the
-- rolled-back-views invariant). A panel's result does last, because it's made in the
-- transaction (see vendor/lua/CHANGES-FROM-LUA.md). Panels can't read the time (see the
-- view-reads invariant), but the kernel's work for a panel uses `time` as the time, like
-- a dry run's timers. Panels aren't part of any entry, so a replay of the history doesn't
-- compute panels.
local VIEWED = {}
-- The result of fn(). fn runs the same way that panels run, in a transaction that's always
-- rolled back.
function Sandbox:worked_out(time, fn)
    local ok, err = pcall(self.transaction, self, function()
        self.now = time
        error({VIEWED, fn()}, 0)
    end)
    assert(not ok)
    if type(err) ~= "table" or err[1] ~= VIEWED then error(err, 0) end
    return err[2]
end

-- The views that the sandbox keeps, until a rule changes. The format is {rules, panels,
-- titles, title_count}. `rules` is the number of rules when the sandbox started keeping
-- the views. `panels` has each person's panels by the person's ID, and then by the panel.
-- `titles` has the titles by the references' text. Each kept view is {reads, result} (see
-- Sandbox:work_out_kept).
function Sandbox:kept_views()
    local kept = self.views_kept
    if not (kept and kept.rules == #self.rules) then
        kept = {rules=#self.rules, panels={}, feeds={}, titles={}, title_count=0}
        self.views_kept = kept
    end
    return kept
end

-- Work out the views that the sandbox doesn't keep, and the kept views that might have
-- changed (see Sandbox:changed_since). So a chat message doesn't make the sandbox work
-- out a panel that reads only proposals (the view-reads invariant). `wanted` lists the
-- views as {kept, key, fn}. fn() gives the view's result, and it runs like a panel (see
-- Sandbox:worked_out). Afterward, kept[key] is the view with its reads.
function Sandbox:work_out_kept(time, wanted)
    local stale = {}
    for _, want in ipairs(wanted) do
        local old = want.kept[want.key]
        if not old or self:changed_since(old.reads) then stale[#stale + 1] = want end
    end
    if #stale == 0 then return end
    local worked = self:worked_out(time, function()
        local list = {}
        for i, want in ipairs(stale) do
            local reads, result = self:noting_reads(want.fn)
            list[i] = {reads=reads, result=result}
        end
        return list
    end)
    for i, want in ipairs(stale) do want.kept[want.key] = worked[i] end
end

-- One feed's posts for one person. The format is {name, posts}, or {name, error} if the
-- feed failed. `posts` is a list of at most MAX_FEED references, like "(Post 3)", from
-- best to worst. The feed has to return references of clickable actions, and the page
-- shows each reference as an item.
function Sandbox:view_feed(feed, viewer)
    self.viewing = {fn=feed.fn, viewer=viewer}
    local ok, result = self:run("return (kernel view feed)", VIEWING)
    self.viewing = nil
    if ok then
        local plain_ok, posts = pcall(self.plain, self, result)
        local valid = plain_ok and type(posts) == "table" and #posts <= MAX_FEED
        for i = 1, valid and #posts or 0 do
            if type(posts[i]) ~= "string" or not self:reference(posts[i]) then valid = false end
        end
        if not valid then
            ok, result = false, "A feed has to return a list of at most " .. MAX_FEED .. " references."
        else
            result = posts
        end
    end
    if not ok then return {name=feed.name, error=short(result)} end
    return {name=feed.name, posts=result}
end

-- The views of some definitions, like the panels, that some people see, by ID. Each
-- person's view is a list with view_one(self, definition, viewer) for each definition.
-- `kept` has the kept views by the person's ID, and then by the definition (see
-- Sandbox:kept_views).
function Sandbox:view_each(kept, definitions, view_one, ids, time)
    local wanted = {}
    for _, id in ipairs(ids) do
        kept[id] = kept[id] or {}
        for _, definition in ipairs(definitions) do
            wanted[#wanted + 1] = {kept=kept[id], key=definition,
                fn=function() return view_one(self, definition, self:person(id)) end}
        end
    end
    self:work_out_kept(time, wanted)
    local shown = {}
    for _, id in ipairs(ids) do
        local view = {}
        for _, definition in ipairs(definitions) do view[#view + 1] = kept[id][definition].result end
        shown[id] = view
    end
    return shown
end

-- The feeds that some people see, by ID, as lists of {name, posts} (see
-- Sandbox:view_feed). Feeds work like panels: they run in a transaction that's always
-- rolled back, and the sandbox keeps each feed until a new rule or a new event of a kind
-- that the feed read.
function Sandbox:view_feeds(ids, time)
    return self:view_each(self:kept_views().feeds, self.feeds, Sandbox.view_feed, ids, time)
end

function Sandbox:view(ids, time)
    return self:view_each(self:kept_views().panels, self.panels, Sandbox.view_panel, ids, time)
end

-- What fn(...) reads, followed by fn's results. The reads format is {stubs, every, upto,
-- rules, sandbox}. `stubs` is the set of the stubs of the events that fn queries (see
-- EventLog:note_read). `every` is true if any new event might change fn's results. For
-- example, `every` is true if fn asks about an event without a name that hasn't happened
-- yet (see Sandbox:occurrence). `upto` is the number of the last event, and `rules` is
-- the number of rules. Code that runs fn while the sandbox notes the code's own reads
-- also gets fn's reads.
function Sandbox:noting_reads(fn, ...)
    local outer, log = self.reads, self.event_log
    local watch = log.watch
    local reads = {stubs={}, every=false, upto=self.event_count, rules=#self.rules, sandbox=self}
    self.reads, log.watch = reads, function(stub) reads.stubs[stub] = true end
    local _ <close> = setmetatable({}, {__close=function()
        self.reads, log.watch = outer, watch
        if outer then merge_reads(outer, reads) end
    end})
    return reads, fn(...)
end

-- Whether something that some code read might have changed since the code ran. `reads` is
-- the code's reads (see Sandbox:noting_reads), or nil. A new rule can change anything,
-- and so can putting the game back as it was, since that makes a new sandbox. Otherwise,
-- only a new event that the code queried can change what the code read. If nothing
-- changed, the reads count as made after the last event, so the next check looks only at
-- the newer events.
function Sandbox:changed_since(reads)
    if not reads or reads.sandbox ~= self or reads.rules ~= #self.rules then return true end
    local upto = self.event_count
    if reads.upto == upto then return false end
    if reads.every then return true end
    -- The stubs of the new events are kept until another event happens, since many reads
    -- are usually checked after each entry
    local new = self.new_stubs
    if not (new and new.upto == upto) then
        new = {upto=upto, after={}}
        self.new_stubs = new
    end
    new.after[reads.upto] = new.after[reads.upto] or self.event_log:stubs_between(reads.upto, upto)
    for stub in pairs(reads.stubs) do
        if new.after[reads.upto][stub] then return true end
    end
    reads.upto = upto
    return false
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
-- a message's menu gets the message's handle, like "(Message 12)".
function Sandbox:menu(stub, args, viewer, time)
    return self:worked_out(time, function()
        local clickable = self.clickables[stub]
        if not clickable then error("That isn't clickable.", 0) end
        local targets = {table.unpack(args)}
        if stub == "Message" then
            targets[1] = references.message(args[1])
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
-- rules do then lasts (see Sandbox:view). The sandbox keeps the titles like panels, too
-- (see Sandbox:work_out_kept). A reference has no title if nothing titles it. A reference
-- also has no title if the title fails or isn't text.
function Sandbox:titles(references_list, time)
    local all = self:kept_views()
    -- Anyone can ask about the title of any reference, like a thread that someone posts
    -- in. So the sandbox starts over once it keeps too many titles.
    if all.title_count > MAX_KEPT_TITLES then all.titles, all.title_count = {}, 0 end
    local kept = all.titles
    local wanted = {}
    for _, reference in ipairs(references_list) do
        local stub, args = self:reference(reference)
        local clickable = stub and self.clickables[stub]
        if clickable and clickable.title then
            if not kept[reference] then all.title_count = all.title_count + 1 end
            wanted[#wanted + 1] = {kept=kept, key=reference, fn=function()
                self.viewing = {fn=function() return clickable.title(table.unpack(args)) end}
                local ok, title = self:run("return (kernel view title)", VIEWING)
                self.viewing = nil
                if ok and type(title) == "string" and #title <= MAX_FIELD then return title end
            end}
        end
    end
    self:work_out_kept(time, wanted)
    local titles = {}
    for _, want in ipairs(wanted) do titles[want.key] = kept[want.key].result end
    return titles
end

-- A message as a person sees it, or nil if the person doesn't see it. `handle` is the
-- message's handle, like "(Message 12)". The message is the event ($sender sent $content
-- to $audience in $thread). The rules' (what $player sees of $message) says what the
-- person sees: the content, nil, or {hidden} for a hidden message, with the reason. If
-- the rules' action fails, or the rules don't define it, the person sees the content if
-- they're the sender or in the audience. Then the second result is the problem. This
-- function runs in a transaction like a panel's (see Sandbox:worked_out). The format is
-- {id, seq, time, from, private, thread, text, parts, censored}. `id` is the message's
-- number, and `seq` is the number of the entry that sent it. `from` is the sender's ID,
-- or nil. `private` is true for a message from a person that isn't for everyone. `parts`
-- is non-nil only for a view. `censored` is the reason that a hidden message was hidden.
-- `reactions` is the list from Sandbox:reactions_seen, or nil for a hidden message.
function Sandbox:seen(viewer, handle)
    local sequence, stub, time = self:occurrence(handle)
    if not sequence or stub ~= SENT then return nil end
    local person = self:person(viewer)
    local _, _, _, entry = self.event_log:by_sequence(sequence)
    local function person_of(id) return self:person(id) end
    local sender, content, audience, thread = self.event_log:arguments(sequence, person_of)
    local fn, ok, result = rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(SEES)), false, nil
    if type(fn) == "function" then
        self.viewing = {fn=fn, viewer=person, message=handle}
        ok, result = self:run("return (kernel view message)", VIEWING)
        self.viewing = nil
    end
    local problem
    if not ok then
        problem = type(fn) == "function" and short(result) or nil
        local listed = false
        for _, member in ipairs(type(audience) == "table" and audience or {}) do
            if member == person then listed = true end
        end
        if not (audience == "everyone" or listed or sender == person) then return nil, problem end
        result = self:plain(content)
    end
    if result == nil then return nil, problem end
    local shown = {id=tonumber(string.match(handle, "(%d+)%)$")), seq=entry, time=time,
        from=sender and self.people.ids[sender] or nil, private=sender ~= nil and audience ~= "everyone" or nil,
        thread=thread}
    if type(result) == "table" and type(result.parts) == "table" then
        shown.parts, shown.text = result.parts, views.text_of(result.parts)
    elseif type(result) == "table" and result.hidden ~= nil then
        shown.text, shown.censored = "", Text(result.hidden)
    else
        shown.text = Text(result)
    end
    if shown.censored == nil then
        local reactions, why = self:reactions_seen(person, handle)
        shown.reactions, problem = reactions, problem or why
    end
    return shown, problem
end

-- Whether the rules allow something that the kernel asks about with an action of theirs.
-- `action` is the action's stub, and `args` are the action's arguments. The action
-- returns yes, or it denies with a reason. The result is true if the rules allow it.
-- Otherwise, the result is false and the reason that the person sees. If the rules don't
-- define the action, the result is `default`. If the action fails for another reason than
-- a denial, the third result is the problem for the server's log. This function has to
-- run in a transaction like a panel's (see Sandbox:worked_out), so the question leaves
-- nothing in the game.
function Sandbox:permits(action, args, default)
    local fn = rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(action))
    if type(fn) ~= "function" then return default end
    self.viewing = {fn=function() return fn(table.unpack(args)) end}
    local ok, result = self:run("return (kernel view permission)", VIEWING)
    self.viewing = nil
    if ok and result then return true end
    if ok then return false, "The rules don't allow that." end
    if errors.is_denial(result) then return false, short(result) end
    return false, "The rules couldn't say whether that's allowed.", describe(result)
end

-- Whether the rules let a person send a direct message to another person, with ($sender
-- may message $recipient) (see Sandbox:permits). `sender` and `recipient` are the
-- people's IDs. If the rules don't define the action, people may message each other.
function Sandbox:may_message(sender, recipient)
    return self:permits(MAY_MESSAGE, {self:person(sender), self:person(recipient)}, true)
end

-- The number of a report's evidence (see DirectMessages:evidence), if a handle is the
-- handle of a time that someone reported someone, like "(Report 3)". Otherwise, nil.
function Sandbox:evidence_number(handle)
    local sequence, stub = self:occurrence(handle)
    if stub ~= REPORTED then return nil end
    local _, _, evidence = self.event_log:arguments(sequence, function(id) return self:person(id) end)
    return math.tointeger(evidence)
end

-- Whether the rules let a person read the evidence of a report, with ($person can read
-- the evidence of $report) (see Sandbox:permits). `person` is the person's ID, and
-- `handle` is the report's handle. If the rules don't define the action, nobody can read
-- the evidence.
function Sandbox:can_read_evidence(person, handle)
    return self:permits(CAN_READ_EVIDENCE, {self:person(person), handle}, false)
end

-- The reactions that a person sees on a message, as a list of {emoji, count, mine}, or
-- nil if the rules don't define (the reactions $viewer sees on $message). `handle` is the
-- message's handle. The second result is the problem if the rules' action fails or gives
-- something else. The list has at most MAX_REACTIONS items. `emoji` is text of at most 32
-- bytes, `count` is a whole number above 0, and `mine` is true or false.
function Sandbox:reactions_seen(person, handle)
    local fn = rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(REACTIONS))
    if type(fn) ~= "function" then return nil end
    self.viewing = {fn=fn, viewer=person, message=handle}
    local ok, result = self:run("return (kernel view message)", VIEWING)
    self.viewing = nil
    if not ok then return nil, short(result) end
    local plain_ok, listed = pcall(self.plain, self, result)
    if not (plain_ok and type(listed) == "table" and #listed <= MAX_REACTIONS) then
        return nil, "the reactions on " .. handle .. " aren't a short list"
    end
    local reactions = {}
    for _, item in ipairs(listed) do
        local emoji, count = type(item) == "table" and item.emoji, type(item) == "table" and item.count
        if type(emoji) ~= "string" or #emoji > 32 or math.type(count) ~= "integer" or count < 1 then
            return nil, "the reactions on " .. handle .. " have an item that isn't {emoji, count, mine}"
        end
        reactions[#reactions + 1] = {emoji=emoji, count=count, mine=item.mine == true}
    end
    return reactions
end

-- The handles of the messages whose reactions changed after the event numbered `after`.
-- A message is in the list once. The kernel reads the reaction
-- events by their stubs, and the message is each event's last argument.
function Sandbox:reacted_messages(after)
    local list, listed = {}, {}
    local function id_of(value) return self.people.ids[value] end
    for _, stub in ipairs({REACTED, TOOK_BACK}) do
        if self.events[stub] then
            local next_event = self.event_log:each(stub, "__?", {n=0}, id_of, nil, self.event_count, true)
            while #list < MAX_SCANNED do
                local sequence, _, _, _, message = next_event()
                if not sequence or sequence <= after then break end
                if type(message) == "string" and not listed[message] then
                    listed[message] = true
                    list[#list + 1] = message
                end
            end
        end
    end
    return list
end

-- The messages that a person sees, newest first, as Sandbox:seen gives them (max: `limit`).
-- The kernel looks at no more than MAX_SCANNED messages. The second result lists the
-- problems with the rules' (what $player sees of $message).
function Sandbox:recent_messages(viewer, limit)
    local list, problems, scanned = {}, {}, 0
    for _, handle in ipairs(self:message_handles(nil, true)) do
        if #list >= limit or scanned >= MAX_SCANNED then break end
        scanned = scanned + 1
        local shown, problem = self:seen(viewer, handle)
        if shown then list[#list + 1] = shown end
        if problem then problems[#problems + 1] = problem end
    end
    return list, problems
end

-- Whether people might see the older messages differently since the event numbered
-- `after`, because one of the events in SEEING happened. A rule could make what people see
-- depend on other events too. Then the pages that are open don't show the change until the
-- person connects again.
function Sandbox:changed_what_people_see(after)
    local function id_of(value) return self.people.ids[value] end
    for _, stub in ipairs(SEEING) do
        if self.events[stub] and self.event_log:last(stub, "", {n=0}, id_of, nil, after, self.event_count) then
            return true
        end
    end
    return false
end

-- The reference of every thread that has a message, whoever the message is for (see
-- EventLog:thread_names)
function Sandbox:thread_names()
    if not self.events[SENT] then return {} end
    return self.event_log:thread_names(SENT, self.event_count)
end

-- A summary of each thread that has messages for everyone (see EventLog:threads)
function Sandbox:threads()
    if not self.events[SENT] then return {} end
    return self.event_log:threads(SENT, self.event_count)
end

-- The messages in a thread that a person sees, newest first, as Sandbox:seen gives them
-- (max: `limit`). `thread` is the thread's reference. If `before` is given, only the
-- messages before message number `before` count. The kernel looks at no more than
-- MAX_SCANNED messages. The second result says whether the thread has older messages. The
-- third result lists the problems with the rules' (what $player sees of $message).
function Sandbox:thread_messages(viewer, thread, before, limit)
    if not self.events[SENT] then return {}, false, {} end
    local upto = self.setting_up and 0 or self.event_count
    if before then
        local sequence = self.event_log:by_ordinal(SENT, before)
        if not sequence then return {}, false, {} end
        upto = math.min(upto, sequence - 1)
    end
    local function id_of(value) return self.people.ids[value] end
    local next_time = self.event_log:each(SENT, "___=", {n=4, [4]=thread}, id_of, nil, upto, true)
    local list, problems, scanned = {}, {}, 0
    while true do
        local sequence, ordinal = next_time()
        if not sequence then return list, false, problems end
        if #list >= limit or scanned >= MAX_SCANNED then return list, true, problems end
        scanned = scanned + 1
        local shown, problem = self:seen(viewer, self:handle_of(SENT, sequence, ordinal))
        if shown then list[#list + 1] = shown end
        if problem then problems[#problems + 1] = problem end
    end
end

-- The number of the last message, or 0. A message's number is the message event's
-- ordinal (see Sandbox:handle_of).
function Sandbox:latest_message()
    if not self.events[SENT] or self.setting_up then return 0 end
    return self.event_log:next_ordinal(SENT) - 1
end

-- The handles of the messages that the rules can see, in chronological order or newest
-- first. If `after` is given, only the messages after the event numbered `after` count.
-- The list has at most MAX_SCANNED handles.
function Sandbox:message_handles(after, newest_first)
    if not self.events[SENT] then return {} end
    local upto = self.setting_up and 0 or self.event_count
    local function id_of(value) return self.people.ids[value] end
    local next_time = self.event_log:each(SENT, "", {n=0}, id_of, nil, upto, true)
    local list = {}
    while #list < MAX_SCANNED do
        local sequence, ordinal = next_time()
        if not sequence or (after and sequence <= after) then break end
        list[#list + 1] = self:handle_of(SENT, sequence, ordinal)
    end
    if not newest_first then
        for i = 1, #list // 2 do list[i], list[#list + 1 - i] = list[#list + 1 - i], list[i] end
    end
    return list
end

-- A person's latest notifications, newest first (max: `limit`), and the number of
-- notifications that the person hasn't read. A notification is the event ($person was
-- notified $text about $ref). The format is {id, text, ref, time, unread}. `id` is the
-- notification's number, like 3 for (Notification 3), and `time` is in milliseconds. A
-- notification is unread if it came after the notification that the person's last
-- ($person read notifications up to $notification) event names. The result is empty if
-- the rules don't define those events.
function Sandbox:notifications(person_id, limit)
    if not self.events[NOTIFIED] then return {}, 0 end
    local person = self:person(person_id)
    local function id_of(value) return self.people.ids[value] end
    local function person_of(id) return self:person(id) end
    local read_through = 0
    if self.events[READ_UPTO] then
        local _, _, _, handle = self.event_log:last(READ_UPTO, "=?", {n=2, person}, id_of, person_of, 0,
            self.event_count)
        read_through = handle and self:occurrence(handle) or 0
    end
    local unread = self.event_log:count(NOTIFIED, "=__", {n=3, person}, id_of, read_through, self.event_count)
    local list = {}
    local each = self.event_log:each(NOTIFIED, "=??", {n=3, person}, id_of, person_of, self.event_count, true)
    while #list < limit do
        local sequence, ordinal, _, text, ref = each()
        if not sequence then break end
        local _, _, time = self.event_log:by_sequence(sequence)
        list[#list + 1] = {id=ordinal, text=Text(text), ref=Text(ref), time=time, unread=sequence > read_through}
    end
    return list, unread
end

-- The handle of the first message in a thread, like "(Message 12)", or nil if the thread
-- has no messages. `thread` is the thread's reference. A post's first message is the
-- post's opening message.
function Sandbox:first_message(thread)
    if not self.events[SENT] then return nil end
    local function id_of(value) return self.people.ids[value] end
    local sequence, ordinal = self.event_log:first(SENT, "___=", {n=4, [4]=thread}, id_of, nil, 0, self.event_count)
    return sequence and self:handle_of(SENT, sequence, ordinal) or nil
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

-- Fail if a rule has made a variable that holds data, like $scores. The game keeps its
-- data in events (see the no-rule-variables invariant). A rule remembers something by
-- making an event happen. Each change to Nomsu's globals is checked in the transaction
-- that makes it (see changedkeys in vendor/lua/CHANGES-FROM-LUA.md). So this check only
-- looks at the globals that the innermost transaction changed, and every other global
-- already passed the check. A changed global has to hold a function, or nothing. A
-- variable has the same name in Nomsu's globals as an action with one word, like $handle
-- and (handle $event). So this check also stops a rule from replacing an action with
-- data.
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
-- don't handle the entry. An entry with a report records ($reporter reported $sender for
-- $quotes saying $note) the same way. The entry's report is {sender, quotes, note}, with
-- the people as IDs.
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
-- self.handled_tries has the results of the tries.
local FAILED = {}
function Sandbox:handle(entry, effects, number)
    local runtime = self.nomsu.environment.RUNTIME_ENV
    -- No listener is running before the entry, even after a failure that left a listener on
    -- the stack (see fire)
    self.listener_stack, self.timing = {}, 0
    if entry.profile or entry.report then
        -- The kernel records the profile or the report as an event. A failure is the
        -- kernel's own error.
        self.now, self.entry_number = entry.time, number
        local ok, err = self:run(function()
            if entry.profile then return self:record_own(PROFILED, self:person(entry.person), entry.profile) end
            local report = entry.report
            self:record_own(REPORTED, self:person(entry.person), self:person(report.sender), report.evidence)
        end, effects or SILENT)
        self.now, self.entry_number = nil, nil
        if not ok then error(err, 0) end
        return true
    end
    if not entry.alarm then
        -- The kernel keeps its own copy of the entry's person and request in
        -- self.handling. The rules can change $event, but (handle $event) and (the sender
        -- of the code $code) use the kernel's copy.
        local person = self:person(entry.person)
        self.handling = {person=person, request=self:from_plain(entry.request), replies=0}
        runtime.event = {person=person, request=self:from_plain(entry.request)}
    end
    -- While the sandbox handles the entry, its events have the entry's time. The rules
    -- read times only from events, so a replay of the entry gives the rules the same
    -- times. People's messages go in the thread that the entry was sent from (see post).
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
        self.handled_tries = self.tried
        return answer
    end)
    local salvaged
    if not ok then
        -- Any other error is the kernel's own error. The rollback undoes the entry the same
        -- way.
        if type(result) == "table" and result[1] == FAILED then result, salvaged = result[2], result[3] end
    end
    runtime.event, self.handling = nil, nil
    self.now, self.thread, self.entry_number = nil, nil, nil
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
Sandbox.schedule, Sandbox.schedule_after, Sandbox.cancel, Sandbox.is_pending, Sandbox.next_due, Sandbox.run_timers =
    timers.schedule, timers.schedule_after, timers.cancel, timers.is_pending, timers.next_due, timers.run

-- Values that the game, people's sandboxes, and trials of code use
Sandbox.SILENT, Sandbox.LIVE_LIMITS, Sandbox.MAX_FIELD = SILENT, LIVE_LIMITS, MAX_FIELD
Sandbox.KERNEL = kernel_code

return Sandbox
