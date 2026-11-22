-- The database where the game is saved, so that the server can replay the game on
-- startup. The database is one SQLite file, plus the -wal and -shm files that SQLite
-- keeps beside it. The database has these tables:
--   journal: the game's history, with one row for each entry, in order. A row has the
--            entry's sequence number and time (see Game:now). The sequence number is the
--            entry's position in the history. A row also has the entry as plain data (see
--            store.lua).
--   events: every event that happened in the entries that are in effect (see events.lua).
--           This table is the only record of those events. The game adds an entry's
--           events as they happen, in the transaction that saves the entry (see
--           Game:commit). When the game replays entries, like after a revert, it first
--           forgets their events. Replaying the entries records the events again.
--   proposals: every proposal that the entries in effect made (see proposals.lua). The
--              game forgets and remakes proposals like events.
--   rules and held_mandates: the rules in force, and the mandates that they hold (see
--                            rule_log.lua). The game forgets and remakes rules like events.
--   threads: every thread that the entries in effect started (see thread_log.lua). The
--            game forgets and remakes threads like events.
--   timers and timer_dues: the timers and their due times (see timer_log.lua). The game
--                          forgets and remakes them like events.
--   profiles: each version of each person's profile (see profile_log.lua). The game
--             forgets and remakes them like events.
--   messages, recipients, reverts and marks: the chat (see chat.lua). The game writes the
--                                            chat in the same transactions as the entries.
--   checkpoints: checkpoints of the game (see checkpoint.lua), each after an entry. A row
--                has the version of the code that made the checkpoint, and whether the
--                checkpoint is kept for good. Checkpoints made after a rule is enacted are
--                kept for good, and the game thins out the others.
--
-- The database is in write-ahead-log mode, and a commit doesn't wait for the disk. So a
-- crash of the machine can lose the last few entries. A crash never leaves part of an
-- entry, and it never leaves the file in a state that SQLite can't read.
local sqlite3 = require("lsqlite3")
local sql = require("sql")
local store = require("store")
local events = require("events")
local chat = require("chat")

local Storage = {}
Storage.__index = Storage
sql.statements(Storage, "the database")

local SCHEMA = [[
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
CREATE TABLE IF NOT EXISTS journal (
    seq INTEGER PRIMARY KEY,
    time INTEGER NOT NULL,
    entry TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS checkpoints (
    entry INTEGER PRIMARY KEY,
    version TEXT NOT NULL,
    kept INTEGER NOT NULL,
    state TEXT NOT NULL
);
]]

-- The number of checkpoints that the database keeps among the checkpoints that aren't
-- kept for good. The database keeps the newest of those checkpoints.
local THINNED_TO = 3

local check = sql.check

-- Returns the database at a path, and makes it if there isn't one. The
-- database reads entries only when they're needed (see Storage:history). The database's
-- record of events is self.events, and the database's chat is self.chat.
function Storage.open(path)
    local db, _, message = sqlite3.open(path)
    if not db then error("Opening " .. path .. " failed: " .. tostring(message), 0) end
    local self = setmetatable({db=db, path=path, added={}, count=0, statements={}}, Storage)
    -- Checkpoints that keep the rules in a column of their own are from an older version.
    -- The game can't use them, so the database drops them (see checkpoint.lua).
    local old = false
    for column in db:nrows("PRAGMA table_info(checkpoints)") do old = old or column.name == "rules" end
    if old then check(db, db:exec("DROP TABLE checkpoints"), "Dropping old checkpoints") end
    check(db, db:exec(SCHEMA), "Setting up " .. path)
    self.select_entry = self:prepare("SELECT entry FROM journal WHERE seq = ?")
    self.insert = self:prepare("INSERT INTO journal (seq, time, entry) VALUES (?, ?, ?)")
    self.insert_checkpoint = self:prepare(
        "INSERT INTO checkpoints (entry, version, kept, state) VALUES (?, ?, ?, ?) "
        .. "ON CONFLICT (entry) DO UPDATE SET version = excluded.version, kept = MAX(kept, excluded.kept), "
        .. "state = excluded.state")
    self.thin = self:prepare("DELETE FROM checkpoints WHERE NOT kept AND entry NOT IN "
        .. "(SELECT entry FROM checkpoints WHERE NOT kept ORDER BY entry DESC LIMIT " .. THINNED_TO .. ")")
    self.select_checkpoint = self:prepare("SELECT entry, state FROM checkpoints "
        .. "WHERE version = ? AND entry <= ? ORDER BY entry DESC LIMIT 1")
    local count, last = table.unpack(self:rows(self:prepare(
        "SELECT COUNT(*), COALESCE(MAX(seq), 0) FROM journal"))[1])
    if count ~= last then error(path .. " is missing entries of the history", 0) end
    self.count = count
    self.events = events.open(db)
    self.chat = chat.open(db)
    return self
end

-- Entry number `seq` of the history, read from the database
function Storage:entry(seq)
    local row = self:rows(self.select_entry, seq)[1]
    if not row then error(self.path .. " has no entry " .. seq .. " of the history", 0) end
    return store.deserialize(row[1])
end

-- The history as an object that acts like a list of its entries. # gives the number of
-- entries. The object reads each entry from the database only when it's needed, and it
-- doesn't keep the entry. Game:note adds entries to the end before Storage:append saves
-- them. The object keeps an added entry until Storage:append saves it.
function Storage:history()
    local storage = self
    return setmetatable({}, {
        __len=function() return storage.count + #storage.added end,
        __index=function(_, seq)
            if math.type(seq) ~= "integer" or seq < 1 then return nil end
            if seq <= storage.count then return storage:entry(seq) end
            return storage.added[seq - storage.count]
        end,
        __newindex=function(_, seq, entry)
            assert(seq == storage.count + #storage.added + 1, "The history can only grow at its end")
            storage.added[#storage.added + 1] = entry
        end,
    })
end

-- Save an entry of the history as entry number `seq`. Raises an error if saving the entry
-- fails. The entry's events are saved in the same transaction. The game opens that
-- transaction (see Game:commit), so if the entry isn't saved, its events aren't either.
function Storage:append(seq, entry)
    local text = store.serialize(entry)
    self:rows(self.insert, seq, math.tointeger(entry.time) or 0, text)
    -- (The history's added entry is saved now, so the history reads the entry from the
    -- database from now on.)
    if seq == self.count + 1 then
        self.count = seq
        if self.added[1] ~= nil then table.remove(self.added, 1) end
    end
end

-- Save a checkpoint of the game after entry number `entry` (see checkpoint.lua).
-- `version` is the version of the code that made the checkpoint. If `kept` is true, the
-- database keeps the checkpoint for good. The database keeps only the newest few
-- checkpoints that aren't kept for good. Raises an error if saving the checkpoint fails.
function Storage:save_checkpoint(entry, version, kept, state)
    local db, what = self.db, "Saving a checkpoint after entry " .. entry
    check(db, db:exec("BEGIN"), what)
    local ok, err = pcall(function()
        self:rows(self.insert_checkpoint, entry, version, kept and 1 or 0, state)
        self:rows(self.thin)
        check(db, db:exec("COMMIT"), what)
    end)
    if not ok then
        db:exec("ROLLBACK")
        error(err, 0)
    end
end

-- The newest checkpoint that code of `version` made, or nil. The checkpoint format is
-- {entry, state}. With `before`, the result is the newest checkpoint after an
-- entry no later than `before`.
function Storage:latest_checkpoint(version, before)
    local row = self:rows(self.select_checkpoint, version, before and math.tointeger(before) or math.maxinteger)[1]
    return row and {entry=row[1], state=row[2]}
end

function Storage:close()
    self.events:close()
    self.chat:close()
    self:finalize()
    self.db:close()
end

return Storage
