-- The database where the game is saved, so it can be replayed on startup. It's one
-- SQLite file (with the -wal and -shm files that SQLite keeps beside it), which has:
--   journal: the game's history, one row for each entry, in order, with its sequence
--            number (its position in the history), its time (see Game:now), and the
--            entry as plain data (see store.lua)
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
]]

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
    if not self.insert then error("Preparing to save to " .. path .. " failed: " .. db:errmsg(), 0) end
    return self, entries
end

-- Save an entry of the history as entry number `seq`. Raises an error if it couldn't be
-- saved, and then it isn't.
function Storage:append(seq, entry)
    local text = store.serialize(entry)
    local insert = self.insert
    check(self.db, insert:bind_values(seq, math.tointeger(entry.time) or 0, text), "Saving entry " .. seq)
    local code = insert:step()
    insert:reset()
    check(self.db, code, "Saving entry " .. seq, sqlite3.DONE)
end

function Storage:close()
    self.insert:finalize()
    self.db:close()
end

return Storage
