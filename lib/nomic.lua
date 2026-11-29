-- A game of Nomic, played with Nomsu. The game keeps its history and handles people who
-- come to the game, send it code, or put it back as it was.
--
-- The rules run in the game's one persistent sandbox (see sandbox.lua). Code that a person
-- submits runs in a separate sandbox (see Game:submit). Requests that the person's code
-- sends are the only way to affect the game. Apart from the rules, which are public,
-- requests are also the only way to learn about the game. A person leaves a sandbox as
-- plain text, and the text comes back into a sandbox as the same person.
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
local view_text = require("views").text_of

local MAX_REQUEST = 64 * 1024
local MAX_ANSWER = 64 * 1024  -- bytes of the answer to one request
local MAX_REQUESTS = 16       -- requests that one submission can send
local MAX_RECENT = 100        -- messages shown to people when they connect
local THREAD_PAGE = 50        -- messages in each page of a thread's older messages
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

-- The system's time as a whole number of milliseconds since 1970 (see Game:now)
local posix_time = require("posix.time")
local function system_clock()
    local t = posix_time.clock_gettime(posix_time.CLOCK_REALTIME)
    return t.tv_sec * 1000 + t.tv_nsec // 1000000
end

-- The entry that entry `i` reverts to, or nil if entry `i` isn't a revert. An entry that
-- was edited by hand might not go back, so clamping keeps the loops below finite.
local function revert_target(history, i)
    local to = history[i].revert_to
    return to and math.max(0, math.min(math.tointeger(to) or 0, i - 1))
end

-- The indices of the history's entries after entry `from` (default: 0) that make the game
-- as it is after entry `last`, in order. The result is nil if a revert after `from` goes
-- back to before `from`. A revert entry {revert_to=N} stands for the entries that make the
-- game as it was after entry N, followed by the profile entries after N. Profiles survive
-- reverts. This function reads only the entries after `from`.
local function effective(history, last, from)
    from = from or 0
    local backward = {}
    local i = last
    while i > from do
        local to = revert_target(history, i)
        if to then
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
        local to = revert_target(history, i)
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

-- fn(self)'s result, kept in self[key] until the rules change
local function kept_until_rules_change(self, key, fn)
    local sandbox, kept = self.sandbox, self[key]
    if not (kept and kept.sandbox == sandbox and kept.count == sandbox:rule_count()) then
        kept = {sandbox=sandbox, count=sandbox:rule_count(), value=fn(self)}
        self[key] = kept
    end
    return kept.value
end

-- fn's result, worked out as of the last entry and then rolled back (see
-- Sandbox:worked_out). The result's `problems` lists the problems with the rules' (what
-- $player sees of $message). The game logs the first problem.
local function worked_out(self, fn)
    local found = Limits.run_unlimited(function() return self.sandbox:worked_out(self.last_time or 0, fn) end)
    if #found.problems > 0 then self.log("working out what people see of messages failed: " .. found.problems[1]) end
    return found
end

-- The IDs of the online people who have come to the game and pass the optional keep(id)
local function online_people(self, keep)
    local joined, ids = {}, {}
    for _, id in ipairs(self:everyone_ids()) do joined[id] = true end
    for _, id in ipairs(self.online()) do
        if joined[id] and (not keep or keep(id)) then ids[#ids + 1] = id end
    end
    return ids
end

-- Do the work of an entry with fn(), and then add the entry to the history and save it,
-- all in one transaction of the record of events (see EventLog:transaction). If saving
-- fails, the game stays as it was, the entry never happened, and the error propagates.
-- Returns fn's results.
function Game:commit(entry, fn)
    return self.event_log:transaction(function()
        local results = table.pack(fn())
        table.insert(self.history, entry)
        self.last_time = math.tointeger(entry.time)
        -- The database's data now includes this entry (see game_info.lua)
        self.event_log.info:set("head", #self.history)
        self.record(entry)
        return table.unpack(results, 1, results.n)
    end)
end

-- The IDs of everyone who has come to the game
function Game:everyone_ids()
    return self.sandbox:everyone_ids()
end

-- The titles of references, by the references' text. A rule's title is like "Rule 7:
-- (winning points) means 100" (see Sandbox.summary), or "Rule 7". The rules give titles to
-- other references, like a proposal (see (title of $call $body) in kernel.nom). The rules
-- work out the titles of `threads`, or of every thread with a message if `threads` is nil.
-- The titles are as of the last entry, so this function doesn't read the clock.
function Game:titles(threads)
    local titles = {}
    local rule_titles = kept_until_rules_change(self, "rule_titles_kept", function()
        local kept = {}
        for i, code in ipairs(self.sandbox:rule_texts()) do
            local summary = Sandbox.summary(code)
            kept[references.rule(i)] = summary ~= "" and "Rule " .. i .. ": " .. summary or "Rule " .. i
        end
        return kept
    end)
    for reference, title in next, rule_titles do titles[reference] = title end
    local defined = Limits.run_unlimited(function()
        local all = {}
        for thread in next, (self.sandbox:threads()) do all[#all + 1] = thread end
        table.sort(all)
        return self.sandbox:titles(threads or all, self.last_time or 0)
    end)
    for reference, title in next, defined do titles[reference] = title end
    return titles
end

-- Whether people can post in the thread about a reference. Only a reference with a title
-- has a thread, so the rules decide which threads exist.
function Game:has_thread(thread)
    return self:titles({thread})[thread] ~= nil
end

-- The threads with a title that have messages for everyone, newest first (see
-- EventLog:threads). The thread format is {thread, last, count, time, first_from,
-- last_from}. `thread` is the thread's reference, like "(Proposal 7)". `last` is the
-- number of the thread's last message. The second result is the general chat's summary,
-- without `thread`, or nil. `titles` defaults to Game:titles().
function Game:threads(_, titles)
    titles = titles or self:titles()
    local list = {}
    local threads, general = self.sandbox:threads()
    for thread, summary in next, threads do
        if titles[thread] then
            summary.thread = thread
            list[#list + 1] = summary
        end
    end
    table.sort(list, function(a, b) return a.last > b.last end)
    return list, general
end

-- A page of the messages in a thread that a person sees, in chronological order (max:
-- THREAD_PAGE). `thread` is the thread's reference, or nil for the general chat. The page
-- has the messages before message number `before`, or the latest messages if `before` is
-- nil. The second result says whether the thread has older messages. The message format
-- is like Game:recent's, and the game keeps what the person was shown in the same way.
function Game:thread_messages(person, thread, before)
    if thread and not self:has_thread(thread) then return {}, false end
    local found = worked_out(self, function()
        local messages, more, problems = self.sandbox:thread_messages(person, thread, before, THREAD_PAGE)
        return {messages=messages, more=more, problems=problems}
    end)
    local list, shown = {}, self.chat_shown[person] or {}
    self.chat_shown[person] = shown
    for i = #found.messages, 1, -1 do
        local message = found.messages[i]
        shown[message.id] = store.serialize(message)
        list[#list + 1] = message
    end
    return list, found.more
end

-- Some messages as each of some people sees them, by the people's IDs (see Sandbox:seen).
-- `handles` lists the messages' handles.
function Game:seen_by(ids, handles)
    return worked_out(self, function()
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
    end).seen
end

-- The most recent messages that a person sees on connecting, in chronological order (max:
-- MAX_RECENT), from the general chat and the threads with titles. The message format is
-- {id, seq, time, text, from, private, parts, thread, censored} (see Sandbox:seen). The
-- game keeps what the person was shown (see Game:refresh_chat).
function Game:recent(person)
    local found = worked_out(self, function()
        local messages, problems = self.sandbox:recent_messages(person, MAX_RECENT)
        return {messages=messages, problems=problems}
    end)
    local titles, list, shown = self:titles(), {}, {}
    for i = #found.messages, 1, -1 do
        local message = found.messages[i]
        if not message.thread or titles[message.thread] then
            list[#list + 1] = message
            shown[message.id] = store.serialize(message)
        end
    end
    self.chat_shown[person] = shown
    return list
end

-- Work out again the messages that each of the people in `ids` was shown. Then tell them
-- which messages changed, like a hidden message, and which they no longer see, like the
-- messages of the entries that a revert undid. The older messages are the ones that the
-- person was shown before their recent messages (see Game:thread_messages).
function Game:refresh_chat(ids)
    local titles
    for _, id in ipairs(ids) do
        local before = self.chat_shown[id]
        if before then
            local changed, now, oldest = {}, {}, math.huge
            local function compare(message, text)
                if before[message.id] and before[message.id] ~= text then
                    message.to = {id}
                    changed[#changed + 1] = message
                end
            end
            for _, message in ipairs(self:recent(id)) do
                local text = store.serialize(message)
                now[message.id], oldest = text, math.min(oldest, message.id)
                compare(message, text)
            end
            local older = {}
            for message_id in next, before do
                if message_id < oldest then older[#older + 1] = references.message(message_id) end
            end
            -- Game:recent forgot the older messages, so the game keeps the ones that the
            -- person still sees
            if #older > 0 then
                titles = titles or self:titles()
                for _, message in ipairs(self:seen_by({id}, older)[id]) do
                    if not message.thread or titles[message.thread] then
                        local text = store.serialize(message)
                        now[message.id], self.chat_shown[id][message.id] = text, text
                        compare(message, text)
                    end
                end
            end
            local removed = {}
            for message_id in next, before do
                if not now[message_id] then removed[#removed + 1] = message_id end
            end
            table.sort(removed)
            if #removed > 0 then self.removed(id, removed) end
            if #changed > 0 then self.marked(changed) end
        end
    end
end

-- The menu that a person sees on clicking a reference, like "(Proposal 15)", a message
-- that the person was sent, or a person who has come to the game (see references.lua).
-- The menu is a list of sections, and each section is like a panel (see Sandbox:menu).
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
    return Limits.run_unlimited(function()
        return self.sandbox:menu(stub, args, person, self:now())
    end)
end

-- Open a menu for a person, and return it like Game:menu. The game works out the menu
-- again with the person's panels until the person closes it (see Game:show_panels).
-- `request` is the page's name for the menu, and the game sends it with each change.
function Game:open_menu(person, reference, request)
    local reads, sections, problem = self.sandbox:noting_reads(self.menu, self, person, reference)
    self.menus[person] = {reference=reference, request=request, shown=store.serialize({sections, problem}),
        reads=reads}
    return sections, problem
end

-- Close the person's open menu if `request` opened it, or if `request` is nil
function Game:close_menu(person, request)
    local open = self.menus[person]
    if open and (request == nil or open.request == request) then self.menus[person] = nil end
end

-- opts:
--   history: the entries that earlier sessions passed to `record`, as a list or as an
--            object that acts like a list (see Storage:history). The default is {}.
--   tell: fn(recipient, message), called with each message that the game sends to a
--         person (see Game:recent). `id` is the message's number, and `seq` is the
--         position of the message's entry in the history. A notice from the kernel, like
--         a revert's announcement, has only `text`, and it isn't kept.
--   record: fn(entry), called with each new entry. `record` saves the entry or raises an
--           error. After an error, the entry didn't happen.
--   event_log: the record of the game's events (see events.lua), in the same database as
--              the entries (see Game:commit). The default keeps the events in memory.
--   rules_changed: fn(rules), called with the list of rules when a rule is enacted or the
--                  game is put back as it was
--   threads_changed: fn(), optional, called when the titles change (see Game:titles) or
--                    the game is put back as it was
--   removed: fn(person, ids), optional, called with the numbers of the messages that a
--            person was shown and doesn't see any more (see Game:refresh_chat)
--   marked: fn(messages), optional, called with the messages that people were shown and
--           now see differently, like a message that was hidden. Each message has `to`, a
--           list of the IDs of the people who see it this way.
--   panels_changed: fn(person, panels), optional, called with a person's panels when the
--                   panels change (see Game:panels)
--   menu_changed: fn(person, request, sections, problem), optional, called with the new
--                 contents of a person's open menu when the menu changes (see
--                 Game:open_menu)
--   online: fn(), optional, which returns the IDs of the people whose panels the game
--           works out. The default is everyone who has come to the game.
--   schedule_changed: fn(), optional, called when the game has changed, since the next
--                     timer's time might have changed too (see Game:next_due)
--   panels_due: fn(), optional, called when the game has changed, so that the caller can
--               run Game:show_panels later. The default runs Game:show_panels at once.
--   log: fn(text), optional, called with the whole text of each error and with the text
--        that the game's sandbox prints
--   clock: fn(), optional, which returns the time in whole milliseconds since 1970. The
--          default is the system's clock.
--   rules: optional, a list of the starting rules' code (see Sandbox.starting_rules). The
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
    for _, name in ipairs({"panels_changed", "log", "menu_changed", "threads_changed", "removed", "marked",
            "schedule_changed"}) do
        self[name] = opts[name] or ignore
    end
    self.online = opts.online or function() return self:everyone_ids() end
    self.panels_due = opts.panels_due or function() self:show_panels() end
    -- The serialized panels that each person was last shown, and the value of `changes`
    -- then (see Game:changed)
    self.shown, self.shown_at, self.changes = {}, {}, 0
    -- The menu that each person has open, by their ID (see Game:open_menu)
    self.menus = {}
    self.event_log = opts.event_log or events.in_memory()
    -- The messages that each person was shown, by their IDs, and whether people might see
    -- some of them differently now (see Game:refresh_chat)
    self.chat_shown, self.chat_stale = {}, false
    -- The database usually has the game's data as it was after the whole history (see
    -- game_info.lua). The game replays the whole history if other code made the data, or
    -- if the data has entries that the history doesn't have.
    local info = self.event_log.info
    if info:get("version") and info:get("format") ~= code_version.format then
        error(events.OLD_DATABASE, 0)
    end
    local head = math.tointeger(tonumber(info:get("head") or "")) or 0
    if opts.replay or info:get("version") ~= code_version.hash or head > #self.history then head = 0 end
    self:rebuild(trusted_entry(self.history, head))
    return self
end

-- The time to record for a new entry, in milliseconds since 1970. The entry's events have
-- this time, so a replay gives the rules the same times. The history's times never go
-- backward, even when the system's clock does.
function Game:now()
    local time = self.clock()
    if math.type(time) ~= "integer" then error("The game's clock has to give a whole number of milliseconds.") end
    local previous = self.last_time
    if previous and previous > time then return previous end
    return time
end

-- Note that the game has changed, so people's panels and the next timer might have changed
function Game:changed()
    self.changes = self.changes + 1
    self.panels_due()
    self.schedule_changed()
end

-- Make the game's sandbox from the game's database as it was after entry `from`, and then
-- replay the entries after `from` that are in effect (see effective). The game starts
-- over from the starting rules if `from` is 0, if a revert after `from` went back to
-- before it, or if the rules in the database don't run. All of this happens in one
-- transaction of the database.
function Game:rebuild(from)
    local _ <close> = self.event_log:savepoint()
    local indices = from > 0 and effective(self.history, #self.history, from)
    if indices then
        self.event_log:forget_after(from)
        local time = math.tointeger(self.history[from].time) or 0
        local ok, sandbox = pcall(Sandbox.new, self.event_log, time)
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
        self.sandbox = Sandbox.start(self.event_log, self.starting_rules)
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

-- Put the game back as it was after entry `to` of the history, like to undo a rule that
-- makes every proposal fail. A revert is the kernel's work, so broken rules can't stop it.
-- A revert is an entry of its own, so nothing is lost from the history, and a later
-- revert to an earlier entry undoes it. The game forgets the data and the messages of the
-- entries that the revert undoes (see Game:refresh_chat), and it tells everyone who has
-- come to the game about the revert in a notice.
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

-- The game handles an entry of the history, saves it, and sends people its messages. The
-- entry is a request or the alarm for timers that are due. `who` describes the entry in
-- the log, like "alice's request". The results are whether the entry was saved, whether
-- the sandbox handled the entry, and the answer or the problem. The game's work doesn't
-- count against the limits of a person's running code. The game sends each view that the
-- rules reply with to the optional reply(text, "view", view). The view format is {title,
-- parts} (see the effects in sandbox.lua).
function Game:handle_entry(entry, who, reply)
    return Limits.run_unlimited(function()
        local printed, notices, replies = Buffer.new(), {}, {}
        local recorded = {}
        entry.recorded = recorded
        local rule_count, before = self.sandbox:rule_count(), self.sandbox.event_count
        local effects = {
            -- If the rules fail, Sandbox:handle undoes everything here along with the
            -- rules' work. The table that `failed` returns survives, because
            -- Sandbox:handle carries it out of the transaction.
            failed=function() return {printed=printed:flush()} end,
            print=function(text) printed:write(text) end,
            notice=function(recipient, text) notices[#notices + 1] = {to=recipient, text=text} end,
            reply=function(view) replies[#replies + 1] = view end,
            send=ignore,
            try=function(prop) return trial(self.sandbox, prop, self.log) end,
        }
        local saved, sent, run_ok, result, output = pcall(self.commit, self, entry, function()
            local handled, answer, salvaged = self.sandbox:handle(entry, effects, #self.history + 1)
            if handled then
                for i, problem in ipairs(self.sandbox.handled_tries) do recorded[i] = problem end
                return nil, true, answer, printed:flush()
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
        -- If the titles changed, send the threads and titles before the messages, so the
        -- messages that mention titled things show the titles
        local titles = store.serialize(self:titles())
        if titles ~= self.titles_sent then
            self.titles_sent = titles
            self.threads_changed()
        end
        if run_ok then self:tell_new_messages(before) end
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

-- Tell the people who are online the messages after the event numbered `before`. If those
-- events might change what people see of older messages, the game works out the older
-- messages again later (see Game:show_panels).
function Game:tell_new_messages(before)
    local handles = self.sandbox:message_handles(before, false)
    if #handles > 0 then
        local ids = online_people(self)
        local seen = self:seen_by(ids, handles)
        for _, id in ipairs(ids) do
            local shown = self.chat_shown[id] or {}
            self.chat_shown[id] = shown
            for _, message in ipairs(seen[id]) do
                shown[message.id] = store.serialize(message)
                self.tell(id, message)
            end
        end
    end
    if self.sandbox:changed_what_people_see(before) then self.chat_stale = true end
end

-- Whether `value` is plain data of at most `max` bytes. The second result is the problem
-- otherwise.
local function sendable(value, max)
    local ok, text = pcall(store.serialize, value)
    if ok and #text <= max then return true end
    return false, ok and "it's too big" or text
end

-- The game handles a request from a thread, or from the general chat if `thread` is nil.
-- Returns whether the game handled the request, followed by the answer or the problem as
-- text. The rules' replies go to `reply` (see Game:handle_entry).
function Game:answer(person, request, thread, reply)
    local ok, why = sendable(request, MAX_REQUEST)
    if not ok then return false, "That request can't be sent: " .. why end
    -- Timers that are already due run first, so the history stays in chronological order
    self:run_due()
    local kind = type(request) == "table" and tostring(request.type) or type(request)
    -- The rules can read the messages that were posted before this request (see
    -- Sandbox:message_handles)
    local entry = {person=person, request=request, time=self:now(), thread=thread}
    local saved, run_ok, result = self:handle_entry(entry, person .. "'s \"" .. kind .. "\" request", reply)
    if not saved then return false, "The game couldn't save that, so it didn't happen." end
    if not run_ok and is_denial(result) then return false, short(result) end
    if not run_ok then return false, "The game had an error: " .. short(result) end
    ok, why = sendable(result, MAX_ANSWER)
    if result ~= nil and not ok then return false, "The game's answer can't be sent: " .. why end
    return true, result
end

-- When the next timer is due (see timers.lua), in milliseconds since 1970, or nil
-- if none is scheduled
function Game:next_due()
    local due = self.sandbox:next_due()
    if due and self.alarm_retry then return math.max(due, self.alarm_retry) end
    return due
end

-- If any timers are due, add an alarm entry that runs them to the history (see
-- Sandbox:handle). Game:answer and Game:set_profile call this function before they add
-- their own entries.
function Game:run_due()
    local due = self:next_due()
    if not due then return end
    local time = self:now()
    if due > time then return end
    self:handle_entry({alarm=true, time=time}, "the timers that were due")
    -- Timers that are still due, like after a failed alarm or a timer that schedules
    -- itself again at once, wait ALARM_RETRY milliseconds so they don't keep the server busy
    local still_due = self.sandbox:next_due()
    self.alarm_retry = still_due and still_due <= time and time + ALARM_RETRY or nil
end

-- Work out the panels of each person who is online, if the game has changed since the
-- person was last shown panels. Call panels_changed for each person whose panels changed
-- (see Game:panels), and menu_changed for each person whose open menu changed.
function Game:show_panels()
    local ids = online_people(self, function(id) return self.shown_at[id] ~= self.changes end)
    -- Working out people's recent messages again is slow, so the game does it only when an
    -- entry might have changed what people see of older messages (see
    -- Sandbox:changed_what_people_see)
    if self.chat_stale then
        self.chat_stale = false
        self:refresh_chat(self.online())
    end
    if #ids == 0 then return end
    local views = Limits.run_unlimited(function() return self.sandbox:view(ids, self:now()) end)
    for _, id in ipairs(ids) do
        local view = views[id]
        self.shown_at[id] = self.changes
        local ok, text = pcall(store.serialize, view)
        if ok and text ~= self.shown[id] then
            self.shown[id] = text
            self.panels_changed(id, view)
        end
        -- A menu is worked out again only if something that the menu read might have
        -- changed (see Sandbox:changed_since)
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
            local shown = store.serialize({sections, problem})
            if shown ~= open.shown then
                open.shown = shown
                self.menu_changed(id, open.request, sections, problem)
            end
        end
    end
end

-- The panels that a person sees now, in order, or {} for someone who hasn't come to the
-- game. The panel format is {name, parts}, or {name, error} if working out the panel
-- failed. `parts` is a list of tables like {text=...}, and it's empty for a hidden panel.
function Game:panels(person)
    if not self.sandbox:profile(person) then return {} end
    local view = Limits.run_unlimited(function() return self.sandbox:view({person}, self:now()) end)[person]
    local ok, text = pcall(store.serialize, view)
    if ok then self.shown[person], self.shown_at[person] = text, self.changes end
    return view
end

-- The code of each rule, in order of the rules' numbers. The list includes the rules that
-- aren't in force any more (see Sandbox:rule_in_force). A removal's code is "".
function Game:rules()
    return self.sandbox:rule_texts()
end

-- The groups of rules that came from the same proposal, or from the starting rules, in
-- order. Each group is {definer, time, rules}. `rules` lists the group's rules as
-- {number, version}. The second result has each rule's group number, by the rule's number.
function Game:enactment_groups()
    local list, numbers, versions = {}, {}, {}
    for number, rule in ipairs(self.sandbox.rules) do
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

-- Each rule, for the rules page, by number (see Sandbox.rules). The format is {versions,
-- in_force}. `versions` lists the rules that defined the same thing, in order, up to this
-- rule. The version format is {code, kind, enactment}. `kind` is "definition" or
-- "removal". `enactment` is the number of the version's enactment (see Game:enactments).
function Game:rule_list()
    local sandbox, list, history = self.sandbox, {}, {}
    local _, enactments = self:enactment_groups()
    for number, rule in ipairs(sandbox.rules) do
        local versions = {table.unpack(history[rule.key] or {})}
        versions[#versions + 1] = {code=rule.code or "", kind=rule.code and "definition" or "removal",
            enactment=enactments[number]}
        history[rule.key] = versions
        list[number] = {versions=versions, in_force=sandbox:rule_in_force(number)}
    end
    return list
end

-- Each enactment: the rules that one proposal defined, or the starting rules. The format
-- is {author, proposal, time, rules}. `author` is the proposer's ID, `proposal` is the
-- proposal's reference, and `time` is the enactment's time. Each of them is false for the
-- starting rules. `rules` lists the enactment's rules in order, as {number, version}.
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
    for i, rule in ipairs(rules) do links[i] = analysis.rule_links(self.sandbox, rule, i, definitions) end
    return links
end

-- The events that the rules declared, sorted by pattern. The format is {pattern, rule,
-- listeners}. `rule` is the declaring rule's number, or false. `listeners` lists the
-- event's listeners in order as {rule, label}. `label` is the listener's call, like
-- "check the outcome of $prop".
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

-- The panels that are in force now, as {name, code}. `code` is the panel's rule's code.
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

-- The rules and the information that the game works out from them, for showing people.
-- The format is {rules, enactments, links, events, commands, panels, actions,
-- rule_actions, clickables}. The fields come from the methods above and from
-- Sandbox:clickable_list. `commands` lists the actions that people can use and that rules
-- define as {pattern, rule}, like "vote yes on $prop" and its rule's number.
function Game:rule_info()
    return kept_until_rules_change(self, "rule_info_kept", function()
        local actions, commands = self:actions(), {}
        for _, action in ipairs(actions) do
            if action.rule then commands[#commands + 1] = {pattern=action.pattern, rule=action.rule} end
        end
        return {rules=self:rule_list(), enactments=self:enactments(), links=self:rule_links(), events=self:events(),
            commands=commands, panels=self:panel_definitions(), actions=actions, rule_actions=self:rule_actions(),
            clickables=self.sandbox:clickable_list()}
    end)
end

-- Each person's profile, like the person's username, by the person's ID (see
-- Sandbox:profiles)
function Game:profiles()
    return self.sandbox:profiles()
end

-- Set a person's profile, a table of text keyed by text, like {username=...}. The rules
-- can read the fields, like $person.username. A change to a profile is an entry of the
-- history.
function Game:set_profile(person, profile)
    local fields, copy = 0, {}
    for k, v in pairs(profile) do
        fields = fields + 1
        if type(k) ~= "string" or type(v) ~= "string" or #k > MAX_FIELD or #v > MAX_FIELD or fields > MAX_PROFILE then
            error("A person's profile has to be a few fields of text.", 0)
        end
        copy[k] = v
    end
    local current = self.sandbox:profile(person)
    if current and store.serialize(current) == store.serialize(copy) then return end
    self:run_due()
    local entry = {person=person, profile=copy, time=self:now()}
    local before = self.sandbox.event_count
    self:commit(entry, function() self.sandbox:handle(entry, nil, #self.history + 1) end)
    -- The listeners of ($person set their profile to $profile) can send messages
    self:tell_new_messages(before)
    self:changed()
end

-- The recipients' IDs and the message of some private table talk, or nil if the text
-- isn't private table talk. Private table talk starts with people separated by commas or
-- spaces, and then a colon, like '(Person "guest:alice"), (Person "guest:bob"): hi'.
-- "psst" can go before the people, and after "psst", braces can surround them. This
-- function doesn't parse the text as Nomsu, because Nomsu would change the message, like
-- "ok? (sure" to "ok? (sure)".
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

-- A person submits some text from a thread, or from the general chat if `thread` is nil.
-- The game reports back to the person with reply(text, kind, view). The kind is "input",
-- "error" or "view". `view` is non-nil only for a view that the rules reply with.
--
-- Code runs in a separate sandbox for the person (see PlayerSandbox.new). That sandbox
-- has only Nomsu without printing, (Person $id), and the request-sending actions that
-- (when $person says ...) rules define. The game handles each request as soon as the
-- code sends it, and the code gets the answer as plain data or fails with the problem.
-- The game first shows the code back to the person alone with reply(code, "input").
--
-- Text that isn't code (see PlayerSandbox:is_code), like "nice proposal!", is table talk.
-- The game handles table talk as a (say $message) request, or as a (psst $people
-- $message) request if the talk starts with recipients (see private_talk). Table talk
-- that replies to a message starts with the message's reference, like "(Message 42) hi",
-- before any recipients. Code doesn't reply to anything.
function Game:submit(person, code, reply, thread)
    if thread ~= nil and not self:has_thread(thread) then
        reply("There's no thread about " .. tostring(thread) .. ", so that wasn't sent.", "error")
        return
    end
    local function talk(request)
        local ok, problem = self:answer(person, request, thread, reply)
        if not ok then reply(problem, "error") end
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
        return talk({type=PRIVATE_CHAT, args={n=2, people, private}})
    end
    local sandbox = PlayerSandbox.new(self.sandbox)
    if not sandbox:is_code(code) then return talk({type=CHAT, args={n=1, said}}) end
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
