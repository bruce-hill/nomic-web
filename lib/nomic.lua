-- A game of Nomic, played with Nomsu: its history, and what happens when people come to
-- it, send it code, or put it back as it was (see STATE_MACHINES.md).
--
-- The rules run in the game's sandbox (see sandbox.lua), and code that's tried, like a
-- proposal, runs in a copy of it (see trial.lua).
--
-- The game has a persistent sandbox, which runs everything that happens in the game,
-- once. Code that a person submits runs in a sandbox of their own, which has none of the
-- game in it: only Nomsu, (print $text), (@ $name), (person with ID $id), and the actions that
-- (when $person says ...) rules define, which send requests. The game handles each
-- request with (handle $event) when it's sent, and the action returns what that returns
-- (as plain data), like a score. That is the only way to affect the game, or to learn
-- about it (other than its rules, which are public). What a person sends that isn't code
-- (see Sandbox:is_code), like "nice proposal!", is table talk, which the game handles as
-- a request to (say $message).
--
-- People leave a sandbox (in requests, answers and panels) as their text, which is plain
-- data, and come back in as the same people.
--
-- Replaying history has to give the same results every time, so everything that gets
-- replayed runs with limits that don't depend on how fast the server is.
local Sandbox = require("sandbox")
local checkpoint = require("checkpoint")
local trial = require("trial")
local analysis = require("rule_analysis")
local Limits = require("nomsu_limits")
local store = require("store")
local Buffer = require("buffer")

local MAX_REQUEST = 64 * 1024
local MAX_ANSWER = 64 * 1024  -- bytes of the answer to one request
local MAX_REQUESTS = 16       -- requests that one submission can send
local MAX_RECENT = 100        -- announcements shown to people when they connect
local MAX_MESSAGES = 64 * 1024 -- bytes of messages that handling one request can send
local CHAT = "say"            -- the type of request that table talk is sent as, like (say $message)
local PRIVATE_CHAT = "psst"   -- and private table talk, like (psst $people $message)
local MAX_PROFILE = 16        -- fields in a person's profile
local ALARM_RETRY = 60000     -- milliseconds that timers still due after an alarm wait
local MAX_FIELD = Sandbox.MAX_FIELD
local short, describe, mention = Sandbox.short, Sandbox.describe, Sandbox.mention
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

-- Longest a trial's process can take, in seconds of real time, before it's killed. Its
-- code stops itself after LIVE_LIMITS (1 second), so this is only for a process that's
-- stuck, and the whole server waits for it, so it's not much more than that.
Game.trial_timeout = 2

-- Try running some code in a copy of the game (see trial.lua), and return the problem with
-- it (or nil if there isn't one), and whether it's a mistake in the code to fix
function Game:trial(code)
    return trial(self.sandbox, code, self.trial_timeout, self.log)
end

-- The messages that an entry sent, in order, as a list of {to, text, from, private} (see
-- the effects in sandbox.lua). entry.said maps each recipient to a list of {text, from,
-- private} that was sent to them, where messages in a row from the same sender, and just
-- as private, are joined into one. (Some older games have private as who it was to.)
-- (Older games said only text from the game: to each recipient as text, or before that
-- to everyone, with entry.said as text, which is {to=nil, text}.)
local function messages(entry)
    if type(entry.said) == "string" then return {{text=entry.said}} end
    local recipients, list = {}, {}
    for to in pairs(entry.said or {}) do recipients[#recipients + 1] = to end
    table.sort(recipients)
    for _, to in ipairs(recipients) do
        local said = entry.said[to]
        if type(said) == "string" then said = {{text=said}} end
        for _, message in ipairs(said) do
            local private = message.private ~= nil and message.private ~= false or nil
            list[#list + 1] = {to=to, text=message.text, from=message.from, private=private}
        end
    end
    return list
end

-- The events that happened in a sandbox after the first `before`, to save with their
-- entry, as {sequence, time, stub, arguments}, with arguments as text
local function events_since(sandbox, before)
    local happened = {}
    for i = before + 1, #sandbox.log do
        local record = sandbox.log[i]
        happened[#happened + 1] = {sequence=record.sequence, time=record.time, stub=record.stub,
            arguments=checkpoint.save_arguments(sandbox, record)}
    end
    return happened
end

-- Do what an entry of the history does, with fn(), and then add it to the history and
-- save it, all in a transaction (see vendor/lua/CHANGES-FROM-LUA.md). If saving it fails
-- (like when the disk is full), the game is as it was, and the entry never happened, and
-- the error goes on. Saving it is the last thing done, so it's saved only if everything
-- else worked. Returns the messages that the entry sends (see Game:note), and then what
-- fn returns.
function Game:commit(entry, fn, reverting)
    return transaction(function()
        local sandbox = self.sandbox
        local before = #sandbox.log
        local results = table.pack(fn())
        local sent = self:note(entry)
        -- (after a revert, which entries are in effect, for record to mark their events)
        local in_effect = reverting and effective(self.history, #self.history) or nil
        self.record(entry, events_since(sandbox, before), in_effect)
        return sent, table.unpack(results, 1, results.n)
    end)
end


-- Add something that happened to what the game knows about (see Game:commit). Requests
-- can be any plain data, like a number, not just tables.
function Game:note(entry)
    table.insert(self.history, entry)
    self.last_time = math.tointeger(entry.time)
    local said = {}
    for _, message in ipairs(messages(entry)) do
        message.seq, message.time = #self.history, entry.time
        said[#said + 1] = message
        self.recent[#self.recent + 1] = message
        if #self.recent > MAX_RECENT then table.remove(self.recent, 1) end
    end
    return said
end

-- How many entries back from the end of the history to look for the recent messages, at
-- most, when the game starts
local RECENT_SEARCH = 1000

-- The last MAX_RECENT messages, from the end of the history
local function recent_messages(history)
    local found = {}
    for i = #history, math.max(1, #history - RECENT_SEARCH + 1), -1 do
        local entry = history[i]
        local list = messages(entry)
        for k = #list, 1, -1 do
            if #found >= MAX_RECENT then break end
            local message = list[k]
            message.seq, message.time = i, entry.time
            found[#found + 1] = message
        end
        if #found >= MAX_RECENT then break end
    end
    local recent = {}
    for k = #found, 1, -1 do recent[#recent + 1] = found[k] end
    return recent
end

-- opts:
--   entries: what happened in earlier sessions (the entries passed to record), as a list
--   history: instead of entries, something like a list of them, which reads each one
--            only when it's needed, with a length (see Storage:history)
--   tell: fn(recipient, message), called with each message that the game sends to a
--         person, as {to, text, from, private, seq, time}: from and private are as the
--         effects in sandbox.lua get them (private is true or nil), seq is its entry's
--         position in the history, and time is when that happened (in milliseconds
--         since 1970, see Game:now). The announcements in self.recent are the same,
--         with a recipient as `to`, or nil if they're for everyone.
--   record: fn(entry, events, in_effect), called with each new entry, which must be saved
--           to replay later, and the events that happened in it (see events_since), and
--           for a revert, the list of the entries in effect after it. It raises an error
--           if it can't save them, and then the entry didn't happen.
--   rules_changed: fn(rules), called with the list of rules when one is enacted
--   panels_changed: fn(person, panels), optional, called with what a person sees (see
--                   Game:panels) when it changes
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
--               `entries` (see checkpoint.lua), to start from instead of replaying them all
--   save_checkpoint: fn(entry, kept, rules, state), optional, which saves a checkpoint
--                    (see Game:checkpoint). Without it, none are made.
--   load_events: fn(entry), optional, which returns the events that are in effect, saved
--                with the entries up to `entry`, in order (see Storage:events_in_effect),
--                for restoring a checkpoint. Without it, checkpoints aren't used.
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
    self.recent = recent_messages(self.history)
    -- (the time of the last entry, kept so it isn't read from the database each time)
    local last = self.history[#self.history]
    self.last_time = last and math.tointeger(last.time)
    self.clock = opts.clock or system_clock
    self.tell, self.record, self.rules_changed = opts.tell, opts.record, opts.rules_changed
    self.panels_changed, self.log = opts.panels_changed or ignore, opts.log or ignore
    self.online = opts.online or function() return self.sandbox.viewers end
    self.panels_due = opts.panels_due or function() self:show_panels() end
    self.schedule_changed = opts.schedule_changed or ignore
    -- What each person was last shown, serialized, to tell when it changes, and how many
    -- times the game had changed by then (see Game:changed)
    self.shown, self.shown_at, self.changes = {}, {}, 0
    self.save_checkpoint, self.check_checkpoints = opts.save_checkpoint, opts.check_checkpoints
    self.load_checkpoint = opts.load_checkpoint or ignore
    self.load_events = opts.load_events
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
function Game:rebuild(from)
    local indices
    self.started_from = nil
    if from and from.entry <= #self.history then
        local after = effective(self.history, #self.history, from.entry)
        if after then
            local ok, sandbox = false, "there's no record of the events before it"
            if self.load_events then
                ok, sandbox = pcall(checkpoint.restore, from.rules, from.state, self.load_events(from.entry))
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
        self.sandbox = Sandbox.new()
        indices = effective(self.history, #self.history)
    end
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
    if self.check_checkpoints and self.load_events then
        local restored = checkpoint.restore(rules, state, self.load_events(entry))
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
-- The events of the entries that it undoes are marked as out of effect where they're
-- saved, and nothing is deleted, so a later revert can put them back. This is the
-- kernel's, not the rules', so broken rules can't stop it. It's an entry of its own, so
-- nothing is lost from the history, and a later revert to before this one undoes it.
-- What was announced since stays announced, and everyone who has come to the game is
-- told about it.
function Game:revert(person, to, reason)
    if math.type(to) ~= "integer" or to < 0 or to >= #self.history then
        error("The game can only be put back to an earlier entry of its history.", 0)
    end
    if reason ~= nil and (type(reason) ~= "string" or #reason > MAX_FIELD) then
        error("The reason for putting the game back has to be some text.", 0)
    end
    local text = mention(person) .. " put the game back as it was after entry " .. to
        .. (reason and ": " .. reason or ".")
    local said = {}
    for _, viewer in ipairs(self.sandbox.viewers) do said[viewer] = {{text=text}} end
    local entry = {person=person, revert_to=to, reason=reason, said=said, time=self:now()}
    local sent = self:commit(entry, ignore, true)
    self:rebuild(self.load_checkpoint(to))
    self:after_entry(true)
    for _, message in ipairs(sent) do self.tell(message.to, message) end
    self.rules_changed(self.sandbox.rules)
    self:changed()
end

-- The game handles an entry of the history (a request, or the alarm for timers that are
-- due), and saves it, and tells people what it said. `who` says whose it is, in the log,
-- like "alice's request". Returns whether it was saved, and then whether the sandbox
-- handled it, and its answer or the problem, and whether some code that the rules tried
-- enacting couldn't be compiled. If it wasn't saved, it didn't happen.
-- Handling it is the game's work, so if some person's code is running, it doesn't count
-- against that code's limits (and the game's sandbox gets its own).
function Game:handle_entry(entry, who)
    return Limits.run_unlimited(function()
        local printed, said, said_size = Buffer.new(), nil, 0
        local recorded, uncompiled = {}, false
        entry.recorded = recorded
        local rule_count = #self.sandbox.rules
        local effects = {
            -- If the rules fail, everything here is undone with what they did (see
            -- Sandbox:handle), except what this returns, which is made then
            failed=function() return {printed=printed:flush(), uncompiled=uncompiled} end,
            print=function(text) printed:write(text) end,
            message=function(recipient, text, from, private)
                private = private or nil
                said_size = said_size + #recipient + #text + #(from or "")
                if said_size > MAX_MESSAGES then return end
                said = said or {}
                said[recipient] = said[recipient] or {}
                local list = said[recipient]
                local last = list[#list]
                if last and last.from == from and last.private == private then
                    last.text = last.text .. "\n" .. text
                else
                    list[#list + 1] = {text=text, from=from, private=private}
                end
            end,
            send=ignore,
            try=function(code)
                local problem, problem_uncompiled = self:trial(code)
                uncompiled = uncompiled or problem_uncompiled
                return problem
            end,
        }
        local saved, sent, run_ok, result, output, uncompiled_now = pcall(self.commit, self, entry, function()
            local handled, answer, salvaged = self.sandbox:handle(entry, effects, #self.history + 1)
            if handled then
                entry.said = said
                for i, problem in ipairs(self.sandbox.handled_tries) do recorded[i] = problem end
                if #self.sandbox.handled_checks > 0 then entry.checked = self.sandbox.handled_checks end
                return true, answer, printed:flush(), uncompiled
            end
            -- An entry that the rules failed to handle did nothing, and replays skip it.
            -- It's still part of the history, which says everything that was asked.
            entry.failed, entry.recorded = true, nil
            salvaged = salvaged or {printed=""}
            return false, answer, salvaged.printed, salvaged.uncompiled or false
        end)
        if not saved then
            self.log("saving " .. who .. " failed, so it didn't happen: " .. tostring(sent))
            return false
        end
        for _, message in ipairs(sent) do self.tell(message.to, message) end
        if output ~= "" then self.log("the game printed, handling " .. who .. ": " .. output) end
        if #self.sandbox.rules ~= rule_count then self.rules_changed(self.sandbox.rules) end
        self:after_entry(#self.sandbox.rules ~= rule_count)
        self:changed()
        if not run_ok then self.log("the game failed to handle " .. who .. ": " .. describe(result)) end
        return true, run_ok, result, uncompiled_now
    end)
end

-- The game handles a request. Returns whether it did, and its answer or the problem
-- (as text), and whether some code that the rules tried enacting couldn't be compiled.
function Game:answer(person, request)
    local ok, request_text = pcall(store.serialize, request)
    if not ok or #request_text > MAX_REQUEST then
        return false, "That request can't be sent: " .. (ok and "it's too big" or request_text), false
    end
    -- Timers that are already due go first, so the history stays in order of time
    self:run_due()
    local kind = type(request) == "table" and tostring(request.type) or type(request)
    local entry = {person=person, request=request, time=self:now()}
    local saved, run_ok, result, uncompiled = self:handle_entry(entry, person .. "'s \"" .. kind .. "\" request")
    if not saved then return false, "The game couldn't save that, so it didn't happen.", false end
    if not run_ok then return false, "The game had an error: " .. short(result), uncompiled end
    if result ~= nil then
        local serialized_ok, serialized = pcall(store.serialize, result)
        if not serialized_ok or #serialized > MAX_ANSWER then
            local why = serialized_ok and "it's too big" or serialized
            return false, "The game's answer can't be sent: " .. why, uncompiled
        end
    end
    return true, result, uncompiled
end

-- When the next timer is due (see Sandbox:schedule), in milliseconds since 1970, or nil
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
    self:handle_entry({alarm=true, time=time}, "the timers that were due")
    -- Timers that are still due, because doing them failed or there were too many of them
    -- (like one that schedules itself again right away), wait before they're tried again,
    -- so they don't keep the server busy
    local still_due = self.sandbox:next_due()
    self.alarm_retry = still_due and still_due <= time and time + ALARM_RETRY or nil
end

-- Work out what the people who are online see, if the game has changed since they were
-- last shown it, and tell each one whose panels changed what they see now (see
-- Game:panels). Each panel was serialized when it was worked out, so the whole view can be
-- too.
function Game:show_panels()
    local joined, ids = self.sandbox.people.profiles, {}
    for _, id in ipairs(self.online()) do
        if joined[id] and self.shown_at[id] ~= self.changes then ids[#ids + 1] = id end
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
    end
end

-- What a person sees now: the panels, in order, as a list of {name, parts} (where parts
-- is a list of tables like {text=...}, and is empty if the panel is hidden), or
-- {name, error} if working out the panel failed. It's empty for someone who hasn't come
-- to the game. Panels can't change the game (see Sandbox:view).
function Game:panels(person)
    if not self.sandbox.people.profiles[person] then return {} end
    local views = Limits.run_unlimited(function() return self.sandbox:view({person}, self:now()) end)
    local view = views[person]
    local ok, text = pcall(store.serialize, view)
    if ok then self.shown[person], self.shown_at[person] = text, self.changes end
    return view
end

-- The rules in force, as a list of code, in the order they took effect
function Game:rules()
    return self.sandbox.rules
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

-- Where each rule has definitions that have been replaced since, as a list for each rule
-- (see analysis.replaced)
function Game:replaced()
    local replaced = {}
    for i, rule in ipairs(self.sandbox.rules) do replaced[i] = analysis.replaced(self.sandbox, rule, i) end
    return replaced
end

-- The actions that people can use (see analysis.actions)
function Game:actions()
    return analysis.actions(Sandbox.for_player(self.sandbox))
end

-- The actions that the rules can use, like ones in a proposal (see analysis.actions)
function Game:rule_actions()
    return analysis.actions(self.sandbox)
end

-- The rules and what's worked out from them, for showing people: {rules, links, replaced,
-- actions, rule_actions}, from the methods above. Working them out takes a while, so it's
-- only done again when the rules change (when one is enacted, or the game is put back).
function Game:rule_info()
    local sandbox, cached = self.sandbox, self.rule_info_cache
    if not (cached and cached.sandbox == sandbox and cached.count == #sandbox.rules) then
        cached = {sandbox=sandbox, count=#sandbox.rules, info={rules=self:rules(), links=self:rule_links(),
            replaced=self:replaced(), actions=self:actions(), rule_actions=self:rule_actions()}}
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
    self:commit(entry, function() self.sandbox:handle(entry, nil, #self.history + 1) end)
    self:after_entry(false)
    self:changed()
end

-- Who some private table talk is for, as a list of their names, and what it says, if it
-- starts with who it's for and a colon: @names, separated by commas or spaces, like
-- "@alice: hi" or "@alice, @bob: hi", which "psst" can go before, or "psst {@alice, @bob}: hi".
-- Nil if it doesn't. This isn't parsed as Nomsu, which would read what's after the colon
-- as code, and change it, like "ok? (sure" to "ok? (sure)".
local function private_talk(text)
    local who, said = string.match(text, "^psst%s*{([^}]*)}%s*:%s*(.*)$")
    if not who then
        local unprefixed = string.gsub(text, "^psst%s+", "", 1)
        who, said = string.match(unprefixed, "^(@[^:\n]*):%s*(.*)$")
    end
    if not who then return nil end
    local names = {}
    local rest = string.gsub(who, "@([%w_%-]+)", function(n) names[#names + 1] = n return "" end)
    if #names == 0 or not string.match(rest, "^[%s,]*$") then return nil end
    return names, said
end

-- Some table talk with each @name of a person as that person's text, so that it means
-- them even if they change their name. An @name that's part of a longer word, like in an
-- email address, isn't anyone.
function Game:pinned_talk(text)
    return (string.gsub(text, "()@([%w_%-]+)", function(at, name)
        if string.find(string.sub(text, at - 1, at - 1), "^[%w_%-]$") then return nil end
        local id = self.sandbox:id_named(name)
        return id and mention(id)
    end))
end

-- The game handles table talk, like Game:answer, and replies with the problem
function Game:talk(person, request, reply)
    local ok, problem, uncompiled = self:answer(person, request)
    if not ok then reply(problem, "error") end
    return uncompiled
end

-- A person submits some code, which runs in a sandbox of their own (see
-- Sandbox.for_player) and reports back to them with reply(text, kind). The game handles each
-- request that the code sends when it's sent, and the code gets the answer, or fails
-- with the problem. Returns whether the code, or code that the game tried enacting for
-- it (like a proposal), couldn't be compiled, so the person can fix it.
-- If what they submit isn't code (see Sandbox:is_code), it's table talk, which the game
-- handles like (say $message), so people don't have to quote what they say, and if it
-- starts with who it's for (see private_talk), like (psst $people $message). Code is shown
-- back to them first, with reply(code, "input"). Other people don't see it.
function Game:submit(person, code, reply)
    local said = string.match(code, "^%s*(.-)%s*$")
    local names, private = private_talk(said)
    if names then
        local people = {}
        for i, name in ipairs(names) do
            local id = self.sandbox:id_named(name)
            if not id then
                reply("@" .. name .. " isn't anyone here (or is more than one person), so that wasn't sent.", "error")
                return false
            end
            people[i] = mention(id)
        end
        return self:talk(person, {type=PRIVATE_CHAT, args={n=2, people, self:pinned_talk(private)}}, reply)
    end
    local sandbox = Sandbox.for_player(self.sandbox)
    if not sandbox:is_code(code) then
        return self:talk(person, {type=CHAT, args={n=1, self:pinned_talk(said)}}, reply)
    end
    reply(code, "input")
    local buf = Buffer.new()
    local requests, uncompiled = 0, false
    local ok, err = sandbox:run(code, {
        print=function(text) buf:write(text) end,
        send=function(request)
            if requests >= MAX_REQUESTS then error("That's too many requests at once.", 0) end
            requests = requests + 1
            local answered, result, request_uncompiled = self:answer(person, self.sandbox:plain(request))
            uncompiled = uncompiled or request_uncompiled
            if not answered then error(result, 0) end
            return self.sandbox:from_plain(result)
        end,
    })
    local output = buf:flush()
    if output ~= "" then reply(output, "result") end
    if not ok then
        self.log(person .. "'s code failed: " .. describe(err))
        local problem, problem_uncompiled = short(err)
        uncompiled = uncompiled or problem_uncompiled
        reply(problem, "error")
    end
    return uncompiled
end

return Game
