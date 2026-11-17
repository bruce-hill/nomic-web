-- Checks that the game is saved in its database, and that an entry that can't be saved
-- never happened
package.path = "lib/?.lua;" .. package.path
local Storage = require("storage")
local Game = require("nomic")

local failures = 0
local function expect(cond, what)
    if not cond then
        failures = failures + 1
        print("FAIL " .. what)
    end
end

-- The events saved with each entry, as {entry, sequence, time, stub, arguments,
-- in_effect} (with arguments as text), in order
local function saved_events(storage)
    local list = {}
    for entry, sequence, time, stub, arguments, in_effect in storage.db:urows(
            "SELECT entry, sequence, time, stub, arguments, in_effect FROM events ORDER BY entry, n") do
        list[#list + 1] = {entry=entry, sequence=sequence, time=time, stub=stub, arguments=arguments,
            in_effect=in_effect == 1}
    end
    return list
end

local dir = os.tmpname()
os.remove(dir)
local path = dir .. ".db"
local function clean()
    for _, suffix in ipairs({"", "-wal", "-shm"}) do os.remove(path .. suffix) end
end
clean()

-- Entries come back in order, exactly
local storage = Storage.open(path)
local entries = storage:history()
expect(#entries == 0, "a new database has no entries")
storage:append(1, {person="alice", profile={username="alice"}, time=1000})
storage:append(2, {person="alice", request={type="say", args={n=1, "hi\n\0 there"}}, time=1001, failed=true},
    {{sequence=1, time=1001, stub="1 joined the game", arguments="return 1"},
     {sequence=2, time=1001, stub="1 said 2", arguments="return 2"}})
local ok, err = pcall(storage.append, storage, 2, {time=1002})
expect(not ok and string.find(err, "Saving entry 2 failed", 1, true), "an entry can't be saved twice")
storage:close()
storage = Storage.open(path)
entries = storage:history()
expect(#entries == 2 and entries[1].profile.username == "alice" and entries[2].request.args[1] == "hi\n\0 there"
    and entries[2].failed == true and entries[2].time == 1001, "entries come back in order, exactly")
local saved = saved_events(storage)
expect(#saved == 2 and saved[1].entry == 2 and saved[1].stub == "1 joined the game" and saved[2].sequence == 2
    and saved[2].arguments == "return 2", "an entry's events are saved with it")
-- If an entry's events can't be saved, the entry isn't either
ok = pcall(storage.append, storage, 3, {time=1002},
    {{sequence=3, time=1002, stub="x", arguments="1"}, {sequence=4, time=1002, stub="x", arguments=nil}})
storage:close()
storage = Storage.open(path)
entries = storage:history()
expect(not ok and #entries == 2 and #saved_events(storage) == 2, "an entry is saved with all its events or not at all")
storage:close()

-- Checkpoints: the newest of a version is found, and those that aren't kept are thinned
storage = Storage.open(path)
expect(storage:latest_checkpoint("v1") == nil, "there are no checkpoints at first")
storage:save_checkpoint(1, "v1", true, "rules 1", "state 1")
for entry = 2, 7 do storage:save_checkpoint(entry, "v1", false, "rules " .. entry, "state " .. entry) end
storage:save_checkpoint(8, "v2", false, "rules 8", "state 8")
local latest = storage:latest_checkpoint("v1")
expect(latest.entry == 7 and latest.rules == "rules 7" and latest.state == "state 7",
    "the newest checkpoint of a version is found")
expect(storage:latest_checkpoint("v2").entry == 8 and storage:latest_checkpoint("v3") == nil,
    "checkpoints of other versions aren't used")
local kept = {}
for entry in storage.db:urows("SELECT entry FROM checkpoints ORDER BY entry") do kept[#kept + 1] = entry end
expect(table.concat(kept, " ") == "1 6 7 8", "only the newest few that aren't kept for good are kept ("
    .. table.concat(kept, " ") .. ")")
storage:save_checkpoint(1, "v1", false, "rules 1", "state 1")
for entry = 9, 12 do storage:save_checkpoint(entry, "v2", false, "rules " .. entry, "state " .. entry) end
local first_kept
for row in storage.db:urows("SELECT kept FROM checkpoints WHERE entry = 1") do first_kept = row end
expect(first_kept == 1, "a checkpoint that's kept for good stays kept when it's saved again")
storage:close()

-- A game that's saved replays as it was
clean()
local function ignore() end
local function new_game(from, record)
    return Game.new({entries=from, tell=ignore, rules_changed=ignore, record=record})
end
storage = Storage.open(path)
local game
game = new_game(nil, function(entry, happened) storage:append(#game.history, entry, happened) end)
for _, name in ipairs({"alice", "bob"}) do
    game:set_profile(name, {username=name})
    game:answer(name, {type="join the game", args={n=0}})
end
game:submit("alice", 'say "hello"', ignore)
storage:close()
storage = Storage.open(path)
entries = storage:history()
local replayed = new_game(entries, ignore)
expect(#entries == #game.history and #replayed.history == #game.history
    and #replayed.sandbox.viewers == 2, "a saved game replays as it was")
local rows = saved_events(storage)
expect(#rows == #game.sandbox.log and #rows > 0 and rows[#rows].stub == game.sandbox.log[#rows].stub
    and rows[1].entry == game.sandbox.log[1].entry, "the game's events are saved with their entries")

-- A revert marks the events of the entries it undoes as out of effect, without deleting
-- them, and a later revert can put them back
local in_effect, newest = {}, 0
for _, row in ipairs(saved_events(storage)) do
    in_effect[row.entry] = row.in_effect
    newest = math.max(newest, row.entry)
end
local last = #game.history
storage:append(last + 1, {person="alice", revert_to=2, time=5000}, {}, {1, 2})
local marked = {}
for _, row in ipairs(saved_events(storage)) do marked[row.entry] = row.in_effect end
expect(in_effect[newest] and newest > 2 and marked[2] == true and marked[newest] == false
    and #saved_events(storage) == #rows,
    "a revert marks what it undid as out of effect, and deletes nothing")
local all = {}
for i = 1, last + 1 do all[i] = i end
storage:append(last + 2, {person="alice", revert_to=last, time=5001}, {}, all)
marked = {}
for _, row in ipairs(saved_events(storage)) do marked[row.entry] = row.in_effect end
expect(marked[newest] == true, "a later revert puts them back in effect")
local upto = storage:events_in_effect(2)
expect(#upto > 0 and upto[#upto].entry <= 2 and upto[1].arguments ~= nil,
    "the events in effect up to an entry can be read, to restore a checkpoint")
game.history[#game.history + 1] = {person="alice", revert_to=2, time=5000}
game.history[#game.history + 1] = {person="alice", revert_to=last, time=5001}

-- A game that starts from a checkpoint reads only the entries after it, and enough of
-- the last ones for the recent messages, not its whole history
do
    local long_path = path .. "-long"
    local long = Storage.open(long_path)
    local checkpoint = require("checkpoint")
    local function options(extra)
        local opts = {tell=ignore, rules_changed=ignore, history=long:history(),
            record=function(entry, happened, now_in_effect)
                long:append(#long:history(), entry, happened, now_in_effect)
            end,
            save_checkpoint=function(entry, keep, rules, state)
                long:save_checkpoint(entry, checkpoint.VERSION, keep, rules, state)
            end,
            load_events=function(entry) return long:events_in_effect(entry) end}
        for k, v in pairs(extra or {}) do opts[k] = v end
        return opts
    end
    local hour = 0
    local playing = Game.new(options({clock=function() hour = hour + 3600000 return hour end}))
    for _, name in ipairs({"alice", "bob"}) do
        playing:set_profile(name, {username=name})
        playing:answer(name, {type="join the game", args={n=0}})
    end
    for i = 1, 300 do playing:submit(i % 2 == 0 and "alice" or "bob", 'say "message ' .. i .. '"', ignore) end
    playing:checkpoint(false)
    local entries_then = #playing.history
    long:close()
    long = Storage.open(long_path)
    local reads = 0
    local read = long.entry
    long.entry = function(...)
        reads = reads + 1
        return read(...)
    end
    local restarted = Game.new(options({checkpoint=long:latest_checkpoint(checkpoint.VERSION)}))
    expect(restarted.started_from == entries_then and #restarted.history == entries_then,
        "a game starts from its checkpoint, with its whole history there to read")
    expect(reads > 0 and reads < entries_then / 2, "only some entries are read when it starts (" .. reads
        .. " of " .. entries_then .. ")")
    expect(#restarted.recent == 100 and string.find(restarted.recent[100].text, "message 300", 1, true),
        "the recent messages are the last ones")
    restarted:submit("alice", 'say "after"', ignore)
    expect(#restarted.history == entries_then + 1 and long:entry(entries_then + 1).request ~= nil,
        "the game goes on, and saves what's next")
    long:close()
    for _, suffix in ipairs({"", "-wal", "-shm"}) do os.remove(long_path .. suffix) end
end

-- If saving an entry fails (like when the disk is full), the entry never happened
local before = #game.history
local saving = true
local fragile = new_game(game.history, function(entry)
    if not saving then error("disk full", 0) end
    storage:append(#game.history + 1, entry)
end)
saving = false
local answered, problem = fragile:answer("bob", {type="join the game", args={n=0}})
expect(not answered and string.find(problem, "couldn't save that", 1, true), "the person is told it wasn't saved")
expect(#fragile.history == before, "an entry that can't be saved isn't in the history")
ok, err = pcall(fragile.set_profile, fragile, "carol", {username="carol"})
expect(not ok and err == "disk full" and fragile.sandbox.people.profiles.carol == nil
    and #fragile.sandbox.viewers == 2, "a profile that can't be saved doesn't change the game")
fragile:submit("alice", 'say "lost"', ignore)
expect(#fragile.history == before, "table talk that can't be saved isn't in the history")
saving = true
fragile:set_profile("carol", {username="carol"})
expect(#fragile.history == before + 1 and fragile.sandbox.people.profiles.carol ~= nil,
    "the game carries on once it can save again")
storage:close()

clean()
if failures > 0 then
    print(failures .. " storage test(s) failed")
    os.exit(1)
end
print("storage: ok")
