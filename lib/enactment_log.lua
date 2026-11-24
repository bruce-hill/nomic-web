-- The code that the game has enacted (see Sandbox:enact). Each enactment is some code that
-- became rules at once, like a starting file in rules/ or a proposal's code. Each top-level
-- statement of an enactment's code is a rule, and the sandbox works out the rules from the
-- enactments in order (see Sandbox:plan). The enactments are kept only in SQLite tables:
--   enactments: one row for each enactment. A row has the enactment's number, the number
--               of the history entry that enacted the code (`enacted_in_entry`), the code,
--               the person ID of the code's author (`author`), the reference of the
--               code's proposal (`proposal`), and the number of the last chat message that
--               the code could read when it was enacted (`last_message`).
--               `enacted_in_entry`, `author` and `proposal` are NULL for a starting file,
--               and `last_message` is 0.
-- The tables are in the database of the record of events (see events.lua). So writes to
-- the tables join the same transactions as events, and a rollback undoes them too.
local sql = require("sql")

local enactment_log = {}

-- An older version of the game kept each enactment as one rule in the `rules` table. A
-- game with that table replays its history with the new code (see code_version.lua).
local SCHEMA = [[
DROP TABLE IF EXISTS rules;
CREATE TABLE IF NOT EXISTS enactments (
    number INTEGER PRIMARY KEY,
    enacted_in_entry INTEGER,
    code TEXT NOT NULL,
    author TEXT,
    proposal TEXT,
    last_message INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS enactments_by_enacted_in_entry ON enactments (enacted_in_entry);
]]

local EnactmentLog = {}
EnactmentLog.__index = EnactmentLog
sql.statements(EnactmentLog, "the enactments")

-- The enactments in a SQLite database, given as an lsqlite3 connection. This function
-- makes the tables if the database doesn't have them yet. Like events.open, this function
-- prepares every statement, so it has to run outside any transaction.
function enactment_log.open(db)
    sql.check(db, db:exec(SCHEMA), "Setting up the enactments")
    local self = setmetatable({db=db, statements={}}, EnactmentLog)
    self.insert = self:prepare("INSERT INTO enactments (number, enacted_in_entry, code, author, proposal, "
        .. "last_message) VALUES (?, ?, ?, ?, ?, ?)")
    self.select = self:prepare("SELECT enacted_in_entry, code, author, proposal, last_message FROM enactments "
        .. "WHERE number = ?")
    self.select_all = self:prepare("SELECT number, enacted_in_entry, code, author, proposal, last_message "
        .. "FROM enactments ORDER BY number")
    self.select_count = self:prepare("SELECT COALESCE(MAX(number), 0) FROM enactments")
    self.select_starting = self:prepare("SELECT COUNT(*) FROM enactments WHERE enacted_in_entry IS NULL")
    self.delete_after = self:prepare("DELETE FROM enactments WHERE enacted_in_entry > ?")
    self.delete_all = self:prepare("DELETE FROM enactments")
    return self
end

-- Keep an enactment with number `number`. `entry` is the number of the history entry that
-- enacts the code, or nil for a starting file. `author` is a person ID, or nil.
-- `proposal` is a proposal's reference, like "(Proposal 3)", or nil.
function EnactmentLog:add(number, entry, code, author, proposal, last_message)
    self:rows(self.insert, number, entry, code, author, proposal, last_message)
end

local function enactment_of(row, first)
    return {enacted_in_entry=row[first], code=row[first + 1], author=row[first + 2], proposal=row[first + 3],
        last_message=row[first + 4]}
end

-- The enactment with a number, or nil if there's no such enactment. The format is
-- {enacted_in_entry, code, author, proposal, last_message}.
function EnactmentLog:get(number)
    local row = self:rows(self.select, number)[1]
    return row and enactment_of(row, 1)
end

-- Every enactment, in order of their numbers, in the format of EnactmentLog:get
function EnactmentLog:all()
    local list = {}
    for i, row in ipairs(self:rows(self.select_all)) do list[i] = enactment_of(row, 2) end
    return list
end

-- The number of enactments
function EnactmentLog:count()
    return self:rows(self.select_count)[1][1]
end

-- The number of starting files
function EnactmentLog:starting()
    return self:rows(self.select_starting)[1][1]
end

-- Forget the enactments of the history entries after entry `entry`. Replaying the entries
-- enacts the code again.
function EnactmentLog:forget_after(entry)
    self:rows(self.delete_after, entry)
end

-- Forget every enactment, including the starting files. A game that starts over adds its
-- starting files again (see Sandbox.start).
function EnactmentLog:forget_all()
    self:rows(self.delete_all)
end

return enactment_log
