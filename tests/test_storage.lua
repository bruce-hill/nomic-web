-- Checks that the game is saved in its database, and that an entry that can't be saved
-- never happened
package.path = "lib/?.lua;" .. package.path
local Storage = require("storage")
local Game = require("nomic")
-- The games in these tests play the kernel's test rules, so they don't depend on the
-- game's own starting rules (see tests/test_kernel.lua)
local RULES = require("sandbox").starting_rules("tests/rules")

local failures = 0
local function expect(cond, what)
    if not cond then
        failures = failures + 1
        print("FAIL " .. what)
    end
end

-- The events that are saved, as {sequence, time, stub}, in order. People's profiles,
-- messages and the starting rules' definitions are events too, and this list leaves them
-- out.
local function saved_events(storage)
    local list = {}
    for sequence, time, stub in storage.db:urows("SELECT sequence, time, stubs.stub FROM events "
            .. "JOIN stubs ON stubs.id = events.stub ORDER BY sequence") do
        if stub ~= "1 set their profile to" and stub ~= "1 defined the 2 3 as" and stub ~= "1 sent 2 to 3 in" then
            list[#list + 1] = {sequence=sequence, time=time, stub=stub}
        end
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

-- A database keeps its game's secret (see game_info.lua)
storage = Storage.open(path)
local secret = storage.events.info:get("secret")
storage:close()
storage = Storage.open(path)
expect(secret and #secret == 64 and storage.events.info:get("secret") == secret, "a database keeps its game's secret")
storage:close()

-- A game that's saved replays as it was
clean()
local function ignore() end
-- A game that replays a copy of some entries. The game adds entries to its history, so
-- the game gets a copy.
local function new_game(from, record)
    return Game.new({rules=RULES, history={table.unpack(from)}, tell=ignore, rules_changed=ignore, record=record})
end
storage = Storage.open(path)
local game
game = Game.new({rules=RULES, tell=ignore, rules_changed=ignore, event_log=storage.events,
    record=function(entry) storage:append(#game.history, entry) end})
for _, name in ipairs({"alice", "bob"}) do game:set_profile(name, {username=name}) end
game:submit("bob", 'say "hi"', ignore, "(Room 1)")
game:submit("alice", 'enact the code:\n    give (Person "alice") 2 points\n    give (Person "bob") 3 points', ignore,
    "(Room 1)")
game:submit("alice", 'say "hello"', ignore, "(Room 1)")
storage:close()
storage = Storage.open(path)
entries = storage:history()
local replayed = new_game(entries, ignore)
expect(#entries == #game.history and #replayed.history == #game.history
    and #replayed:everyone_ids() == 2, "a saved game replays as it was")
local rows = saved_events(storage)
local POINTS = "1 's points went from 2 to"
-- The enactment records the proposal, the two changes in points, and the enactment
local starting = #game.sandbox.rules
expect(#rows == 4 and game.sandbox.event_count == starting + 8 and rows[1].time == entries[4].time
    and rows[4].time == entries[4].time and rows[1].stub == "1 proposed" and rows[2].stub == POINTS
    and rows[3].stub == POINTS and rows[4].stub == "proposal 1 was enacted",
    "the game's events are saved with their entries")

-- A revert forgets the events of the entries that the revert undoes. A later revert that
-- puts those entries back records their events again.
storage:close()
storage = Storage.open(path)
local last = #storage:history()
local told_removed = {}
game = Game.new({rules=RULES, history=storage:history(), tell=ignore, rules_changed=ignore, event_log=storage.events,
    record=function(entry) storage:append(#game.history, entry) end,
    removed=function(person, ids) told_removed[person] = ids end})
game:recent("bob")
game:revert("alice", 2, "test")
local undone = saved_events(storage)
expect(#undone == 0 and game.sandbox.event_count == starting + 2 and #game:recent("bob") == 0,
    "a revert forgets the events of the entries it undoes, including their messages")
expect(told_removed.bob and #told_removed.bob == 2, "the people who were shown the messages are told that they're gone")
game:revert("alice", last, "undo")
local said = {}
for _, message in ipairs(game:recent("bob")) do said[#said + 1] = message.text end
expect(#said == 2 and said[1] == "hi" and said[2] == "hello", "a later revert puts the messages back")
local redone = saved_events(storage)
expect(#redone == #rows and redone[#redone].stub == rows[#rows].stub and redone[#redone].time == rows[#rows].time,
    "a later revert records the events again")

-- A restarted game starts from the database's data, and it reads only a few entries of
-- the history, not the whole history. The game's chat is still there.
do
    local long_path = path .. "-long"
    local long = Storage.open(long_path)
    local function options(extra)
        local opts = {rules=RULES, tell=ignore, rules_changed=ignore, history=long:history(),
            record=function(entry) long:append(#long:history(), entry) end,
            event_log=long.events}
        for k, v in pairs(extra or {}) do opts[k] = v end
        return opts
    end
    local hour = 0
    local playing = Game.new(options({clock=function() hour = hour + 3600000 return hour end}))
    for _, name in ipairs({"alice", "bob"}) do playing:set_profile(name, {username=name}) end
    for i = 1, 300 do
        playing:submit(i % 2 == 0 and "alice" or "bob", 'say "message ' .. i .. '"', ignore, "(Room 1)")
    end
    local entries_then = #playing.history
    long:close()
    long = Storage.open(long_path)
    local reads = 0
    local read = long.entry
    long.entry = function(...)
        reads = reads + 1
        return read(...)
    end
    local restarted = Game.new(options())
    expect(restarted.replayed_from == entries_then and #restarted.history == entries_then,
        "a game starts from the database's data, with its whole history there to read")
    expect(reads > 0 and reads < entries_then / 2, "only some entries are read when it starts (" .. reads
        .. " of " .. entries_then .. ")")
    local recent = restarted:recent("alice")
    expect(#recent == 100 and string.find(recent[100].text, "message 300", 1, true),
        "the recent messages are the last ones")
    restarted:submit("alice", 'say "after"', ignore, "(Room 1)")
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
local answered, problem = fragile:answer("bob", {type="say", args={n=1, "hi"}})
expect(not answered and string.find(problem, "couldn't save that", 1, true), "the person is told it wasn't saved")
expect(#fragile.history == before, "an entry that can't be saved isn't in the history")
expect(fragile.event_log:latest() == events_before and fragile.sandbox.event_count == events_before,
    "an entry that can't be saved keeps none of its events")
ok, err = pcall(fragile.set_profile, fragile, "carol", {username="carol"})
expect(not ok and err == "disk full" and fragile:profiles().carol == nil
    and #fragile:everyone_ids() == 2, "a profile that can't be saved doesn't change the game")
fragile:submit("alice", 'say "lost"', ignore, "(Room 1)")
expect(#fragile.history == before, "table talk that can't be saved isn't in the history")
local lost = fragile:recent("alice")
expect(#lost == 0 or not string.find(lost[#lost].text, "lost", 1, true),
    "table talk that can't be saved isn't in the chat")
saving = true
fragile:set_profile("carol", {username="carol"})
expect(#fragile.history == before + 1 and fragile:profiles().carol ~= nil,
    "the game carries on once it can save again")
storage:close()

-- Direct messages are saved in the database, apart from the journal and the events. A
-- restart keeps them, and a replay of the history leaves them as they are.
clean()
storage = Storage.open(path)
local chatty
chatty = Game.new({history=storage:history(), rules=RULES, tell=ignore, rules_changed=ignore,
    record=function(entry) storage:append(#chatty.history, entry) end, event_log=storage.events,
    direct_messages=storage.direct_messages})
chatty:set_profile("alice", {username="alice"})
chatty:set_profile("bob", {username="bob"})
expect(chatty:dm_send("alice", "bob", "private words"), "a game with a database sends a direct message")
chatty:dm_read("bob", "alice", 1)
chatty:dm_block("bob", "alice", true)
local journal_has_it = false
for entry in storage.db:urows("SELECT entry FROM journal") do
    if string.find(entry, "private words", 1, true) then journal_has_it = true end
end
expect(not journal_has_it, "the journal doesn't have a direct message")
storage:close()
storage = Storage.open(path)
local restarted = Game.new({history=storage:history(), rules=RULES, tell=ignore, rules_changed=ignore,
    record=ignore, event_log=storage.events, direct_messages=storage.direct_messages, replay=true})
local conversation = restarted:dm_history("bob", "alice")
expect(#conversation == 1 and conversation[1].text == "private words"
    and restarted:dm_list("bob")[1].unread == 0, "a restart keeps the direct messages and what people read")
expect(restarted:dm_blocks("bob")[1] == "alice", "a restart keeps the blocks")
storage:close()

clean()
if failures > 0 then
    print(failures .. " storage test(s) failed")
    os.exit(1)
end
print("storage: ok")
