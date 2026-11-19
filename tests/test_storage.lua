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
    for sequence, time, stub in storage.db:urows("SELECT sequence, time, stub FROM events ORDER BY sequence") do
        list[#list + 1] = {sequence=sequence, time=time, stub=stub}
    end
    return list
end

-- The number that some SQL counts
local function first_row_count(db, sql)
    for count in db:urows(sql) do return count end -- luacheck: ignore 512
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
expect(not ok and string.find(err, "Saving entry 2 failed", 1, true), "an entry can't be saved twice")
storage:close()
storage = Storage.open(path)
entries = storage:history()
expect(#entries == 2 and entries[1].profile.username == "alice" and entries[2].request.args[1] == "hi\n\0 there"
    and entries[2].failed == true and entries[2].time == 1001, "entries come back in order, exactly")
storage:close()

-- A database from before events were kept one argument to a column isn't used
clean()
do
    local old = require("lsqlite3").open(path)
    old:exec("CREATE TABLE events (entry INTEGER, n INTEGER, arguments TEXT)")
    old:close()
end
ok, err = pcall(Storage.open, path)
expect(not ok and string.find(err, "make clean", 1, true), "a database that keeps events the old way isn't used")
clean()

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
game = Game.new({tell=ignore, rules_changed=ignore, event_log=storage.events,
    chat=storage.chat, record=function(entry) storage:append(#game.history, entry) end})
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
expect(#rows == 2 and game.sandbox.event_count == 2 and rows[1].time == entries[2].time
    and rows[2].time == entries[4].time and rows[2].stub == "1 joined the game",
    "the game's events are saved with their entries")

-- A revert forgets the events of the entries it undoes, and a later revert that puts them
-- back records them again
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
expect(#undone == 1 and game.sandbox.event_count == 1 and undone[1].time == rows[1].time,
    "a revert forgets the events of the entries it undoes")
game:revert("alice", last, "undo")
expect(spans_text(storage.chat:undone()) == last .. "-" .. #game.history,
    "a later revert that puts them back puts their messages back, and undoes the first revert's")
local said = {}
for _, message in ipairs(game:recent("bob")) do said[#said + 1] = message.text end
expect(string.find(said[#said - 2], "hello", 1, true) and string.find(said[#said - 1], "after entry 2: test", 1, true)
    and string.find(said[#said], "undo", 1, true), "what was said stays said when the game is put back")
local redone = saved_events(storage)
expect(#redone == #rows and redone[#redone].stub == rows[#rows].stub and redone[#redone].time == rows[#rows].time,
    "a later revert records them again")

-- A game that starts from a checkpoint reads only the entries after it, not its whole
-- history, and its chat is still there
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
local answered, problem = fragile:answer("bob", {type="join the game", args={n=0}})
expect(not answered and string.find(problem, "couldn't save that", 1, true), "the person is told it wasn't saved")
expect(#fragile.history == before, "an entry that can't be saved isn't in the history")
fragile:answer("dave", {type="join the game", args={n=0}})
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

-- Going back from the last entry, each revert skips the entries it undid, and the
-- reverts among them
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

-- A database from before the chat was kept in its own tables gets it from what its
-- entries said, in all the ways that older games said it
clean()
do
    local sqlite3 = require("lsqlite3")
    local store = require("store")
    local db = sqlite3.open(path)
    db:exec("CREATE TABLE journal (seq INTEGER PRIMARY KEY, time INTEGER NOT NULL, entry TEXT NOT NULL)")
    local old = {
        {person="alice", request={type="join the game", args={}}, recorded={}, said={alice="hello\nthere"}, time=1},
        {person="bob", request={type="join the game", args={}}, recorded={}, said="for everyone", time=2},
        {person="bob", request={type="say", args={n=1, "hi"}}, recorded={}, time=3,
            said={alice={{text="hi", from="bob"}}, bob={{text="hi", from="bob"}}}},
        {person="bob", request={type="psst", args={n=2}}, recorded={}, time=4,
            said={alice={{text="psst", from="bob", private="alice"}}}},
        {person="alice", revert_to=2, time=5, said={alice={{text="put back"}}, bob={{text="put back"}}}},
    }
    local insert = db:prepare("INSERT INTO journal (seq, time, entry) VALUES (?, ?, ?)")
    for seq, entry in ipairs(old) do
        insert:bind_values(seq, entry.time, store.serialize(entry))
        insert:step()
        insert:reset()
    end
    insert:finalize()
    db:close()
    storage = Storage.open(path)
    local function shown(person)
        local list = {}
        for _, m in ipairs(storage.chat:recent(person, 100)) do
            list[#list + 1] = m.seq .. ":" .. (m.from or "") .. (m.private and "(private)" or "") .. ":" .. m.text
        end
        return table.concat(list, " | ")
    end
    expect(shown("alice") == "1::hello\nthere | 2::for everyone | 3:bob:hi | 4:bob(private):psst | 5::put back",
        "an older game's messages are moved to the chat (alice was shown " .. shown("alice") .. ")")
    expect(shown("bob") == "2::for everyone | 3:bob:hi | 5::put back",
        "each person has their own (bob was shown " .. shown("bob") .. ")")
    local moved = first_row_count(storage.db, "SELECT COUNT(*) FROM messages")
    expect(moved == 5, "a message to many people is moved once (got " .. moved .. ")")
    expect(spans_text(storage.chat:undone()) == "2-5", "an older game's reverts are moved too")
    storage:close()
    storage = Storage.open(path)
    expect(first_row_count(storage.db, "SELECT COUNT(*) FROM messages") == 5, "it's only moved once")
    storage:close()
end

-- A database from before people in the chat were references has them upgraded once, when
-- it's opened (see references.lua)
clean()
do
    storage = Storage.open(path)
    expect(first_row_count(storage.db, "PRAGMA user_version") == 1, "a new database is the latest version")
    storage.chat:post(1, 1000, {{text="hi 𓊆guest:alice𓊇 at 𓊆time:5𓊇"}, {text="𓊆person:rc:1𓊇"}})
    storage.db:exec("PRAGMA user_version = 0")
    storage:close()
    storage = Storage.open(path)
    local texts = {}
    for text in storage.db:urows("SELECT text FROM messages ORDER BY id") do texts[#texts + 1] = text end
    expect(table.concat(texts, " | ") == "hi 𓊆person:guest:alice𓊇 at 𓊆time:5𓊇 | 𓊆person:rc:1𓊇",
        "people in an older chat become references, and references stay as they are")
    expect(first_row_count(storage.db, "PRAGMA user_version") == 1, "the database is upgraded once")
    storage:close()
end

clean()
if failures > 0 then
    print(failures .. " storage test(s) failed")
    os.exit(1)
end
print("storage: ok")
