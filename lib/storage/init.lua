-- The database where the game is saved, so that the server can start the game again. The
-- database is one SQLite file, plus the -wal and -shm files that SQLite keeps beside it.
-- The database has these tables:
--   journal: the game's history, with one row for each entry, in order. A row has the
--            entry's sequence number and time (see Game:now). The sequence number is the
--            entry's position in the history. A row also has the entry as plain data (see
--            plain_data.lua).
--   events: every event that happened in the entries that are in effect (see
--           storage/events.lua). This table is the only record of those events.
--           Definitions, timers and people's profiles are events too (see
--           Kernel:load_definitions, kernel/timers.lua and Kernel:profile). The game adds
--           an entry's events as they happen, in the transaction that saves the entry
--           (see Game:commit). When the game replays entries, like after a revert, it
--           first forgets their events. Replaying the entries records the events again.
--   blocked_texts: the hashes of the text values that the operator removed (see
--                  storage/events.lua)
--   game_info: facts about the game's data, like the number of entries that the data
--              includes (see EventLog:fact)
--   dm_messages, dm_reads, dm_blocks, dm_reports: the direct messages between people,
--   their blocks and the evidence of reports (see storage/direct_messages.lua).
--                          Nothing about them is in the journal or in the events, so a
--                          replay and a revert leave them as they are.
--
-- SQLite overwrites deleted content with zeros (secure_delete), so text that the operator
-- removes leaves the file (see redaction.lua).
--
-- The database is in write-ahead-log mode, and a commit doesn't wait for the disk. So a
-- crash of the machine can lose the last few entries. A crash never leaves part of an
-- entry, and it never leaves the file in a state that SQLite can't read.
local sqlite3 = require("lsqlite3")
local SqliteQueries = require("storage.sqlite_queries")
local plain_data = require("plain_data")
local events = require("storage.events")
local direct_messages = require("storage.direct_messages")

local Storage = SqliteQueries.subclass("the database")

local SCHEMA = [[
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA secure_delete = ON;
CREATE TABLE IF NOT EXISTS journal (
    seq INTEGER PRIMARY KEY,
    time INTEGER NOT NULL,
    entry TEXT NOT NULL
);
]]

-- Returns the database at a path, and makes it if there isn't one. The database reads
-- entries only when they're needed (see Storage:history). The database's record of events
-- is self.events. The chat's messages are events too.
function Storage.open(path)
    local db, _, message = sqlite3.open(path)
    if not db then error("Opening " .. path .. " failed: " .. tostring(message), 0) end
    local self = setmetatable({db=db, path=path, added={}, count=0, statements={}}, Storage)
    SqliteQueries.check(db, db:exec(SCHEMA), "Setting up " .. path)
    self.select_entry = self:prepare("SELECT entry FROM journal WHERE seq = ?")
    self.insert = self:prepare("INSERT INTO journal (seq, time, entry) VALUES (?, ?, ?)")
    local count, last = table.unpack(self:rows(self:prepare(
        "SELECT COUNT(*), COALESCE(MAX(seq), 0) FROM journal"))[1])
    if count ~= last then error(path .. " is missing entries of the history", 0) end
    self.count = count
    self.events = events.open(db)
    self.direct_messages = direct_messages.open(db)
    return self
end

-- Entry number `seq` of the history, read from the database
function Storage:entry(seq)
    local row = self:rows(self.select_entry, seq)[1]
    if not row then error(self.path .. " has no entry " .. seq .. " of the history", 0) end
    return plain_data.deserialize(row[1])
end

-- The history as an object that acts like a list of its entries. # gives the number of
-- entries. The object reads each entry from the database only when it's needed, and it
-- doesn't keep the entry. Game:commit adds entries to the end before Storage:append saves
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
    local text = plain_data.serialize(entry)
    self:rows(self.insert, seq, math.tointeger(entry.time) or 0, text)
    -- (The history's added entry is saved now, so the history reads the entry from the
    -- database from now on.)
    if seq == self.count + 1 then
        self.count = seq
        if self.added[1] ~= nil then table.remove(self.added, 1) end
    end
end

function Storage:close()
    self.events:close()
    self.direct_messages:close()
    self:finalize()
    self.db:close()
end

return Storage
