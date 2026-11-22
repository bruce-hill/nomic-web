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
local checkpoint = require("checkpoint")
local trial = require("trial")
local analysis = require("rule_analysis")
local Limits = require("nomsu_limits")
local store = require("store")
local Buffer = require("buffer")
local events = require("events")
local chat = require("chat")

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
local short, describe = errors.short, errors.describe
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
-- that starts from a checkpoint doesn't read its whole history.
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

-- The newest entry no later than `entry` whose checkpoint agrees with the record of
-- events. A revert forgets the events after its checkpoint (see Game:rebuild). Then later
-- entries record other events with the same numbers. So once a revert goes back to before
-- an entry, the entry's checkpoint no longer agrees with the record, even if a later revert
-- undoes that revert.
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

-- Try running some code in the game, and then undo the code's work (see trial.lua).
-- Returns the problem with the code, or nil if there isn't one.
function Game:trial(code)
    return trial(self.sandbox, code, self.log)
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

-- The threads, as the database keeps them (see thread_log.lua). The format is {started,
-- topic, title}.
function Game:threads_data()
    return self.event_log.threads:all()
end

-- The titles of references, by the references' text. The page shows each reference as
-- its title. A rule's title is a summary of its code, like
-- "Rule 9: (winning points) means 100" (see Sandbox.summary). A thread has the title that
-- it was started with. The rules also give titles to the threads' topics, like a
-- proposal (see (title of $call $body) in kernel.nom). This function works out the titles
-- as of the last entry, so it doesn't read the clock.
function Game:titles()
    local titles, topics = {}, {}
    for i, rule in ipairs(self.event_log.rules:all()) do
        local summary = Sandbox.summary(rule.code)
        titles[references.rule(i)] = summary ~= "" and "Rule " .. i .. ": " .. summary or nil
    end
    for i, data in ipairs(self:threads_data()) do
        if data.title ~= "" then titles[references.call("Thread $", {i})] = data.title end
        if data.topic then topics[#topics + 1] = data.topic end
    end
    local defined = Limits.run_unlimited(function()
        return self.sandbox:titles(topics, self.last_time or 0, self.chat:latest())
    end)
    for reference, title in next, defined do titles[reference] = title end
    return titles
end

-- The threads that people see (see (new thread $title) in kernel.nom). The thread format
-- is {thread, title, topic, last, started}. `thread` is the thread's reference, like
-- "(Thread 3)". `topic` is the thread's topic, or nil. `started` is the number of the last
-- message before the thread was started. `last` is the number of the last message in the
-- thread that the person can read, or `started` if that number is larger. The page lists
-- the threads by `last`.
function Game:threads(person)
    local last, list = self.chat:threads(person), {}
    for i, data in ipairs(self:threads_data()) do
        local thread = references.call("Thread $", {i})
        list[i] = {thread=thread, title=data.title ~= "" and data.title or "Thread " .. i, topic=data.topic,
            last=math.max(last[thread] or 0, data.started or 0), started=data.started or 0}
    end
    return list
end

-- The most recent messages that a person can read in `thread`, in chronological order
-- (max: MAX_RECENT). If `thread` is nil, the messages are from the general chat. A person
-- sees these messages on connecting or on opening the thread. The message format is
-- {id, seq, time, text, from, private, parts, thread, censored} (see Chat:recent and
-- with_marks).
function Game:recent(person, thread)
    local list, ids = self.chat:recent(person, MAX_RECENT, thread), {}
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
    local stub, args = nil, nil
    if type(reference) == "string" then stub, args = self.sandbox:reference(reference) end
    local clickable = stub and self.sandbox.clickables[stub]
    local _, arity = string.gsub(clickable and clickable.pattern or "", "%$", "")
    if not clickable or #args ~= arity then return nil, "Only something clickable has a menu." end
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
--   entries: a list of the entries that earlier sessions passed to `record`
--   history: a replacement for `entries` that acts like a list of entries and has a
--            length. The history reads each entry only when the entry is needed (see
--            Storage:history).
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
--   threads_changed: fn(), optional, called when a thread is started, the titles change,
--                    or the game is put back as it was. At those times, people's lists of
--                    threads can change (see Game:threads). The titles can change too (see
--                    Game:titles).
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
--   checkpoint: {entry, state}, optional, a checkpoint of the game after one of the
--               entries (see checkpoint.lua). If the record of events has the events up
--               to the checkpoint, the game starts from the checkpoint instead of
--               replaying all of the entries.
--   save_checkpoint: fn(entry, kept, state), optional, which saves a checkpoint
--                    (see Game:checkpoint). Without `save_checkpoint`, the game makes no
--                    checkpoints.
--   load_checkpoint: fn(entry), optional, which returns the newest checkpoint after an
--                    entry no later than `entry`, or nil. The checkpoint format is
--                    {entry, state}. A revert starts from that checkpoint (see
--                    Game:revert).
--   checkpoint_every: the greatest number of entries between checkpoints (default: 50)
--   check_checkpoints: if true, the game restores each checkpoint as it's
--                      made, and compares the restored sandbox with the game. A
--                      difference is an error (see Game:checkpoint).
function Game.new(opts)
    local self = setmetatable({}, Game)
    -- The history can be a list, or an object that acts like a list and reads entries
    -- only when they're needed (see Storage:history)
    if opts.history then
        self.history = opts.history
    else
        self.history = {}
        for i, entry in ipairs(opts.entries or {}) do self.history[i] = entry end
    end
    -- (The game keeps the last entry's time so that it doesn't read the entry from the
    -- database each time.)
    local last = self.history[#self.history]
    self.last_time = last and math.tointeger(last.time)
    self.clock = opts.clock or system_clock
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
    self.save_checkpoint, self.check_checkpoints = opts.save_checkpoint, opts.check_checkpoints
    self.load_checkpoint = opts.load_checkpoint or ignore
    self.event_log = opts.event_log or events.in_memory()
    self.chat = opts.chat or chat.open(self.event_log.db)
    self.checkpoint_every = opts.checkpoint_every or 50
    self:rebuild(opts.checkpoint)
    self.checkpointed = self.started_from or 0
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

-- Make the game's sandbox again by replaying the history (see effective). If a checkpoint
-- is given, the game starts from the checkpoint and replays only the entries after it.
-- The game replays the whole history instead if the checkpoint doesn't load, or if a
-- revert after the checkpoint went back to before it. The game forgets the events, the
-- proposals, the rules, the threads, the timers and the profiles after the checkpoint, or
-- all of them if it doesn't start from one. A game that doesn't start from a checkpoint
-- runs the starting rules in rules/*.nom again. Replaying the entries makes the forgotten
-- things again. All of this happens in one transaction of the database.
function Game:rebuild(from)
    local _ <close> = self.event_log:savepoint()
    local indices
    local function find_message(id) return self.chat:message(id) end
    self.started_from = nil
    if from and from.entry <= #self.history and trusted_entry(self.history, from.entry) == from.entry then
        local after = effective(self.history, #self.history, from.entry)
        if after then
            -- The checkpoint's sandbox runs the rules that the database keeps
            self.event_log.rules:forget_after(from.entry)
            self.event_log.threads:forget_after(from.entry)
            self.event_log.timers:forget_after(from.entry)
            self.event_log.profiles:forget_after(from.entry)
            local time = math.tointeger(self.history[from.entry].time) or 0
            local ok, sandbox = pcall(checkpoint.restore, from.state, self.event_log, find_message, time)
            if ok and self.event_log:latest() < sandbox.event_count then
                ok, sandbox = false, "the record of events doesn't have the events before it"
            end
            if ok then
                self.sandbox, self.started_from = sandbox, from.entry
                for _, problem in ipairs(sandbox.problems) do self.log("restoring a checkpoint: " .. problem) end
                indices = after
            else
                self.log("the checkpoint after entry " .. from.entry .. " didn't load: " .. tostring(sandbox))
            end
        end
    end
    if not self.started_from then
        self.event_log.threads:forget_after(0)
        self.event_log.timers:forget_after(0)
        self.event_log.profiles:forget_after(0)
        self.sandbox = Sandbox.start(self.event_log, find_message)
        indices = effective(self.history, #self.history)
    end
    self.event_log:forget_after(self.sandbox.event_count)
    self.event_log.proposals:forget_after(self.started_from or 0)
    local failures = self.sandbox:replay(self.history, indices)
    self.log("Replaying finished with " .. #failures .. " failures"
        .. (self.started_from and " (from the checkpoint after entry " .. self.started_from .. ")" or ""))
end

-- Save a checkpoint of the game as it is (see checkpoint.lua), if the game has somewhere
-- to save checkpoints. A checkpoint that's `kept` is never thinned out. With
-- check_checkpoints, the game restores the checkpoint and compares the restored sandbox
-- with the game. A difference is an error.
function Game:checkpoint(kept)
    if not self.save_checkpoint or #self.history == 0 then return end
    local entry = #self.history
    local time = math.tointeger(self.history[entry].time) or 0
    local state = checkpoint.capture(self.sandbox, entry, time)
    self.save_checkpoint(entry, kept, state)
    self.checkpointed = entry
    if self.check_checkpoints then
        local restored = checkpoint.restore(state, self.event_log, self.sandbox.find_message, time)
        local difference = checkpoint.difference(self.sandbox, restored, entry, time)
        if difference then
            error("The checkpoint after entry " .. entry .. " differs from the game: " .. difference, 0)
        end
    end
end

-- After an entry, make a checkpoint if a rule was enacted, and keep that checkpoint for
-- good. Otherwise, make a checkpoint every checkpoint_every entries. If making a
-- checkpoint fails, the game logs the problem, but the entry still happened.
function Game:after_entry(enacted)
    if not self.save_checkpoint then return end
    if enacted or #self.history - self.checkpointed >= self.checkpoint_every then
        local ok, err = pcall(self.checkpoint, self, enacted)
        if not ok then self.log("making a checkpoint failed: " .. tostring(err)) end
    end
end

-- Put the game back as it was after entry `to` of the history. `to` is the entry's seq.
-- A revert can undo a rule that broke the game in a way that the rules might not be able
-- to fix, like a rule that makes every proposal fail. The game starts from the newest
-- checkpoint at or before entry `to`, if there is one. Then the game replays the entries
-- after that checkpoint and makes a new checkpoint. The game forgets the events of the
-- entries that the revert undoes. A later revert that puts those entries back records
-- their events again by replaying them. A revert is the kernel's work, not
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
    self:rebuild(self.load_checkpoint(trusted_entry(self.history, to)))
    self:after_entry(true)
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
-- limits of its own instead.
function Game:handle_entry(entry, who)
    return Limits.run_unlimited(function()
        local printed, posted, posted_size, marks = Buffer.new(), {}, 0, {}
        local recorded = {}
        entry.recorded = recorded
        local rule_count, thread_count = self.sandbox:rule_count(), self.event_log.threads:count()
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
            send=ignore,
            try=function(code) return self:trial(code) end,
        }
        local saved, sent, run_ok, result, output = pcall(self.commit, self, entry, function()
            local handled, answer, salvaged = self.sandbox:handle(entry, effects, #self.history + 1)
            if handled then
                for i, problem in ipairs(self.sandbox.handled_tries) do recorded[i] = problem end
                if #self.sandbox.handled_checks > 0 then entry.checked = self.sandbox.handled_checks end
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
        -- If the threads or titles changed, send the threads and titles before the
        -- messages. Then the messages that mention threads and titled things show the
        -- titles. A new rule or a revised proposal changes the titles.
        local titles = store.serialize(self:titles())
        if titles ~= self.titles_sent or self.event_log.threads:count() ~= thread_count then
            self.titles_sent = titles
            self.threads_changed()
        end
        for _, message in ipairs(sent) do self.tell(message.to, message) end
        if run_ok and #marks > 0 then
            local ids, seen = {}, {}
            for _, mark in ipairs(marks) do
                if not seen[mark.message] then ids[#ids + 1], seen[mark.message] = mark.message, true end
            end
            self.marked(self:marks(ids))
        end
        if output ~= "" then self.log("the game printed, handling " .. who .. ": " .. output) end
        local enacted = self.sandbox:rule_count() ~= rule_count
        if enacted then self.rules_changed(self:rules()) end
        self:after_entry(enacted)
        self:changed()
        if not run_ok then self.log("the game failed to handle " .. who .. ": " .. describe(result)) end
        return true, run_ok, result
    end)
end

-- The game handles a request. `thread` is the thread that the request came from, or nil
-- (see Game:submit). Returns whether the game handled the request, followed by the answer
-- or the problem as text.
function Game:answer(person, request, thread)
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
    local saved, run_ok, result = self:handle_entry(entry, person .. "'s \"" .. kind .. "\" request")
    if not saved then return false, "The game couldn't save that, so it didn't happen." end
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

-- The rules in force, as a list of code as people see it, in the order they took effect
function Game:rules()
    return self.sandbox:rule_texts()
end

-- A list of the IDs of the people who proposed each rule, with false for a rule that
-- nobody proposed. The second result is the number of rules that the game started with.
function Game:rule_authors()
    local rules, authors = self.event_log.rules, {}
    for i, rule in ipairs(rules:all()) do authors[i] = rule.author or false end
    return authors, rules:starting()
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

-- The places in each rule where definitions have been replaced since, and the places
-- where definitions are still in force and can be edited. Each of the two results has a
-- list for each rule (see analysis.chunks).
function Game:chunks()
    local replaced, editable = {}, {}
    for i, rule in ipairs(self:rules()) do
        replaced[i], editable[i] = analysis.chunks(self.sandbox, rule, i)
    end
    return replaced, editable
end

-- The definitions of the panels that are in force now. The item format is {name, code}.
-- `code` is the panel's definition with the definition's comments (see
-- analysis.statements). People can edit the definition.
function Game:panel_definitions()
    local sandbox, definitions = self.sandbox, {}
    for i, rule in ipairs(self:rules()) do
        for _, statement in ipairs(analysis.statements(sandbox, rule, i)) do
            for _, key in ipairs(statement.in_force and statement.defines or {}) do
                local name = string.match(key, "^panel (.*)")
                if name then
                    definitions[#definitions + 1] = {name, string.sub(rule, statement[1] + 1, statement[2])}
                end
            end
        end
    end
    return definitions
end

-- The rules as they are now, for people to read. The result has a list of statements to
-- show for each rule. The list is empty for a rule that has nothing in force any more.
-- Each definition in force shows in the place where the things that it
-- defines were first defined. So a change to a rule shows in the changed rule, and
-- definitions that have been replaced don't show. A statement that isn't a definition,
-- like (give $player 10 points), ran once, when its rule was enacted. So such
-- a statement shows only in the starting rules, where it sets the game up. A
-- statement that keeps doing something still shows, like a statement that schedules
-- something to happen every day. A rule with only comments left doesn't show. The
-- statement format is {rule, start, stop, sep, edit} (see analysis.statements). `rule` is
-- the number of the rule that the statement is from. `edit` is whether the statement is a
-- definition. People can edit definitions.
function Game:merged_rules()
    local sandbox, statements, starting = self.sandbox, {}, self.event_log.rules:starting()
    for i, rule in ipairs(self:rules()) do statements[i] = analysis.statements(sandbox, rule, i) end
    -- The place where each thing was first defined, as {rule, statement}
    local home = {}
    for i, list in ipairs(statements) do
        for j, statement in ipairs(list) do
            for _, key in ipairs(statement.defines or {}) do home[key] = home[key] or {i, j} end
        end
    end
    -- The definitions in force that show in an earlier definition's place, by that place's
    -- rule and statement
    local moved = {}
    for i, list in ipairs(statements) do
        for j, statement in ipairs(list) do
            if statement.in_force then
                local at = {i, j}
                for _, key in ipairs(statement.defines) do
                    local h = home[key]
                    if h[1] < at[1] or (h[1] == at[1] and h[2] < at[2]) then at = h end
                end
                if at[1] ~= i or at[2] ~= j then
                    moved[at[1]] = moved[at[1]] or {}
                    moved[at[1]][at[2]] = moved[at[1]][at[2]] or {}
                    table.insert(moved[at[1]][at[2]], {rule=i, statement=statement})
                end
                statement.moved = at[1] ~= i or at[2] ~= j
            end
        end
    end
    local layout = {}
    for i, list in ipairs(statements) do
        local shown, any = {}, false
        local function show(rule, statement, sep)
            shown[#shown + 1] = {rule, statement[1], statement[2], #shown > 0 and sep or "",
                statement.defines ~= nil}
            any = any or not statement.comment
        end
        for j, statement in ipairs(list) do
            local once = not statement.defines and not statement.comment
            if (once and (i <= starting or statement.lasting)) or statement.comment
                    or (statement.in_force and not statement.moved) then
                show(i, statement, statement.sep)
            end
            for _, m in ipairs(moved[i] and moved[i][j] or {}) do show(m.rule, m.statement, statement.sep) end
        end
        layout[i] = any and shown or {}
    end
    return layout
end

-- The actions that people can use (see analysis.actions)
function Game:actions()
    return analysis.actions(PlayerSandbox.new(self.sandbox))
end

-- The actions that the rules can use, like ones in a proposal (see analysis.actions)
function Game:rule_actions()
    return analysis.actions(self.sandbox)
end

-- The rules and the information that the game works out from the rules, for showing
-- people. The format is {rules, authors, starting, links, replaced, editable, merged,
-- panels, actions, rule_actions, clickables}. The fields come from the methods above and
-- from Sandbox:clickable_list. Working out the fields takes a while. So the game works them
-- out again only when the rules change, like when a rule is enacted or the game is
-- put back.
function Game:rule_info()
    local sandbox, cached = self.sandbox, self.rule_info_cache
    if not (cached and cached.sandbox == sandbox and cached.count == sandbox:rule_count()) then
        local replaced, editable = self:chunks()
        local authors, starting = self:rule_authors()
        cached = {sandbox=sandbox, count=sandbox:rule_count(), info={rules=self:rules(), authors=authors,
            starting=starting, links=self:rule_links(),
            replaced=replaced, editable=editable, merged=self:merged_rules(), panels=self:panel_definitions(),
            actions=self:actions(),
            rule_actions=self:rule_actions(), clickables=sandbox:clickable_list()}}
        self.rule_info_cache = cached
    end
    return cached.info
end

-- Each person's profile, like the person's username, by the person's ID (see
-- profile_log.lua)
function Game:profiles()
    return self.event_log.profiles:all()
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
    self:after_entry(false)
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
    local ok, problem = self:answer(person, request, thread)
    if not ok then reply(problem, "error") end
end

-- A person submits some code. The code runs in a separate sandbox for the person (see
-- PlayerSandbox.new). The game reports back to the person with reply(text, kind). The
-- game handles each request as soon as the code sends it. The code gets the
-- answer, or it fails with the problem.
-- If the submitted text isn't code (see PlayerSandbox:is_code), the text is table talk.
-- The game handles table talk as a (say $message) request, so people don't have to quote
-- what they say. If table talk starts with recipients (see private_talk), the game
-- handles it as a (psst $people $message) request. Table talk that replies to
-- a message starts with the message's reference, like "(Message 42) hi". The reference
-- comes before anything else, like the recipients. The game checks whether the text
-- after the reference is code or private table talk. Code doesn't reply to anything. The
-- message of private table talk starts with the reference of the message that the talk
-- replies to. The game shows code back to the person first with reply(code, "input").
-- Other people don't see the code. A person can submit text from a thread, like
-- "(Thread 3)". The messages of text from a thread go in that thread (see
-- Sandbox:handle).
function Game:submit(person, code, reply, thread)
    if thread ~= nil and not self.sandbox:thread_number(thread) then
        reply("There's no thread " .. tostring(thread) .. ", so that wasn't sent.", "error")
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
    local requests = 0
    local ok, err = sandbox:run(code, {
        send=function(request)
            if requests >= MAX_REQUESTS then
                error("That's too many requests at once (the limit is " .. MAX_REQUESTS .. ").", 0)
            end
            requests = requests + 1
            local answered, result = self:answer(person, self.sandbox:plain(request), thread)
            if not answered then error(result, 0) end
            return self.sandbox:from_plain(result)
        end,
    })
    if not ok then
        self.log(person .. "'s code failed: " .. describe(err))
        reply(short(err), "error")
    end
end

return Game
