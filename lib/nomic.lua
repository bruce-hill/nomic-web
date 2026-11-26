-- A game of Nomic, played with Nomsu. The game keeps its history and handles people who
-- come to the game, send it code, or put it back as it was (see
-- STATE_MACHINES.md).
--
-- The rules run in the game's sandbox (see sandbox.lua). Code that's tried, like a
-- proposal, also runs in the game's sandbox, in a transaction that's undone (see
-- trial.lua).
--
-- The game has one persistent sandbox, and that sandbox runs everything that happens in
-- the game, once. Code that a person submits runs in a separate sandbox for that person.
-- The person's sandbox has none of the game in it: only Nomsu
-- without printing, (Person $id), and the request-sending actions that
-- (when $person says ...) rules define. The game handles a request with (handle $event)
-- as soon as the action sends it. The action returns the result of
-- (handle $event) as plain data, like a score. Requests are the only way to affect the
-- game. Apart from the rules, which are public, requests are also the only way to learn
-- about the game. Text that a person sends that isn't code (see PlayerSandbox:is_code),
-- like "nice proposal!", is table talk. The game handles table talk as a (say $message)
-- request.
--
-- A person in a request, an answer or a panel leaves a sandbox as plain text. The
-- person's text comes back into a sandbox as the same person.
--
-- Replaying the history has to give the same results every time. So everything that gets
-- replayed runs with limits that don't depend on the server's speed.
local Sandbox = require("sandbox")
local PlayerSandbox = require("player_sandbox")
local code_version = require("code_version")
local trial = require("trial")
local analysis = require("rule_analysis")
local Limits = require("nomsu_limits")
local store = require("store")
local Buffer = require("buffer")
local events = require("events")
local chat = require("chat")
local view_text = require("views").text_of

local MAX_REQUEST = 64 * 1024
local MAX_ANSWER = 64 * 1024  -- bytes of the answer to one request
local MAX_REQUESTS = 16       -- requests that one submission can send
local MAX_RECENT = 100        -- messages shown to people when they connect
local MAX_MESSAGES = 64 * 1024 -- bytes of messages that handling one request can send
local MAX_MARKS = 256         -- marks that handling one request can add to messages (see chat.lua)
local CHAT = "say"            -- the type of request for table talk, like (say $message)
local PRIVATE_CHAT = "psst"   -- the type of request for private table talk, like (psst $people $message)
local MAX_PROFILE = 16        -- fields in a person's profile
local ALARM_RETRY = 60000     -- milliseconds that timers wait if they're still due after an alarm
local MAX_FIELD = Sandbox.MAX_FIELD
local errors = require("errors")
local short, describe, is_denial = errors.short, errors.describe, errors.is_denial
local references = require("references")
local mention = references.person
local function ignore() end

-- The system's time as a whole number of milliseconds since 1970. Each entry of the
-- history records the time that the entry happened with this clock, so that the rules can
-- tell the time (see Game:now).
local posix_time = require("posix.time")
local function system_clock()
    local t = posix_time.clock_gettime(posix_time.CLOCK_REALTIME)
    return t.tv_sec * 1000 + t.tv_nsec // 1000000
end

-- The indices of the history's entries after entry `from` that make the game as it is
-- after entry `last`, in order. `from` defaults to 0. The result is nil if a revert after
-- `from` goes back to before `from`. A revert entry {revert_to=N} puts the game back as it
-- was after entry N, except that people's profiles stay as they are. So a revert entry
-- stands for the entries that make the game as it was after entry N, followed by the
-- profile entries after N. This function reads only the entries after `from`, so a game
-- that starts from its database doesn't read its whole history.
local function effective(history, last, from)
    from = from or 0
    local backward = {}
    local i = last
    while i > from do
        local to = history[i].revert_to
        if to then
            -- Game:revert only makes revert entries that go back to an earlier entry. This
            -- entry comes from the database, though, and an entry that was edited by hand
            -- might not go back. Clamping `to` keeps this loop from running forever or
            -- going before the start.
            to = math.max(0, math.min(math.tointeger(to) or 0, i - 1))
            if to < from then return nil end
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

-- The newest entry no later than `entry` after which the game's database still has the
-- game's data as it was. A revert forgets the data of the entries after its target (see
-- Game:rebuild). So once a revert goes back to before an entry, the database no longer has
-- the data as it was after that entry, even if a later revert undoes that revert.
local function trusted_entry(history, entry)
    local i = entry + 1
    while i <= #history do
        local to = history[i].revert_to
        to = to and math.max(0, math.min(math.tointeger(to) or 0, i - 1))
        if to and to < entry then
            entry, i = to, to + 1
        else
            i = i + 1
        end
    end
    return entry
end

local Game = {}
Game.__index = Game

-- Try enacting a proposal in the game, and then undo the code's work (see trial.lua).
-- Returns the problem with enacting the proposal, or nil if there isn't one.
function Game:trial(prop)
    return trial(self.sandbox, prop, self.log)
end

-- Whether two lists have the same things, in the same order
local function same_list(a, b)
    if #a ~= #b then return false end
    for i = 1, #a do
        if a[i] ~= b[i] then return false end
    end
    return true
end

-- The widgets of a message from the game. A view has its own widgets. Any other message
-- has one widget for its text.
local function parts_of(message)
    return message.parts or {{kind="text", text=message.text}}
end

-- A list of messages (see Chat:post) with each run of similar messages joined into one
-- message. A run is messages in a row with the same sender, privacy, thread and
-- recipients. The joined message's text has each message's text on its own line. If any
-- message in the run is a view, the joined message's widgets are all of the messages'
-- widgets in order.
local function merged(messages)
    local list = {}
    for _, message in ipairs(messages) do
        local last = list[#list]
        if last and last.from == message.from and last.private == message.private
            and last.thread == message.thread and same_list(last.to, message.to) then
            if last.parts or message.parts then
                local parts = {table.unpack(parts_of(last))}
                table.move(parts_of(message), 1, #parts_of(message), #parts + 1, parts)
                last.parts = parts
            end
            last.text = (last.text == "" or message.text == "") and last.text .. message.text
                or last.text .. "\n" .. message.text
        else
            list[#list + 1] = {text=message.text, from=message.from, private=message.private, parts=message.parts,
                thread=message.thread, to=message.to}
        end
    end
    return list
end

-- Do the work of an entry of the history with fn(), and then add the entry to the
-- history and save it. All of this happens in a transaction that the record of
-- events joins (see EventLog:transaction). So the entry is saved with its events
-- and messages. If saving the entry fails, like when the disk is full, the game stays as
-- it was and the entry never happened. The error then propagates. Saving is the last
-- step, so the entry is saved only if everything else worked. fn's first result is the
-- list of messages that the entry posts (see Chat:post), or nil. This function returns
-- the messages that it sends (see Game:note), followed by fn's other results.
function Game:commit(entry, fn)
    return self.event_log:transaction(function()
        local results = table.pack(fn())
        local sent = self:note(entry, results[1] or {})
        -- The database's data now includes this entry (see game_info.lua)
        self.event_log.info:set("head", #self.history)
        self.record(entry)
        return sent, table.unpack(results, 2, results.n)
    end)
end

-- Add an entry to the history, and post the entry's messages to the chat (see
-- Game:commit). Returns the messages that were sent, with one item for each recipient of
-- each message. The item format is {id, to, text, from, private, parts, thread, seq,
-- time}. An entry's request can be any plain data, like a number, not just a table.
function Game:note(entry, messages)
    table.insert(self.history, entry)
    self.last_time = math.tointeger(entry.time)
    local seq = #self.history
    self.chat:post(seq, self.last_time or 0, messages)
    local sent = {}
    for _, message in ipairs(messages) do
        for _, to in ipairs(message.to) do
            sent[#sent + 1] = {id=message.id, to=to, text=message.text, from=message.from,
                private=message.private, parts=message.parts, thread=message.thread, seq=seq, time=entry.time}
        end
    end
    return sent
end

-- A message as people are shown it, like one from Chat:recent, with the totals of its
-- marks applied (from Chat:marks_of). Its `censored` field is the
-- reason that the message is censored, or nil. A censored message's text is replaced with
-- "", and its widgets are removed.
local function with_marks(message, marks)
    message.censored = marks.censored
    if marks.censored then message.text, message.parts = "", nil end
    return message
end

-- The IDs of everyone who has come to the game
function Game:everyone_ids()
    return self.sandbox:everyone_ids()
end

-- The titles of references, by the references' text. The page shows each reference's
-- title. A rule's title is a summary of its code, like "Rule 7: (winning points) means
-- 100" (see Sandbox.summary), or "Rule 7" if the summary is empty. The rules give titles to
-- the references that threads are about, like a proposal (see (title of $call $body) in
-- kernel.nom). Only a reference with a title has a thread (see Game:has_thread). The
-- rules work out the titles of the references in `threads`. Without `threads`, the rules
-- work out the titles of every thread that has a message. This function works out the
-- titles as of the last entry, so it doesn't read the clock.
function Game:titles(threads)
    local titles = {}
    for i, code in ipairs(self.sandbox:rule_texts()) do
        local summary = Sandbox.summary(code)
        titles[references.rule(i)] = summary ~= "" and "Rule " .. i .. ": " .. summary or "Rule " .. i
    end
    local defined = Limits.run_unlimited(function()
        return self.sandbox:titles(threads or self.chat:all_threads(), self.last_time or 0, self.chat:latest())
    end)
    for reference, title in next, defined do titles[reference] = title end
    return titles
end

-- Whether people can post in the thread about a reference. Only a reference with a title
-- has a thread. So the rules decide which threads exist, and the rules can hide a thread by
-- taking away the reference's title.
function Game:has_thread(thread)
    return self:titles({thread})[thread] ~= nil
end

-- The threads that a person can read (see (post $message to $people in $thread) in
-- KERNEL.md). The thread format is {thread, last}. `thread` is the reference that the
-- thread is about, like "(Proposal 7)". `last` is the number of the last message in the
-- thread that the person can read. The page lists the threads by `last`. A thread without
-- a title isn't listed (see Game:has_thread). `titles` is from Game:titles. If `titles` is
-- nil, this function calls Game:titles.
function Game:threads(person, titles)
    titles = titles or self:titles()
    local list = {}
    for thread, last in next, self.chat:threads(person) do
        if titles[thread] then list[#list + 1] = {thread=thread, last=last} end
    end
    table.sort(list, function(a, b) return a.last > b.last end)
    return list
end

-- The most recent messages that a person can read, in chronological order (max:
-- MAX_RECENT). The messages are from the general chat and from every thread that has a
-- title (see Game:has_thread). A person sees these messages on connecting. The message
-- format is {id, seq, time, text, from, private, parts, thread, censored} (see Chat:recent
-- and with_marks).
function Game:recent(person)
    local titles, list, ids = self:titles(), {}, {}
    for _, message in ipairs(self.chat:recent(person, MAX_RECENT)) do
        if not message.thread or titles[message.thread] then list[#list + 1] = message end
    end
    for i, message in ipairs(list) do ids[i] = message.id end
    local marks = self.chat:marks_of(ids)
    for _, message in ipairs(list) do with_marks(message, marks[message.id]) end
    return list
end

-- Some messages as people are shown them, by the messages' numbers. The message format is
-- {id, text, parts, to, censored} (see with_marks). `to` is a list of the IDs of the
-- people who can read the message. `spans` is from Chat:undone. If `spans` is nil, this
-- function calls Chat:undone.
function Game:marks(ids, spans)
    local list, marks = {}, self.chat:marks_of(ids, spans)
    for _, id in ipairs(ids) do
        local message = self.chat:message(id)
        if message then
            with_marks(message, marks[id])
            -- Everyone can read a non-private message in a thread (see chat.was_sent)
            local to = message.thread and not message.private and self:everyone_ids() or message.to
            list[#list + 1] = {id=id, text=message.text, parts=message.parts, to=to, censored=message.censored}
        end
    end
    return list
end

-- The menu that a person sees on clicking something. `reference` names the clicked thing
-- (see references.lua). The reference can be like "(Proposal 15)", or it can name a
-- message that the person was sent, like "(Message 42)". The reference can also name a
-- person who has come to the game, like '(Person "guest:alice")'. The menu is a list of
-- the sections that show something, and each section is like a panel (see Sandbox:menu).
-- Returns nil and the problem if the clicked thing has no menu. Menus can't change the
-- game.
function Game:menu(person, reference)
    local stub, args = self.sandbox:reference(reference)
    if not stub then return nil, "Only something clickable has a menu." end
    if stub == "Message" then
        local message = math.tointeger(args[1]) and self.chat:message(math.tointeger(args[1]))
        if not message or not chat.was_sent(message, person) then return nil, "That isn't a message you were sent." end
    elseif stub == "Person" and not self.sandbox:profile(args[1]) then
        return nil, "That isn't anyone who has come to the game."
    end
    if not self.sandbox:profile(person) then return nil, "Only people who have come to the game have menus." end
    return Limits.run_unlimited(function()
        return self.sandbox:menu(stub, args, person, self:now(), self.chat:latest())
    end)
end

-- Open a menu for a person (see Game:menu). Whenever the game changes, it works out
-- the menu again with the person's panels (see Game:show_panels). The game stops when the
-- person closes the menu or opens another one. `request` is the page's name for the menu.
-- The game sends `request` to the page with each change. Returns the menu, or nil and the
-- problem, like Game:menu.
function Game:open_menu(person, reference, request)
    local sections, problem = self:menu(person, reference)
    self.menus[person] = {reference=reference, request=request, shown=store.serialize({sections, problem})}
    return sections, problem
end

-- Close the menu that a person has open if `request` opened that menu. If `request` is
-- nil, close any menu that the person has open.
function Game:close_menu(person, request)
    local open = self.menus[person]
    if open and (request == nil or open.request == request) then self.menus[person] = nil end
end

-- opts:
--   history: the entries that earlier sessions passed to `record`, as a list or as an
--            object that acts like a list (see Storage:history). The game adds new
--            entries to the end of the history. Without `history`, the game starts with
--            an empty list.
--   tell: fn(recipient, message), called with each message that the game sends to a
--         person. The message format is {id, to, text, from, private, parts, thread, seq,
--         time}. `id` is the message's number in the chat (see chat.lua). `from` and
--         `private` are as the effects in sandbox.lua get them, and `private` is true or
--         nil. `seq` is the position of the message's entry in the history. `time` is the
--         entry's time in milliseconds since 1970 (see Game:now).
--   record: fn(entry), called with each new entry. `record` must save the entry so that
--           the game can replay it later. If `record` can't save the entry, it
--           raises an error, and the entry didn't happen.
--   event_log: the record of the game's events (see events.lua). If the entries are
--              saved, the record of events is in the same database as the entries. So an
--              entry and its events are saved together (see Game:commit). Without
--              `event_log`, the game keeps a record of events in memory, and that record
--              isn't saved.
--   chat: the chat (see chat.lua), in the same database as `event_log`. Without `chat`,
--         the game keeps the chat in the database of `event_log`, and it doesn't
--         close the chat.
--   rules_changed: fn(rules), called with the list of rules when a rule is enacted or the
--                  game is put back as it was
--   threads_changed: fn(), optional, called when the titles change or the game is put
--                    back as it was. The titles can change (see Game:titles), and people's
--                    lists of threads can change after a revert (see Game:threads).
--   undone: fn(spans), optional, called when the game is put back as it was. `spans`
--           says which entries are on timelines that were undone (see Chat:undone).
--   marked: fn(messages), optional, called with the messages whose marks changed, as
--           people are shown the messages now (see Game:marks). Marks change when a
--           message is censored, for example, or when the game is put back as it was.
--   panels_changed: fn(person, panels), optional, called with a person's panels when the
--                   panels change (see Game:panels)
--   menu_changed: fn(person, request, sections, problem), optional, called with the new
--                 contents of a person's open menu when the menu changes (see
--                 Game:open_menu)
--   online: fn(), optional, which returns the IDs of the people whose panels the game
--           works out when it changes. Without `online`, the game works out the
--           panels of everyone who has come to the game.
--   schedule_changed: fn(), optional, called when the game has changed. The time that the
--                     next timer is due might have changed too (see Game:next_due).
--   panels_due: fn(), optional, called when the game has changed, so that the caller can
--               run Game:show_panels later. Without `panels_due`, the game runs
--               Game:show_panels at once. The server waits a little before running
--               Game:show_panels, so that people see many changes together.
--   log: fn(text), optional, called with the whole text of each error to help debug the
--        error. The game also calls `log` with the text that the game's sandbox prints.
--   clock: fn(), optional, which returns the time as a whole number of milliseconds since
--          1970. The default is the system's clock. A test can pass a clock of its own to
--          choose the time.
--   rules: optional, a list of the starting rules' code (see Sandbox.starting_rules). The
--          game runs the starting rules when it starts over (see Game:rebuild). The
--          default is the starting rules in rules/*.nom.
--   replay: if true, the game replays the whole history, even if the database already
--           has the game's data (see Game:rebuild)
function Game.new(opts)
    local self = setmetatable({}, Game)
    self.history = opts.history or {}
    -- (The game keeps the last entry's time so that it doesn't read the entry from the
    -- database each time.)
    local last = self.history[#self.history]
    self.last_time = last and math.tointeger(last.time)
    self.clock = opts.clock or system_clock
    self.starting_rules = opts.rules
    self.tell, self.record, self.rules_changed = opts.tell, opts.record, opts.rules_changed
    self.panels_changed, self.log = opts.panels_changed or ignore, opts.log or ignore
    self.menu_changed, self.threads_changed = opts.menu_changed or ignore, opts.threads_changed or ignore
    self.undone, self.marked = opts.undone or ignore, opts.marked or ignore
    self.online = opts.online or function() return self:everyone_ids() end
    self.panels_due = opts.panels_due or function() self:show_panels() end
    self.schedule_changed = opts.schedule_changed or ignore
    -- The serialized panels that each person was last shown, so that the game can tell when
    -- they change. `shown_at` has the number of times that the game had changed when
    -- each person was last shown panels (see Game:changed).
    self.shown, self.shown_at, self.changes = {}, {}, 0
    -- The menu that each person has open, by their ID (see Game:open_menu)
    self.menus = {}
    self.event_log = opts.event_log or events.in_memory()
    self.chat = opts.chat or chat.open(self.event_log.db)
    -- The database usually has the game's data as it was after the whole history (see
    -- game_info.lua). Then the game replays nothing. The game replays the whole history if
    -- the data was made with other code, or if the database has data from entries that
    -- the history doesn't have.
    local info = self.event_log.info
    if info:get("version") and info:get("format") ~= code_version.format then
        error("This database is from an older version of Nomic Web. Start a new game with a new database.", 0)
    end
    local head = math.tointeger(tonumber(info:get("head") or "")) or 0
    if opts.replay or info:get("version") ~= code_version.hash or head > #self.history then head = 0 end
    self:rebuild(trusted_entry(self.history, head))
    return self
end

-- The time to record for a new entry of the history, in milliseconds since 1970. The
-- rules read an entry's time as (now) while the game handles the entry. The rules never
-- read a clock, so replaying the history gives them the same times. The system's
-- clock can go backward, like when the clock is corrected. The history's times never go
-- backward, though: an entry is never earlier than the entry before it.
function Game:now()
    local time = self.clock()
    if math.type(time) ~= "integer" then error("The game's clock has to give a whole number of milliseconds.") end
    local previous = self.last_time
    if previous and previous > time then return previous end
    return time
end

-- Note that the game has changed. People's panels and the time that the next timer is due
-- might have changed too.
function Game:changed()
    self.changes = self.changes + 1
    self.panels_due()
    self.schedule_changed()
end

-- Make the game's sandbox from the game's database, as the game was after entry `from` of
-- the history. First, the database forgets what the entries after `from` did (see
-- EventLog:forget_after). Then the game replays the entries after `from` that are in
-- effect (see effective). The game starts over if `from` is 0, if a revert after `from`
-- went back to before it, or if the rules in the database don't run. Then the game runs
-- the starting rules and replays the whole history. All of this happens in one
-- transaction of the database. Afterward, the database has the game's data as it is after
-- the whole history.
function Game:rebuild(from)
    local _ <close> = self.event_log:savepoint()
    local function find_message(id) return self.chat:message(id) end
    local indices = from > 0 and effective(self.history, #self.history, from)
    if indices then
        self.event_log:forget_after(from)
        local time = math.tointeger(self.history[from].time) or 0
        local ok, sandbox = pcall(Sandbox.new, self.event_log, find_message, time)
        if ok then
            self.sandbox = sandbox
            for _, problem in ipairs(sandbox.problems) do self.log("running the rules again: " .. problem) end
        else
            self.log("the game's data after entry " .. from .. " didn't load: " .. tostring(sandbox))
            indices = nil
        end
    end
    if not indices then
        from, indices = 0, effective(self.history, #self.history)
        self.event_log:forget_after(0)
        self.sandbox = Sandbox.start(self.event_log, find_message, self.starting_rules)
    end
    -- The entry after which the game replayed the history, for the log and the tests
    self.replayed_from = from
    local failures = self.sandbox:replay(self.history, indices)
    self.sandbox:work_out_calls()
    self.event_log.info:set("head", #self.history)
    self.event_log.info:set("version", code_version.hash)
    self.event_log.info:set("format", code_version.format)
    self.log("Replaying " .. #indices .. " entries after entry " .. from .. " finished with " .. #failures
        .. " failures")
end

-- Put the game back as it was after entry `to` of the history. `to` is the entry's seq.
-- A revert can undo a rule that broke the game in a way that the rules might not be able
-- to fix, like a rule that makes every proposal fail. The game forgets the data of the
-- entries that the revert undoes (see Game:rebuild). A later revert that puts those
-- entries back makes their data again by replaying them. A revert is the kernel's work, not
-- the rules' work, so broken rules can't stop it. A revert is an entry of its own,
-- so nothing is lost from the history. A later revert to an entry before this revert
-- undoes this revert. The messages that were posted after entry `to` stay in the chat, on
-- a timeline that was undone (see Chat:undone). The game tells everyone who has come to
-- the game about the revert.
function Game:revert(person, to, reason)
    if math.type(to) ~= "integer" or to < 0 or to >= #self.history then
        error("The game can only be put back to an earlier entry of its history.", 0)
    end
    if reason ~= nil and (type(reason) ~= "string" or #reason > MAX_FIELD) then
        error("The reason for putting the game back has to be some text.", 0)
    end
    local text = mention(person) .. " put the game back as it was after entry " .. to
        .. (reason and ": " .. reason or ".")
    local entry = {person=person, revert_to=to, reason=reason, time=self:now()}
    local undone_before = self.chat:undone()
    local sent = self:commit(entry, function()
        self.chat:revert(#self.history + 1, to)
        return {{text=text, to=self:everyone_ids()}}
    end)
    self:rebuild(trusted_entry(self.history, to))
    local undone = self.chat:undone()
    self.undone(undone)
    -- Marks that were undone or put back change how people are shown the marked messages.
    -- The changed marks are the marks on timelines that were undone before the revert or
    -- are undone now, but not both.
    local spans, was, now = {}, {}, {}
    for _, span in ipairs(undone_before) do was[span[1] .. ":" .. span[2]] = true end
    for _, span in ipairs(undone) do now[span[1] .. ":" .. span[2]] = true end
    for _, span in ipairs(undone_before) do
        if not now[span[1] .. ":" .. span[2]] then spans[#spans + 1] = span end
    end
    for _, span in ipairs(undone) do
        if not was[span[1] .. ":" .. span[2]] then spans[#spans + 1] = span end
    end
    local marked, before, changed = self.chat:marked_in(spans), {}, {}
    for _, message in ipairs(self:marks(marked, undone_before)) do before[message.id] = store.serialize(message) end
    for _, message in ipairs(self:marks(marked, undone)) do
        if before[message.id] ~= store.serialize(message) then changed[#changed + 1] = message end
    end
    if #changed > 0 then self.marked(changed) end
    self.threads_changed()
    for _, message in ipairs(sent) do self.tell(message.to, message) end
    self.rules_changed(self:rules())
    self:changed()
end

-- The game handles an entry of the history, saves it, and sends people its
-- messages. The entry is a request or the alarm for timers that are due. `who`
-- describes the entry in the log, like "alice's request". The first result is whether
-- the entry was saved. An entry that wasn't saved didn't happen. The second result is
-- whether the sandbox handled the entry, and the third result is the answer or the
-- problem. Handling the entry is the game's work. So if some person's code is running,
-- the game's work doesn't count against that code's limits. The game's sandbox gets
-- limits of its own instead. If the rules handle the entry, the game sends each view that
-- the rules reply with to reply(text, "view", view). The view format is {title, parts}
-- (see the effects in sandbox.lua). `reply` is optional.
function Game:handle_entry(entry, who, reply)
    return Limits.run_unlimited(function()
        local printed, posted, posted_size, marks, replies = Buffer.new(), {}, 0, {}, {}
        local recorded = {}
        entry.recorded = recorded
        local rule_count = self.sandbox:rule_count()
        local effects = {
            -- If the rules fail, Sandbox:handle undoes everything here along with the
            -- rules' work. The table that `failed` returns survives, because
            -- Sandbox:handle carries it out of the transaction.
            failed=function() return {printed=printed:flush()} end,
            print=function(text) printed:write(text) end,
            -- Posting to many people calls this function once for each person with the
            -- same message. This function joins those calls into one message to all of the
            -- people. The function `merged` joins other messages in a row.
            message=function(recipient, text, from, private, parts, thread)
                private = private or nil
                local last = posted[#posted]
                if last and last.text == text and last.from == from and last.private == private
                    and last.parts == parts and last.thread == thread and not last.has[recipient] then
                    posted_size = posted_size + #recipient
                    if posted_size > MAX_MESSAGES then return end
                    last.to[#last.to + 1], last.has[recipient] = recipient, true
                else
                    posted_size = posted_size + #recipient + #text + #(from or "")
                        + (parts and #store.serialize(parts) or 0)
                    if posted_size > MAX_MESSAGES then return end
                    posted[#posted + 1] = {text=text, from=from, private=private, parts=parts, thread=thread,
                        to={recipient}, has={[recipient]=true}}
                end
            end,
            mark=function(mark)
                if #marks >= MAX_MARKS then
                    error("That's too many changes to messages at once (the limit is " .. MAX_MARKS .. ").", 0)
                end
                marks[#marks + 1] = mark
            end,
            reply=function(view) replies[#replies + 1] = view end,
            send=ignore,
            try=function(prop) return self:trial(prop) end,
        }
        local saved, sent, run_ok, result, output = pcall(self.commit, self, entry, function()
            local handled, answer, salvaged = self.sandbox:handle(entry, effects, #self.history + 1)
            if handled then
                for i, problem in ipairs(self.sandbox.handled_tries) do recorded[i] = problem end
                self.chat:mark(#self.history + 1, marks)
                return merged(posted), true, answer, printed:flush()
            end
            -- An entry that the rules failed to handle did nothing, and replays skip the
            -- entry. The entry is still part of the history, because the history records
            -- every request that people made.
            entry.failed, entry.recorded = true, nil
            salvaged = salvaged or {printed=""}
            return nil, false, answer, salvaged.printed
        end)
        if not saved then
            self.log("saving " .. who .. " failed, so it didn't happen: " .. tostring(sent))
            return false
        end
        -- If the titles changed, send the threads and titles before the messages. Then the
        -- messages that mention titled things show the titles. A new rule, a new proposal
        -- or a new thread can change the titles. The page adds a new thread to its list
        -- when the thread's first message comes.
        local titles = store.serialize(self:titles())
        if titles ~= self.titles_sent then
            self.titles_sent = titles
            self.threads_changed()
        end
        for _, message in ipairs(sent) do self.tell(message.to, message) end
        if run_ok and reply then
            for _, view in ipairs(replies) do reply(view_text(view.parts), "view", view) end
        end
        if run_ok and #marks > 0 then
            local ids, seen = {}, {}
            for _, mark in ipairs(marks) do
                if not seen[mark.message] then ids[#ids + 1], seen[mark.message] = mark.message, true end
            end
            self.marked(self:marks(ids))
        end
        if output ~= "" then self.log("the game printed, handling " .. who .. ": " .. output) end
        if self.sandbox:rule_count() ~= rule_count then self.rules_changed(self:rules()) end
        self:changed()
        if not run_ok and is_denial(result) then
            self.log("the rules denied " .. who .. ": " .. short(result))
        elseif not run_ok then
            self.log("the game failed to handle " .. who .. ": " .. describe(result))
        end
        return true, run_ok, result
    end)
end

-- The game handles a request. `thread` is the thread that the request came from, or nil
-- (see Game:submit). Returns whether the game handled the request, followed by the answer
-- or the problem as text. The rules' replies go to `reply` (see Game:handle_entry).
function Game:answer(person, request, thread, reply)
    local ok, request_text = pcall(store.serialize, request)
    if not ok or #request_text > MAX_REQUEST then
        return false, "That request can't be sent: " .. (ok and "it's too big" or request_text), false
    end
    -- Timers that are already due run first, so the history stays in chronological order
    self:run_due()
    local kind = type(request) == "table" and tostring(request.type) or type(request)
    -- The rules can read the messages that were posted before this request (see
    -- Sandbox:message)
    local entry = {person=person, request=request, time=self:now(), last_message=self.chat:latest(), thread=thread}
    local saved, run_ok, result = self:handle_entry(entry, person .. "'s \"" .. kind .. "\" request", reply)
    if not saved then return false, "The game couldn't save that, so it didn't happen." end
    if not run_ok and is_denial(result) then return false, short(result) end
    if not run_ok then return false, "The game had an error: " .. short(result) end
    if result ~= nil then
        local serialized_ok, serialized = pcall(store.serialize, result)
        if not serialized_ok or #serialized > MAX_ANSWER then
            local why = serialized_ok and "it's too big" or serialized
            return false, "The game's answer can't be sent: " .. why
        end
    end
    return true, result
end

-- When the next timer is due (see timers.lua), in milliseconds since 1970, or nil
-- if none is scheduled
function Game:next_due()
    local due = self.sandbox:next_due()
    if due and self.alarm_retry then return math.max(due, self.alarm_retry) end
    return due
end

-- If any timers are due, add an alarm entry to the history. The alarm entry runs the
-- timers that are due (see Sandbox:handle). The server calls this function when the next
-- timer is due. Game:answer and Game:set_profile also call this function before they add
-- their own entries.
function Game:run_due()
    local due = self:next_due()
    if not due then return end
    local time = self:now()
    if due > time then return end
    self:handle_entry({alarm=true, time=time, last_message=self.chat:latest()}, "the timers that were due")
    -- Timers that are still due wait ALARM_RETRY milliseconds before the game tries them
    -- again, so that they don't keep the server busy. Timers can still be due after an
    -- alarm because the alarm failed, or because a run scheduled them, like a timer that
    -- schedules itself again right away.
    local still_due = self.sandbox:next_due()
    self.alarm_retry = still_due and still_due <= time and time + ALARM_RETRY or nil
end

-- Work out the panels of each person who is online, if the game has changed since the
-- person was last shown panels. Call panels_changed for each person whose panels changed
-- (see Game:panels). Call menu_changed for each person whose open menu changed (see
-- Game:open_menu). Each panel was serialized when it was worked out, so the whole
-- view can be serialized too.
function Game:show_panels()
    local joined, ids = {}, {}
    for _, id in ipairs(self:everyone_ids()) do joined[id] = true end
    for _, id in ipairs(self.online()) do
        if joined[id] and self.shown_at[id] ~= self.changes then ids[#ids + 1] = id end
    end
    if #ids == 0 then return end
    local views = Limits.run_unlimited(function() return self.sandbox:view(ids, self:now(), self.chat:latest()) end)
    for _, id in ipairs(ids) do
        local view = views[id]
        self.shown_at[id] = self.changes
        local ok, text = pcall(store.serialize, view)
        if ok and text ~= self.shown[id] then
            self.shown[id] = text
            self.panels_changed(id, view)
        end
        local open = self.menus[id]
        if open then
            local worked, sections, problem = xpcall(self.menu, debug.traceback, self, id, open.reference)
            if not worked then
                self.log("working out a menu failed: " .. tostring(sections))
                sections, problem = nil, "That menu couldn't be worked out."
            end
            local shown = store.serialize({sections, problem})
            if shown ~= open.shown then
                open.shown = shown
                self.menu_changed(id, open.request, sections, problem)
            end
        end
    end
end

-- The panels that a person sees now, in order. The panel format is {name, parts}, or
-- {name, error} if working out the panel failed. `parts` is a list of tables like
-- {text=...}, and it's empty if the panel is hidden. The list of panels is empty for
-- someone who hasn't come to the game. Panels can't change the game (see Sandbox:view).
function Game:panels(person)
    if not self.sandbox:profile(person) then return {} end
    local views = Limits.run_unlimited(function()
        return self.sandbox:view({person}, self:now(), self.chat:latest())
    end)
    local view = views[person]
    local ok, text = pcall(store.serialize, view)
    if ok then self.shown[person], self.shown_at[person] = text, self.changes end
    return view
end

-- The code of each rule, in order of the rules' numbers. The list includes the rules that
-- aren't in force any more (see Sandbox:rule_in_force). A removal's code is "".
function Game:rules()
    return self.sandbox:rule_texts()
end

-- Each rule, for the rules page, by number. Each rule is a definition event (see
-- Sandbox.rules). The format is {versions, in_force}. `versions` lists the rules that
-- defined the same thing up to this rule, in order, ending with this rule. The version
-- format is {code, kind, enactment}. `kind` is "definition", or "removal" for a rule that
-- removed a definition. `enactment` is the number of the version's enactment (see
-- Game:enactments).
function Game:rule_list()
    local sandbox, list, history, enactments = self.sandbox, {}, {}, self:enactment_numbers()
    for number, rule in ipairs(sandbox.rules) do
        local versions = history[rule.key] or {}
        versions = {table.unpack(versions)}
        versions[#versions + 1] = {code=rule.code or "", kind=rule.code and "definition" or "removal",
            enactment=enactments[number]}
        history[rule.key] = versions
        list[number] = {versions=versions, in_force=sandbox:rule_in_force(number)}
    end
    return list
end

-- The groups of rules that came from the same proposal, or from the starting rules, in
-- the order that the rules were defined. The format is {list, numbers}. `list` has each
-- group as {definer, time, rules}. `rules` lists the group's rules as {number, version}.
-- `numbers` has each rule's group number, by the rule's number.
function Game:enactment_groups()
    local sandbox, list, numbers, versions = self.sandbox, {}, {}, {}
    for number, rule in ipairs(sandbox.rules) do
        versions[rule.key] = (versions[rule.key] or 0) + 1
        local last = list[#list]
        if not last or last.definer ~= rule.definer then
            last = {definer=rule.definer, time=rule.time, rules={}}
            list[#list + 1] = last
        end
        last.rules[#last.rules + 1] = {number, versions[rule.key]}
        numbers[number] = #list
    end
    return list, numbers
end

-- Each rule's enactment number, by the rule's number (see Game:enactments)
function Game:enactment_numbers()
    local _, numbers = self:enactment_groups()
    return numbers
end

-- Each enactment: the rules that one proposal defined, or the starting rules. The format
-- is {author, proposal, time, rules}. `author` is the ID of the person who proposed the
-- code, or false. `proposal` is the proposal's reference, or false. `time` is the time
-- that the proposal was enacted, in milliseconds since 1970, or false for the starting
-- rules. `rules` lists the enactment's rules in order, as {number, version}.
function Game:enactments()
    local list = {}
    for i, group in ipairs((self:enactment_groups())) do
        local author = false
        if group.definer then
            local ok, person = pcall(self.sandbox.proposal_of, self.sandbox, group.definer)
            author = ok and self.sandbox.people.ids[person] or false
        end
        list[i] = {author=author, proposal=group.definer or false, time=group.time or false, rules=group.rules}
    end
    return list
end

-- The places where each rule uses actions that rules define. The result has a list for
-- each rule (see analysis.rule_links).
function Game:rule_links()
    local links, definitions, rules = {}, {}, self:rules()
    for i, rule in ipairs(rules) do definitions[i] = analysis.definitions(self.sandbox, rule) end
    for i, rule in ipairs(rules) do
        links[i] = analysis.rule_links(self.sandbox, rule, i, definitions)
    end
    return links
end

-- The events that the rules declared, sorted by pattern. The format is {pattern, rule,
-- listeners}. `rule` is the number of the rule that declares the event, or false.
-- `listeners` lists what happens after the event, in order, as {rule, label}. `rule` is
-- the number of the listener's rule, and `label` is the listener's call, like "check the
-- outcome of $prop".
function Game:events()
    local sandbox, list = self.sandbox, {}
    for stub, listeners in next, sandbox.events do
        local after = {}
        for i, listener in ipairs(listeners) do after[i] = {rule=listener.rule or false, label=listener.label} end
        list[#list + 1] = {pattern=analysis.event_pattern(sandbox, stub),
            rule=sandbox.owners["event " .. stub] or false, listeners=after}
    end
    table.sort(list, function(a, b) return a.pattern < b.pattern end)
    return list
end

-- The definitions of the panels that are in force now. The item format is {name, code}.
-- `code` is the code of the panel's rule. People can edit the definition.
function Game:panel_definitions()
    local sandbox, definitions = self.sandbox, {}
    for _, panel in ipairs(sandbox.panels) do
        local number = sandbox.owners["panel " .. panel.name]
        if number then definitions[#definitions + 1] = {panel.name, sandbox:rule_code(number)} end
    end
    return definitions
end

-- The actions that people can use (see analysis.actions)
function Game:actions()
    return analysis.actions(PlayerSandbox.new(self.sandbox))
end

-- The actions that the rules can use, like ones in a proposal (see analysis.actions)
function Game:rule_actions()
    return analysis.actions(self.sandbox)
end

-- The actions that people can use and that rules define, sorted by pattern. The format is
-- {pattern, rule}, like "vote yes on $prop" and the number of the rule that defines it.
function Game:commands()
    local list = {}
    for _, action in ipairs(self:actions()) do
        if action.rule then list[#list + 1] = {pattern=action.pattern, rule=action.rule} end
    end
    return list
end

-- The rules and the information that the game works out from the rules, for showing
-- people. The format is {rules, enactments, links, events, commands, panels, actions,
-- rule_actions, clickables}. `rules` comes from Game:rule_list. The other fields come from the methods
-- above and from Sandbox:clickable_list. Working out the fields takes a while. So the game works them
-- out again only when the rules change, like when a rule is enacted or the game is
-- put back.
function Game:rule_info()
    local sandbox, cached = self.sandbox, self.rule_info_cache
    if not (cached and cached.sandbox == sandbox and cached.count == sandbox:rule_count()) then
        cached = {sandbox=sandbox, count=sandbox:rule_count(), info={rules=self:rule_list(),
            enactments=self:enactments(), links=self:rule_links(), events=self:events(), commands=self:commands(),
            panels=self:panel_definitions(), actions=self:actions(), rule_actions=self:rule_actions(),
            clickables=sandbox:clickable_list()}}
        self.rule_info_cache = cached
    end
    return cached.info
end

-- Each person's profile, like the person's username, by the person's ID (see
-- profile_log.lua)
function Game:profiles()
    return self.sandbox:profiles()
end

-- Set a person's profile, like the person's username. The rules can read a profile's
-- fields, like $person.username. A profile is a table of text keyed by text. A change to a
-- profile is an entry of the history, so replaying the history gives the same game.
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
    local current = self.sandbox:profile(person)
    if current and store.serialize(current) == store.serialize(profile) then return end
    self:run_due()
    local entry = {person=person, profile=profile, time=self:now()}
    self:commit(entry, function() self.sandbox:handle(entry, nil, #self.history + 1) end)
    self:changed()
end

-- The recipients and the message of some private table talk. The first result is a list
-- of the recipients' IDs, and the second result is the message. Private table talk
-- starts with the recipients and a colon. The recipients are people like
-- '(Person "guest:alice")', separated by commas or spaces. An example is
-- '(Person "guest:alice"), (Person "guest:bob"): hi'. "psst" can go before the
-- recipients. After "psst", braces can surround the recipients, like
-- 'psst {(Person "guest:alice"), (Person "guest:bob")}: hi'. The page lets people type a
-- recipient as @alice. Returns nil if the text isn't private table talk. This function
-- doesn't parse the text as Nomsu, because Nomsu would read the message after the colon
-- as code and change the message. For example, Nomsu would change "ok? (sure" to
-- "ok? (sure)".
local function private_talk(text)
    local rest, braced = string.gsub(text, "^psst%s*{", "", 1)
    if braced == 0 then rest = string.gsub(text, "^psst%s+", "", 1) end
    local people, at = {}, 1
    while true do
        local id, after = string.match(rest, "^[%s,]*" .. references.PERSON_PATTERN .. "()", at)
        if not id then break end
        people[#people + 1], at = id, after
    end
    if #people == 0 then return nil end
    local said = string.match(rest, braced > 0 and "^[%s,]*}%s*:%s*(.*)$" or "^%s*:%s*(.*)$", at)
    if not said then return nil end
    return people, said
end

-- Answer a table talk request with Game:answer, and reply with the problem if the request
-- fails
function Game:talk(person, request, reply, thread)
    local ok, problem = self:answer(person, request, thread, reply)
    if not ok then reply(problem, "error") end
end

-- A person submits some code. The code runs in a separate sandbox for the person (see
-- PlayerSandbox.new). The game reports back to the person with reply(text, kind, view).
-- The kind is "input", "error" or "view". `view` is non-nil only for a view that the
-- rules reply with (see Game:handle_entry). The game handles each request as soon as the
-- code sends it. The code gets the answer, or it fails with the problem.
-- If the submitted text isn't code (see PlayerSandbox:is_code), the text is table talk.
-- The game handles table talk as a (say $message) request, so people don't have to quote
-- what they say. If table talk starts with recipients (see private_talk), the game
-- handles it as a (psst $people $message) request. Table talk that replies to
-- a message starts with the message's reference, like "(Message 42) hi". The reference
-- comes before anything else, like the recipients. The game checks whether the text
-- after the reference is code or private table talk. Code doesn't reply to anything. The
-- message of private table talk starts with the reference of the message that the talk
-- replies to. The game shows code back to the person first with reply(code, "input").
-- Other people don't see the code. A person can submit text from the thread about a
-- reference, like "(Proposal 7)". The messages of text from a thread go in that thread (see
-- Sandbox:handle).
function Game:submit(person, code, reply, thread)
    if thread ~= nil and not self:has_thread(thread) then
        reply("There's no thread about " .. tostring(thread) .. ", so that wasn't sent.", "error")
        return
    end
    local said = string.match(code, "^%s*(.-)%s*$")
    local replying, rest = string.match(said, "^(" .. references.MESSAGE_PATTERN .. ")%s*(.*)$")
    if replying then code = rest end
    local who, private = private_talk(rest or said)
    if who and replying then private = replying .. " " .. private end
    if who then
        local people = {}
        for i, id in ipairs(who) do
            if not self.sandbox:profile(id) then
                reply(mention(id) .. " isn't anyone here, so that wasn't sent.", "error")
                return
            end
            people[i] = mention(id)
        end
        return self:talk(person, {type=PRIVATE_CHAT, args={n=2, people, private}}, reply, thread)
    end
    local sandbox = PlayerSandbox.new(self.sandbox)
    if not sandbox:is_code(code) then
        return self:talk(person, {type=CHAT, args={n=1, said}}, reply, thread)
    end
    reply(code, "input")
    -- A request that failed is already in the log (see Game:handle_entry)
    local requests, request_failed = 0, false
    local ok, err = sandbox:run(code, {
        send=function(request)
            if requests >= MAX_REQUESTS then
                error("That's too many requests at once (the limit is " .. MAX_REQUESTS .. ").", 0)
            end
            requests = requests + 1
            local answered, result = self:answer(person, self.sandbox:plain(request), thread, reply)
            if not answered then
                request_failed = true
                error(result, 0)
            end
            return self.sandbox:from_plain(result)
        end,
    })
    if not ok then
        -- Players' code failing is part of playing the game, so the log keeps only the message
        if not request_failed then self.log(person .. "'s code failed: " .. short(err)) end
        reply(short(err), "error")
    end
end

return Game
