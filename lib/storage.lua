-- The database where the game is saved, so it can be replayed on startup. It's one
-- SQLite file (with the -wal and -shm files that SQLite keeps beside it), which has:
--   journal: the game's history, one row for each entry, in order, with its sequence
--            number (its position in the history), its time (see Game:now), and the
--            entry as plain data (see store.lua)
--   events: every event that happened in the entries that are in effect (see events.lua),
--           which is the only record of them. The game adds an entry's events as they
--           happen, in the transaction that saves the entry (see Game:commit). When it
--           replays entries, like after a revert, it forgets their events first, and
--           replaying them records them again.
--   messages and recipients: the chat (see chat.lua), which is written in the same
--                            transactions.
--   checkpoints: checkpoints of the game (see checkpoint.lua), each after an entry, with
--                the version of the code that made it, and whether it's kept for good
--                (those made after a rule is enacted are; others are thinned out)
--
-- The database is in write-ahead-log mode, and a commit doesn't wait for the disk, so a
-- crash of the machine can lose the last few entries, but never leaves part of one, or
-- the file in a state that SQLite can't read.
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
    rules TEXT NOT NULL,
    state TEXT NOT NULL
);
]]

-- How many checkpoints that aren't kept for good are kept, the newest ones
local THINNED_TO = 3

local check = sql.check

-- Returns the database at a path (made if there isn't one). Its entries are read only
-- when they're needed (see Storage:history), its record of events is self.events, and
-- its chat is self.chat.
function Storage.open(path)
    local db, _, message = sqlite3.open(path)
    if not db then error("Opening " .. path .. " failed: " .. tostring(message), 0) end
    local self = setmetatable({db=db, path=path, added={}, count=0, statements={}}, Storage)
    check(db, db:exec(SCHEMA), "Setting up " .. path)
    self.select_entry = self:prepare("SELECT entry FROM journal WHERE seq = ?")
    self.insert = self:prepare("INSERT INTO journal (seq, time, entry) VALUES (?, ?, ?)")
    self.insert_checkpoint = self:prepare(
        "INSERT INTO checkpoints (entry, version, kept, rules, state) VALUES (?, ?, ?, ?, ?) "
        .. "ON CONFLICT (entry) DO UPDATE SET version = excluded.version, kept = MAX(kept, excluded.kept), "
        .. "rules = excluded.rules, state = excluded.state")
    self.thin = self:prepare("DELETE FROM checkpoints WHERE NOT kept AND entry NOT IN "
        .. "(SELECT entry FROM checkpoints WHERE NOT kept ORDER BY entry DESC LIMIT " .. THINNED_TO .. ")")
    self.select_checkpoint = self:prepare("SELECT entry, rules, state FROM checkpoints "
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

-- The history, like a list of its entries, which reads each one from the database when
-- it's needed (and doesn't keep it), with # for how many there are. An entry added to the
-- end (by Game:note, before Storage:append saves it) is kept until it's saved.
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

-- Save an entry of the history as entry number `seq`. Raises an error if it couldn't be
-- saved. Its events are saved in the same transaction, which the game opens (see
-- Game:commit), so if it's not saved, they aren't either.
function Storage:append(seq, entry)
    local text = store.serialize(entry)
    self:rows(self.insert, seq, math.tointeger(entry.time) or 0, text)
    -- (an entry that the history had added is saved now, so it's read from here)
    if seq == self.count + 1 then
        self.count = seq
        if self.added[1] ~= nil then table.remove(self.added, 1) end
    end
end

-- Save a checkpoint of the game after entry number `entry` (see checkpoint.lua), made by
-- code of some version. If `kept`, it's kept for good, and otherwise only the newest few
-- that aren't are kept. Raises an error if it couldn't be saved.
function Storage:save_checkpoint(entry, version, kept, rules, state)
    local db, what = self.db, "Saving a checkpoint after entry " .. entry
    check(db, db:exec("BEGIN"), what)
    local ok, err = pcall(function()
        self:rows(self.insert_checkpoint, entry, version, kept and 1 or 0, rules, state)
        self:rows(self.thin)
        check(db, db:exec("COMMIT"), what)
    end)
    if not ok then
        db:exec("ROLLBACK")
        error(err, 0)
    end
end

-- The newest checkpoint made by code of some version, as {entry, rules, state}, or nil.
-- With `before`, the newest one after an entry no later than that.
function Storage:latest_checkpoint(version, before)
    local row = self:rows(self.select_checkpoint, version, before and math.tointeger(before) or math.maxinteger)[1]
    return row and {entry=row[1], rules=row[2], state=row[3]}
end

function Storage:close()
    self.events:close()
    self.chat:close()
    self:finalize()
    self.db:close()
end

return Storage
