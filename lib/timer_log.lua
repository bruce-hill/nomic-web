-- The timers (see timers.lua). The timers are kept only in SQLite tables:
--   timers: one row for each timer. A row has the timer's number, the number of the history
--           entry that scheduled the timer (`scheduled_in_entry`), the stub of the action
--           that the timer runs (`action`), and the action's arguments. The arguments
--           are kept as store.serialize_args saves them. `interval` is the milliseconds
--           between the timer's runs, or NULL for a timer that goes off once.
--           `ended_in_entry` is the number of the entry that cancelled the timer or ran it
--           for the last time, or NULL while the timer is scheduled.
--   timer_dues: the times that each timer was due. A row has the timer's number, the number
--               of the entry that set the due time (`set_in_entry`), and the due time in
--               milliseconds since 1970. Scheduling a timer sets its first due time, and
--               each run of a repeating timer sets the next one. A timer is due at the time
--               in its row with the latest entry. An entry sets each timer's due time at
--               most once, so the table grows with the alarm entries in the history.
-- The tables are in the database of the record of events (see events.lua). So writes to
-- the tables join the same transactions as events, and a rollback undoes them too.
local sql = require("sql")
local store = require("store")

local timer_log = {}

local SCHEMA = [[
CREATE TABLE IF NOT EXISTS timers (
    number INTEGER PRIMARY KEY,
    scheduled_in_entry INTEGER NOT NULL,
    action TEXT NOT NULL,
    args TEXT NOT NULL,
    interval INTEGER,
    ended_in_entry INTEGER
);
CREATE INDEX IF NOT EXISTS timers_by_scheduled_in_entry ON timers (scheduled_in_entry);
CREATE INDEX IF NOT EXISTS timers_by_ended_in_entry ON timers (ended_in_entry);
CREATE TABLE IF NOT EXISTS timer_dues (
    timer INTEGER NOT NULL,
    set_in_entry INTEGER NOT NULL,
    due INTEGER NOT NULL,
    PRIMARY KEY (timer, set_in_entry)
);
CREATE INDEX IF NOT EXISTS timer_dues_by_set_in_entry ON timer_dues (set_in_entry);
]]

-- The scheduled timers with their due times, as SQL that a condition completes
local SCHEDULED = "SELECT t.number, t.action, t.args, t.interval, d.due FROM timers t JOIN timer_dues d "
    .. "ON d.timer = t.number AND d.set_in_entry = (SELECT MAX(set_in_entry) FROM timer_dues WHERE timer = t.number) "
    .. "WHERE t.ended_in_entry IS NULL"

local TimerLog = {}
TimerLog.__index = TimerLog
sql.statements(TimerLog, "the timers")

-- The timers in a SQLite database, given as an lsqlite3 connection. This function makes
-- the tables if the database doesn't have them yet. Like events.open, this function
-- prepares every statement, so it has to run outside any transaction.
function timer_log.open(db)
    sql.check(db, db:exec(SCHEMA), "Setting up the timers")
    local self = setmetatable({db=db, statements={}}, TimerLog)
    self.insert = self:prepare("INSERT INTO timers (number, scheduled_in_entry, action, args, interval) "
        .. "VALUES ((SELECT COALESCE(MAX(number), 0) + 1 FROM timers), ?, ?, ?, ?) RETURNING number")
    self.set_due = self:prepare("INSERT OR REPLACE INTO timer_dues (timer, set_in_entry, due) VALUES (?, ?, ?)")
    self.end_timer = self:prepare("UPDATE timers SET ended_in_entry = ? WHERE number = ?")
    self.cancel_action = self:prepare("UPDATE timers SET ended_in_entry = ? "
        .. "WHERE action = ? AND ended_in_entry IS NULL")
    self.select_next = self:prepare(SCHEDULED .. " AND t.scheduled_in_entry < ? AND d.due <= ? "
        .. "ORDER BY d.due, t.number LIMIT 1")
    self.select_next_due = self:prepare("SELECT MIN(due) FROM (" .. SCHEDULED .. ")")
    self.delete_dues_after = self:prepare("DELETE FROM timer_dues WHERE set_in_entry > ?")
    self.delete_after = self:prepare("DELETE FROM timers WHERE scheduled_in_entry > ?")
    self.reopen_after = self:prepare("UPDATE timers SET ended_in_entry = NULL WHERE ended_in_entry > ?")
    return self
end

-- Keep a new timer, and return its number. `entry` is the number of the history entry
-- that schedules it. `args` is a list of data, and id_of(v) is the ID of the person v, or
-- nil if v isn't a person. `due` and `interval` are in milliseconds, and `interval` is nil
-- for a timer that goes off once. This function fails if the arguments aren't data. The
-- error names the arguments with `name` (see store.serialize_args).
function TimerLog:add(entry, action, args, id_of, name, due, interval)
    local text = store.serialize_args(args, id_of, name)
    local number = self:rows(self.insert, entry, action, text, interval)[1][1]
    self:rows(self.set_due, number, entry, due)
    return number
end

-- The timer that's due next among the timers that entries before entry `entry` scheduled,
-- if it's due by `now`. The format is {number, action, args, interval, due}. person(id)
-- gives the person with each ID in the arguments. The result is nil if no such timer is
-- due. Timers that are due at the same time come in the order that they were scheduled.
function TimerLog:next(entry, now, person)
    local row = self:rows(self.select_next, entry, now)[1]
    if not row then return nil end
    return {number=row[1], action=row[2], args=store.deserialize_args(row[3], person), interval=row[4], due=row[5]}
end

-- When the next timer is due, or nil if no timer is scheduled
function TimerLog:next_due()
    return self:rows(self.select_next_due)[1][1]
end

-- Set when a timer is next due, in entry `entry`
function TimerLog:set_next_due(number, entry, due)
    self:rows(self.set_due, number, entry, due)
end

-- End a timer in entry `entry`
function TimerLog:finish(number, entry)
    self:rows(self.end_timer, entry, number)
end

-- End every scheduled timer that runs an action, in entry `entry`
function TimerLog:cancel(action, entry)
    self:rows(self.cancel_action, entry, action)
end

-- Forget what the history entries after entry `entry` did to the timers. The timers that
-- those entries scheduled are forgotten, the due times that they set are forgotten, and the
-- timers that they ended are scheduled again. Replaying the entries does the same things
-- again.
function TimerLog:forget_after(entry)
    self:rows(self.delete_dues_after, entry)
    self:rows(self.delete_after, entry)
    self:rows(self.reopen_after, entry)
end

return timer_log
