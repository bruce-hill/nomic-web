-- The chat: every message that the game has posted (see POST in sandbox.lua), which is
-- kept only in SQLite tables, in the same database as the record of events:
--   messages: one row for each message, numbered in the order they were posted, with the
--             seq of the entry that posted it (its position in the history), that entry's
--             time (in milliseconds since 1970), its sender (a person's ID for chat, or
--             NULL for a message from the game), whether it's private (see
--             (psst $people $message)), its text, and its widgets, as JSON, if it's
--             from the game and is a view (see POST_VIEW in sandbox.lua), or NULL, and
--             the thread it's in, as a reference, like "(Thread 3)", or NULL if it's in
--             the general chat
--   recipients: who each message was posted to, one row for each of them.
--   reverts: each time the game was put back as it was (see Game:revert), with the seq
--            of the entry that did it, and the seq of the entry it went back to
--   marks: what was done to messages after they were posted, in order: a reaction that
--          someone added ("react") or undid ("unreact"), with who and the reaction, or a
--          message that was hidden ("hide"), with why, or unhidden ("unhide"). Each has
--          the seq of the entry that did it.
-- A message that's posted to many people is kept once, with a recipient row for each.
-- Messages stay when the game is put back as it was, but the ones from entries that it
-- undid are on a timeline that was undone (see Chat:undone), which a later revert that
-- puts those entries back puts them back on, too. Like the events, they're written in
-- the transaction that saves their entry (see Game:commit), so an entry that isn't saved
-- posted nothing. Marks are kept the same way, and a mark from an entry that was undone
-- is undone too.
--
-- The rules can read messages (see Chat:message), but not marks, which only the page
-- shows: what the rules read has to be the same when the history is replayed, and marks
-- on timelines that were undone, or from later entries, would change it.
--
-- Every statement is prepared when the chat is opened, outside any transaction, for the
-- reasons in events.lua.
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
    person TEXT,
    value TEXT
);
CREATE INDEX IF NOT EXISTS marks_by_message ON marks (message);
CREATE INDEX IF NOT EXISTS marks_by_seq ON marks (seq);
]]

local Chat = {}
Chat.__index = Chat
sql.statements(Chat, "the chat")

-- The chat in a SQLite database (an lsqlite3 connection), which is made there if it isn't
function chat.open(db)
    sql.check(db, db:exec(SCHEMA), "Setting up the chat")
    -- Messages from before there were threads are in the general chat
    local has_thread = false
    for name in db:urows("SELECT name FROM pragma_table_info('messages')") do
        has_thread = has_thread or name == "thread"
    end
    if not has_thread then
        sql.check(db, db:exec("ALTER TABLE messages ADD COLUMN thread TEXT"), "Adding threads to the chat")
    end
    local self = setmetatable({db=db, statements={}}, Chat)
    self.insert = self:prepare("INSERT INTO messages (seq, time, sender, private, text, parts, thread) "
        .. "VALUES (?, ?, ?, ?, ?, ?, ?)")
    self.insert_recipient = self:prepare("INSERT INTO recipients (message, person) VALUES (?, ?)")
    self.insert_revert = self:prepare("INSERT INTO reverts (seq, revert_to) VALUES (?, ?)")
    self.select_reverts = self:prepare("SELECT seq, revert_to FROM reverts ORDER BY seq DESC")
    self.select_latest = self:prepare("SELECT COALESCE(MAX(id), 0) FROM messages")
    self.insert_mark = self:prepare("INSERT INTO marks (message, seq, kind, person, value) VALUES (?, ?, ?, ?, ?)")
    self.select_marks = self:prepare("SELECT message, seq, kind, person, value FROM marks "
        .. "WHERE message BETWEEN ? AND ? ORDER BY rowid")
    self.select_marked = self:prepare("SELECT DISTINCT message FROM marks WHERE seq > ? AND seq < ?")
    self.select_message = self:prepare("SELECT id, seq, time, sender, private, text, parts, thread FROM messages "
        .. "WHERE id = ?")
    self.select_recipients = self:prepare("SELECT person FROM recipients WHERE message = ? ORDER BY rowid")
    self.select_recent = self:prepare("SELECT id, seq, time, sender, private, text, parts, thread FROM messages "
        .. "WHERE id IN (SELECT message FROM recipients JOIN messages ON messages.id = message "
        .. "WHERE person = ?1 AND thread IS NULL ORDER BY message DESC LIMIT ?2) ORDER BY id")
    -- (Everyone can read what isn't private in a thread, whoever it was posted to)
    local readable = "(private = 0 OR id IN (SELECT message FROM recipients WHERE person = ?1))"
    self.select_thread = self:prepare("SELECT id, seq, time, sender, private, text, parts, thread FROM messages "
        .. "WHERE id IN (SELECT id FROM messages WHERE thread = ?3 AND " .. readable
        .. " ORDER BY id DESC LIMIT ?2) ORDER BY id")
    self.select_threads = self:prepare("SELECT thread, MAX(id) FROM messages WHERE thread IS NOT NULL AND "
        .. readable .. " GROUP BY thread")
    return self
end

-- Keep the messages that entry number `seq` posted, at `time`, as a list of {text, from,
-- private, parts, thread, to}, where `to` is a list of the IDs of the people it was posted
-- to. Each message is given its number, as its id.
function Chat:post(seq, time, messages)
    for _, message in ipairs(messages) do
        self:rows(self.insert, seq, time, message.from, message.private and 1 or 0, message.text,
            message.parts and json.encode(message.parts), message.thread)
        message.id = self.db:last_insert_rowid()
        for _, person in ipairs(message.to) do self:rows(self.insert_recipient, message.id, person) end
    end
end

-- Keep that entry number `seq` put the game back as it was after entry number `to`
function Chat:revert(seq, to)
    self:rows(self.insert_revert, seq, to)
end

-- Which entries are on timelines that were undone, so their messages are too, as a list
-- of {after, before}, newest first, for the entries after `after` and before `before`
-- (the revert that undid them). Going back from the last entry, a revert skips back to
-- the entry it went back to, and the entries it skipped are undone, along with any
-- reverts among them.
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

-- The last `limit` messages that a person was sent in the general chat, or that they can
-- read in a thread (what isn't private there, and what's private to them), oldest first,
-- as a list of {id, seq, time, text, from, private, parts, thread}, where private is true
-- or nil, and parts is nil unless it's a view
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

-- The number of the last message that a person can read in each thread, by the thread
function Chat:threads(person)
    local last = {}
    for _, row in ipairs(self:rows(self.select_threads, person)) do last[row[1]] = row[2] end
    return last
end

-- A message, by its number, as {id, seq, time, text, from, private, parts, to} (like
-- Chat:recent, with the IDs of the people it was posted to as `to`), or nil if there's
-- no message with that number
function Chat:message(id)
    local row = self:rows(self.select_message, id)[1]
    if not row then return nil end
    local to = {}
    for i, recipient in ipairs(self:rows(self.select_recipients, id)) do to[i] = recipient[1] end
    return {id=row[1], seq=row[2], time=row[3], from=row[4], private=row[5] ~= 0 or nil, text=row[6],
        parts=row[7] and json.decode(row[7]), thread=row[8], to=to}
end

-- Whether a message (as Chat:message gives it) was posted to a person, which everyone was,
-- if it's in a thread and isn't private
function chat.was_sent(message, person)
    if message.thread and not message.private then return true end
    for _, id in ipairs(message.to) do
        if id == person then return true end
    end
    return false
end

-- Keep what entry number `seq` did to messages, as a list of {message, kind, person,
-- value} (see the marks table)
function Chat:mark(seq, marks)
    for _, mark in ipairs(marks) do
        self:rows(self.insert_mark, mark.message, seq, mark.kind, mark.person, mark.value)
    end
end

-- Whether entry number `seq` is on a timeline that was undone, which `spans` (from
-- Chat:undone) says
local function is_undone(spans, seq)
    for _, span in ipairs(spans) do
        if seq > span[1] and seq < span[2] then return true end
    end
    return false
end

-- What the marks on some messages (by their numbers) that weren't undone add up to, by
-- the message's number, as {id, reactions, hidden}: reactions is a list of {reaction,
-- people}, in the order that each was first added, where people is a list of the IDs of
-- who added it, in order, and hidden is why the message is hidden, or nil if it isn't.
-- `spans` is from Chat:undone, which this reads if it's nil. The marks of all of them are
-- read at once, from the first message's to the last's.
function Chat:marks_of(ids, spans)
    spans = spans or self:undone()
    local marks, first, last = {}, math.huge, 0
    for _, id in ipairs(ids) do
        marks[id] = {id=id, reactions={}}
        first, last = math.min(first, id), math.max(last, id)
    end
    for _, row in ipairs(#ids > 0 and self:rows(self.select_marks, first, last) or {}) do
        local message, seq, kind, person, value = row[1], row[2], row[3], row[4], row[5]
        local mark = marks[message]
        if mark and not is_undone(spans, seq) then
            local reactions = mark.reactions
            if kind == "react" or kind == "unreact" then
                local found
                for _, reaction in ipairs(reactions) do
                    if reaction[1] == value then found = reaction end
                end
                if not found and kind == "react" then
                    found = {value, {}}
                    reactions[#reactions + 1] = found
                end
                local people = found and found[2] or {}
                local at
                for i, p in ipairs(people) do
                    if p == person then at = i end
                end
                if kind == "react" and not at then people[#people + 1] = person end
                if kind == "unreact" and at then table.remove(people, at) end
            elseif kind == "hide" then
                mark.hidden = value or ""
            elseif kind == "unhide" then
                mark.hidden = nil
            end
        end
    end
    for _, mark in pairs(marks) do
        local shown = {}
        for _, reaction in ipairs(mark.reactions) do
            if #reaction[2] > 0 then shown[#shown + 1] = {reaction=reaction[1], people=reaction[2]} end
        end
        mark.reactions = shown
    end
    return marks
end

-- The numbers of the messages that have marks from the entries in some spans (like
-- Chat:undone's), in order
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
