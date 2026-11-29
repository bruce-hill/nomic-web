-- A game of Nomic, played with Nomsu. The game keeps its history and handles people who
-- come to the game, send it code, or put it back as it was.
--
-- The rules run in the game's kernel (see kernel/init.lua). Code that's tried, like a
-- proposal, also runs in the game's sandbox, in a transaction that's undone (see
-- kernel/trial.lua).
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
local Kernel = require("kernel")
local PlayerSandbox = require("kernel.player_sandbox")
local code_version = require("kernel.code_version")
local trial = require("kernel.trial")
local analysis = require("kernel.analysis")
local Limits = require("nomsu_limits")
local plain_data = require("plain_data")
local events = require("storage.events")
local direct_messages = require("storage.direct_messages")
local view_text = require("kernel.views").text_of

local MAX_REQUEST = 64 * 1024
local MAX_ANSWER = 64 * 1024  -- bytes of the answer to one request
local MAX_REQUESTS = 16       -- requests that one submission can send
local MAX_RECENT = 100        -- messages shown to people when they connect
local MAX_PRINTED = 64 * 1024  -- bytes of printed text that the log keeps
local THREAD_PAGE = 50        -- messages in each page of a thread's older messages
local MAX_NOTIFICATIONS = 50   -- notifications shown to a person
local CHAT = "say"            -- the type of request for table talk, like (say $message)
local MAX_PROFILE = 16        -- fields in a person's profile
local MAX_NOTE = 1000         -- bytes in the note of a report of direct messages
local MAX_REPORTS = 5         -- reports that one person can make in an hour
local ALARM_RETRY = 60000     -- milliseconds that timers wait if they're still due after an alarm
local MAX_FIELD = Kernel.MAX_FIELD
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

-- Try enacting a proposal in the game, and then undo the code's work (see
-- kernel/trial.lua). Returns the problem with enacting the proposal, or nil if there
-- isn't one.
function Game:trial(prop)
    return trial(self.sandbox, prop, self.log)
end

-- Do the work of an entry of the history with fn(), and then add the entry to the
-- history and save it. All of this happens in a transaction that the record of
-- events joins (see EventLog:transaction). So the entry is saved with its events,
-- including its messages. If saving the entry fails, like when the disk is full, the game
-- stays as it was and the entry never happened. The error then propagates. Saving is the
-- last step, so the entry is saved only if everything else worked. This function returns
-- fn's results.
function Game:commit(entry, fn)
    return self.event_log:transaction(function()
        local results = table.pack(fn())
        self:note(entry)
        -- The database's data now includes this entry (see EventLog:fact)
        self.event_log:set_fact("head", #self.history)
        self.record(entry)
        return table.unpack(results, 1, results.n)
    end)
end

-- Add an entry to the history (see Game:commit). An entry's request can be any plain data,
-- like a number, not just a table.
function Game:note(entry)
    table.insert(self.history, entry)
    self.last_time = math.tointeger(entry.time)
end

-- The IDs of everyone who has come to the game
function Game:everyone_ids()
    return self.sandbox:everyone_ids()
end

-- The titles of references, by the references' text. The page shows each reference's
-- title. A rule's title is a summary of its code, like "Rule 7: (winning points) means
-- 100" (see Kernel.summary), or "Rule 7" if the summary is empty. The rules give titles
-- to the references that threads are about, like a proposal (see (title of $call $body)
-- in kernel.nom). Only a reference with a title has a thread (see Game:has_thread). The
-- rules work out the titles of the references in `threads`. Without `threads`, the rules
-- work out the titles of every thread that has a message. This function works out the
-- titles as of the last entry, so it doesn't read the clock.
function Game:titles(threads)
    local titles = {}
    for reference, title in next, self:rule_titles() do titles[reference] = title end
    local defined = Limits.run_unlimited(function()
        local all = self.sandbox:thread_names()
        table.sort(all)
        return self.sandbox:titles(threads or all, self.last_time or 0)
    end)
    for reference, title in next, defined do titles[reference] = title end
    return titles
end

-- The rules' titles, by the rules' references (see Game:titles). The game works out the
-- titles again only when the rules change, like Game:rule_info.
function Game:rule_titles()
    local sandbox, cached = self.sandbox, self.rule_titles_cache
    if not (cached and cached.sandbox == sandbox and cached.count == sandbox:rule_count()) then
        cached = {sandbox=sandbox, count=sandbox:rule_count(), titles={}}
        for i, code in ipairs(sandbox:rule_texts()) do
            local summary = Kernel.summary(code)
            cached.titles[references.rule(i)] = summary ~= "" and "Rule " .. i .. ": " .. summary or "Rule " .. i
        end
        self.rule_titles_cache = cached
    end
    return cached.titles
end

-- Whether people can post in the thread about a reference. Only a reference with a title
-- has a thread. So the rules decide which threads exist, and the rules can hide a thread by
-- taking away the reference's title.
function Game:has_thread(thread)
    return self:titles({thread})[thread] ~= nil
end

-- The threads that have messages for everyone, with a summary of each thread's messages
-- for everyone (see EventLog:threads). The thread format is {thread, last, count, time,
-- first_from, last_from}. `thread` is the reference that the thread is about, like "(Post
-- 7)". `last` is the number of the thread's last message. The page lists the threads by
-- `last`. A thread without a title isn't listed (see Game:has_thread). `titles` is from
-- Game:titles. If `titles` is nil, this function calls Game:titles.
function Game:threads(_, titles)
    titles = titles or self:titles()
    local list = {}
    for thread, summary in next, self.sandbox:threads() do
        if titles[thread] then
            summary.thread = thread
            list[#list + 1] = summary
        end
    end
    table.sort(list, function(a, b) return a.last > b.last end)
    return list
end

-- A page of the messages in a thread that a person sees, in chronological order (max:
-- THREAD_PAGE). `thread` is the thread's reference. If `before` is given, the page has
-- the messages before message number `before`. Otherwise, the page has the thread's
-- latest messages. The second result says whether the thread has older messages. A thread
-- without a title has no messages (see Game:has_thread). The message format is like
-- Game:recent's, and the game keeps what the person was shown in the same way.
function Game:thread_messages(person, thread, before)
    if not thread or not self:has_thread(thread) then return {}, false end
    local found = Limits.run_unlimited(function()
        return self.sandbox:worked_out(self.last_time or 0, function()
            local messages, more, problems = self.sandbox:thread_messages(person, thread, before, THREAD_PAGE)
            return {messages=messages, more=more, problems=problems}
        end)
    end)
    if #found.problems > 0 then self.log("working out what people see of messages failed: " .. found.problems[1]) end
    local list, shown = {}, self.chat_shown[person] or {}
    self.chat_shown[person] = shown
    for i = #found.messages, 1, -1 do
        local message = found.messages[i]
        shown[message.id] = plain_data.serialize(message)
        list[#list + 1] = message
    end
    return list, found.more
end

-- Some messages as each of some people sees them, by the people's IDs, in a transaction
-- that's always rolled back (see Kernel:seen). `handles` lists the messages' handles. The
-- game logs the problems with the rules' (what $player sees of $message).
function Game:seen_by(ids, handles)
    local result = Limits.run_unlimited(function()
        return self.sandbox:worked_out(self.last_time or 0, function()
            local seen, problems = {}, {}
            for _, id in ipairs(ids) do
                local list = {}
                for _, handle in ipairs(handles) do
                    local message, problem = self.sandbox:seen(id, handle)
                    if message then list[#list + 1] = message end
                    if problem then problems[#problems + 1] = problem end
                end
                seen[id] = list
            end
            return {seen=seen, problems=problems}
        end)
    end)
    if #result.problems > 0 then self.log("working out what people see of messages failed: " .. result.problems[1]) end
    return result.seen
end

-- The most recent messages that a person sees, in chronological order (max: MAX_RECENT).
-- The messages are from every thread that has a title (see Game:has_thread). A person
-- sees these messages on connecting. The message format is {id, seq, time, text, from,
-- private, parts, thread, censored} (see Kernel:seen). The game keeps what the person was
-- shown, so it can tell when the messages change (see Game:refresh_chat).
function Game:recent(person)
    local found = Limits.run_unlimited(function()
        return self.sandbox:worked_out(self.last_time or 0, function()
            local messages, problems = self.sandbox:recent_messages(person, MAX_RECENT)
            return {messages=messages, problems=problems}
        end)
    end)
    if #found.problems > 0 then self.log("working out what people see of messages failed: " .. found.problems[1]) end
    local titles, list = self:titles(), {}
    for i = #found.messages, 1, -1 do
        local message = found.messages[i]
        if titles[message.thread] then list[#list + 1] = message end
    end
    local shown = {}
    for _, message in ipairs(list) do shown[message.id] = plain_data.serialize(message) end
    self.chat_shown[person] = shown
    return list
end

-- Work out again the messages that each person was shown, and tell them what changed (see
-- Game:recent). A message changes when it's hidden, for example. A message that a person
-- no longer sees is removed, like the messages of the entries that a revert undid. The
-- game works out the person's recent messages again, and then the older messages that the
-- person was shown, like a thread's older messages (see Game:thread_messages). `ids`
-- lists the people's IDs.
function Game:refresh_chat(ids)
    local titles
    for _, id in ipairs(ids) do
        local before = self.chat_shown[id]
        if before then
            local changed, removed, now, oldest = {}, {}, {}, math.huge
            for _, message in ipairs(self:recent(id)) do
                local text = plain_data.serialize(message)
                now[message.id], oldest = text, math.min(oldest, message.id)
                if before[message.id] and before[message.id] ~= text then
                    message.to = {id}
                    changed[#changed + 1] = message
                end
            end
            local older = {}
            for message_id in next, before do
                if message_id < oldest then
                    older[#older + 1] = references.message(message_id)
                elseif not now[message_id] then
                    removed[#removed + 1] = message_id
                end
            end
            -- Game:recent forgot the older messages, so the game keeps the ones that the
            -- person still sees
            local still = {}
            if #older > 0 then
                titles = titles or self:titles()
                for _, message in ipairs(self:seen_by({id}, older)[id]) do
                    if titles[message.thread] then
                        local text = plain_data.serialize(message)
                        still[message.id], self.chat_shown[id][message.id] = true, text
                        if before[message.id] ~= text then
                            message.to = {id}
                            changed[#changed + 1] = message
                        end
                    end
                end
            end
            for message_id in next, before do
                if message_id < oldest and not still[message_id] then removed[#removed + 1] = message_id end
            end
            table.sort(removed)
            if #removed > 0 then self.removed(id, removed) end
            if #changed > 0 then self.marked(changed) end
        end
    end
end

-- The menu that a person sees on clicking something. `reference` names the clicked thing
-- (see references.lua). The reference can be like "(Proposal 15)", or it can name a
-- message that the person was sent, like "(Message 42)". The reference can also name a
-- person who has come to the game, like '(Person "guest:alice")'. The menu is a list of
-- the sections that show something, and each section is like a panel (see Kernel:menu).
-- The kernel adds the evidence of a report for the people who can read it (see
-- Game:evidence_section).
-- Returns nil and the problem if the clicked thing has no menu. Menus can't change the
-- game.
function Game:menu(person, reference)
    local stub, args = self.sandbox:reference(reference)
    if not stub then return nil, "Only something clickable has a menu." end
    if stub == "Message" then
        local seen = self:seen_by({person}, {reference})[person]
        if #seen == 0 then return nil, "That isn't a message you were sent." end
    elseif stub == "Person" and not self.sandbox:profile(args[1]) then
        return nil, "That isn't anyone who has come to the game."
    end
    if not self.sandbox:profile(person) then return nil, "Only people who have come to the game have menus." end
    local time = self:now()
    return Limits.run_unlimited(function()
        local sections = self.sandbox:menu(stub, args, person, time)
        local evidence = self.sandbox:worked_out(time, function() return self:evidence_section(person, reference) end)
        if evidence then sections[#sections + 1] = evidence end
        return sections
    end)
end

-- Open a menu for a person (see Game:menu). Whenever the game changes, it works out
-- the menu again with the person's panels (see Game:show_panels). The game stops when the
-- person closes the menu or opens another one. `request` is the page's name for the menu.
-- The game sends `request` to the page with each change. Returns the menu, or nil and the
-- problem, like Game:menu.
function Game:open_menu(person, reference, request)
    local reads, sections, problem = self.sandbox:noting_reads(self.menu, self, person, reference)
    self.menus[person] = {reference=reference, request=request, shown=plain_data.serialize({sections, problem}),
        reads=reads}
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
--         person. A message is the rules' event ($sender sent $content to $audience in
--         $thread), as the person sees it (see Kernel:seen). The format is {id, text,
--         from, private, parts, thread, seq, time, censored}. `id` is the message's
--         number, and `seq` is the position of the message's entry in the history. `time`
--         is the message's time in milliseconds since 1970 (see Game:now). A notice from
--         the kernel, like a revert's announcement, has only `text`, and it isn't kept.
--   record: fn(entry), called with each new entry. `record` must save the entry so that
--           the game can replay it later. If `record` can't save the entry, it
--           raises an error, and the entry didn't happen.
--   event_log: the record of the game's events (see storage/events.lua). If the entries
--              are saved, the record of events is in the same database as the entries. So
--              an entry and its events are saved together (see Game:commit). Without
--              `event_log`, the game keeps a record of events in memory, and that record
--              isn't saved.
--   rules_changed: fn(rules), called with the list of rules when a rule is enacted or the
--                  game is put back as it was
--   threads_changed: fn(), optional, called when the titles change or the game is put
--                    back as it was. The titles can change (see Game:titles), and people's
--                    lists of threads can change after a revert (see Game:threads).
--   removed: fn(person, ids), optional, called with the numbers of the messages that a
--            person was shown and doesn't see any more, like the messages of the entries
--            that a revert undid (see Game:refresh_chat)
--   marked: fn(messages), optional, called with the messages that people were shown and
--           now see differently, like a message that was hidden. Each message has `to`, a
--           list of the IDs of the people who see it this way.
--   panels_changed: fn(person, panels), optional, called with a person's panels when the
--                   panels change (see Game:panels)
--   feeds_changed: fn(person, feeds, openings), optional, called with a person's feeds
--                  when the feeds change (see Game:feeds)
--   notifications_changed: fn(person, notifications, unread), optional, called with a
--                          person's notifications when they change (see
--                          Game:notifications)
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
--   direct_messages: the store of the direct messages (see storage/direct_messages.lua).
--                    If the messages are saved, the store is in the same database as the
--                    entries. Without `direct_messages`, the game keeps the messages in
--                    memory, and they aren't saved.
--   rules: optional, a list of the starting rules' code (see Kernel.starting_rules). The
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
    self.feeds_changed = opts.feeds_changed or ignore
    self.notifications_changed = opts.notifications_changed or ignore
    self.removed, self.marked = opts.removed or ignore, opts.marked or ignore
    self.online = opts.online or function() return self:everyone_ids() end
    self.panels_due = opts.panels_due or function() self:show_panels() end
    self.schedule_changed = opts.schedule_changed or ignore
    -- The serialized panels that each person was last shown, so that the game can tell when
    -- they change. `shown_at` has the number of times that the game had changed when
    -- each person was last shown panels (see Game:changed).
    self.shown, self.shown_at, self.changes = {}, {}, 0
    -- The serialized feeds that each person was last shown (see Game:show_feeds)
    self.shown_feeds, self.shown_notifications = {}, {}
    -- The reads of working out each person's notifications (see Game:work_out_notifications)
    self.notification_reads = {}
    -- The menu that each person has open, by their ID (see Game:open_menu)
    self.menus = {}
    self.event_log = opts.event_log or events.in_memory()
    self.direct_messages = opts.direct_messages or direct_messages.in_memory()
    -- The messages that each person was shown, by their IDs, and whether people might see
    -- some of them differently now (see Game:refresh_chat)
    self.chat_shown, self.chat_stale = {}, false
    -- The database usually has the game's data as it was after the whole history (see
    -- EventLog:fact). Then the game replays nothing. The game replays the whole history if
    -- the data was made with other code, or if the database has data from entries that
    -- the history doesn't have.
    local log = self.event_log
    if log:fact("version") and log:fact("format") ~= code_version.format then
        error(events.OLD_DATABASE, 0)
    end
    local head = math.tointeger(tonumber(log:fact("head") or "")) or 0
    if opts.replay or log:fact("version") ~= code_version.hash or head > #self.history then head = 0 end
    self:rebuild(trusted_entry(self.history, head))
    return self
end

-- The time to record for a new entry of the history, in milliseconds since 1970. The
-- events that happen while the game handles the entry have the entry's time. The rules
-- never read a clock, so replaying the history gives them the same times. The system's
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
    local indices = from > 0 and effective(self.history, #self.history, from)
    if indices then
        self.event_log:forget_after(from)
        local time = math.tointeger(self.history[from].time) or 0
        local ok, sandbox = pcall(Kernel.new, self.event_log, time)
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
        self.sandbox = Kernel.start(self.event_log, self.starting_rules)
    end
    -- The entry after which the game replayed the history, for the log and the tests
    self.replayed_from = from
    local failures = self.sandbox:replay(self.history, indices)
    self.sandbox:work_out_calls()
    self.event_log:set_fact("head", #self.history)
    self.event_log:set_fact("version", code_version.hash)
    self.event_log:set_fact("format", code_version.format)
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
-- undoes this revert. Messages are events, so a revert forgets the messages of the
-- entries that it undoes, and the game tells people (see Game:refresh_chat). The game
-- tells everyone who has come to the game about the revert, in a notice.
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
    self:commit(entry, function() return nil end)
    self:rebuild(trusted_entry(self.history, to))
    self:refresh_chat(self.online())
    self.threads_changed()
    for _, id in ipairs(self:everyone_ids()) do self.tell(id, {text=text}) end
    self.rules_changed(self:rules())
    self:changed()
end

-- The text that the sandbox printed, cut to MAX_PRINTED bytes and without its final
-- newline. Nomsu's (say $text) ends each line with a newline.
local function flush_printed(parts)
    local text = string.sub(table.concat(parts), 1, MAX_PRINTED)
    return (string.gsub(text, "\n$", ""))
end

-- The game handles an entry of the history, saves it, and sends people its messages. The
-- entry is a request or the alarm for timers that are due. `who` describes the entry in
-- the log, like "alice's request". The first result is whether the entry was saved. An
-- entry that wasn't saved didn't happen. The second result is whether the sandbox handled
-- the entry, and the third result is the answer or the problem. Handling the entry is the
-- game's work. So if some person's code is running, the game's work doesn't count against
-- that code's limits. The game's sandbox gets limits of its own instead. If the rules
-- handle the entry, the game sends each view that the rules reply with to reply(text,
-- "view", view). The view format is {title, parts} (see the effects in sandbox/init.lua).
-- `reply` is optional.
function Game:handle_entry(entry, who, reply)
    return Limits.run_unlimited(function()
        local printed, notices, replies = {}, {}, {}
        local recorded = {}
        entry.recorded = recorded
        local rule_count, before = self.sandbox:rule_count(), self.sandbox.event_count
        local effects = {
            -- If the rules fail, Kernel:handle undoes everything here along with the
            -- rules' work. The table that `failed` returns survives, because
            -- Kernel:handle carries it out of the transaction.
            failed=function() return {printed=flush_printed(printed)} end,
            print=function(text) printed[#printed + 1] = text end,
            notice=function(recipient, text) notices[#notices + 1] = {to=recipient, text=text} end,
            reply=function(view) replies[#replies + 1] = view end,
            send=ignore,
            try=function(prop) return self:trial(prop) end,
        }
        local saved, sent, run_ok, result, output = pcall(self.commit, self, entry, function()
            local handled, answer, salvaged = self.sandbox:handle(entry, effects, #self.history + 1)
            if handled then
                for i, problem in ipairs(self.sandbox.handled_tries) do recorded[i] = problem end
                return nil, true, answer, flush_printed(printed)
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
        local titles = plain_data.serialize(self:titles())
        if titles ~= self.titles_sent then
            self.titles_sent = titles
            self.threads_changed()
        end
        if run_ok then
            self:tell_new_messages(before)
            self:tell_reactions(before)
            if self.sandbox:changed_what_people_see(before) then self.chat_stale = true end
        end
        for _, notice in ipairs(run_ok and notices or {}) do self.tell(notice.to, {text=notice.text}) end
        if run_ok and reply then
            for _, view in ipairs(replies) do reply(view_text(view.parts), "view", view) end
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

-- Tell the people who are online the new messages that they see. The new messages are
-- the messages after the event numbered `before` (see Game:seen_by).
function Game:tell_new_messages(before)
    local handles = self.sandbox:message_handles(before, false)
    if #handles == 0 then return end
    local ids, joined = {}, {}
    for _, id in ipairs(self:everyone_ids()) do joined[id] = true end
    for _, id in ipairs(self.online()) do
        if joined[id] then ids[#ids + 1] = id end
    end
    local seen = self:seen_by(ids, handles)
    for _, id in ipairs(ids) do
        local shown = self.chat_shown[id] or {}
        self.chat_shown[id] = shown
        for _, message in ipairs(seen[id]) do
            shown[message.id] = plain_data.serialize(message)
            self.tell(id, message)
        end
    end
end

-- Tell the people who are online about the messages whose reactions changed after the
-- event numbered `before`. Only a message that a person was shown changes on the person's
-- page, as a marked message (see Game:refresh_chat). A reaction marks only its own
-- message, so one reaction doesn't send a whole thread again.
function Game:tell_reactions(before)
    local handles = self.sandbox:reacted_messages(before)
    if #handles == 0 then return end
    local ids, joined = {}, {}
    for _, id in ipairs(self:everyone_ids()) do joined[id] = true end
    for _, id in ipairs(self.online()) do
        if joined[id] then ids[#ids + 1] = id end
    end
    local seen = self:seen_by(ids, handles)
    local changed = {}
    for _, id in ipairs(ids) do
        local shown = self.chat_shown[id] or {}
        for _, message in ipairs(seen[id]) do
            local text = plain_data.serialize(message)
            if shown[message.id] and shown[message.id] ~= text then
                shown[message.id], message.to = text, {id}
                changed[#changed + 1] = message
            end
        end
    end
    if #changed > 0 then self.marked(changed) end
end

-- The game handles a request. `thread` is the thread that the request came from, or nil
-- (see Game:submit). Returns whether the game handled the request, followed by the answer
-- or the problem as text. The rules' replies go to `reply` (see Game:handle_entry).
function Game:answer(person, request, thread, reply)
    local ok, request_text = pcall(plain_data.serialize, request)
    if not ok or #request_text > MAX_REQUEST then
        return false, "That request can't be sent: " .. (ok and "it's too big" or request_text), false
    end
    -- Timers that are already due run first, so the history stays in chronological order
    self:run_due()
    local kind = type(request) == "table" and tostring(request.type) or type(request)
    -- The rules can read the messages that were posted before this request (see
    -- Kernel:message_handles)
    local entry = {person=person, request=request, time=self:now(), thread=thread}
    local saved, run_ok, result = self:handle_entry(entry, person .. "'s \"" .. kind .. "\" request", reply)
    if not saved then return false, "The game couldn't save that, so it didn't happen." end
    if not run_ok and is_denial(result) then return false, short(result) end
    if not run_ok then return false, "The game had an error: " .. short(result) end
    if result ~= nil then
        local serialized_ok, serialized = pcall(plain_data.serialize, result)
        if not serialized_ok or #serialized > MAX_ANSWER then
            local why = serialized_ok and "it's too big" or serialized
            return false, "The game's answer can't be sent: " .. why
        end
    end
    return true, result
end

-- When the next timer is due (see kernel/timers.lua), in milliseconds since 1970, or nil
-- if none is scheduled
function Game:next_due()
    local due = self.sandbox:next_due()
    if due and self.alarm_retry then return math.max(due, self.alarm_retry) end
    return due
end

-- If any timers are due, add an alarm entry to the history. The alarm entry runs the
-- timers that are due (see Kernel:handle). The server calls this function when the next
-- timer is due. Game:answer and Game:set_profile also call this function before they add
-- their own entries.
function Game:run_due()
    local due = self:next_due()
    if not due then return end
    local time = self:now()
    if due > time then return end
    self:handle_entry({alarm=true, time=time}, "the timers that were due")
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
    -- Working out people's recent messages again is slow, so the game does it only when
    -- an entry might have changed what people see of older messages (see
    -- Kernel:changed_what_people_see)
    if self.chat_stale then
        self.chat_stale = false
        self:refresh_chat(self.online())
    end
    if #ids == 0 then return end
    local views = Limits.run_unlimited(function() return self.sandbox:view(ids, self:now()) end)
    for _, id in ipairs(ids) do
        local view = views[id]
        self.shown_at[id] = self.changes
        local ok, text = pcall(plain_data.serialize, view)
        if ok and text ~= self.shown[id] then
            self.shown[id] = text
            self.panels_changed(id, view)
        end
        self:show_feeds(id)
        self:show_notifications(id)
        -- A menu is worked out again only if something that the menu read might have
        -- changed (see Kernel:changed_since)
        local open = self.menus[id]
        if open and self.sandbox:changed_since(open.reads) then
            local sandbox = self.sandbox
            local worked, reads, sections, problem = xpcall(sandbox.noting_reads, debug.traceback, sandbox,
                self.menu, self, id, open.reference)
            if not worked then
                self.log("working out a menu failed: " .. tostring(reads))
                reads, sections, problem = nil, nil, "That menu couldn't be worked out."
            end
            open.reads = reads
            local shown = plain_data.serialize({sections, problem})
            if shown ~= open.shown then
                open.shown = shown
                self.menu_changed(id, open.request, sections, problem)
            end
        end
    end
end

-- A person's latest notifications, newest first, and the number that the person hasn't
-- read (see Kernel:notifications). The game keeps the reads of the work, so that it works
-- out the notifications again only after an event of a kind that the work read (see
-- Game:show_notifications).
function Game:work_out_notifications(person)
    self.notification_reads[person] = nil
    if not self.sandbox:profile(person) then return {}, 0 end
    local sandbox = self.sandbox
    local found = Limits.run_unlimited(function()
        -- (The reads are made in the transaction, since the transaction undoes changes to
        -- tables that were made outside it. See Kernel:worked_out.)
        return sandbox:worked_out(self.last_time or 0, function()
            local reads, list, unread = sandbox:noting_reads(sandbox.notifications, sandbox, person, MAX_NOTIFICATIONS)
            return {reads=reads, list=list, unread=unread}
        end)
    end)
    self.notification_reads[person] = found.reads
    return found.list, found.unread
end

-- The notifications that a person sees now (see Game:work_out_notifications). The game
-- keeps what the person was shown, so that it can tell when the notifications change.
function Game:notifications(person)
    local list, unread = self:work_out_notifications(person)
    local ok, text = pcall(plain_data.serialize, {list, unread})
    if ok then self.shown_notifications[person] = text end
    return list, unread
end

-- Call notifications_changed if a person's notifications changed since the person was
-- last shown them
function Game:show_notifications(person)
    if not self.sandbox:changed_since(self.notification_reads[person]) then return end
    local list, unread = self:work_out_notifications(person)
    local ok, text = pcall(plain_data.serialize, {list, unread})
    if ok and text ~= self.shown_notifications[person] then
        self.shown_notifications[person] = text
        self.notifications_changed(person, list, unread)
    end
end

-- Work out a person's feeds, and call feeds_changed if they changed since the person was
-- last shown them. The sandbox keeps each feed until the feed's reads change (see
-- Kernel:view_feeds), so this is quick when nothing that a feed read has changed.
function Game:show_feeds(person)
    local views = Limits.run_unlimited(function() return self.sandbox:view_feeds({person}, self.last_time or 0) end)
    local ok, text = pcall(plain_data.serialize, views[person])
    if ok and text ~= self.shown_feeds[person] then
        self.shown_feeds[person] = text
        self.feeds_changed(person, views[person], self:feed_openings(person, views[person]))
    end
end

-- A person's feeds, in order, and the opening message of each post in the feeds, as the
-- person sees it, by the post's reference (see Game:feed_openings). The feed format is
-- {name, posts}, or {name, error} if working out the feed failed. `posts` is a list of
-- references, best first. The list of feeds is empty for someone who hasn't come to the
-- game. Feeds can't change the game (see Kernel:view_feeds).
function Game:feeds(person)
    if not self.sandbox:profile(person) then return {}, {} end
    local views = Limits.run_unlimited(function() return self.sandbox:view_feeds({person}, self.last_time or 0) end)
    local ok, text = pcall(plain_data.serialize, views[person])
    if ok then self.shown_feeds[person] = text end
    return views[person], self:feed_openings(person, views[person])
end

-- The opening message of each post in some feeds, as a person sees it (see Kernel:seen),
-- by the post's reference. The game keeps what the person was shown, so the person's page
-- hears when a reaction changes (see Game:tell_reactions). A post whose opening message
-- the person doesn't see has no opening.
function Game:feed_openings(person, feeds)
    local found = Limits.run_unlimited(function()
        -- (The list is made in the transaction, since the transaction undoes changes to
        -- tables that were made outside it. See Kernel:worked_out.)
        return self.sandbox:worked_out(self.last_time or 0, function()
            local handles, asked = {}, {}
            for _, feed in ipairs(feeds) do
                for _, post in ipairs(feed.posts or {}) do
                    if not asked[post] then
                        asked[post] = true
                        handles[#handles + 1] = self.sandbox:first_message(post)
                    end
                end
            end
            return handles
        end)
    end)
    local openings = {}
    if #found == 0 then return openings end
    local shown = self.chat_shown[person] or {}
    self.chat_shown[person] = shown
    for _, message in ipairs(self:seen_by({person}, found)[person]) do
        if message.thread and not openings[message.thread] then
            openings[message.thread] = message
            shown[message.id] = plain_data.serialize(message)
        end
    end
    return openings
end

-- The panels that a person sees now, in order. The panel format is {name, parts}, or
-- {name, error} if working out the panel failed. `parts` is a list of tables like
-- {text=...}, and it's empty if the panel is hidden. The list of panels is empty for
-- someone who hasn't come to the game. Panels can't change the game (see Kernel:view).
function Game:panels(person)
    if not self.sandbox:profile(person) then return {} end
    local views = Limits.run_unlimited(function()
        return self.sandbox:view({person}, self:now())
    end)
    local view = views[person]
    local ok, text = pcall(plain_data.serialize, view)
    if ok then self.shown[person], self.shown_at[person] = text, self.changes end
    return view
end

-- The code of each rule, in order of the rules' numbers. The list includes the rules that
-- aren't in force any more (see Kernel:rule_in_force). A removal's code is "".
function Game:rules()
    return self.sandbox:rule_texts()
end

-- Each rule, for the rules page, by number. Each rule is a definition event (see
-- Kernel.rules). The format is {versions, in_force}. `versions` lists the rules that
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
-- rule_actions, clickables}. `rules` comes from Game:rule_list. The other fields come
-- from the methods above and from Kernel:clickable_list. Working out the fields takes a
-- while. So the game works them out again only when the rules change, like when a rule is
-- enacted or the game is put back.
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
-- Kernel:profiles)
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
    if current and plain_data.serialize(current) == plain_data.serialize(profile) then return end
    self:run_due()
    self:commit_kernel_entry({person=person, profile=profile, time=self:now()})
end

-- Commit an entry that the kernel records as an event, like a profile or a report (see
-- Kernel:handle). The event's listeners can send messages. If the rules' checks deny the
-- event, this function raises the denial, and the entry didn't happen.
function Game:commit_kernel_entry(entry)
    local before = self.sandbox.event_count
    self:commit(entry, function() self.sandbox:handle(entry, nil, #self.history + 1) end)
    self:tell_new_messages(before)
    if self.sandbox:changed_what_people_see(before) then self.chat_stale = true end
    self:changed()
end

-- The people that a person has exchanged direct messages with, the latest conversation
-- first (see DirectMessages:list). The format is {with, last, unread}.
function Game:dm_list(person)
    return self.direct_messages:list(person)
end

-- The IDs of the people that a person blocked from direct messages, in sorted order (see
-- Game:dm_block)
function Game:dm_blocks(person)
    return self.direct_messages:blocks(person)
end

-- Block or unblock direct messages between a person and another person. `blocked` is true
-- to block, or false to unblock. Only the person who blocked knows about a block, so the
-- block is in the server's tables and not in the game (see the sealed-dms invariant). The
-- result is true, or nil and the problem that the person sees.
function Game:dm_block(person, other, blocked)
    if type(other) ~= "string" or not self.sandbox:profile(other) then
        return nil, "That isn't anyone who has come to the game."
    end
    if person == other then return nil, "You can't block yourself." end
    self.direct_messages:block(person, other, blocked == true)
    return true
end

-- Send a direct message from a person to another person. The person has to have come to
-- the game. Neither person can have blocked the other, and the rules have to allow the
-- message (see Kernel:may_message). The refusal for a block doesn't say who blocked whom.
-- The rules answer in a transaction that's always rolled back, and they never see the
-- message or the blocks. The result is the message as {seq, sender, time, text}. If the
-- message isn't sent, the result is nil and the problem that the sender sees. A direct
-- message isn't an entry of the history, so a replay doesn't send it again.
function Game:dm_send(person, other, text)
    local problem = direct_messages.problem_with(text)
    if problem then return nil, problem end
    if type(other) ~= "string" or not self.sandbox:profile(other) then
        return nil, "That isn't anyone who has come to the game."
    end
    if person == other then return nil, "You can't message yourself." end
    local time = self:now()
    if self.direct_messages:is_too_fast(person, time) then
        return nil, "You're sending messages too fast. Wait a moment, and then try again."
    end
    if self.direct_messages:is_blocked_between(person, other) then
        return nil, "You can't message " .. mention(other) .. "."
    end
    local verdict = Limits.run_unlimited(function()
        return self.sandbox:worked_out(self.last_time or 0, function()
            local allowed, reason, bug = self.sandbox:may_message(person, other)
            return {allowed=allowed, reason=reason, problem=bug}
        end)
    end)
    if verdict.problem then
        self.log("working out whether " .. person .. " may message " .. other .. " failed: " .. verdict.problem)
    end
    if not verdict.allowed then return nil, verdict.reason end
    return self.direct_messages:send(person, other, (string.match(text, "^%s*(.-)%s*$")), time)
end

-- Report a direct message that a person was sent. The kernel keeps the report's evidence:
-- the reported message, up to 5 messages before it, and the reporter's note (see
-- DirectMessages:evidence). The report is an entry of the history, and the kernel records
-- ($reporter reported $sender with evidence $number) (see Kernel:handle). Neither the
-- entry nor the event has the messages or the note. The kernel shows the evidence only to
-- the people that the rules allow (see Game:menu). The rules define the event and its
-- checks. The result is true, or nil and the problem that the reporter sees.
function Game:dm_report(person, other, seq, note)
    seq = math.tointeger(seq)
    if type(other) ~= "string" or person == other or not seq or seq < 1 then
        return nil, "You can only report a message that someone sent you."
    end
    if note == nil then note = "" end
    if type(note) ~= "string" or #note > MAX_NOTE or not utf8.len(note) then
        return nil, "The note has to be text of at most " .. MAX_NOTE .. " bytes."
    end
    local time = self:now()
    if self.direct_messages:is_too_fast("report " .. person, time, MAX_REPORTS, 3600000) then
        return nil, "You've made " .. MAX_REPORTS .. " reports in the last hour. Wait a while, and then try again."
    end
    local evidence = self.direct_messages:add_report(person, other, seq, (string.match(note, "^%s*(.-)%s*$")), time)
    if not evidence then return nil, "You can only report a message that someone sent you." end
    self:run_due()
    -- The rules' checks of the report event can deny the report
    local saved, err = pcall(self.commit_kernel_entry, self,
        {person=person, report={sender=other, evidence=evidence}, time=self:now()})
    if not saved then
        self.direct_messages:remove_report(evidence)
        if is_denial(err) then return nil, short(err) end
        error(err, 0)
    end
    return true
end

-- The section of a report's menu that shows the report's evidence, or nil if the person
-- can't read it (see Kernel:can_read_evidence). The section is like a panel (see
-- Kernel:view_panel). This function has to run in a transaction like a panel's (see
-- Kernel:worked_out).
function Game:evidence_section(person, reference)
    local number = self.sandbox:evidence_number(reference)
    local evidence = number and self.direct_messages:evidence(number)
    if not (evidence and self.sandbox:can_read_evidence(person, reference)) then return nil end
    local parts = {}
    if evidence.note ~= "" then parts[1] = {kind="text", text="Note: " .. evidence.note} end
    for _, quote in ipairs(evidence.quotes) do
        parts[#parts + 1] = {kind="text", text=mention(quote.sender) .. ": " .. quote.text}
    end
    return {name="Reported messages", parts=parts}
end

-- A page of the direct messages between a person and another person, in chronological
-- order, and whether there are older messages (see DirectMessages:history). `before` is the
-- number of a message, or nil for the latest page.
function Game:dm_history(person, other, before)
    if type(other) ~= "string" then return {}, false end
    return self.direct_messages:history(person, other, math.tointeger(before))
end

-- Record that a person has read the direct messages from another person up to the message
-- numbered `seq` (see DirectMessages:read)
function Game:dm_read(person, other, seq)
    if type(other) ~= "string" then return end
    self.direct_messages:read(person, other, math.tointeger(seq))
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
-- what they say. Table talk that replies to a message starts with the message's
-- reference, like "(Message 42) hi". The game checks whether the text after the reference
-- is code. Code doesn't reply to anything. The game shows code back to the person first
-- with reply(code, "input").
-- Other people don't see the code. A person can submit text from the thread about a
-- reference, like "(Proposal 7)". The messages of text from a thread go in that thread
-- (see Kernel:handle).
function Game:submit(person, code, reply, thread)
    if thread ~= nil and not self:has_thread(thread) then
        reply("There's no thread about " .. tostring(thread) .. ", so that wasn't sent.", "error")
        return
    end
    local said = string.match(code, "^%s*(.-)%s*$")
    local replying, rest = string.match(said, "^(" .. references.MESSAGE_PATTERN .. ")%s*(.*)$")
    if replying then code = rest end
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
