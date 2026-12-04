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
local code_version = require("kernel.code_version")
local trial = require("kernel.trial")
local PlayerSandbox = require("kernel.player_sandbox")
local Limits = require("nomsu_limits")
local plain_data = require("plain_data")
local events = require("storage.events")
local direct_messages = require("storage.direct_messages")
local view_text = require("kernel.views").text_of
local errors = require("errors")
local short, describe, is_denial = errors.short, errors.describe, errors.is_denial
local references = require("references")
local mention = references.person
local MAX_FIELD = Kernel.MAX_FIELD
local MAX_REQUEST = 64 * 1024
local MAX_ANSWER = 64 * 1024  -- bytes of the answer to one request
local MAX_REQUESTS = 16       -- requests that one submission can send
local MAX_PRINTED = 64 * 1024  -- bytes of printed text that the log keeps
local MAX_PROFILE = 16        -- fields in a person's profile
local ALARM_RETRY = 60000     -- milliseconds that timers wait if they're still due after an alarm
local CHAT = "say"            -- the type of request for table talk, like (say $message)
local DAY = 24 * 60 * 60 * 1000  -- milliseconds in a day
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

-- Do the work of an entry of the history with fn(), and then add the entry to the history
-- and save it. All of this happens in a transaction that the record of events joins (see
-- EventLog:transaction). So the entry is saved with its events, including its messages.
-- If saving the entry fails, like when the disk is full, the game stays as it was and the
-- entry never happened. The error then propagates. Saving is the last step, so the entry
-- is saved only if everything else worked. This function returns fn's results.
function Game:commit(entry, fn)
    return self.event_log:transaction(function()
        local results = table.pack(fn())
        -- An entry's request can be any plain data, like a number, not just a table
        table.insert(self.history, entry)
        self.last_time = math.tointeger(entry.time)
        -- The database's data now includes this entry (see EventLog:fact)
        self.event_log:set_fact("head", #self.history)
        self.record(entry)
        return table.unpack(results, 1, results.n)
    end)
end

-- The IDs of everyone who has come to the game
function Game:everyone_ids()
    return self.sandbox:everyone_ids()
end

-- fn's results, worked out like a panel as of the last entry, in a transaction that's
-- always rolled back (see Kernel:worked_out)
function Game:worked_out(fn)
    local results = Limits.run_unlimited(function()
        return self.sandbox:worked_out(self.last_time or 0, function() return table.pack(fn()) end)
    end)
    return table.unpack(results, 1, results.n)
end

-- Log the first of the problems with the rules' (what $player sees of $message)
function Game:log_seeing_problems(problems)
    if #problems > 0 then self.log("working out what people see of messages failed: " .. problems[1]) end
end

-- opts:
--   history: the entries that earlier sessions passed to `record`, as a list or as an
--            object that acts like a list (see Storage:history). The game adds new
--            entries to the end of the history. Without `history`, the game starts with
--            an empty list.
--   tell: fn(recipient, message), called with each message that the game sends to a
--         person. A message is the rules' event ($sender sent $content in
--         $thread), as the person sees it (see Kernel:seen). The format is {id, text,
--         from, parts, thread, seq, time, censored}. `id` is the message's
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
--   feeds_changed: fn(person, feeds), optional, called with a person's feeds when the
--                  feeds change (see Game:feeds)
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
--   daily_bytes: optional, the most bytes of requests that one person can send in a day
--                (see Game:spend). The operator sets it, so a mistake in a rule can't fill
--                the database.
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
    for _, name in ipairs({"panels_changed", "log", "menu_changed", "threads_changed", "feeds_changed",
        "notifications_changed", "removed", "marked", "schedule_changed"}) do
        self[name] = opts[name] or ignore
    end
    self.online = opts.online or function() return self:everyone_ids() end
    self.panels_due = opts.panels_due or function() self:show_panels() end
    -- The serialized panels that each person was last shown, so that the game can tell
    -- when they change. `shown_at` has the number of times that the game had changed when
    -- each person was last shown panels (see Game:changed).
    self.shown, self.shown_at, self.changes = {}, {}, 0
    -- The serialized feeds that each person was last shown (see Game:feeds)
    self.shown_feeds, self.shown_notifications = {}, {}
    -- The reads of working out each person's notifications (see Game:notifications)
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
    local head = math.tointeger(tonumber(log:fact("head") or "")) or 0
    if opts.replay or log:fact("version") ~= code_version.hash or head > #self.history then head = 0 end
    self:rebuild(trusted_entry(self.history, head))
    self.daily_bytes = opts.daily_bytes
    -- The bytes of each person's requests in the last day, as a list of {time, bytes} by
    -- the person's ID. The game reads the last day of the history once.
    self.spent = {}
    if self.daily_bytes then
        local i = #self.history
        while i > 0 do
            local entry = self.history[i]
            if not entry.time or entry.time <= (self.last_time or 0) - DAY then break end
            if entry.person and entry.request ~= nil then
                local list = self.spent[entry.person] or {}
                table.insert(list, 1, {entry.time, #plain_data.serialize(entry.request)})
                self.spent[entry.person] = list
            end
            i = i - 1
        end
    end
    return self
end

-- Count `bytes` of a request against a person's daily quota (see Game.new's daily_bytes).
-- Returns false if the request would go over the quota, and then nothing is counted.
function Game:spend(person, bytes, time)
    if not self.daily_bytes then return true end
    local list, total = {}, bytes
    for _, item in ipairs(self.spent[person] or {}) do
        if item[1] > time - DAY then
            list[#list + 1] = item
            total = total + item[2]
        end
    end
    self.spent[person] = list
    if total > self.daily_bytes then return false end
    list[#list + 1] = {time, bytes}
    return true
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
            -- A trial enacts a proposal and then undoes the code's work (see
            -- kernel/trial.lua)
            try=function(prop, code) return trial(self.sandbox, prop, code, self.log) end,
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
        -- If the titles changed, send the threads and titles before the messages. Then
        -- the messages that mention titled things show the titles. A new rule, a new
        -- proposal or a new post can change the titles. The page adds a new thread to its
        -- list when it gets the threads.
        local titles = self:titles()
        if titles ~= self.titles_checked then
            self.titles_checked = titles
            local text = plain_data.serialize(titles)
            if text ~= self.titles_sent then
                self.titles_sent = text
                self.threads_changed()
            end
        end
        if run_ok then
            self:tell_messages(before)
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

-- The game handles a request. `thread` is the thread that the request came from, or nil
-- (see Game:submit). Returns whether the game handled the request, followed by the answer
-- or the problem as text. The rules' replies go to `reply` (see Game:handle_entry).
function Game:answer(person, request, thread, reply)
    local ok, request_text = pcall(plain_data.serialize, request)
    if not ok or #request_text > MAX_REQUEST then
        return false, "That request can't be sent: " .. (ok and "it's too big" or request_text), false
    end
    if self.event_log:has_blocked_text(request) then
        return false, "That text was removed from the game, so it can't be sent again."
    end
    -- Timers that are already due run first, so the history stays in chronological order
    self:run_due()
    if not self:spend(person, #request_text, self:now()) then
        return false, "You've sent as much as you can today. Try again tomorrow."
    end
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
    self:tell_messages(before)
    self:changed()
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
        local ok, problem = self:answer(person, {type=CHAT, args={n=1, said}}, thread, reply)
        if not ok then reply(problem, "error") end
        return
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

for _, part in ipairs({"nomic.threads", "nomic.messages", "nomic.panels", "nomic.menus",
    "nomic.direct_messages", "nomic.rules_page"}) do
    for name, method in pairs(require(part)) do Game[name] = method end
end

return Game
