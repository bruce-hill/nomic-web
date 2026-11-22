-- A game of Nomic, played with Nomsu: its history, and what happens when people come to
-- it, send it code, or put it back as it was (see STATE_MACHINES.md).
--
-- The rules run in the game's sandbox (see sandbox.lua), and so does code that's tried,
-- like a proposal, in a transaction that's undone (see trial.lua).
--
-- The game has a persistent sandbox, which runs everything that happens in the game,
-- once. Code that a person submits runs in a sandbox of their own, which has none of the
-- game in it: only Nomsu (but not printing), (Person $id), and the actions that
-- (when $person says ...) rules define, which send requests. The game handles each
-- request with (handle $event) when it's sent, and the action returns what that returns
-- (as plain data), like a score. That is the only way to affect the game, or to learn
-- about it (other than its rules, which are public). What a person sends that isn't code
-- (see PlayerSandbox:is_code), like "nice proposal!", is table talk, which the game handles as
-- a request to (say $message).
--
-- People leave a sandbox (in requests, answers and panels) as their text, which is plain
-- data, and come back in as the same people.
--
-- Replaying history has to give the same results every time, so everything that gets
-- replayed runs with limits that don't depend on how fast the server is.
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
local MAX_MARKS = 256         -- things that handling one request can do to messages (see chat.lua)
local CHAT = "say"            -- the type of request that table talk is sent as, like (say $message)
local PRIVATE_CHAT = "psst"   -- and private table talk, like (psst $people $message)
local MAX_PROFILE = 16        -- fields in a person's profile
local ALARM_RETRY = 60000     -- milliseconds that timers still due after an alarm wait
local MAX_FIELD = Sandbox.MAX_FIELD
local errors = require("errors")
local short, describe = errors.short, errors.describe
local references = require("references")
local mention = references.person
local function ignore() end

-- The time, as a whole number of milliseconds since 1970. Entries of the history record
-- when they happened with this, so that the rules can tell the time (see Game:now).
local posix_time = require("posix.time")
local function system_clock()
    local t = posix_time.clock_gettime(posix_time.CLOCK_REALTIME)
    return t.tv_sec * 1000 + t.tv_nsec // 1000000
end

-- Which entries of the history (as indices, in order) after entry `from` (0 if not given)
-- make the game as it is after entry `last`, or nil if a revert after `from` goes back to
-- before it. A revert entry, {revert_to=N}, puts the game back as it was after entry N,
-- except that people's profiles stay as they are, so it stands for the entries that make
-- the game as it was after entry N, then the profile entries after N. This only reads the
-- entries after `from`, so a game that starts from a checkpoint doesn't read its whole history.
local function effective(history, last, from)
    from = from or 0
    local backward = {}
    local i = last
    while i > from do
        local to = history[i].revert_to
        if to then
            -- Game:revert only makes entries that go back to an earlier one, but this is
            -- whatever the database says, so one that doesn't (like one that was
            -- edited by hand) can't make this loop forever or go before the start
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

local Game = {}
Game.__index = Game

-- Try running some code in the game, undoing it after (see trial.lua), and return the
-- problem with it (or nil if there isn't one)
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

-- The widgets of a message from the game: its own, if it's a view, or else its text
local function parts_of(message)
    return message.parts or {{kind="text", text=message.text}}
end

-- What a list of messages (see Chat:post) is when messages in a row from the same sender,
-- just as private, to the same people, are joined into one, a line each, or with the
-- widgets of each, one after the other, if one is a view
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

-- Do what an entry of the history does, with fn(), and then add it to the history and
-- save it, all in a transaction that the record of events joins (see
-- EventLog:transaction), so the entry is saved with its events and its messages. If
-- saving it fails (like when the disk is full), the game is as it was, and the entry
-- never happened, and the error goes on. Saving it is the last thing done, so it's saved
-- only if everything else worked. fn returns the messages that the entry posts (a list
-- for Chat:post, or nil), and then what this returns after the messages that it sends
-- (see Game:note).
function Game:commit(entry, fn)
    return self.event_log:transaction(function()
        local results = table.pack(fn())
        local sent = self:note(entry, results[1] or {})
        self.record(entry)
        return sent, table.unpack(results, 2, results.n)
    end)
end

-- Add something that happened to what the game knows about, and the messages that it
-- posted to the chat (see Game:commit), and return those as a list of {id, to, text,
-- from, private, parts, seq, time}, one for each person that each is to. Requests can be any
-- plain data, like a number, not just tables.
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

-- What people are shown of a message (like one from Chat:recent), with what its marks
-- add up to (from Chat:marks_of): why it's censored, if it is, in which case its text is
-- left out, as "", and so are its widgets
local function with_marks(message, marks)
    message.censored = marks.censored
    if marks.censored then message.text, message.parts = "", nil end
    return message
end

-- The IDs of everyone who has come to the game
function Game:everyone_ids()
    local ids = {}
    for id in pairs(self.sandbox.people.profiles) do ids[#ids + 1] = id end
    table.sort(ids)
    return ids
end

-- The threads, as the game's sandbox keeps them (see NEW_THREAD in sandbox.lua)
function Game:threads_data()
    return self.sandbox.threads
end

-- The titles of references, by their text, which the page shows. A rule's title comes from
-- what's in it, like "Rule 9: (winning points) means 100" (see Sandbox.summary). A thread
-- has its own title. The rules title what each thread is about, like a proposal (see (title
-- of $call $body) in kernel.nom). Titles are worked out as of the last entry, so working
-- them out doesn't read the clock.
function Game:titles()
    local titles, topics = {}, {}
    for i, code in ipairs(self.sandbox.code) do
        local summary = Sandbox.summary(code)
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

-- The threads (see (new thread $title) in kernel.nom) that people see, as a list of
-- {thread, title, topic, last, started}, where thread is its reference, like "(Thread 3)",
-- topic is what it's about, if anything, started is the number of the last message before
-- it was started, and last is the number of the last message in it that a person can
-- read, or started, which the page lists them by
function Game:threads(person)
    local last, list = self.chat:threads(person), {}
    for i, data in ipairs(self:threads_data()) do
        local thread = references.call("Thread $", {i})
        list[i] = {thread=thread, title=data.title ~= "" and data.title or "Thread " .. i, topic=data.topic,
            last=math.max(last[thread] or 0, data.started or 0), started=data.started or 0}
    end
    return list
end

-- The last messages that a person was sent in a thread (or the general chat, if it's nil),
-- oldest first, which they're shown when they connect, or open the thread, as a list of
-- {id, seq, time, text, from, private, parts, thread, censored} (see Chat:recent
-- and with_marks)
function Game:recent(person, thread)
    local list, ids = self.chat:recent(person, MAX_RECENT, thread), {}
    for i, message in ipairs(list) do ids[i] = message.id end
    local marks = self.chat:marks_of(ids)
    for _, message in ipairs(list) do with_marks(message, marks[message.id]) end
    return list
end

-- What people are shown of some messages, by their numbers, as a list of {id, text, parts,
-- to, censored} (see with_marks), where `to` is who it was posted to, as a list of
-- IDs. `spans` is from Chat:undone, which this reads if it's nil.
function Game:marks(ids, spans)
    local list, marks = {}, self.chat:marks_of(ids, spans)
    for _, id in ipairs(ids) do
        local message = self.chat:message(id)
        if message then
            with_marks(message, marks[id])
            -- Everyone can read a message in a thread that isn't private (see chat.was_sent)
            local to = message.thread and not message.private and self:everyone_ids() or message.to
            list[#list + 1] = {id=id, text=message.text, parts=message.parts, to=to, censored=message.censored}
        end
    end
    return list
end

-- The menu that a person sees when they click something, by its reference (see
-- references.lua), like "(Proposal 15)", or a message that they were sent, like
-- "(Message 42)", or a person who has come to the game, like '(Person "guest:alice")'.
-- It's a list of the sections that show something, each like a panel (see
-- Sandbox:menu). Returns nil and the problem if there's no menu for it. Menus can't
-- change the game.
function Game:menu(person, reference)
    local stub, args = nil, nil
    if type(reference) == "string" then stub, args = self.sandbox:reference(reference) end
    local clickable = stub and self.sandbox.clickables[stub]
    local _, arity = string.gsub(clickable and clickable.pattern or "", "%$", "")
    if not clickable or #args ~= arity then return nil, "Only something clickable has a menu." end
    if stub == "Message" then
        local message = math.tointeger(args[1]) and self.chat:message(math.tointeger(args[1]))
        if not message or not chat.was_sent(message, person) then return nil, "That isn't a message you were sent." end
    elseif stub == "Person" and not self.sandbox.people.profiles[args[1]] then
        return nil, "That isn't anyone who has come to the game."
    end
    if not self.sandbox.people.profiles[person] then return nil, "Only people who have come to the game have menus." end
    return Limits.run_unlimited(function()
        return self.sandbox:menu(stub, args, person, self:now(), self.chat:latest())
    end)
end

-- Open a menu for a person (see Game:menu), which is worked out again with their panels
-- when the game changes (see Game:show_panels), until they close it, or open another.
-- `request` is what the page calls it, which it's told with each change. Returns the
-- menu, or nil and the problem, like Game:menu.
function Game:open_menu(person, reference, request)
    local sections, problem = self:menu(person, reference)
    self.menus[person] = {reference=reference, request=request, shown=store.serialize({sections, problem})}
    return sections, problem
end

-- Close the menu that a person has open, if it's the one that `request` opened, or any
-- menu, if `request` is nil
function Game:close_menu(person, request)
    local open = self.menus[person]
    if open and (request == nil or open.request == request) then self.menus[person] = nil end
end

-- opts:
--   entries: what happened in earlier sessions (the entries passed to record), as a list
--   history: instead of entries, something like a list of them, which reads each one
--            only when it's needed, with a length (see Storage:history)
--   tell: fn(recipient, message), called with each message that the game sends to a
--         person, as {id, to, text, from, private, seq, time}: id is its number in the
--         chat (see chat.lua), from and private are as the effects in sandbox.lua get
--         them (private is true or nil), seq is its entry's position in the history, and
--         time is when that happened (in milliseconds since 1970, see Game:now)
--   record: fn(entry), called with each new entry, which must be saved to replay later.
--           It raises an error if it can't save it, and then the entry didn't happen.
--   event_log: the record of the game's events (see events.lua), which is in the same
--              database as the entries, if they're saved, so an entry and its events are
--              saved together (see Game:commit). Without it, the game has a record of its
--              own, which isn't saved.
--   chat: the chat (see chat.lua), in the same database as event_log. Without it, the
--         game keeps its chat in that database, and doesn't close it.
--   rules_changed: fn(rules), called with the list of rules when one is enacted
--   threads_changed: fn(), optional, called when a thread is started or something's title
--                    changes, or the game is put back as it was, so people's lists of
--                    threads (see Game:threads) and the titles (see Game:titles) change
--   undone: fn(spans), optional, called with which entries are on timelines that were
--           undone (see Chat:undone) when the game is put back as it was
--   marked: fn(messages), optional, called with what people are shown now of the
--           messages whose marks changed (see Game:marks), like when one was censored,
--           or the game was put back as it was
--   panels_changed: fn(person, panels), optional, called with what a person sees (see
--                   Game:panels) when it changes
--   menu_changed: fn(person, request, sections, problem), optional, called with what the
--                 menu that a person has open shows (see Game:open_menu) when it changes
--   online: fn(), optional, which returns the IDs of the people whose panels are worked
--           out when the game changes (everyone who has come to the game, if it's not
--           given)
--   schedule_changed: fn(), optional, called when the game has changed, since when the next
--                     timer is due might have changed too (see Game:next_due)
--   panels_due: fn(), optional, called when the game has changed, so panels should be
--               worked out again with Game:show_panels (at once, if it's not given; the
--               server waits a little, so that many changes are shown together)
--   log: fn(text), optional, called with the whole of each error, to help debug it, and
--        with what the game's sandbox prints
--   clock: fn(), optional, which returns the time as a whole number of milliseconds
--          since 1970 (the system's clock, unless a test wants to choose the time)
--   checkpoint: {entry, rules, state}, optional, a checkpoint of the game after one of
--               `entries` (see checkpoint.lua), to start from instead of replaying them all,
--               if the record of events has the events up to it
--   save_checkpoint: fn(entry, kept, rules, state), optional, which saves a checkpoint
--                    (see Game:checkpoint). Without it, none are made.
--   load_checkpoint: fn(entry), optional, which returns the newest checkpoint after an
--                    entry no later than `entry`, as {entry, rules, state}, or nil. A
--                    revert starts from it (see Game:revert).
--   checkpoint_every: how many entries there are at most between checkpoints (50)
--   check_checkpoints: if true, each checkpoint is restored as it's made, and compared
--                      with the game, and a difference is an error (see Game:checkpoint)
function Game.new(opts)
    local self = setmetatable({}, Game)
    -- The history can be a list, or something like one (see Storage:history), which reads
    -- entries as they're needed
    if opts.history then
        self.history = opts.history
    else
        self.history = {}
        for i, entry in ipairs(opts.entries or {}) do self.history[i] = entry end
    end
    -- (the time of the last entry, kept so it isn't read from the database each time)
    local last = self.history[#self.history]
    self.last_time = last and math.tointeger(last.time)
    self.clock = opts.clock or system_clock
    self.tell, self.record, self.rules_changed = opts.tell, opts.record, opts.rules_changed
    self.panels_changed, self.log = opts.panels_changed or ignore, opts.log or ignore
    self.menu_changed, self.threads_changed = opts.menu_changed or ignore, opts.threads_changed or ignore
    self.undone, self.marked = opts.undone or ignore, opts.marked or ignore
    self.online = opts.online or function() return self.sandbox.viewers end
    self.panels_due = opts.panels_due or function() self:show_panels() end
    self.schedule_changed = opts.schedule_changed or ignore
    -- What each person was last shown, serialized, to tell when it changes, and how many
    -- times the game had changed by then (see Game:changed)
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
-- rules read an entry's time as (now) while it's handled, and never read a clock, so
-- replaying the history gives them the same times. The system's clock can go backwards
-- (like when it's corrected), but the history's times never do: an entry is never earlier
-- than the one before it.
function Game:now()
    local time = self.clock()
    if math.type(time) ~= "integer" then error("The game's clock has to give a whole number of milliseconds.") end
    local previous = self.last_time
    if previous and previous > time then return previous end
    return time
end

-- The game has changed, so what people see might have too
function Game:changed()
    self.changes = self.changes + 1
    self.panels_due()
    self.schedule_changed()
end

-- Make the game's sandbox again, by replaying the history (see effective)
-- If a checkpoint is given, it starts from that, and only replays the entries after it,
-- unless a revert after it went back to before it (see effective), or it doesn't load.
-- The events after the checkpoint (or all of them) are forgotten, and replaying the
-- entries records them again, all in one transaction of the database.
function Game:rebuild(from)
    local _ <close> = self.event_log:savepoint()
    local indices
    local function find_message(id) return self.chat:message(id) end
    self.started_from = nil
    if from and from.entry <= #self.history then
        local after = effective(self.history, #self.history, from.entry)
        if after then
            local ok, sandbox = pcall(checkpoint.restore, from.rules, from.state, self.event_log, find_message)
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
        self.sandbox = Sandbox.new(nil, nil, self.event_log, nil, find_message)
        indices = effective(self.history, #self.history)
    end
    self.event_log:forget_after(self.sandbox.event_count)
    local failures = self.sandbox:replay(self.history, indices)
    self.log("Replaying finished with " .. #failures .. " failures"
        .. (self.started_from and " (from the checkpoint after entry " .. self.started_from .. ")" or ""))
end

-- Save a checkpoint of the game as it is (see checkpoint.lua), if there's anywhere to save
-- one. A checkpoint that's `kept` is never thinned out. With check_checkpoints, the
-- checkpoint is restored and compared with the game, and a difference is an error.
function Game:checkpoint(kept)
    if not self.save_checkpoint or #self.history == 0 then return end
    local entry = #self.history
    local time = math.tointeger(self.history[entry].time) or 0
    local rules, state = checkpoint.capture(self.sandbox, entry, time)
    self.save_checkpoint(entry, kept, rules, state)
    self.checkpointed = entry
    if self.check_checkpoints then
        local restored = checkpoint.restore(rules, state, self.event_log, self.sandbox.find_message)
        local difference = checkpoint.difference(self.sandbox, restored, entry, time)
        if difference then
            error("The checkpoint after entry " .. entry .. " differs from the game: " .. difference, 0)
        end
    end
end

-- After an entry: a checkpoint is made if a rule was enacted, which is kept for good,
-- and otherwise every checkpoint_every entries. A checkpoint that can't be made is
-- logged, but the entry still happened.
function Game:after_entry(enacted)
    if not self.save_checkpoint then return end
    if enacted or #self.history - self.checkpointed >= self.checkpoint_every then
        local ok, err = pcall(self.checkpoint, self, enacted)
        if not ok then self.log("making a checkpoint failed: " .. tostring(err)) end
    end
end

-- Put the game back as it was after entry `to` of its history (its seq), like before a
-- rule that broke it was enacted, which the rules might not be able to fix (like one that
-- makes every proposal fail). It starts from the newest checkpoint at or before entry
-- `to`, if there is one, and replays the entries after it, and then makes a checkpoint.
-- The events of the entries that it undoes are forgotten, and a later revert that puts
-- the entries back records them again, as it replays them. This is the
-- kernel's, not the rules', so broken rules can't stop it. It's an entry of its own, so
-- nothing is lost from the history, and a later revert to before this one undoes it.
-- What was announced since stays in the chat, on a timeline that was undone (see
-- Chat:undone), and everyone who has come to the game is told about it.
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
        return {{text=text, to=self.sandbox.viewers}}
    end)
    self:rebuild(self.load_checkpoint(to))
    self:after_entry(true)
    local undone = self.chat:undone()
    self.undone(undone)
    -- Marks that were undone, or put back, change what people are shown of their
    -- messages, and those are the marks on timelines that were undone before or are now,
    -- but not both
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
    self.rules_changed(self.sandbox.rules)
    self:changed()
end

-- The game handles an entry of the history (a request, or the alarm for timers that are
-- due), and saves it, and tells people what it said. `who` says whose it is, in the log,
-- like "alice's request". Returns whether it was saved, and then whether the sandbox
-- handled it, and its answer or the problem. If it wasn't saved, it didn't happen.
-- Handling it is the game's work, so if some person's code is running, it doesn't count
-- against that code's limits (and the game's sandbox gets its own).
function Game:handle_entry(entry, who)
    return Limits.run_unlimited(function()
        local printed, posted, posted_size, marks = Buffer.new(), {}, 0, {}
        local recorded = {}
        entry.recorded = recorded
        local rule_count, thread_count = #self.sandbox.rules, #self.sandbox.threads
        local effects = {
            -- If the rules fail, everything here is undone with what they did (see
            -- Sandbox:handle), except what this returns, which is made then
            failed=function() return {printed=printed:flush()} end,
            print=function(text) printed:write(text) end,
            -- Posting to many people sends them the same message in turn, which is one
            -- message to all of them (see merged for messages in a row)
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
            local handled, answer, salvaged = self.sandbox:handle(entry, effects)
            if handled then
                for i, problem in ipairs(self.sandbox.handled_tries) do recorded[i] = problem end
                if #self.sandbox.handled_checks > 0 then entry.checked = self.sandbox.handled_checks end
                self.chat:mark(#self.history + 1, marks)
                return merged(posted), true, answer, printed:flush()
            end
            -- An entry that the rules failed to handle did nothing, and replays skip it.
            -- It's still part of the history, which says everything that was asked.
            entry.failed, entry.recorded = true, nil
            salvaged = salvaged or {printed=""}
            return nil, false, answer, salvaged.printed
        end)
        if not saved then
            self.log("saving " .. who .. " failed, so it didn't happen: " .. tostring(sent))
            return false
        end
        -- Send the threads and titles first if they changed, so the messages that mention
        -- threads and titled things show the titles. A new rule or a revised proposal
        -- changes the titles.
        local titles = store.serialize(self:titles())
        if titles ~= self.titles_sent or #self.sandbox.threads ~= thread_count then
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
        if #self.sandbox.rules ~= rule_count then self.rules_changed(self.sandbox.rules) end
        self:after_entry(#self.sandbox.rules ~= rule_count)
        self:changed()
        if not run_ok then self.log("the game failed to handle " .. who .. ": " .. describe(result)) end
        return true, run_ok, result
    end)
end

-- The game handles a request, from a thread (see Game:submit), if it's from one. Returns
-- whether it did, and its answer or the problem (as text).
function Game:answer(person, request, thread)
    local ok, request_text = pcall(store.serialize, request)
    if not ok or #request_text > MAX_REQUEST then
        return false, "That request can't be sent: " .. (ok and "it's too big" or request_text), false
    end
    -- Timers that are already due go first, so the history stays in order of time
    self:run_due()
    local kind = type(request) == "table" and tostring(request.type) or type(request)
    -- The rules can read the messages before this (see Sandbox:message)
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

-- If any timers are due, add an alarm entry to the history, which runs them (see
-- Sandbox:handle). The server calls this when the next one is due, and requests call it
-- first.
function Game:run_due()
    local due = self:next_due()
    if not due then return end
    local time = self:now()
    if due > time then return end
    self:handle_entry({alarm=true, time=time, last_message=self.chat:latest()}, "the timers that were due")
    -- Timers that are still due, because doing them failed or there were too many of them
    -- (like one that schedules itself again right away), wait before they're tried again,
    -- so they don't keep the server busy
    local still_due = self.sandbox:next_due()
    self.alarm_retry = still_due and still_due <= time and time + ALARM_RETRY or nil
end

-- Work out what the people who are online see, if the game has changed since they were
-- last shown it, and tell each one whose panels changed what they see now (see
-- Game:panels), and whose open menu changed what it shows (see Game:open_menu). Each
-- panel was serialized when it was worked out, so the whole view can be too.
function Game:show_panels()
    local joined, ids = self.sandbox.people.profiles, {}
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

-- What a person sees now: the panels, in order, as a list of {name, parts} (where parts
-- is a list of tables like {text=...}, and is empty if the panel is hidden), or
-- {name, error} if working out the panel failed. It's empty for someone who hasn't come
-- to the game. Panels can't change the game (see Sandbox:view).
function Game:panels(person)
    if not self.sandbox.people.profiles[person] then return {} end
    local views = Limits.run_unlimited(function()
        return self.sandbox:view({person}, self:now(), self.chat:latest())
    end)
    local view = views[person]
    local ok, text = pcall(store.serialize, view)
    if ok then self.shown[person], self.shown_at[person] = text, self.changes end
    return view
end

-- The rules in force, as a list of code, in the order they took effect
function Game:rules()
    return self.sandbox.rules
end

-- Who proposed each rule, as a list of their IDs, with false for one that nobody proposed,
-- and how many of the rules the game started with
function Game:rule_authors()
    local sandbox, authors = self.sandbox, {}
    for i = 1, #sandbox.rules do authors[i] = sandbox.authors[i] or false end
    return authors, sandbox.starting
end

-- Where each rule uses actions that rules define, as a list for each rule (see
-- analysis.rule_links)
function Game:rule_links()
    local links = {}
    local definitions = {}
    for i, rule in ipairs(self.sandbox.rules) do definitions[i] = analysis.definitions(self.sandbox, rule) end
    for i, rule in ipairs(self.sandbox.rules) do
        links[i] = analysis.rule_links(self.sandbox, rule, i, definitions)
    end
    return links
end

-- Where each rule has definitions that have been replaced since, and ones that are still
-- in force, which can be edited, as two lists with a list for each rule (see
-- analysis.chunks)
function Game:chunks()
    local replaced, editable = {}, {}
    for i, rule in ipairs(self.sandbox.rules) do
        replaced[i], editable[i] = analysis.chunks(self.sandbox, rule, i)
    end
    return replaced, editable
end

-- Where each panel is defined now, as a list of {name, code}, where code is the
-- definition that's in force (see analysis.statements), with its comments, which can be edited
function Game:panel_definitions()
    local sandbox, definitions = self.sandbox, {}
    for i, rule in ipairs(sandbox.rules) do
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

-- The rules as they are now, for reading: a list with what to show for each rule, which is
-- empty for a rule that has nothing in force any more. Each definition in force shows where
-- what it defines was first defined, so a change to a rule shows in it, and definitions
-- that have been replaced don't show. What isn't a definition, like (give $player 10 points),
-- was done once, when its rule was enacted, so it only shows in the starting rules, where
-- it sets the game up, unless it keeps doing something, like what's scheduled to happen
-- every day. A rule with only comments left doesn't show. What to show is a list of
-- {rule, start, stop, sep, edit} (see analysis.statements), where rule is the rule that
-- it's from, and edit is whether it's a definition, which can be edited.
function Game:merged_rules()
    local sandbox, statements = self.sandbox, {}
    for i, rule in ipairs(sandbox.rules) do statements[i] = analysis.statements(sandbox, rule, i) end
    -- Where each thing was first defined, as {rule, statement}
    local home = {}
    for i, list in ipairs(statements) do
        for j, statement in ipairs(list) do
            for _, key in ipairs(statement.defines or {}) do home[key] = home[key] or {i, j} end
        end
    end
    -- The definitions in force that show where something else was defined, by rule and statement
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
            if (once and (i <= sandbox.starting or statement.lasting)) or statement.comment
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

-- The rules and what's worked out from them, for showing people: {rules, authors, starting,
-- links, replaced, editable, merged, panels, actions, rule_actions, clickables}, from the methods above (and
-- Sandbox:clickable_list). Working them out takes a
-- while, so it's only done again when the rules change (when one is enacted, or the game
-- is put back).
function Game:rule_info()
    local sandbox, cached = self.sandbox, self.rule_info_cache
    if not (cached and cached.sandbox == sandbox and cached.count == #sandbox.rules) then
        local replaced, editable = self:chunks()
        local authors, starting = self:rule_authors()
        cached = {sandbox=sandbox, count=#sandbox.rules, info={rules=self:rules(), authors=authors,
            starting=starting, links=self:rule_links(),
            replaced=replaced, editable=editable, merged=self:merged_rules(), panels=self:panel_definitions(),
            actions=self:actions(),
            rule_actions=self:rule_actions(), clickables=sandbox:clickable_list()}}
        self.rule_info_cache = cached
    end
    return cached.info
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
    self:run_due()
    local entry = {person=person, profile=profile, time=self:now()}
    self:commit(entry, function() self.sandbox:handle(entry) end)
    self:after_entry(false)
    self:changed()
end

-- Who some private table talk is for, as a list of IDs, and what it says, if it starts
-- with who it's for and a colon: people like '(Person "guest:alice")', separated by
-- commas or spaces, like '(Person "guest:alice"), (Person "guest:bob"): hi', which "psst"
-- can go before, or 'psst {(Person "guest:alice"), (Person "guest:bob")}: hi'. (The page
-- lets people type these as @alice.)
-- Nil if it doesn't. This isn't parsed as Nomsu, which would read what's after the colon
-- as code, and change it, like "ok? (sure" to "ok? (sure)".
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

-- The game handles table talk, like Game:answer, and replies with the problem
function Game:talk(person, request, reply, thread)
    local ok, problem = self:answer(person, request, thread)
    if not ok then reply(problem, "error") end
end

-- A person submits some code, which runs in a sandbox of their own (see
-- PlayerSandbox.new) and reports back to them with reply(text, kind). The game handles each
-- request that the code sends when it's sent, and the code gets the answer, or fails
-- with the problem.
-- If what they submit isn't code (see PlayerSandbox:is_code), it's table talk, which the game
-- handles like (say $message), so people don't have to quote what they say, and if it
-- starts with who it's for (see private_talk), like (psst $people $message). Table talk
-- that replies to a message starts with it, like "(Message 42) hi", before anything else,
-- like who it's for, and what comes after it is what's code or private: code doesn't reply
-- to anything, and private table talk's message starts with what it replies to. Code is
-- shown back to them first, with reply(code, "input"). Other people don't see it.
-- It can be sent from a thread, like "(Thread 3)", which what it says goes in (see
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
            if not self.sandbox.people.profiles[id] then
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
