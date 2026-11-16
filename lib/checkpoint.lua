-- Checkpoints of the game's sandbox, so the server can start from one instead of replaying
-- the whole history (see I1 in STATE_MACHINES.md).
--
-- A checkpoint is two texts. Its rules are the code of every rule, in order, including the
-- starting rules (so editing rules/*.nom doesn't change a game that's going on), as it was
-- run, and as people see it. Its state is everything else that the rules can't make
-- again, saved with store.serialize_state:
--   entry: the number of the last entry of the history that it includes
--   time: that entry's time
--   data: the game's data ($game, and the other variables that rules made), by name
--   profiles: what the game knows about each person, by ID
--   event_count: how many events have happened
-- The record of every event that happened (see events.lua) isn't in a checkpoint. It's
-- saved with each event's entry (see storage.lua), and given to checkpoint.restore.
--   timers: the timers that are scheduled, and timer_count, how many have been (see
--           Sandbox:schedule)
--   random: the state of Nomsu's random number generator
-- Restoring one makes a sandbox by running its rules, which defines everything again
-- (I11), and then puts back its state, over whatever running the rules did.
local Sandbox = require("sandbox")
local store = require("store")
local Text = require("text")

local checkpoint = {}

-- A short hash of some text (FNV-1a, 64 bits), as hexadecimal, to tell versions apart
local function hash(text)
    local h = -3750763034362895579  -- 14695981039346656037, as a signed integer
    for i = 1, #text do
        h = (h ~ string.byte(text, i)) * 1099511628211
    end
    return string.format("%016x", h)
end

-- What a checkpoint depends on, other than itself: the kernel, the code that makes
-- and restores checkpoints and what's in them (this file, sandbox.lua, events.lua and
-- store.lua), and the versions of Nomsu and Lua. A checkpoint made with another version
-- isn't used, and the game replays its history instead. FORMAT is changed by hand when
-- what a checkpoint holds changes in a way the code's text doesn't show.
local FORMAT = 2
local HERE = string.match(debug.getinfo(1, "S").source, "^@(.*/)") or "./"
local function read(name)
    local f = assert(io.open(HERE .. name, "rb"))
    local text = f:read("a")
    f:close()
    return text
end
do
    local parts = {"format " .. FORMAT, Sandbox.KERNEL, table.concat(require("nomsu_version"), "."), _VERSION}
    for _, name in ipairs({"checkpoint.lua", "sandbox.lua", "events.lua", "store.lua"}) do
        parts[#parts + 1] = read(name)
    end
    checkpoint.VERSION = hash(table.concat(parts, "\0"))
end

-- The variables that rules made, which hold data (rather than functions)
local function data_of(sandbox)
    local data = {}
    for name, value in next, sandbox.nomsu.environment.RUNTIME_ENV do
        if not sandbox.kernel_globals[name] and type(value) ~= "function" then data[name] = value end
    end
    return data
end

-- The state of Nomsu's random number generator, as the six numbers it keeps, which are
-- the upvalues of its 'state' function (see nomsu_random.lua)
local function random_state(sandbox)
    return {sandbox.nomsu.environment.RANDOM.state()}
end
local function set_random_state(sandbox, numbers)
    local state = sandbox.nomsu.environment.RANDOM.state
    for i = 1, 6 do
        local name = debug.getupvalue(state, i)
        if not name then error("Nomsu's random number generator isn't as a checkpoint expects", 0) end
        debug.setupvalue(state, i, numbers[i])
    end
end

-- A checkpoint of a sandbox, after entry number `entry`, which happened at `time`: its
-- rules and its state, as two texts
function checkpoint.capture(sandbox, entry, time)
    local ids = sandbox.people.ids
    local state = {entry=entry, time=time, data=data_of(sandbox), profiles=sandbox.people.profiles,
        event_count=sandbox.event_count, timers=sandbox.timers, timer_count=sandbox.timer_count,
        random=random_state(sandbox)}
    return store.serialize({code=sandbox.code, shown=sandbox.rules, time=time}),
        store.serialize_state(state, function(v) return ids[v] end)
end

-- The text of an event's arguments, as it's saved with its entry (see events_since in
-- nomic.lua), and the arguments again, as a list with n
function checkpoint.save_arguments(sandbox, record)
    local ids = sandbox.people.ids
    return store.serialize_state({n=record.n, table.unpack(record, 1, record.n)}, function(v) return ids[v] end)
end
local function load_arguments(sandbox, text)
    return store.deserialize_state(text, function(id) return sandbox:person(id) end)
end

-- A sandbox made from a checkpoint, and the number of the last entry that it includes.
-- `events` are the events that are in effect up to that entry, as they're saved (see
-- Storage:events_in_effect), in order. Rules that fail as they run again are listed in
-- sandbox.problems.
function checkpoint.restore(rules_text, state_text, events)
    local rules = store.deserialize(rules_text)
    -- (the rules run first, at the checkpoint's time, and the state is read after, with
    -- the sandbox's people)
    local sandbox = Sandbox.new(rules.code, rules.time)
    sandbox.rules = rules.shown
    local state = store.deserialize_state(state_text, function(id) return sandbox:person(id) end)
    local runtime = sandbox.nomsu.environment.RUNTIME_ENV
    for name in next, data_of(sandbox) do
        if state.data[name] == nil then runtime[name] = nil end
    end
    for name, value in next, state.data do runtime[name] = value end
    sandbox.people.profiles = state.profiles
    sandbox.viewers = {}
    for id in next, state.profiles do sandbox.viewers[#sandbox.viewers + 1] = id end
    table.sort(sandbox.viewers)
    sandbox.log, sandbox.event_count = {}, state.event_count
    for stub in next, sandbox.occurrences do sandbox.occurrences[stub] = {} end
    for _, saved in ipairs(events or {}) do
        local record = load_arguments(sandbox, saved.arguments)
        record.sequence, record.time, record.entry, record.stub = saved.sequence, saved.time, saved.entry, saved.stub
        sandbox.log[#sandbox.log + 1] = record
        local occurrences = sandbox.occurrences[record.stub] or {}
        sandbox.occurrences[record.stub] = occurrences
        occurrences[#occurrences + 1] = record
    end
    sandbox.timers, sandbox.timer_count = state.timers, state.timer_count
    set_random_state(sandbox, state.random)
    return sandbox, state.entry
end

-- Where the code of everything that a sandbox defines came from, by what it is, like
-- "action wave" or "panel 1 Scoreboard", so that two sandboxes that define the same things
-- with the same code agree. Nomsu names each function's source like
-- "@<anonymous file #12>[280:349]": the place in the code that it ran (a rule), with a
-- number that counts in each process, which is left out. (Compiled code can't be compared
-- instead: Nomsu sometimes compiles the same rule to different bytecode.)
local function definitions(sandbox)
    local defined = {}
    local function add(what, fn)
        if type(fn) ~= "function" then return end
        local info = debug.getinfo(fn, "Su")
        defined[what] = string.gsub(info.source, "<anonymous file #%d+>", "<anonymous file>")
            .. " " .. info.linedefined .. "-" .. info.lastlinedefined .. " " .. info.nparams .. " " .. info.nups
    end
    for name, value in next, sandbox.nomsu.environment.RUNTIME_ENV do
        add("action " .. Text.from_lua_id(name), value)
    end
    for i, panel in ipairs(sandbox.panels) do add("panel " .. i .. " " .. panel.name, panel.fn) end
    for stub, listeners in next, sandbox.events do
        defined["event " .. stub] = "declared"
        for i, listener in ipairs(listeners) do
            add("after " .. stub .. " " .. i .. " " .. listener.name, listener.fn)
        end
    end
    for kind, handler in next, sandbox.handlers do add("handler " .. kind, handler) end
    for stub, fn in next, sandbox.player_actions do add("player action " .. stub, fn) end
    return defined
end

-- Nil if running a sandbox's rules again defines the same things that it has now, or else
-- what differs, as text (see I8 in STATE_MACHINES.md). A rule that chooses what to define from
-- the game's data, or that fails without it, could define something else when the
-- server starts again from a checkpoint, which runs the rules from the start.
function checkpoint.restart_problem(sandbox, time)
    local rules, state = checkpoint.capture(sandbox, 0, time)
    local restored = checkpoint.restore(rules, state)
    if #restored.problems > 0 then return restored.problems[1] end
    local a, b = definitions(sandbox), definitions(restored)
    for what, code in next, a do
        if b[what] ~= code then return what .. " wouldn't be defined the same way" end
    end
    for what in next, b do
        if a[what] == nil then return what .. " would be defined, but isn't now" end
    end
    return nil
end

-- Nil if a sandbox restored from a checkpoint is like the sandbox it was made from, or
-- else the first difference that's found, as text: its rules failing as they run again,
-- its state (which is compared as the text of a checkpoint of each), or what it defines
function checkpoint.difference(live, restored, entry, time)
    if #restored.problems > 0 then return "a rule failed as it ran again: " .. restored.problems[1] end
    local live_rules, live_state = checkpoint.capture(live, entry, time)
    local rules, state = checkpoint.capture(restored, entry, time)
    if rules ~= live_rules then return "the rules differ" end
    if #live.log ~= #restored.log then
        return "the record of events differs: " .. #live.log .. " events, and " .. #restored.log .. " restored"
    end
    for i, record in ipairs(live.log) do
        local other = restored.log[i]
        if checkpoint.save_arguments(live, record) ~= checkpoint.save_arguments(restored, other)
                or record.stub ~= other.stub or record.sequence ~= other.sequence or record.time ~= other.time
                or record.entry ~= other.entry then
            return "the record of event " .. i .. " (" .. record.stub .. ") differs"
        end
    end
    if state ~= live_state then
        local a, b = live_state, state
        local i = 1
        while string.sub(a, i, i) == string.sub(b, i, i) do i = i + 1 end
        local line_start = i
        while line_start > 1 and string.sub(a, line_start - 1, line_start - 1) ~= "\n" do
            line_start = line_start - 1
        end
        return "the state differs, at: " .. string.match(string.sub(a, line_start), "^[^\n]*")
            .. " (restored: " .. string.match(string.sub(b, line_start), "^[^\n]*") .. ")"
    end
    local a, b = definitions(live), definitions(restored)
    for what, code in next, a do
        if b[what] ~= code then return what .. " is defined differently" end
    end
    for what in next, b do
        if a[what] == nil then return what .. " is defined only in the restored sandbox" end
    end
    return nil
end

return checkpoint
