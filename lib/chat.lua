-- The chat. The chat holds every message that the game has posted (see (post $message to
-- $people) in sandbox.lua). The messages are kept only in SQLite tables, in the same
-- database as the record of events:
--   messages: one row for each message, numbered in the order that they were posted. A
--             row has the seq of the entry that posted the message. The seq is
--             the entry's position in the history. A row also has the entry's time in
--             milliseconds since 1970. `sender` is a person's ID for chat, or NULL for a
--             message from the game. `private` says whether the message is private (see
--             (psst $people $message)). `text` is the message's text. `parts` is the
--             message's widgets as JSON. `parts` is non-NULL only for a view from the game
--             (see kernel_post_view in sandbox.lua). `thread` is the reference that the
--             message's thread is about, like "(Proposal 7)", or NULL for a message in the
--             general chat.
--   recipients: the people that each message was posted to, with one row for each person
--   reverts: each time the game was put back as it was (see Game:revert). A row has the
--            seq of the revert entry and the seq of the entry that the revert went back
--            to.
--   marks: the changes to messages after they were posted, in order. A mark
--          censors a message ("censor") with a reason, or uncensors it
--          ("uncensor"). Each mark has the seq of the entry that made the mark.
-- A message that's posted to many people is kept once, with a recipient row for each
-- person. Messages stay when the game is put back as it was. The messages from entries
-- that a revert undid are on a timeline that was undone (see Chat:undone). A later revert
-- that puts those entries back also puts their messages back. Messages are written
-- in the transaction that saves their entry, like the events (see Game:commit). So an
-- entry that isn't saved posted nothing. Marks are kept the same way, and a mark from an
-- entry that was undone is undone too.
--
-- The rules can read messages (see Chat:message), but the rules can't read marks. Only
-- the page shows marks. The values that the rules read have to be the same when the
-- history is replayed. Marks on timelines that were undone, or marks from later entries,
-- would change those values.
--
-- chat.open prepares every statement outside any transaction, for the reasons in
-- events.lua.
local sql = require("sql")
local json = require("json")

local chat = {}

local SCHEMA = [[
CREATE TABLE IF NOT EXISTS messages (
    id INTEGER PRIMARY KEY,
    seq INTEGER NOT NULL,
    time INTEGER NOT NULL,
    sender TEXT,
    private INTEGER NOT NULL,
    text TEXT NOT NULL,
    parts TEXT,
    thread TEXT
);
CREATE TABLE IF NOT EXISTS recipients (
    message INTEGER NOT NULL,
    person TEXT
);
CREATE INDEX IF NOT EXISTS recipients_by_person ON recipients (person, message);
CREATE TABLE IF NOT EXISTS reverts (
    seq INTEGER PRIMARY KEY,
    revert_to INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS marks (
    message INTEGER NOT NULL,
    seq INTEGER NOT NULL,
    kind TEXT NOT NULL,
    value TEXT
);
CREATE INDEX IF NOT EXISTS marks_by_message ON marks (message);
CREATE INDEX IF NOT EXISTS marks_by_seq ON marks (seq);
]]

local Chat = {}
Chat.__index = Chat
sql.statements(Chat, "the chat")

-- The chat in a SQLite database, given as an lsqlite3 connection. This function makes the
-- chat's tables if the database doesn't have them yet.
function chat.open(db)
    sql.check(db, db:exec(SCHEMA), "Setting up the chat")
    local self = setmetatable({db=db, statements={}}, Chat)
    self.insert = self:prepare("INSERT INTO messages (seq, time, sender, private, text, parts, thread) "
        .. "VALUES (?, ?, ?, ?, ?, ?, ?)")
    self.insert_recipient = self:prepare("INSERT INTO recipients (message, person) VALUES (?, ?)")
    self.insert_revert = self:prepare("INSERT INTO reverts (seq, revert_to) VALUES (?, ?)")
    self.select_reverts = self:prepare("SELECT seq, revert_to FROM reverts ORDER BY seq DESC")
    self.select_latest = self:prepare("SELECT COALESCE(MAX(id), 0) FROM messages")
    self.insert_mark = self:prepare("INSERT INTO marks (message, seq, kind, value) VALUES (?, ?, ?, ?)")
    self.select_marks = self:prepare("SELECT message, seq, kind, value FROM marks "
        .. "WHERE message BETWEEN ? AND ? ORDER BY rowid")
    self.select_marked = self:prepare("SELECT DISTINCT message FROM marks WHERE seq > ? AND seq < ?")
    self.select_message = self:prepare("SELECT id, seq, time, sender, private, text, parts, thread FROM messages "
        .. "WHERE id = ?")
    self.select_recipients = self:prepare("SELECT person FROM recipients WHERE message = ? ORDER BY rowid")
    self.select_recent = self:prepare("SELECT id, seq, time, sender, private, text, parts, thread FROM messages "
        .. "WHERE id IN (SELECT message FROM recipients JOIN messages ON messages.id = message "
        .. "WHERE person = ?1 AND thread IS NULL ORDER BY message DESC LIMIT ?2) ORDER BY id")
    -- (Everyone can read a non-private message in a thread, whoever the message was
    -- posted to.)
    local readable = "(private = 0 OR id IN (SELECT message FROM recipients WHERE person = ?1))"
    self.select_thread = self:prepare("SELECT id, seq, time, sender, private, text, parts, thread FROM messages "
        .. "WHERE id IN (SELECT id FROM messages WHERE thread = ?3 AND " .. readable
        .. " ORDER BY id DESC LIMIT ?2) ORDER BY id")
    self.select_threads = self:prepare("SELECT thread, MAX(id) FROM messages WHERE thread IS NOT NULL AND "
        .. readable .. " GROUP BY thread")
    self.select_all_threads = self:prepare("SELECT DISTINCT thread FROM messages WHERE thread IS NOT NULL "
        .. "ORDER BY thread")
    return self
end

-- Keep the messages that entry number `seq` posted at `time`. The message format is
-- {text, from, private, parts, thread, to}. `to` is a list of the IDs of the people that
-- the message was posted to. This function sets each message's `id` to its number.
function Chat:post(seq, time, messages)
    for _, message in ipairs(messages) do
        self:rows(self.insert, seq, time, message.from, message.private and 1 or 0, message.text,
            message.parts and json.encode(message.parts), message.thread)
        message.id = self.db:last_insert_rowid()
        for _, person in ipairs(message.to) do self:rows(self.insert_recipient, message.id, person) end
    end
end

-- Record that entry number `seq` put the game back as it was after entry number `to`
function Chat:revert(seq, to)
    self:rows(self.insert_revert, seq, to)
end

-- The spans of entries that are on timelines that were undone. The messages of the
-- entries in the spans are undone too. The span format is {after, before}, and the spans
-- are newest first. A span holds the entries after `after` and before `before`. `before`
-- is the revert that undid the entries. This function goes back from the last entry. Each
-- revert skips back to the entry that it went back to. The entries that the
-- revert skipped are undone, along with any reverts among the skipped entries.
function Chat:undone()
    local spans, upto = {}, math.huge
    for _, row in ipairs(self:rows(self.select_reverts)) do
        local seq, to = row[1], row[2]
        if seq <= upto then
            spans[#spans + 1] = {to, seq}
            upto = to
        end
    end
    return spans
end

-- The number of the last message, or 0
function Chat:latest()
    return self:rows(self.select_latest)[1][1]
end

-- The most recent messages that a person can read in chronological order (max: `limit`).
-- People can read general chat messages sent to the person, non-private messages in
-- threads, and private messages sent to the person. The messages come from `thread`, or
-- from the general chat if `thread` is nil. The message format is {id, seq, time, text,
-- from, private, parts, thread}. `private` is true or nil. `parts` is non-nil only for
-- messages with views.
function Chat:recent(person, limit, thread)
    local list = {}
    local rows = thread and self:rows(self.select_thread, person, limit, thread)
        or self:rows(self.select_recent, person, limit)
    for i, row in ipairs(rows) do
        list[i] = {id=row[1], seq=row[2], time=row[3], from=row[4], private=row[5] ~= 0 or nil, text=row[6],
            parts=row[7] and json.decode(row[7]), thread=row[8]}
    end
    return list
end

-- The number of the last message that a person can read in each thread, keyed by the
-- thread's reference
function Chat:threads(person)
    local last = {}
    for _, row in ipairs(self:rows(self.select_threads, person)) do last[row[1]] = row[2] end
    return last
end

-- Every thread that has a message, by the reference that the thread is about, in
-- alphabetical order
function Chat:all_threads()
    local list = {}
    for i, row in ipairs(self:rows(self.select_all_threads)) do list[i] = row[1] end
    return list
end

-- The message with the number `id`, or nil if there's no such message. The message format
-- is {id, seq, time, text, from, private, parts, thread, to}, like Chat:recent's. `to` is
-- a list of the IDs of the people that the message was posted to.
function Chat:message(id)
    local row = self:rows(self.select_message, id)[1]
    if not row then return nil end
    local to = {}
    for i, recipient in ipairs(self:rows(self.select_recipients, id)) do to[i] = recipient[1] end
    return {id=row[1], seq=row[2], time=row[3], from=row[4], private=row[5] ~= 0 or nil, text=row[6],
        parts=row[7] and json.decode(row[7]), thread=row[8], to=to}
end

-- Whether a message (as Chat:message gives it) was posted to a person. A non-private
-- message in a thread counts as posted to everyone.
function chat.was_sent(message, person)
    if message.thread and not message.private then return true end
    for _, id in ipairs(message.to) do
        if id == person then return true end
    end
    return false
end

-- Keep the marks that entry number `seq` made on messages. The mark format is
-- {message, kind, value} (see the marks table).
function Chat:mark(seq, marks)
    for _, mark in ipairs(marks) do
        self:rows(self.insert_mark, mark.message, seq, mark.kind, mark.value)
    end
end

-- Whether entry number `seq` is on a timeline that was undone, according to `spans` (from
-- Chat:undone)
local function is_undone(spans, seq)
    for _, span in ipairs(spans) do
        if seq > span[1] and seq < span[2] then return true end
    end
    return false
end

-- The totals of the marks that weren't undone on some messages, keyed by the messages'
-- numbers. The total format is {id, censored}. `censored` is the reason that the message
-- is censored, or nil. `spans` is from Chat:undone. If `spans` is nil, this function
-- calls Chat:undone. This function reads the marks of all of the messages in one query,
-- from the first message's marks to the last's.
function Chat:marks_of(ids, spans)
    spans = spans or self:undone()
    local marks, first, last = {}, math.huge, 0
    for _, id in ipairs(ids) do
        marks[id] = {id=id}
        first, last = math.min(first, id), math.max(last, id)
    end
    for _, row in ipairs(#ids > 0 and self:rows(self.select_marks, first, last) or {}) do
        local message, seq, kind, value = row[1], row[2], row[3], row[4]
        local mark = marks[message]
        if mark and not is_undone(spans, seq) then
            if kind == "censor" then
                mark.censored = value or ""
            elseif kind == "uncensor" then
                mark.censored = nil
            end
        end
    end
    return marks
end

-- The numbers of the messages that have marks from the entries in some spans, in
-- increasing order. The spans are like Chat:undone's.
function Chat:marked_in(spans)
    local ids, found = {}, {}
    for _, span in ipairs(spans) do
        for _, row in ipairs(self:rows(self.select_marked, span[1], span[2])) do
            if not found[row[1]] then ids[#ids + 1], found[row[1]] = row[1], true end
        end
    end
    table.sort(ids)
    return ids
end

-- Finalize the chat's statements
Chat.close = Chat.finalize

return chat
