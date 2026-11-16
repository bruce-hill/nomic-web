-- The database where the game is saved, so it can be replayed on startup. It's one
-- SQLite file (with the -wal and -shm files that SQLite keeps beside it), which has:
--   journal: the game's history, one row for each entry, in order, with its sequence
--            number (its position in the history), its time (see Game:now), and the
--            entry as plain data (see store.lua)
--   events: the events that happened in each entry (see events.lua), with the entry's
--           number, the event's number in it, its sequence number when it happened
--           (counting every event in the game as it was then), its time, its stub (like
--           "1 voted 2"), and its arguments, saved with store.serialize_state
--   checkpoints: checkpoints of the game (see checkpoint.lua), each after an entry, with
--                the version of the code that made it, and whether it's kept for good
--                (those made after a rule is enacted are; others are thinned out)
-- An entry's events are saved with it, so the two never disagree.
--
-- The database is in write-ahead-log mode, and a commit doesn't wait for the disk, so a
-- crash of the machine can lose the last few entries, but never leaves part of one, or
-- the file in a state that SQLite can't read.
local sqlite3 = require("lsqlite3")
local store = require("store")

local Storage = {}
Storage.__index = Storage

local SCHEMA = [[
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
CREATE TABLE IF NOT EXISTS journal (
    seq INTEGER PRIMARY KEY,
    time INTEGER NOT NULL,
    entry TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS events (
    entry INTEGER NOT NULL,
    n INTEGER NOT NULL,
    sequence INTEGER NOT NULL,
    time INTEGER,
    stub TEXT NOT NULL,
    arguments TEXT NOT NULL,
    PRIMARY KEY (entry, n)
);
CREATE INDEX IF NOT EXISTS events_by_stub ON events (stub, entry);
CREATE TABLE IF NOT EXISTS checkpoints (
    entry INTEGER PRIMARY KEY,
    version TEXT NOT NULL,
    kept INTEGER NOT NULL,
    rules TEXT NOT NULL,
    state TEXT NOT NULL
);
]]

-- How many checkpoints that aren't kept for good are kept, the newest ones
local THINNED_TO = 3

-- Raises an error that says what SQLite said, unless code is OK (or `allowed`)
local function check(db, code, what, allowed)
    if code ~= sqlite3.OK and code ~= allowed then
        error(what .. " failed: " .. db:errmsg(), 0)
    end
end

-- Returns the database at a path (made if there isn't one), and the entries saved in it,
-- in order
function Storage.open(path)
    local db, _, message = sqlite3.open(path)
    if not db then error("Opening " .. path .. " failed: " .. tostring(message), 0) end
    local self = setmetatable({db=db, path=path}, Storage)
    check(db, db:exec(SCHEMA), "Setting up " .. path)
    local entries = {}
    for seq, text in db:urows("SELECT seq, entry FROM journal ORDER BY seq") do
        if seq ~= #entries + 1 then
            error(path .. " is missing entry " .. (#entries + 1) .. " of the history", 0)
        end
        entries[seq] = store.deserialize(text)
    end
    self.insert = db:prepare("INSERT INTO journal (seq, time, entry) VALUES (?, ?, ?)")
    self.insert_event = db:prepare(
        "INSERT INTO events (entry, n, sequence, time, stub, arguments) VALUES (?, ?, ?, ?, ?, ?)")
    self.insert_checkpoint = db:prepare(
        "INSERT OR REPLACE INTO checkpoints (entry, version, kept, rules, state) VALUES (?, ?, ?, ?, ?)")
    self.thin = db:prepare("DELETE FROM checkpoints WHERE NOT kept AND entry NOT IN "
        .. "(SELECT entry FROM checkpoints WHERE NOT kept ORDER BY entry DESC LIMIT " .. THINNED_TO .. ")")
    if not (self.insert and self.insert_event and self.insert_checkpoint and self.thin) then
        error("Preparing to save to " .. path .. " failed: " .. db:errmsg(), 0)
    end
    return self, entries
end

local function run(db, statement, what, ...)
    check(db, statement:bind_values(...), what)
    local code = statement:step()
    statement:reset()
    check(db, code, what, sqlite3.DONE)
end

-- Save an entry of the history as entry number `seq`, with the events that happened in
-- it, as {sequence, time, stub, arguments}, where arguments is text. Raises an error if
-- it couldn't be saved, and then none of it is.
function Storage:append(seq, entry, happened)
    local db, what = self.db, "Saving entry " .. seq
    local text = store.serialize(entry)
    check(db, db:exec("BEGIN"), what)
    local ok, err = pcall(function()
        run(db, self.insert, what, seq, math.tointeger(entry.time) or 0, text)
        for n, event in ipairs(happened or {}) do
            run(db, self.insert_event, what, seq, n, event.sequence, math.tointeger(event.time), event.stub,
                event.arguments)
        end
        check(db, db:exec("COMMIT"), what)
    end)
    if not ok then
        db:exec("ROLLBACK")
        error(err, 0)
    end
end

-- The events saved with each entry, as {entry, sequence, time, stub, arguments} (with
-- arguments as text), in order
function Storage:events()
    local list = {}
    for entry, sequence, time, stub, arguments in self.db:urows(
            "SELECT entry, sequence, time, stub, arguments FROM events ORDER BY entry, n") do
        list[#list + 1] = {entry=entry, sequence=sequence, time=time, stub=stub, arguments=arguments}
    end
    return list
end

-- Save a checkpoint of the game after entry number `entry` (see checkpoint.lua), made by
-- code of some version. If `kept`, it's kept for good, and otherwise only the newest few
-- that aren't are kept. Raises an error if it couldn't be saved.
function Storage:save_checkpoint(entry, version, kept, rules, state)
    local db, what = self.db, "Saving a checkpoint after entry " .. entry
    check(db, db:exec("BEGIN"), what)
    local ok, err = pcall(function()
        run(db, self.insert_checkpoint, what, entry, version, kept and 1 or 0, rules, state)
        run(db, self.thin, what)
        check(db, db:exec("COMMIT"), what)
    end)
    if not ok then
        db:exec("ROLLBACK")
        error(err, 0)
    end
end

-- The newest checkpoint made by code of some version, as {entry, rules, state}, or nil
function Storage:latest_checkpoint(version)
    local found
    for entry, rules, state in self.db:urows("SELECT entry, rules, state FROM checkpoints WHERE version = '"
            .. string.gsub(version, "'", "''") .. "' ORDER BY entry DESC LIMIT 1") do
        found = {entry=entry, rules=rules, state=state}
    end
    return found
end

function Storage:close()
    self.insert:finalize()
    self.insert_event:finalize()
    self.insert_checkpoint:finalize()
    self.thin:finalize()
    self.db:close()
end

return Storage
