-- The game's sandbox, where Nomsu code runs its rules, which is the base of the sandboxes
-- that people's code runs in (see player_sandbox.lua).
--
-- Almost everything about the game is defined by its rules, which are Nomsu code that
-- players can change. The kernel (kernel.nom, after player_kernel.nom, which is all that
-- people's sandboxes have) gives the rules a few things that can't be done in a sandbox,
-- which KERNEL.md lists, with the help of the functions that Sandbox.new gives it.
require("nomsu_install")
local nomsu = require("nomsu")
local Text = require("text")
local store = require("store")
local analysis = require("rule_analysis")
local Limits = require("nomsu_limits")
local events = require("events")
local references = require("references")
local errors = require("errors")
local syntax = require("kernel_syntax")
local views = require("views")
local timers = require("timers")
local short, describe = errors.short, errors.describe

local MAX_TRIES = 2           -- times that one run can use (try enacting)
local MAX_PANEL = 16 * 1024   -- bytes of what one panel shows to one person
local MAX_COPY = 1e6          -- values in one copy of what leaves a sandbox
local MAX_FIELD = 1024        -- bytes of a person's ID, or one field of their profile
local SUMMARY_LENGTH = 48     -- characters that a summary of some code is cut short to, for a title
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

-- The rules the game starts with, one per file named like rules/01-announcements.nom in
-- the directory above this file's, in the order of their numbers. Rules run in order, so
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

-- Sandboxed code can only reach the outside world through its effects, which are given
-- for each run:
--   print: fn(text), called with what the code prints
--   message: fn(recipient, text, from, private, parts), called with the messages that the
--            code posts to people, by ID: from is who said it, for chat, or nil if it's
--            from the game, private is whether that chat is just for some people, and
--            parts are the widgets of a message from the game that's a view, or nil
--            (posting one message to many people gives each the same parts)
--   mark: fn(mark), called with what the code does to messages that were posted, as
--         {message, kind, value} (see the marks table in chat.lua)
--   send: fn(request), called with the requests that the code sends, returns the answer
--   try: fn(code, n), returns the problem with some code, or nil, for the run's nth try
--        (which is recorded with the entry, for replays)
--   checked: fn(n), optional, returns what the run's nth check that a rule works the same
--            after a restart found (see Sandbox:enact), as it was recorded with the entry:
--            the problem, or false, or nil if it wasn't recorded (then it's checked)
local function ignore() end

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
        if count.n > MAX_COPY then error("That value is too big to send.", 0) end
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
-- Each rule reads the messages that it could when it was enacted, up to its number in
-- `last_messages` (none, if it's not given), which find_message finds (see
-- Sandbox:message), so it does the same as it did then.
function Sandbox.new(rules, time, event_log, last_messages, find_message)
    -- rule_numbers: which rule some code that was run is, by its text
    -- player_actions: the actions that players can use, by stub, as the functions that
    --                 (when $player says ...) defined here
    -- quoted: which arguments of those are code, like (propose: $code), as a list of
    --         booleans, by stub
    -- panels: what (panel $name for $viewer: ...) defined, as a list of {name, fn}, in
    --         the order they were first defined
    -- clickables: what ($call is clickable) made clickable, by the call's stub, as
    --             {pattern, sections}: pattern is the call with "$" for each argument,
    --             like "Proposal $", and sections are its menu, a list like panels
    -- messages: each message that the rules have read, by its number (objects), and
    --           what the chat has of each one, by the message (rows; see
    --           Sandbox:message), which are both weak, like people
    -- last_message: the number of the last message that the rules can read now
    -- last_messages: the last_message of each rule when it was enacted, by its number (0
    --                for the starting rules), which it reads up to when it runs again
    -- viewers: the IDs of everyone who has come to the game, sorted, which this sandbox's
    --          history says (not who's online)
    -- events: what ($event is an event) declared, by stub, as the list of what to do after
    --         it, as {name, fn}, in the order they were first added
    -- event_log: the record of every event that happened (see events.lua)
    -- event_count: how many events have happened, of every kind, which is the number of
    --              the last one, and the last that the rules can see
    -- timers: the timers that are scheduled (see timers.lua), in the order they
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
        timers={}, timer_count=0, building={}, find_message=find_message}, Sandbox)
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
    -- The ballot that a reference like "(Ballot 3)" names (see (ballot for $code) in
    -- kernel.nom). If the reference doesn't name a ballot, this function fails. If `maybe`
    -- is set, this function returns nil instead.
    local function ballot_of(ref, maybe)
        local n = type(ref) == "string" and math.tointeger(tonumber(string.match(ref, "^%(Ballot (%d+)%)$")))
        local ballot = n and self.ballots[n]
        if not ballot and not maybe then error("That isn't a ballot: " .. tostring(ref), 0) end
        return ballot
    end
    -- Everyone who has come to the game, sorted by ID, as people
    local function runtime_everyone()
        local ids = {}
        for id in pairs(self.people.profiles) do ids[#ids + 1] = id end
        table.sort(ids)
        local list = {}
        for i, id in ipairs(ids) do list[i] = self:person(id) end
        return list
    end
    -- Post a message, with the widgets of a view (see Sandbox:collect) if it's from the game
    -- and is one, in a thread, like "(Thread 3)", or nil for the general chat. A person's
    -- message goes in the thread the request that posts it was sent from, unless it says
    -- where (see Sandbox:handle). Checks everything before posting anything, so a mistake
    -- posts nothing.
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
        -- A thread is for everyone, so a message in one that isn't private goes to everyone
        -- (and people who come later can read it too: see Chat:recent)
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
            EVERYONE=runtime_everyone,
            IS_PERSON=function(value) return self.people.ids[value] ~= nil end,
            TIMESTAMP=references.timestamp,
            RULE=references.rule,
            -- The rule that some code (a syntax tree) is in, as a reference to it, while
            -- it's compiled, or a compile error, which says that `what` can only be used
            -- in a rule, if it isn't in one (see analysis.rule_of)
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
            -- A message is censored with why, as text, or from (because $reason), which it
            -- shows with the rule that censored it, like "spam (Rule 14)"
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
                local threads = self.threads
                -- (It was started after the messages that the entry can read, which it's listed
                -- as being as recent as, until something's said in it: see Game:threads)
                threads[#threads + 1] = {topic=topic, started=self.last_message or 0, title=title}
                return references.call("Thread $", {#threads})
            end,
            SUMMARY=function(code)
                if type(code) ~= "string" then error("Only code, as text, can be summarized.", 0) end
                return Sandbox.summary(code)
            end,
            -- A message from the game that's a view, from fn() (see Sandbox:collect),
            -- which posts nothing if the view adds nothing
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
            -- The Lua code for what a button runs, while it's compiled (see views.button_lua)
            BUTTON_CODE_FOR=function(body) return views.button_lua(self.nomsu.environment, body, clickables) end,
            -- Enacting a ballot enacts the ballot's code with the mandates that the
            -- ballot's approvals earn. Enacting a ballot also closes the ballot. A closed
            -- ballot can't be enacted. Code that isn't on a ballot earns no mandates.
            enact=function(code, author)
                local ballot, earned = ballot_of(code, true), nil
                if ballot then
                    if not ballot.open then error(code .. " isn't open.", 0) end
                    earned = self:earned(ballot.approvers, author)
                    ballot.open, code = false, ballot.code
                end
                self:enact(code, author, earned)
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
            THE_APPROVERS=function()
                if not self.earning then error("(the approvers) only works while a mandate is being worked out.", 0) end
                return {table.unpack(self.earning.approvers)}
            end,
            THE_AUTHOR=function()
                if not self.earning then error("(the author) only works while a mandate is being worked out.", 0) end
                return self.earning.author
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
                -- When the rules run again, each rule keeps the mandates that
                -- checkpoint.lua saved for the rule.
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
            OPEN_BALLOT=function(code)
                if type(code) ~= "string" then error("A ballot is for some code, as text.", 0) end
                local ballot = {code=code, approvers={}, open=true}
                self.ballots[#self.ballots + 1] = ballot
                -- The request might have this code as an argument that's code. If so, the
                -- person who sent the request approves of the ballot.
                local event = self.nomsu.environment.RUNTIME_ENV.event
                local request = event and event.request
                local quoted = type(request) == "table" and self.quoted[request.type]
                for i, is_code in ipairs(quoted or {}) do
                    if is_code and type(request.args) == "table" and request.args[i] == code then
                        ballot.approvers[1] = self.people.ids[event.person]
                        break
                    end
                end
                -- The person whose request opened the ballot is the ballot's author. Some
                -- mandates look at the author.
                ballot.author = event and self.people.ids[event.person]
                return references.call("Ballot $", {#self.ballots})
            end,
            BALLOT_CODE=function(ref) return ballot_of(ref).code end,
            BALLOT_APPROVERS=function(ref)
                local approvers = {}
                for i, id in ipairs(ballot_of(ref).approvers) do approvers[i] = self:person(id) end
                return approvers
            end,
            BALLOT_IS_OPEN=function(ref) return ballot_of(ref).open end,
            -- Whether the ballot's approvals would earn everything that the ballot's code
            -- needs now (see Sandbox:needs_of). `others` are people whose approval is
            -- counted too.
            WOULD_BE_ALLOWED=function(ref, others)
                local ballot = ballot_of(ref)
                if not ballot.open then return false end
                -- If the ballot's code fails now, nobody can work out what the code needs.
                -- Then the code needs what (anything else) needs. Enacting the ballot will
                -- report the failure.
                local enactment = self:needs_of(ballot.code)
                local default = self.requirements["anything else"]
                if not enactment then
                    enactment = {needs={default and {requirement=default}}}
                end
                local ids, seen = {}, {}
                for _, id in ipairs(ballot.approvers) do ids[#ids + 1], seen[id] = id, true end
                for _, person in ipairs(others or {}) do
                    local id = self.people.ids[person]
                    if id and not seen[id] then ids[#ids + 1], seen[id] = id, true end
                end
                local earned = self:earned(ids, ballot.author and self:person(ballot.author))
                for _, need in ipairs(enactment.needs) do
                    if not self:satisfies(need.requirement, earned) then return false end
                end
                return true
            end,
            -- What enacting the ballot's code needs now, as lines of text. Each need is one
            -- line, like "Needs (a majority), to change (winning points)." Warnings about
            -- the mandates that the code asks for come after.
            WHAT_IT_NEEDS=function(ref)
                local ballot = ballot_of(ref)
                local enactment, problem = self:needs_of(ballot.code)
                if not enactment then return {"It can't be enacted now: " .. short(problem)} end
                local list = {}
                for _, need in ipairs(enactment.needs) do
                    list[#list + 1] = "Needs " .. need.requirement.text .. ", " .. need.why .. "."
                end
                for _, warning in ipairs(self:authority_warnings(ballot.code, enactment.authorized or {})) do
                    list[#list + 1] = "⚠️ " .. warning
                end
                return list
            end,
            CLOSE_BALLOT=function(ref) ballot_of(ref).open = false end,
            -- Only someone's request to approve of this ballot can record an approval. The
            -- approval is always for the person who sent the request. So no rule can
            -- approve of a ballot for anyone.
            APPROVE=function(ref)
                local event = self.nomsu.environment.RUNTIME_ENV.event
                local request = event and event.request
                if type(request) ~= "table" or request.type ~= "approve of" or type(request.args) ~= "table"
                        or request.args[1] ~= ref then
                    local ballot = tostring(ref)
                    error("Only a request to approve of " .. ballot .. " can approve of " .. ballot .. ".", 0)
                end
                local ballot = ballot_of(ref)
                if not ballot.open then error(ref .. " isn't open.", 0) end
                local id = self.people.ids[event.person]
                for _, approver in ipairs(ballot.approvers) do
                    if approver == id then error("You've already approved of " .. ref .. ".", 0) end
                end
                ballot.approvers[#ballot.approvers + 1] = id
                return ref
            end,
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
            -- Unless something defines it, a call of what's clickable is its text, like
            -- "(Proposal 15)", as it is in people's sandboxes, so the rules can write it, like
            -- (post $message to $people in (Proposal 15))
            CLICKABLE=function(stub, pattern)
                self:may_define("What's clickable")
                clickable(stub, pattern)
                -- (The kernel's are made clickable before the sandbox is, and define themselves)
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
            end,
            TITLE_OF=function(stub, pattern, fn)
                self:may_define("Titles", fn)
                clickable(stub, pattern).title = fn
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
                self:check_call(stub)
                -- An event that can only happen in some actions has to happen in those
                -- actions' code.
                local places = self.only_in[stub]
                if places and not self.setting_up and not places[self.definition_stack[#self.definition_stack]] then
                    local names = {}
                    for place in next, places do names[#names + 1] = self:label(place) end
                    table.sort(names)
                    error(self:label(stub) .. " can only happen in " .. table.concat(names, " or ") .. ".", 0)
                end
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
                fn = self:attributed(fn, analysis.rule_of(self, fn))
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
            -- that its arguments match (see kernel_syntax.lua and events.lua)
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
            -- The Lua code for the kernel's syntax of events and timers (see kernel_syntax.lua)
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
                -- Only handle the request that's being handled, as from the person who sent
                -- the request. Otherwise a rule could make up a request, like one from
                -- someone else.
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
    -- Random numbers that rules use have to come out the same in every replay (I1)
    self.enacting = 1
    assert(self.nomsu:run("seed random with 1"))
    -- The kernel is the game's own code, which the limits aren't for, and loading it is the
    -- same every time
    self.nomsu.limits = nil
    assert(self.nomsu:run("use \"kernel\""))
    self.nomsu.limits = REPLAYED_LIMITS
    self.nomsu:seal()
    -- The rules can't ask for the server's input, which would stop the game while it waits,
    -- or exit
    local runtime = self.nomsu.environment.RUNTIME_ENV
    runtime.ask = nil
    runtime.exit = nil
    runtime.quit = nil
    -- What's in Nomsu's globals before the rules, which isn't the game's data
    self.kernel_globals = {}
    for name in next, self.nomsu.environment.RUNTIME_ENV do self.kernel_globals[name] = true end
    -- ($event, which is only there while an entry is handled, isn't the game's data either,
    -- and it can have messages in it, which can't be saved)
    self.kernel_globals.event = true
    -- The threads (see (new thread $title) in kernel.nom) and the ballots (see (ballot for
    -- $code)) are the game's data, and checkpoints keep them. Each thread is {topic,
    -- started, title}. Each ballot is {code, approvers, author, open}, with people as their
    -- IDs. Only the kernel's functions can change threads and ballots.
    self.threads, self.ballots = {}, {}
    -- What the rules say about authority (see "Authority" in KERNEL.md). `mandates` has the
    -- function that decides whether a ballot earns each mandate. `requirements` has what
    -- calling each action needs, and `changing` has what changing each action needs, as
    -- {fn, text}. `constitution` is the set of actions that the constitution lists. `held`
    -- has the mandates that each rule holds, by the rule's number.
    self.mandates, self.requirements, self.changing, self.constitution = {}, {}, {}, {}
    self.held, self.includes = {}, {}
    -- `rule_stack` lists the rules whose code is running, with the innermost last (see
    -- Sandbox:calling_rule). `wrapped` has the function that each of the kernel's wrappers
    -- wraps (see Sandbox:attributed). `calls` has what each chunk of code calls (see
    -- analysis.calls_by_definition), by the chunk's text.
    self.rule_stack, self.wrapped, self.calls = {}, setmetatable({}, {__mode="k"}), {}
    -- The functions in Nomsu's globals that Sandbox:wrap_actions has looked at.
    self.looked_at = setmetatable({}, {__mode="k"})
    -- `definition_stack` goes with `rule_stack`, and says which definition's code is
    -- running. Each entry is an action's stub, what players say for a request's handler, or
    -- false (see Sandbox:attributed). `only_in` has the set of actions that each event can
    -- happen in (see ONLY_IN).
    self.definition_stack, self.only_in = {}, {}
    -- rules: the text of each rule, as people see it; code: each one's code, as it was run;
    -- starting: how many of them the game started with (see checkpoint.restore for a game
    -- that's started again); authors: who proposed each of the others, by number, as IDs
    self.rules, self.problems, self.now = {table.unpack(rules or initial_rules)}, {}, time
    self.starting = #self.rules
    self.code, self.setting_up, self.last_messages = {table.unpack(self.rules)}, true, {}
    for number, rule in ipairs(self.rules) do
        self.rule_numbers[rule] = number
        self.last_messages[number] = last_messages and last_messages[number] or 0
        self.last_message = self.last_messages[number]
        local ok, err = self:run(rule, SILENT)
        if not ok then
            if not rules then error(err, 0) end
            self.problems[#self.problems + 1] = "rule " .. number .. ": " .. describe(err)
        end
    end
    self.enacting, self.now, self.setting_up, self.last_message = 0, nil, nil, nil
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
function Sandbox:enact(code, author, earned)
    if self.viewing then error("A panel can't enact anything.", 0) end
    local author_id = author ~= nil and self.people.ids[author]
    if author ~= nil and not author_id then error("A rule's author has to be a person.", 0) end
    self:atomically(function()
        local number = #self.rules + 1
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
        if not self.setting_up then
            for _, need in ipairs(enactment.needs) do
                if not self:satisfies(need.requirement, earned or {}) then
                    error("Enacting this needs " .. need.requirement.text .. ", " .. need.why .. ".", 0)
                end
            end
            -- The rule holds each mandate that the rule asked for and the ballot earned.
            -- The rule also holds what those mandates include.
            if enactment.authorized then
                local held = {}
                local function hold(stub)
                    if held[stub] or not earned[stub] then return end
                    held[stub] = true
                    for _, included in ipairs(self.includes[stub] or {}) do hold(included) end
                end
                for stub in next, enactment.authorized do hold(stub) end
                self.held[number] = held
            end
        end
        self:wrap_actions()
        self.enacting = self.enacting - 1
        self.rules[number] = "# Rule " .. number .. ": enacted during the game\n" .. code
        self.code[number] = code
        self.last_messages[number] = self.last_message or 0
        self.authors[number] = author_id or nil
        -- (not while the rules run again, in a copy, which this would do again forever)
        if not self.setting_up then
            local restart = self:check_restart()
            if restart then error("This wouldn't work the same after the game restarts: " .. restart, 0) end
        end
    end)
end

-- Where the code of each thing a sandbox defines came from. The keys say what each thing
-- is, like "action wave", "panel 1 Scoreboard" or "menu message 1 Reply". Two sandboxes
-- that define the same things with the same code give the same table (see
-- checkpoint.restart_problem). Enacting a rule compares the table before and after, to see
-- what changed (see Sandbox:enact). Nomsu names a function's source like "@<anonymous file
-- #12>[280:349]", which is where the function is in a rule. The number after "#" counts up
-- in each process, so the table leaves the number out. Compiled code can't be compared,
-- since Nomsu sometimes compiles the same rule to different bytecode.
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

-- The action that a definition (see Sandbox:definitions) is part of. "action censor" is
-- part of "censor", and an entry in the constitution is part of "the constitution". Other
-- definitions, like panels, are part of "anything else".
local function defined_stub(what)
    local player_action = string.match(what, "^player action (.*)$") or string.match(what, "^happens in (.*)$")
    if player_action then return player_action end
    local kind, stub = string.match(what, "^(%a+) (.*)$")
    if kind == "action" or kind == "handler" or kind == "event" or kind == "mandate" or kind == "needs"
            or kind == "changing" then
        return stub
    end
    if kind == "constitution" then return "the constitution" end
    return "anything else"
end

-- What changing an action needs, from the requirements before the enactment (see
-- Sandbox:start_enactment). An action that's part of the constitution needs what changing
-- the constitution needs (see Sandbox:constitutional). Any other action needs its own
-- requirement for changing the action, or else what changing anything else needs.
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

-- Whether some mandates meet a requirement (see NEEDS). The mandates might be a rule's, or
-- what a ballot earned. While the requirement runs, each mandate says whether the mandate
-- is one of the given mandates.
function Sandbox:satisfies(requirement, held)
    local outer = self.checking
    self.checking = held
    local ok, result = pcall(requirement.fn)
    self.checking = outer
    return ok and result == true
end

-- The mandates that some approvals earn. The approvers are IDs, and `author` is who
-- proposed the code.
function Sandbox:earned(approver_ids, author)
    local approvers = {}
    for i, id in ipairs(approver_ids) do approvers[i] = self:person(id) end
    local outer = self.earning
    self.earning = {approvers=approvers, author=author}
    local earned = {}
    for stub, fn in next, self.mandates do
        local ok, result = pcall(fn)
        earned[stub] = ok and result == true or nil
    end
    self.earning = outer
    return earned
end

-- What each definition in some code calls (see analysis.calls_by_definition). The answer is
-- kept, by the code's text.
function Sandbox:calls_in(code)
    local calls = self.calls[code]
    if not calls then
        calls = analysis.calls_by_definition(self, code)
        self.calls[code] = calls
    end
    return calls
end

-- What an action's definition calls now, as a set of stubs. The key is the action's stub.
-- For the function that decides whether a ballot earns a mandate, the key is "mandate " and
-- the mandate's name. The calls come from the Nomsu code that defines the action, like a
-- rule or the kernel. A function written in Lua has no calls here.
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

-- Some actions, and everything they call, directly or not, as a set of stubs.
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

-- What's part of the constitution, as a set of stubs (see (the constitution has $actions)
-- in kernel.nom). That's what the constitution lists, each mandate, what (anything else)
-- needs, and the constitution's own declarations. Everything that any of those call is part
-- of the constitution too. So changing something that those depend on counts as changing
-- the constitution.
function Sandbox:constitutional()
    local roots = {}
    for stub in next, self.constitution do roots[stub] = true end
    for stub in next, self.mandates do roots[stub], roots["mandate " .. stub] = true, true end
    local reached = self:reach(roots)
    reached["anything else"], reached["the constitution"] = true, true
    return reached
end

-- The actions that the code of each rule with mandates depends on (see Sandbox:reach). Each
-- action has {mandates, rules}: the rules that depend on the action, and the mandates that
-- those rules hold. Changing the action needs those mandates. This keeps a rule's code from
-- doing more than the rule's mandates allow (I20).
function Sandbox:protected()
    local protected = {}
    for number, held in next, self.held do
        if next(held) then
            local roots = {}
            for _, calls in next, self:calls_in(self.code[number] or "") do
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
-- since their code is the kernel's (see FIRE). Neither is what players say, which only
-- sends a request.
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

-- Note that the enactment that's running changes what an action needs. Changing the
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
-- definition's code is running, from `defines`. `defines` is an action's stub, or what
-- players say for a request's handler (see ONLY_IN). If `guarded` is set, the wrapper
-- checks what the action needs before the function runs (see Sandbox:check_call). The
-- kernel's own functions do the same (see CENSOR).
local popper = {__close=function(running)
    table.remove(running.sandbox.rule_stack)
    table.remove(running.sandbox.definition_stack)
end}
function Sandbox:attributed(fn, number, defines, guarded)
    -- The kernel's own functions aren't any rule's, so they aren't wrapped.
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

-- Check what a guarded action needs (see NEEDS) as the action is called. The check is
-- against the mandates of the rule whose code calls the action. Code that's being enacted
-- or tried isn't checked here. Instead, what the code calls is noted, and checked after the
-- code has run (see Sandbox:enact).
function Sandbox:check_call(stub)
    local requirement = self.requirements[stub]
    if not requirement or self.setting_up then return end
    local rule, enactment = self:calling_rule(), self.enactment
    if enactment and rule == enactment.number then
        table.insert(enactment.needs, {requirement=requirement, why="to do " .. self:label(stub)})
        return
    end
    local held = rule and self.held[rule] or {}
    if not self:satisfies(requirement, held) then
        error((rule and "(Rule " .. rule .. ")" or "This") .. " can't do " .. self:label(stub) .. ": it holds "
            .. held_text(held) .. ", and that needs " .. requirement.text .. ".", 0)
    end
end

-- Whether some code only calls actions that need something, with arguments that are written
-- out, like censor (Message 123) (because "spam"). The requirements come from `was` (see
-- Sandbox:start_enactment). Nothing can be hidden in arguments like these, so the code only
-- needs what those actions need.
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

-- The parts of the game that what code needs can depend on (see Sandbox:needs_of). They're
-- what's happened, the rules, the ballots, the threads, the people, the time, and the
-- messages that the rules can read.
function Sandbox:state_key()
    local people = 0
    for _ in next, self.people.profiles do people = people + 1 end
    return table.concat({self.event_count, #self.rules, #self.ballots, #self.threads, people,
        tostring(self.now), self.last_message or 0}, " ")
end

-- What enacting some code would need now (see Sandbox:start_enactment). This function
-- returns the enactment, which has the code's needs and the mandates that the code asks
-- for. If the code fails, this function returns nil and the problem. The code runs in a
-- transaction that's always rolled back, so nothing the code does lasts. The code's limits
-- don't depend on time, so a replay works out the same answer. The limits don't count
-- against the code that asks, either. The answer is kept while the game stays the same (see
-- Sandbox:state_key). A trial of the same code keeps its answer the same way (see
-- trial.lua). Replays don't try code, so replays work the answer out here.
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
            local number = #self.rules + 1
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

-- Warnings about the mandates that some code asks for, which are a set of names. A
-- definition in the code might call something that needs a mandate that the rule wouldn't
-- hold, so the call would fail. The code might also ask for mandates that nothing in the
-- code needs. Those mandates only make what the code calls harder to change (see I20).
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

-- Start noting what some code needs as the code is enacted or tried (see
-- Sandbox:check_call). `number` is the rule that the code will be. The notes use the
-- requirements from before the code runs. So a rule can't lower a requirement and then rely
-- on the lower one. This is the kernel's work, so this work doesn't count against the
-- code's limits. What each chunk of code calls is kept, so this work costs less when it
-- runs again. Counting the cost would make replays differ.
function Sandbox:start_enactment(number)
    local enactment = {number=number, needs={}, declared={}, outer=self.enactment}
    if not self.setting_up then
        Limits.run_unlimited(function()
            enactment.defined = self:definitions()
            enactment.was = {requirements=copy(self.requirements), changing=copy(self.changing),
                constitutional=self:constitutional(), protected=self:protected()}
        end)
    end
    self.enactment = enactment
    return enactment
end

-- Finish noting what some code needs, after the code has run (see Sandbox:start_enactment).
function Sandbox:finish_enactment(enactment, code)
    self.enactment = enactment.outer
    if self.setting_up then return end
    Limits.run_unlimited(self.note_changes, self, enactment, code)
end

-- Note what changing each thing that some code changed needs. Also note what (anything
-- else) needs, unless the code only calls actions that need something.
function Sandbox:note_changes(enactment, code)
    local was, changed, after = enactment.was, {}, self:definitions()
    for what, source in next, after do
        if enactment.defined[what] ~= source then changed[defined_stub(what)] = true end
    end
    for what in next, enactment.defined do
        if after[what] == nil then changed[defined_stub(what)] = true end
    end
    for _, stub in ipairs(enactment.declared) do changed[stub] = true end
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
    .. "from one request to the next, make an event happen, and ask about it with (the last time ...)."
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

-- (Functions that the kernel makes here, like a call of what's clickable that gives its
-- text, are made the same way when the rules run again, so they're fine.)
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

-- A short summary of some code, for a title (see views.summary), like "(winning points)
-- means 100"
function Sandbox.summary(code)
    return views.summary(code, SUMMARY_LENGTH)
end

-- The number of a thread (see (new thread $title) in kernel.nom), from its reference, like
-- 3 for "(Thread 3)", or nil if it isn't one
function Sandbox:thread_number(thread)
    local n = type(thread) == "string" and math.tointeger(tonumber(string.match(thread, "^%(Thread (%d+)%)$")))
    return n and n >= 1 and n <= #self.threads and n or nil
end

-- What some code, like a proposal, would change in the rules, if it were enacted now, as
-- the widgets that (show changes $code) shows: one {kind="change", code, old, rule} for
-- each of its statements (see analysis.statements), where code is the statement, with the
-- text between it and the one before, old is what it would replace in the rules, if
-- anything, and rule is the first rule that that's in. Code that can't be parsed is one
-- change, which replaces nothing.
function Sandbox:changes(code)
    local statements = analysis.statements(self, code, #self.rules + 1)
    if #statements == 0 then return {{kind="change", code=code}} end
    local rules = {}
    -- The definitions in force in a rule that define any of some things, as their text
    local function replaced(number, keys)
        rules[number] = rules[number] or analysis.statements(self, self.rules[number], number)
        local wanted, found = {}, {}
        for _, key in ipairs(keys) do wanted[key] = true end
        for _, statement in ipairs(rules[number]) do
            local matches = false
            for _, key in ipairs(statement.in_force and statement.defines or {}) do
                matches = matches or wanted[key]
            end
            if matches then found[#found + 1] = string.sub(self.rules[number], statement[1] + 1, statement[2]) end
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
    if not ok then return {name=panel.name, error=short(result)} end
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
        local shown = {}
        for _, id in ipairs(ids) do
            local view = {}
            for _, panel in ipairs(self.panels) do view[#view + 1] = self:view_panel(panel, self:person(id)) end
            shown[id] = view
        end
        return shown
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

-- The titles of some references, by the references' text (see (title of $call $body) in
-- kernel.nom). Titles are worked out like panels (see Sandbox:view), so nothing the rules
-- do then lasts. A reference has no title if nothing titles the reference. A reference also
-- has no title if the title fails or isn't text.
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

-- Fail if a rule has made a variable that holds data, like $scores. The game keeps its data
-- in events (see I12). A rule remembers something by making an event happen.
function Sandbox:check_variables()
    for name, value in next, self.nomsu.environment.RUNTIME_ENV do
        if not self.kernel_globals[name] and type(value) ~= "function" then
            error("Rules can't keep data in variables, like $" .. Text.from_lua_id(name) .. ". To remember "
                .. "something, make an event happen, and ask about it with (the last time ...).", 0)
        end
    end
end

-- Fail unless the game's data can be saved (see store.serialize_state). No rule may keep
-- data in a variable. Timers have to be scheduled with data. A function, for example,
-- couldn't be kept in a checkpoint.
function Sandbox:check_state()
    local ids = self.people.ids
    local function id_of(value) return ids[value] end
    self:check_variables()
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
    -- time they can tell, so replaying the entry gives them the same one. What people say
    -- goes in the thread the entry was sent from (see post).
    self.now, self.thread = entry.time, entry.thread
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
    self.now, self.last_message, self.thread = nil, nil, nil
    return ok, result, salvaged
end

-- Replays the entries of the history at these indices, in order. Returns the errors that
-- happened, as {entry=number, err=error}
function Sandbox:replay(history, indices)
    local failures = {}
    for _, i in ipairs(indices) do
        local entry = history[i]
        -- An entry that failed did nothing (see Sandbox:handle), so there's nothing to
        -- replay, and what its tries found wasn't kept
        if not entry.failed then
            -- An entry that can't be handled at all (like one from an older version of the
            -- game) is one of the errors, rather than stopping the replay
            local handled, ok, err = pcall(self.handle, self, entry, replaying(entry))
            if not handled then ok, err = false, ok end
            if not ok then failures[#failures + 1] = {entry=i, err=err} end
        end
    end
    return failures
end

-- Timers (see timers.lua)
Sandbox.schedule, Sandbox.cancel, Sandbox.next_due, Sandbox.run_timers =
    timers.schedule, timers.cancel, timers.next_due, timers.run

-- For the game, people's sandboxes, and trials of code
Sandbox.SILENT, Sandbox.LIVE_LIMITS, Sandbox.MAX_FIELD = SILENT, LIVE_LIMITS, MAX_FIELD
Sandbox.KERNEL, Sandbox.PLAYER_KERNEL = kernel, player_kernel

return Sandbox
