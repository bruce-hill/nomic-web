-- Checkpoints of the game's sandbox. The server can start from a checkpoint instead of
-- replaying the whole history (see I1 in STATE_MACHINES.md).
--
-- A checkpoint is two texts: the checkpoint's rules and the checkpoint's state. The rules
-- text has the code of every rule in order, including the starting rules. So editing
-- rules/*.nom doesn't change a game that's going on. The rules text has each rule's code
-- as it was run, and as people see it. The rules text also has the last
-- message that each rule could read when it was enacted. When a rule runs again,
-- it reads messages up to that one. The rules text also has the mandates that
-- each rule holds (see Sandbox:enact). Restoring a checkpoint doesn't work out the
-- mandates again. The state text has everything else that the rules can't make again,
-- saved with store.serialize_state:
--   entry: the number of the last entry of the history that the checkpoint includes
--   time: the time of that entry
--   threads, proposals: the threads and the proposals (see Sandbox.new)
--   profiles: each person's profile, by the person's ID
--   event_count: the number of events that have happened
--   timers: the timers that are scheduled (see timers.lua)
--   timer_count: the number of timers that have been scheduled
--   random: the state of Nomsu's random number generator
-- The record of every event that happened (see events.lua) isn't in a checkpoint. The
-- record is kept in the game's database, and the restored sandbox shares it.
-- Restoring a checkpoint makes a sandbox by running the checkpoint's rules. Running the
-- rules defines everything again (I11). Then the restore puts back the checkpoint's state
-- over the results of running the rules.
local Sandbox = require("sandbox")
local store = require("store")

local checkpoint = {}

-- A short hash of some text (FNV-1a, 64 bits), as hexadecimal, to tell versions apart
local function hash(text)
    local h = -3750763034362895579  -- 14695981039346656037, as a signed integer
    for i = 1, #text do
        h = (h ~ string.byte(text, i)) * 1099511628211
    end
    return string.format("%016x", h)
end

-- The version of the things that a checkpoint depends on, other than the checkpoint
-- itself. A checkpoint depends on the kernel and on the versions of Nomsu and Lua. A
-- checkpoint also depends on the files with the code that makes and restores checkpoints
-- and the code of the things in checkpoints: this file, sandbox.lua, kernel_syntax.lua,
-- views.lua, timers.lua, events.lua and store.lua. The game doesn't use a checkpoint that
-- was made with another version. The game replays the history instead. Change FORMAT by
-- hand when a checkpoint's contents change in a way that the code's text doesn't show.
local FORMAT = 5
local HERE = string.match(debug.getinfo(1, "S").source, "^@(.*/)") or "./"
local function read(name)
    local f = assert(io.open(HERE .. name, "rb"))
    local text = f:read("a")
    f:close()
    return text
end
do
    local parts = {"format " .. FORMAT, Sandbox.KERNEL, table.concat(require("nomsu_version"), "."), _VERSION}
    local files = {"checkpoint.lua", "sandbox.lua", "kernel_syntax.lua", "views.lua", "timers.lua", "events.lua",
        "store.lua"}
    for _, name in ipairs(files) do
        parts[#parts + 1] = read(name)
    end
    checkpoint.VERSION = hash(table.concat(parts, "\0"))
end

-- The state of Nomsu's random number generator as six numbers. The numbers are the
-- upvalues of the generator's 'state' function (see nomsu_random.lua).
local function random_state(sandbox)
    return {sandbox.nomsu.environment.RANDOM.state()}
end
local function set_random_state(sandbox, numbers)
    local state = sandbox.nomsu.environment.RANDOM.state
    for i = 1, 6 do
        local name = debug.getupvalue(state, i)
        if not name then
            error("Nomsu's random number generator doesn't have the state that a checkpoint expects.", 0)
        end
        debug.setupvalue(state, i, numbers[i])
    end
end

-- A checkpoint of a sandbox after entry number `entry`. `time` is the entry's time.
-- Returns the checkpoint's rules and state as two texts.
function checkpoint.capture(sandbox, entry, time)
    local ids = sandbox.people.ids
    local state = {entry=entry, time=time, threads=sandbox.threads, proposals=sandbox.proposals,
        profiles=sandbox.people.profiles, event_count=sandbox.event_count, timers=sandbox.timers,
        timer_count=sandbox.timer_count, random=random_state(sandbox)}
    return store.serialize({code=sandbox.code, shown=sandbox.rules, starting=sandbox.starting,
        authors=sandbox.authors, last_messages=sandbox.last_messages, held=sandbox.held, time=time}),
        store.serialize_state(state, function(v) return ids[v] end)
end

-- A sandbox made from a checkpoint, and the number of the last entry that the checkpoint
-- includes. The sandbox records events in `event_log` (see events.lua). `event_log` has
-- to have the events up to the checkpoint. The sandbox finds the messages that rules read
-- with find_message (see Sandbox:message). sandbox.problems lists the rules that fail
-- when they run again.
function checkpoint.restore(rules_text, state_text, event_log, find_message)
    local rules = store.deserialize(rules_text)
    -- (The rules run first, at the checkpoint's time. The state is read afterward, with
    -- the sandbox's people.)
    local sandbox = Sandbox.new(rules.code, rules.time, event_log, rules.last_messages, find_message)
    sandbox.rules, sandbox.authors, sandbox.starting = rules.shown, rules.authors, rules.starting
    sandbox.held = rules.held or {}
    local state = store.deserialize_state(state_text, function(id) return sandbox:person(id) end)
    sandbox.threads, sandbox.proposals = state.threads, state.proposals
    sandbox.people.profiles = state.profiles
    sandbox.viewers = {}
    for id in next, state.profiles do sandbox.viewers[#sandbox.viewers + 1] = id end
    table.sort(sandbox.viewers)
    sandbox.event_count = state.event_count
    sandbox.timers, sandbox.timer_count = state.timers, state.timer_count
    set_random_state(sandbox, state.random)
    return sandbox, state.entry
end

-- Nil if running a sandbox's rules again defines the same things that the sandbox has
-- now. Otherwise, the difference as text (see I8 in STATE_MACHINES.md). A rule might
-- choose the rule's definitions based on the game's data, or a rule might fail without
-- the game's data. Such a rule could define something else when the server starts again
-- from a checkpoint, because restoring a checkpoint runs the rules from the start.
function checkpoint.restart_problem(sandbox, time)
    local rules, state = checkpoint.capture(sandbox, 0, time)
    local restored = checkpoint.restore(rules, state, sandbox.event_log, sandbox.find_message)
    if #restored.problems > 0 then return restored.problems[1] end
    local a, b = sandbox:definitions(), restored:definitions()
    for what, code in next, a do
        if b[what] ~= code then return what .. " wouldn't be defined the same way" end
    end
    for what in next, b do
        if a[what] == nil then return what .. " would be defined, but isn't now" end
    end
    return nil
end

-- Nil if a sandbox restored from a checkpoint is like the sandbox that the checkpoint was
-- made from. Otherwise, the first difference as text. A difference can be a rule that
-- fails when the rule runs again, or a difference in the rules, the state or the
-- definitions. This function compares the states by comparing the text of a checkpoint
-- of each sandbox.
function checkpoint.difference(live, restored, entry, time)
    if #restored.problems > 0 then return "a rule failed as it ran again: " .. restored.problems[1] end
    local live_rules, live_state = checkpoint.capture(live, entry, time)
    local rules, state = checkpoint.capture(restored, entry, time)
    if rules ~= live_rules then return "the rules differ" end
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
    local a, b = live:definitions(), restored:definitions()
    for what, code in next, a do
        if b[what] ~= code then return what .. " is defined differently" end
    end
    for what in next, b do
        if a[what] == nil then return what .. " is defined only in the restored sandbox" end
    end
    return nil
end

return checkpoint
