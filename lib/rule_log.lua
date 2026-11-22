-- The rules in force (see Sandbox:enact). The rules are kept only in SQLite tables:
--   rules: one row for each rule. A row has the rule's number, the number of the history
--          entry that enacted the rule (`enacted_in_entry`), the rule's code, the person ID
--          of the rule's author (`author`), and the number of the last chat message that
--          the rule could read when it was enacted (`last_message`). `enacted_in_entry`
--          and `author` are NULL for a starting rule, and `last_message` is 0.
--   held_mandates: one row for each mandate that a rule holds (see authorize with). A row
--                  has the rule's number and the mandate's stub.
-- The tables are in the database of the record of events (see events.lua). So writes to
-- the tables join the same transactions as events, and a rollback undoes them too.
local sql = require("sql")

local rule_log = {}

local SCHEMA = [[
CREATE TABLE IF NOT EXISTS rules (
    number INTEGER PRIMARY KEY,
    enacted_in_entry INTEGER,
    code TEXT NOT NULL,
    author TEXT,
    last_message INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS rules_by_enacted_in_entry ON rules (enacted_in_entry);
CREATE TABLE IF NOT EXISTS held_mandates (
    rule INTEGER NOT NULL,
    mandate TEXT NOT NULL,
    PRIMARY KEY (rule, mandate)
);
]]

local RuleLog = {}
RuleLog.__index = RuleLog
sql.statements(RuleLog, "the rules")

-- The rules in a SQLite database, given as an lsqlite3 connection. This function makes the
-- tables if the database doesn't have them yet. Like events.open, this function prepares
-- every statement, so it has to run outside any transaction.
function rule_log.open(db)
    sql.check(db, db:exec(SCHEMA), "Setting up the rules")
    local self = setmetatable({db=db, statements={}}, RuleLog)
    self.insert = self:prepare("INSERT INTO rules (number, enacted_in_entry, code, author, last_message) "
        .. "VALUES (?, ?, ?, ?, ?)")
    self.insert_held = self:prepare("INSERT OR IGNORE INTO held_mandates (rule, mandate) VALUES (?, ?)")
    self.select = self:prepare("SELECT enacted_in_entry, code, author, last_message FROM rules WHERE number = ?")
    self.select_all = self:prepare("SELECT number, enacted_in_entry, code, author, last_message FROM rules "
        .. "ORDER BY number")
    self.select_count = self:prepare("SELECT COALESCE(MAX(number), 0) FROM rules")
    self.select_starting = self:prepare("SELECT COUNT(*) FROM rules WHERE enacted_in_entry IS NULL")
    self.select_held = self:prepare("SELECT mandate FROM held_mandates WHERE rule = ?")
    self.select_all_held = self:prepare("SELECT rule, mandate FROM held_mandates")
    self.delete_held_after = self:prepare("DELETE FROM held_mandates WHERE rule IN "
        .. "(SELECT number FROM rules WHERE enacted_in_entry > ?)")
    self.delete_after = self:prepare("DELETE FROM rules WHERE enacted_in_entry > ?")
    self.delete_all_held = self:prepare("DELETE FROM held_mandates")
    self.delete_all = self:prepare("DELETE FROM rules")
    return self
end

-- Keep a rule with number `number`. `entry` is the number of the history entry that
-- enacts it, or nil for a starting rule. `author` is a person ID, or nil.
function RuleLog:add(number, entry, code, author, last_message)
    self:rows(self.insert, number, entry, code, author, last_message)
end

-- Keep the mandates that a rule holds. `held` is a set of mandates' stubs.
function RuleLog:hold(number, held)
    for mandate in next, held do self:rows(self.insert_held, number, mandate) end
end

local function rule_of(row, first)
    return {enacted_in_entry=row[first], code=row[first + 1], author=row[first + 2], last_message=row[first + 3]}
end

-- The rule with a number, or nil if there's no such rule. The format is
-- {enacted_in_entry, code, author, last_message}.
function RuleLog:get(number)
    local row = self:rows(self.select, number)[1]
    return row and rule_of(row, 1)
end

-- Every rule, in order of their numbers, in the format of RuleLog:get
function RuleLog:all()
    local list = {}
    for i, row in ipairs(self:rows(self.select_all)) do list[i] = rule_of(row, 2) end
    return list
end

-- The number of rules
function RuleLog:count()
    return self:rows(self.select_count)[1][1]
end

-- The number of starting rules
function RuleLog:starting()
    return self:rows(self.select_starting)[1][1]
end

-- The mandates that a rule holds, as a set of stubs
function RuleLog:held(number)
    local held = {}
    for _, row in ipairs(self:rows(self.select_held, number)) do held[row[1]] = true end
    return held
end

-- The mandates that each rule holds, as a set of stubs, by the rule's number. Rules that
-- hold nothing aren't in the result.
function RuleLog:all_held()
    local by_rule = {}
    for _, row in ipairs(self:rows(self.select_all_held)) do
        by_rule[row[1]] = by_rule[row[1]] or {}
        by_rule[row[1]][row[2]] = true
    end
    return by_rule
end

-- Forget the rules that the history entries after entry `entry` enacted. Replaying the
-- entries enacts the rules again.
function RuleLog:forget_after(entry)
    self:rows(self.delete_held_after, entry)
    self:rows(self.delete_after, entry)
end

-- Forget every rule, including the starting rules. A game that starts over adds its
-- starting rules again (see Sandbox.new).
function RuleLog:forget_all()
    self:rows(self.delete_all_held)
    self:rows(self.delete_all)
end

return rule_log
