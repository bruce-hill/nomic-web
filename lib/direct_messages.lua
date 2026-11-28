-- The direct messages between people (see the sealed-dms invariant). A direct message is
-- between two people, so the store keeps each pair's messages together. The store is only
-- SQLite tables, and nothing about them is in the game's history, in the record of
-- events, or in a sandbox. A replay and a revert never touch them. The tables are:
--   dm_messages: one row for each message. A row has the pair's IDs in sorted order
--                (`low` and `high`), the message's number in the pair's messages (`seq`,
--                counting from 1), the sender's ID, the time in milliseconds since 1970
--                and the text. A message's number reveals nothing about other people's
--                messages.
--   dm_reads: one row for each person and other person who have exchanged messages. A row
--             has the `seq` of the last message from the other person that the person
--             read.
--   dm_blocks: one row for each person (`blocker`) and each person that they blocked
--              (`blocked`). Neither person can message the other while the block lasts.
--              Only the blocker knows about a block, so blocks are here and not in the
--              game.
--   dm_reports: one row for each report of a message. A row has the report's number
--               (`id`), the reporter's ID, the sender's ID, the reported message's `seq`,
--               the reporter's note and the time. The game knows only that the reporter
--               reported the sender, with the report's number as evidence (see
--               Game:dm_report). The kernel shows the evidence only to the people that
--               the rules allow. Numbers are never used again, even after a report is
--               removed.
-- Like events.open, this module prepares every statement when it opens, so it has to open
-- outside any transaction. The module never writes while the sandbox works out a view,
-- because that transaction is always rolled back.
local sqlite3 = require("lsqlite3")
local sql = require("sql")

local direct_messages = {}

local MAX_TEXT = 4000         -- bytes in a message
local MAX_PER_MINUTE = 30     -- tries to send a message that one person can make in a minute
local PREVIEW = 200       -- the most characters of a conversation's last message that a list has
local QUOTED = 5          -- the messages before a reported message that a report's evidence has
local PAGE = 50               -- the most messages that one page of a pair's messages has
direct_messages.MAX_TEXT, direct_messages.PAGE = MAX_TEXT, PAGE

local SCHEMA = {
    "CREATE TABLE IF NOT EXISTS dm_messages (low TEXT NOT NULL, high TEXT NOT NULL, seq INTEGER NOT NULL, "
        .. "sender TEXT NOT NULL, time INTEGER NOT NULL, text TEXT NOT NULL, PRIMARY KEY (low, high, seq)) "
        .. "WITHOUT ROWID",
    "CREATE INDEX IF NOT EXISTS dm_messages_by_high ON dm_messages (high, low, seq)",
    "CREATE TABLE IF NOT EXISTS dm_reads (person TEXT NOT NULL, other TEXT NOT NULL, last_read INTEGER NOT NULL, "
        .. "PRIMARY KEY (person, other)) WITHOUT ROWID",
    "CREATE TABLE IF NOT EXISTS dm_blocks (blocker TEXT NOT NULL, blocked TEXT NOT NULL, "
        .. "PRIMARY KEY (blocker, blocked)) WITHOUT ROWID",
    "CREATE TABLE IF NOT EXISTS dm_reports (id INTEGER PRIMARY KEY AUTOINCREMENT, reporter TEXT NOT NULL, "
        .. "sender TEXT NOT NULL, seq INTEGER NOT NULL, note TEXT NOT NULL, time INTEGER NOT NULL)",
}

local DirectMessages = {}
DirectMessages.__index = DirectMessages
sql.statements(DirectMessages, "the direct messages")
local check = sql.check

-- The direct messages in a SQLite database, given as an lsqlite3 connection. This
-- function makes the tables if the database doesn't have them yet.
function direct_messages.open(db)
    for _, statement in ipairs(SCHEMA) do check(db, db:exec(statement), "Setting up the direct messages") end
    local self = setmetatable({db=db, statements={}, tries={}}, DirectMessages)
    self.insert = self:prepare("INSERT INTO dm_messages (low, high, seq, sender, time, text) "
        .. "SELECT ?1, ?2, COALESCE(MAX(seq), 0) + 1, ?3, ?4, ?5 FROM dm_messages WHERE low = ?1 AND high = ?2 "
        .. "RETURNING seq")
    self.select_last = self:prepare("SELECT COALESCE(MAX(seq), 0) FROM dm_messages WHERE low = ?1 AND high = ?2")
    self.select_page = self:prepare("SELECT seq, sender, time, text FROM dm_messages WHERE low = ?1 AND high = ?2 "
        .. "AND (?3 IS NULL OR seq < ?3) ORDER BY seq DESC LIMIT ?4")
    self.select_last_read = self:prepare("SELECT last_read FROM dm_reads WHERE person = ?1 AND other = ?2")
    self.upsert_read = self:prepare("INSERT INTO dm_reads (person, other, last_read) VALUES (?1, ?2, ?3) "
        .. "ON CONFLICT (person, other) DO UPDATE SET last_read = MAX(last_read, excluded.last_read)")
    self.insert_block = self:prepare("INSERT OR IGNORE INTO dm_blocks (blocker, blocked) VALUES (?1, ?2)")
    self.delete_block = self:prepare("DELETE FROM dm_blocks WHERE blocker = ?1 AND blocked = ?2")
    self.select_blocks = self:prepare("SELECT blocked FROM dm_blocks WHERE blocker = ?1 ORDER BY blocked")
    self.select_blocked = self:prepare("SELECT 1 FROM dm_blocks WHERE (blocker = ?1 AND blocked = ?2) "
        .. "OR (blocker = ?2 AND blocked = ?1)")
    self.insert_report = self:prepare("INSERT INTO dm_reports (reporter, sender, seq, note, time) "
        .. "VALUES (?1, ?2, ?3, ?4, ?5) RETURNING id")
    self.delete_report = self:prepare("DELETE FROM dm_reports WHERE id = ?1")
    self.select_report = self:prepare("SELECT reporter, sender, seq, note, time FROM dm_reports WHERE id = ?1")
    -- Each pair that has a message with the person in it, with the pair's last message
    -- and the number of messages from the other person that the person hasn't read
    self.select_list = self:prepare("SELECT m.low, m.high, m.seq, m.sender, m.time, "
        .. "substr(m.text, 1, " .. PREVIEW .. "), "
        .. "(SELECT COUNT(*) FROM dm_messages u WHERE u.low = m.low AND u.high = m.high AND u.sender <> ?1 "
        .. "AND u.seq > COALESCE((SELECT r.last_read FROM dm_reads r WHERE r.person = ?1 "
        .. "AND r.other = CASE WHEN m.low = ?1 THEN m.high ELSE m.low END), 0)) "
        .. "FROM dm_messages m WHERE (m.low = ?1 OR m.high = ?1) AND m.seq = "
        .. "(SELECT MAX(x.seq) FROM dm_messages x WHERE x.low = m.low AND x.high = m.high) "
        .. "ORDER BY m.time DESC, m.seq DESC")
    return self
end

-- A store in a database of its own, for a game that isn't saved, like a test's game. The
-- messages are lost when the store is closed.
function direct_messages.in_memory()
    local store = direct_messages.open(sqlite3.open_memory())
    store.owns_db = true
    return store
end

-- The pair of IDs in sorted order
local function pair(a, b)
    if a < b then return a, b end
    return b, a
end

-- The problem with some text as a message, or nil if the text can be a message. The text
-- is nonblank, and it's valid UTF-8 of at most MAX_TEXT bytes.
function direct_messages.problem_with(text)
    if type(text) ~= "string" then return "A message has to be text." end
    if not string.find(text, "%S") then return "A message can't be blank." end
    if #text > MAX_TEXT then return "A message can have at most " .. MAX_TEXT .. " bytes." end
    if not utf8.len(text) then return "A message has to be valid text." end
end

-- Whether a person has tried to send too many messages in the last minute. If not, this
-- method counts a try at `time`, which is in milliseconds since 1970. With `most` and
-- `milliseconds`, the limit is that many tries in that long. The key can be any text, like
-- "report " and a person's ID, to limit another kind of try. A person's tries
-- include the ones that the rules refused, so refused tries can't use up the game's time.
function DirectMessages:is_too_fast(person, time, most, milliseconds)
    most, milliseconds = most or MAX_PER_MINUTE, milliseconds or 60000
    local tries = {}
    for _, tried in ipairs(self.tries[person] or {}) do
        if tried > time - milliseconds then tries[#tries + 1] = tried end
    end
    self.tries[person] = tries
    if #tries >= most then return true end
    tries[#tries + 1] = time
    return false
end

-- Store a message from one person to another at `time`, in milliseconds since 1970. The
-- people have to be different. The result is the message as {seq, sender, time, text}.
-- The sender has read the other person's messages up to the new one.
function DirectMessages:send(sender, recipient, text, time)
    assert(sender ~= recipient, "A person can't message themselves.")
    local low, high = pair(sender, recipient)
    local seq = self:rows(self.insert, low, high, sender, time, text)[1][1]
    self:rows(self.upsert_read, sender, recipient, seq)
    return {seq=seq, sender=sender, time=time, text=text}
end

-- A page of the messages between two people, in chronological order (max: PAGE). If
-- `before` is given, the page has the messages before the one with that number.
-- Otherwise, the page has the latest messages. The second result says whether there are
-- older messages. The message format is {seq, sender, time, text}.
function DirectMessages:history(person, other, before)
    local low, high = pair(person, other)
    local list = {}
    for _, row in ipairs(self:rows(self.select_page, low, high, before, PAGE + 1)) do
        table.insert(list, 1, {seq=row[1], sender=row[2], time=row[3], text=row[4]})
    end
    local more = #list > PAGE
    if more then table.remove(list, 1) end
    return list, more
end

-- The people that a person has exchanged messages with, the person's latest conversation
-- first. The format is {with, last, unread}. `with` is the other person's ID. `last` is
-- the pair's last message, as {seq, sender, time, text}. `unread` is the number of
-- messages from the other person that the person hasn't read.
function DirectMessages:list(person)
    local list = {}
    for _, row in ipairs(self:rows(self.select_list, person)) do
        list[#list + 1] = {with=row[1] == person and row[2] or row[1],
            last={seq=row[3], sender=row[4], time=row[5], text=row[6]}, unread=row[7]}
    end
    return list
end

-- Store a report of the message numbered `seq` from `sender` to `reporter`, with the
-- reporter's note, at `time`. The result is the report's number, or nil if the pair has
-- no such message from `sender`.
function DirectMessages:add_report(reporter, sender, seq, note, time)
    local low, high = pair(reporter, sender)
    local rows = self:rows(self.select_page, low, high, seq + 1, 1)
    if not rows[1] or rows[1][1] ~= seq or rows[1][2] ~= sender then return nil end
    return self:rows(self.insert_report, reporter, sender, seq, note, time)[1][1]
end

-- Remove a report, like a report that the rules refused (see Game:dm_report)
function DirectMessages:remove_report(id)
    self:rows(self.delete_report, id)
end

-- The evidence of a report, or nil if there's no report with the number `id`. The format
-- is {reporter, sender, note, time, quotes}. `quotes` has the reported message and up to
-- QUOTED messages before it, oldest first, as {sender, time, text}. The messages come
-- from the store, so the reporter can't change them.
function DirectMessages:evidence(id)
    local row = self:rows(self.select_report, id)[1]
    if not row then return nil end
    local reporter, sender, seq = row[1], row[2], row[3]
    local low, high = pair(reporter, sender)
    local quotes = {}
    for _, message in ipairs(self:rows(self.select_page, low, high, seq + 1, QUOTED + 1)) do
        table.insert(quotes, 1, {sender=message[2], time=message[3], text=message[4]})
    end
    return {reporter=reporter, sender=sender, note=row[4], time=row[5], quotes=quotes}
end

-- Record that a person has read the messages from another person up to the one numbered
-- `seq`. A number past the pair's last message counts as the last message. A pair without
-- messages stays as it was.
function DirectMessages:read(person, other, seq)
    local low, high = pair(person, other)
    local last = self:rows(self.select_last, low, high)[1][1]
    if last == 0 or math.type(seq) ~= "integer" or seq < 1 then return end
    self:rows(self.upsert_read, person, other, math.min(seq, last))
end

-- Block or unblock a person. `blocked` is true to block the other person, or false to
-- unblock them. Blocking a person twice is the same as once.
function DirectMessages:block(person, other, blocked)
    self:rows(blocked and self.insert_block or self.delete_block, person, other)
end

-- The IDs of the people that a person blocked, in sorted order
function DirectMessages:blocks(person)
    local list = {}
    for _, row in ipairs(self:rows(self.select_blocks, person)) do list[#list + 1] = row[1] end
    return list
end

-- Whether either of two people blocked the other
function DirectMessages:is_blocked_between(a, b)
    return self:rows(self.select_blocked, a, b)[1] ~= nil
end

-- Finalize the store's statements. If the store owns its database, close the database too
-- (see direct_messages.in_memory).
function DirectMessages:close()
    self:finalize()
    if self.owns_db then self.db:close() end
end

return direct_messages
