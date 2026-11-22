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

-- The events that are saved, as {sequence, time, stub}, in order
local function saved_events(storage)
    local list = {}
    for sequence, time, stub in storage.db:urows("SELECT sequence, time, stubs.stub FROM events "
            .. "JOIN stubs ON stubs.id = events.stub ORDER BY sequence") do
        list[#list + 1] = {sequence=sequence, time=time, stub=stub}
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
storage:append(2, {person="alice", request={type="say", args={n=1, "hi\n\0 there"}}, time=1001, failed=true})
local ok, err = pcall(storage.append, storage, 2, {time=1002})
expect(not ok and string.find(err, "UNIQUE constraint failed", 1, true), "an entry can't be saved twice")
storage:close()
storage = Storage.open(path)
entries = storage:history()
expect(#entries == 2 and entries[1].profile.username == "alice" and entries[2].request.args[1] == "hi\n\0 there"
    and entries[2].failed == true and entries[2].time == 1001, "entries come back in order, exactly")
storage:close()

clean()

-- The newest checkpoint of each version is found. Old checkpoints that aren't kept for good
-- are thinned out.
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
expect(table.concat(kept, " ") == "1 6 7 8",
    "of the checkpoints that aren't kept for good, only the newest few remain (" .. table.concat(kept, " ") .. ")")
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
game = Game.new({tell=ignore, rules_changed=ignore, event_log=storage.events,
    chat=storage.chat, record=function(entry) storage:append(#game.history, entry) end})
for _, name in ipairs({"alice", "bob"}) do game:set_profile(name, {username=name}) end
game:submit("bob", 'say "hi"', ignore)
game:answer("alice", {type="propose", args={n=1, "do nothing"}})
game:submit("alice", 'say "hello"', ignore)
storage:close()
storage = Storage.open(path)
entries = storage:history()
local replayed = new_game(entries, ignore)
expect(#entries == #game.history and #replayed.history == #game.history
    and #replayed.sandbox.viewers == 2, "a saved game replays as it was")
local rows = saved_events(storage)
expect(#rows == 6 and game.sandbox.event_count == 6 and rows[1].time == entries[3].time
    and rows[2].time == entries[4].time and rows[6].time == entries[4].time and rows[6].stub == "1 voted 2 on",
    "the game's events are saved with their entries")

-- A revert forgets the events of the entries that the revert undoes. A later revert that
-- puts those entries back records their events again.
storage:close()
storage = Storage.open(path)
local last = #storage:history()
local told_undone
game = Game.new({history=storage:history(), tell=ignore, rules_changed=ignore, event_log=storage.events,
    chat=storage.chat, record=function(entry) storage:append(#game.history, entry) end,
    undone=function(spans) told_undone = spans end})
game:revert("alice", 2, "test")
local function spans_text(spans)
    local list = {}
    for _, span in ipairs(spans) do list[#list + 1] = span[1] .. "-" .. span[2] end
    return table.concat(list, " ")
end
local first_revert = #game.history
expect(spans_text(storage.chat:undone()) == "2-" .. first_revert,
    "a revert puts the messages of the entries it undoes on a timeline that was undone")
expect(told_undone and spans_text(told_undone) == "2-" .. first_revert, "the server is told what was undone")
local undone = saved_events(storage)
expect(#undone == 0 and game.sandbox.event_count == 0,
    "a revert forgets the events of the entries it undoes")
game:revert("alice", last, "undo")
expect(spans_text(storage.chat:undone()) == last .. "-" .. #game.history,
    "a later revert restores the undone entries' messages, and undoes the first revert's messages")
local said = {}
for _, message in ipairs(game:recent("bob")) do said[#said + 1] = message.text end
expect(string.find(said[#said - 2], "hello", 1, true) and string.find(said[#said - 1], "after entry 2: test", 1, true)
    and string.find(said[#said], "undo", 1, true), "what was said stays said when the game is put back")
local redone = saved_events(storage)
expect(#redone == #rows and redone[#redone].stub == rows[#rows].stub and redone[#redone].time == rows[#rows].time,
    "a later revert records the events again")

-- A game that starts from a checkpoint reads only the entries after the checkpoint, not
-- the whole history. The game's chat is still there.
do
    local long_path = path .. "-long"
    local long = Storage.open(long_path)
    local checkpoint = require("checkpoint")
    local function options(extra)
        local opts = {tell=ignore, rules_changed=ignore, history=long:history(),
            record=function(entry) long:append(#long:history(), entry) end,
            event_log=long.events,
            chat=long.chat,
            save_checkpoint=function(entry, keep, rules, state)
                long:save_checkpoint(entry, checkpoint.VERSION, keep, rules, state)
            end}
        for k, v in pairs(extra or {}) do opts[k] = v end
        return opts
    end
    local hour = 0
    local playing = Game.new(options({clock=function() hour = hour + 3600000 return hour end}))
    for _, name in ipairs({"alice", "bob"}) do playing:set_profile(name, {username=name}) end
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
    local recent = restarted:recent("alice")
    expect(#recent == 100 and string.find(recent[100].text, "message 300", 1, true),
        "the recent messages are the last ones")
    restarted:submit("alice", 'say "after"', ignore)
    expect(#restarted.history == entries_then + 1 and long:entry(entries_then + 1).request ~= nil,
        "the game goes on, and saves what's next")
    long:close()
    for _, suffix in ipairs({"", "-wal", "-shm"}) do os.remove(long_path .. suffix) end
end

-- If saving an entry fails (like when the disk is full), the entry never happened, and
-- neither did its events
local before = #game.history
local saving = true
local fragile = new_game(game.history, function(entry)
    if not saving then error("disk full", 0) end
    storage:append(#game.history + 1, entry)
end)
saving = false
local events_before = fragile.event_log:latest()
local answered, problem = fragile:answer("bob", {type="approve", args={n=0}})
expect(not answered and string.find(problem, "couldn't save that", 1, true), "the person is told it wasn't saved")
expect(#fragile.history == before, "an entry that can't be saved isn't in the history")
expect(fragile.event_log:latest() == events_before and fragile.sandbox.event_count == events_before,
    "an entry that can't be saved keeps none of its events")
ok, err = pcall(fragile.set_profile, fragile, "carol", {username="carol"})
expect(not ok and err == "disk full" and fragile.sandbox.people.profiles.carol == nil
    and #fragile.sandbox.viewers == 2, "a profile that can't be saved doesn't change the game")
fragile:submit("alice", 'say "lost"', ignore)
expect(#fragile.history == before, "table talk that can't be saved isn't in the history")
local lost = fragile:recent("alice")
expect(#lost == 0 or not string.find(lost[#lost].text, "lost", 1, true),
    "table talk that can't be saved isn't in the chat")
saving = true
fragile:set_profile("carol", {username="carol"})
expect(#fragile.history == before + 1 and fragile.sandbox.people.profiles.carol ~= nil,
    "the game carries on once it can save again")
storage:close()

-- The undone entries are found by going back from the last entry. Each revert skips the
-- entries that it undid, including any reverts among those entries.
do
    local chat = require("chat")
    local db = require("lsqlite3").open_memory()
    local history = chat.open(db)
    history:revert(5, 2)
    history:revert(8, 6)
    history:revert(10, 7)
    expect(spans_text(history:undone()) == "7-10 2-5",
        "reverts that were undone don't undo anything (got " .. spans_text(history:undone()) .. ")")
    history:close()
    db:close()
end

-- Opening the database recreates an events table that keeps stubs as text. Replaying the
-- history records the events again.
clean()
do
    local old = require("lsqlite3").open(path)
    old:exec("CREATE TABLE events (sequence INTEGER PRIMARY KEY, time INTEGER, stub TEXT NOT NULL, "
        .. "a1, a2, a3, a4, a5, a6, a7, a8); INSERT INTO events (sequence, time, stub) VALUES (1, 0, '1 voted')")
    old:close()
    storage = Storage.open(path)
    local stub_type
    for column in storage.db:nrows("PRAGMA table_info(events)") do
        if column.name == "stub" then stub_type = column.type end
    end
    expect(stub_type == "INTEGER" and #saved_events(storage) == 0, "an old events table is recreated")
    storage:close()
end

clean()
if failures > 0 then
    print(failures .. " storage test(s) failed")
    os.exit(1)
end
print("storage: ok")
