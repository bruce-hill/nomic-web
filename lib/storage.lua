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
--                            transactions. A database from before the chat was kept
--                            there gets it from what its entries said, when it's opened.
--   checkpoints: checkpoints of the game (see checkpoint.lua), each after an entry, with
--                the version of the code that made it, and whether it's kept for good
--                (those made after a rule is enacted are; others are thinned out)
-- Its user_version (see SQLite's PRAGMA user_version) is the version of how it's kept,
-- which is upgraded when it's opened:
--   0: people in the chat are written as their IDs alone, like "𓊆guest:alice𓊇"
--   1: they're references, like "𓊆person:guest:alice𓊇" (see references.lua)
--
-- The database is in write-ahead-log mode, and a commit doesn't wait for the disk, so a
-- crash of the machine can lose the last few entries, but never leaves part of one, or
-- the file in a state that SQLite can't read.
local sqlite3 = require("lsqlite3")
local store = require("store")
local events = require("events")
local chat = require("chat")
local references = require("references")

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

-- The first row that some SQL gives with some values, as a list, or nil. Its statement is
-- finalized here, rather than left for the garbage collector.
local function first_row(db, sql, ...)
    local statement = db:prepare(sql)
    if not statement then error("Reading " .. sql .. " failed: " .. db:errmsg(), 0) end
    check(db, statement:bind_values(...), "Reading " .. sql)
    local row = statement:step() == sqlite3.ROW and statement:get_values() or nil
    statement:finalize()
    return row
end

-- Returns the database at a path (made if there isn't one). Its entries are read only
-- when they're needed (see Storage:history), its record of events is self.events, and
-- its chat is self.chat.
function Storage.open(path)
    local db, _, message = sqlite3.open(path)
    if not db then error("Opening " .. path .. " failed: " .. tostring(message), 0) end
    local self = setmetatable({db=db, path=path, added={}, count=0}, Storage)
    check(db, db:exec(SCHEMA), "Setting up " .. path)
    local count, last = table.unpack(first_row(db, "SELECT COUNT(*), COALESCE(MAX(seq), 0) FROM journal"))
    if count ~= last then error(path .. " is missing entries of the history", 0) end
    self.count = count
    self.select_entry = db:prepare("SELECT entry FROM journal WHERE seq = ?")
    self.insert = db:prepare("INSERT INTO journal (seq, time, entry) VALUES (?, ?, ?)")
    self.insert_checkpoint = db:prepare(
        "INSERT INTO checkpoints (entry, version, kept, rules, state) VALUES (?, ?, ?, ?, ?) "
        .. "ON CONFLICT (entry) DO UPDATE SET version = excluded.version, kept = MAX(kept, excluded.kept), "
        .. "rules = excluded.rules, state = excluded.state")
    self.thin = db:prepare("DELETE FROM checkpoints WHERE NOT kept AND entry NOT IN "
        .. "(SELECT entry FROM checkpoints WHERE NOT kept ORDER BY entry DESC LIMIT " .. THINNED_TO .. ")")
    if not (self.insert and self.insert_checkpoint and self.thin and self.select_entry) then
        error("Preparing to save to " .. path .. " failed: " .. db:errmsg(), 0)
    end
    self.events = events.open(db)
    if chat.exists(db) then self.chat = chat.open(db) else self:start_chat() end
    if first_row(db, "PRAGMA user_version")[1] < 1 then self:upgrade() end
    return self
end

-- Upgrade the database from version 0, all at once, so that if it fails, it's done again
-- next time
function Storage:upgrade()
    local db, what = self.db, "Upgrading " .. self.path
    check(db, db:exec("BEGIN"), what)
    local ok, err = pcall(function()
        self.chat:rewrite(references.upgraded)
        check(db, db:exec("PRAGMA user_version = 1"), what)
        check(db, db:exec("COMMIT"), what)
    end)
    if not ok then
        db:exec("ROLLBACK")
        error(err, 0)
    end
end

-- Make the chat, with what the entries of an older game said, which they kept themselves,
-- all at once, so that if it fails, it's made again next time
function Storage:start_chat()
    local db, what = self.db, "Making the chat of " .. self.path
    check(db, db:exec("BEGIN"), what)
    local ok, err = pcall(function()
        self.chat = chat.open(db)
        for seq = 1, self.count do
            local entry = self:entry(seq)
            self.chat:post(seq, math.tointeger(entry.time) or 0, chat.from_said(entry.said))
            -- (going back to an earlier entry, as replaying it does: see effective in nomic.lua)
            if entry.revert_to then
                self.chat:revert(seq, math.max(0, math.min(math.tointeger(entry.revert_to) or 0, seq - 1)))
            end
        end
        check(db, db:exec("COMMIT"), what)
    end)
    if not ok then
        if self.chat then self.chat:close() end
        db:exec("ROLLBACK")
        error(err, 0)
    end
end

-- Entry number `seq` of the history, read from the database
function Storage:entry(seq)
    local statement, text = self.select_entry, nil
    check(self.db, statement:bind_values(seq), "Reading entry " .. seq)
    for row in statement:urows() do text = row end
    statement:reset()
    if text == nil then error(self.path .. " has no entry " .. seq .. " of the history", 0) end
    return store.deserialize(text)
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

local function run(db, statement, what, ...)
    check(db, statement:bind_values(...), what)
    local code = statement:step()
    statement:reset()
    check(db, code, what, sqlite3.DONE)
end

-- Save an entry of the history as entry number `seq`. Raises an error if it couldn't be
-- saved. Its events are saved in the same transaction, which the game opens (see
-- Game:commit), so if it's not saved, they aren't either.
function Storage:append(seq, entry)
    local text = store.serialize(entry)
    run(self.db, self.insert, "Saving entry " .. seq, seq, math.tointeger(entry.time) or 0, text)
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
        run(db, self.insert_checkpoint, what, entry, version, kept and 1 or 0, rules, state)
        run(db, self.thin, what)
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
    local row = first_row(self.db, "SELECT entry, rules, state FROM checkpoints WHERE version = ? AND entry <= ? "
        .. "ORDER BY entry DESC LIMIT 1", version, before and math.tointeger(before) or math.maxinteger)
    return row and {entry=row[1], rules=row[2], state=row[3]}
end

function Storage:close()
    self.events:close()
    self.chat:close()
    self.insert:finalize()
    self.insert_checkpoint:finalize()
    self.thin:finalize()
    self.select_entry:finalize()
    self.db:close()
end

return Storage
