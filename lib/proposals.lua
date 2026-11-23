-- The proposals (see (a new proposal of $code) in kernel.nom). The proposals are kept only
-- in a SQLite table:
--   proposals: one row for each proposal. A row has the proposal's number (`id`), the
--              number of the history entry that made the proposal (`made_in_entry`), and
--              that entry's time in milliseconds since 1970 (`made_at`). A row also has
--              the person ID of the proposal's author (`author`), or NULL if the proposal
--              has no author, and the proposal's code. `closed_in_entry` is the number of
--              the entry that closed the proposal, or NULL while the proposal is open.
-- The table is in the database of the record of events (see events.lua). So writes to the
-- table join the same transactions as events, and a rollback undoes them too.
--
-- Proposals are numbered from 1. A new proposal's number is one more than the largest
-- number that's kept. So when a replay makes proposals again after
-- ProposalLog:forget_after, the proposals get the same numbers.
local sql = require("sql")

local proposals = {}

local SCHEMA = [[
CREATE TABLE IF NOT EXISTS proposals (
    id INTEGER PRIMARY KEY,
    made_in_entry INTEGER NOT NULL,
    made_at INTEGER NOT NULL,
    author TEXT,
    code TEXT NOT NULL,
    closed_in_entry INTEGER
);
CREATE INDEX IF NOT EXISTS proposals_by_made_in_entry ON proposals (made_in_entry);
CREATE INDEX IF NOT EXISTS proposals_by_closed_in_entry ON proposals (closed_in_entry);
]]

local ProposalLog = {}
ProposalLog.__index = ProposalLog
sql.statements(ProposalLog, "the proposals")

-- The proposals in a SQLite database, given as an lsqlite3 connection. This function makes
-- the table if the database doesn't have it yet. Like events.open, this function prepares
-- every statement, so it has to run outside any transaction.
function proposals.open(db)
    sql.check(db, db:exec(SCHEMA), "Setting up the proposals")
    local self = setmetatable({db=db, statements={}}, ProposalLog)
    self.insert = self:prepare("INSERT INTO proposals (id, made_in_entry, made_at, author, code) "
        .. "VALUES ((SELECT COALESCE(MAX(id), 0) + 1 FROM proposals), ?, ?, ?, ?) RETURNING id")
    self.select = self:prepare("SELECT made_in_entry, made_at, author, code, closed_in_entry "
        .. "FROM proposals WHERE id = ?")
    self.select_count = self:prepare("SELECT COALESCE(MAX(id), 0) FROM proposals")
    self.select_open_count = self:prepare("SELECT COUNT(*) FROM proposals WHERE closed_in_entry IS NULL")
    self.update_closed = self:prepare("UPDATE proposals SET closed_in_entry = ? WHERE id = ?")
    self.delete_after = self:prepare("DELETE FROM proposals WHERE made_in_entry > ?")
    self.reopen_after = self:prepare("UPDATE proposals SET closed_in_entry = NULL WHERE closed_in_entry > ?")
    return self
end

-- Keep a new proposal, and return its number. `entry` is the number of the history entry
-- that makes it, and `time` is the entry's time. `author` is a person ID, or nil.
function ProposalLog:add(entry, time, author, code)
    return self:rows(self.insert, entry, time, author, code)[1][1]
end

-- The proposal with a number, or nil if there's no such proposal. The format is
-- {made_in_entry, made_at, author, code, closed_in_entry}.
function ProposalLog:get(id)
    local row = self:rows(self.select, id)[1]
    if not row then return nil end
    return {made_in_entry=row[1], made_at=row[2], author=row[3], code=row[4], closed_in_entry=row[5]}
end

-- The number of proposals
function ProposalLog:count()
    return self:rows(self.select_count)[1][1]
end

-- The number of open proposals
function ProposalLog:open_count()
    return self:rows(self.select_open_count)[1][1]
end

-- Close a proposal in history entry `entry`. With nil for `entry`, the proposal is open
-- again.
function ProposalLog:set_closed(id, entry)
    self:rows(self.update_closed, entry, id)
end

-- Forget what the history entries after entry `entry` did to the proposals. The proposals
-- that those entries made are forgotten, and the proposals that they closed are open
-- again. Replaying the entries does the same things again.
function ProposalLog:forget_after(entry)
    self:rows(self.delete_after, entry)
    self:rows(self.reopen_after, entry)
end

return proposals
