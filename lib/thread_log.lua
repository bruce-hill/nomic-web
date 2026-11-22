-- The threads (see (new thread $title) in kernel.nom). The threads are kept only in a
-- SQLite table:
--   threads: one row for each thread. A row has the thread's number, the number of the
--            history entry that started the thread (`started_in_entry`), and the number of
--            the last chat message before the thread started (`started_after_message`). A
--            row also has the thread's topic, like "(Proposal 7)", or NULL, and the
--            thread's title.
-- The table is in the database of the record of events (see events.lua). So writes to the
-- table join the same transactions as events, and a rollback undoes them too. The chat's
-- messages name their threads by reference, like "(Thread 3)" (see chat.lua).
local sql = require("sql")

local thread_log = {}

local SCHEMA = [[
CREATE TABLE IF NOT EXISTS threads (
    number INTEGER PRIMARY KEY,
    started_in_entry INTEGER NOT NULL,
    started_after_message INTEGER NOT NULL,
    topic TEXT,
    title TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS threads_by_started_in_entry ON threads (started_in_entry);
]]

local ThreadLog = {}
ThreadLog.__index = ThreadLog
sql.statements(ThreadLog, "the threads")

-- The threads in a SQLite database, given as an lsqlite3 connection. This function makes
-- the table if the database doesn't have it yet. Like events.open, this function prepares
-- every statement, so it has to run outside any transaction.
function thread_log.open(db)
    sql.check(db, db:exec(SCHEMA), "Setting up the threads")
    local self = setmetatable({db=db, statements={}}, ThreadLog)
    self.insert = self:prepare("INSERT INTO threads (number, started_in_entry, started_after_message, topic, title) "
        .. "VALUES ((SELECT COALESCE(MAX(number), 0) + 1 FROM threads), ?, ?, ?, ?) RETURNING number")
    self.select_all = self:prepare("SELECT started_after_message, topic, title FROM threads ORDER BY number")
    self.select_count = self:prepare("SELECT COALESCE(MAX(number), 0) FROM threads")
    self.delete_after = self:prepare("DELETE FROM threads WHERE started_in_entry > ?")
    return self
end

-- Keep a new thread, and return its number. `entry` is the number of the history entry
-- that starts it, and `after_message` is the number of the last chat message before it.
-- `topic` is a reference, or nil.
function ThreadLog:add(entry, after_message, topic, title)
    return self:rows(self.insert, entry, after_message, topic, title)[1][1]
end

-- Every thread, in order of their numbers. The format is {started, topic, title}.
-- `started` is the number of the last chat message before the thread started.
function ThreadLog:all()
    local list = {}
    for i, row in ipairs(self:rows(self.select_all)) do list[i] = {started=row[1], topic=row[2], title=row[3]} end
    return list
end

-- The number of threads
function ThreadLog:count()
    return self:rows(self.select_count)[1][1]
end

-- Forget the threads that the history entries after entry `entry` started. Replaying the
-- entries starts the threads again.
function ThreadLog:forget_after(entry)
    self:rows(self.delete_after, entry)
end

return thread_log
