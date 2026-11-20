-- The chat: every message that the game has posted (see POST in sandbox.lua), which is
-- kept only in SQLite tables, in the same database as the record of events:
--   messages: one row for each message, numbered in the order they were posted, with the
--             seq of the entry that posted it (its position in the history), that entry's
--             time (in milliseconds since 1970), its sender (a person's ID for chat, or
--             NULL for a message from the game), whether it's private (see
--             (psst $people $message)), its text, and its widgets, as JSON, if it's
--             from the game and is a view (see POST_VIEW in sandbox.lua), or NULL
--   recipients: who each message was posted to, one row for each of them. A person of
--               NULL is everyone (which only older games have: see chat.from_said).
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
local sqlite3 = require("lsqlite3")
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
    parts TEXT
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

local function check(db, code, what, allowed)
    if code ~= sqlite3.OK and code ~= allowed then error(what .. " failed: " .. db:errmsg(), 0) end
end

-- Whether a database has a chat yet
function chat.exists(db)
    local sql = "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'messages'"
    for _ in db:urows(sql) do -- luacheck: ignore 512
        return true
    end
    return false
end

-- The chat in a SQLite database (an lsqlite3 connection), which is made there if it isn't
function chat.open(db)
    check(db, db:exec(SCHEMA), "Setting up the chat")
    local self = setmetatable({db=db, statements={}}, Chat)
    self.insert = self:prepare("INSERT INTO messages (seq, time, sender, private, text, parts) "
        .. "VALUES (?, ?, ?, ?, ?, ?)")
    self.insert_recipient = self:prepare("INSERT INTO recipients (message, person) VALUES (?, ?)")
    self.insert_revert = self:prepare("INSERT INTO reverts (seq, revert_to) VALUES (?, ?)")
    self.select_reverts = self:prepare("SELECT seq, revert_to FROM reverts ORDER BY seq DESC")
    self.select_latest = self:prepare("SELECT COALESCE(MAX(id), 0) FROM messages")
    self.insert_mark = self:prepare("INSERT INTO marks (message, seq, kind, person, value) VALUES (?, ?, ?, ?, ?)")
    self.select_marks = self:prepare("SELECT message, seq, kind, person, value FROM marks "
        .. "WHERE message BETWEEN ? AND ? ORDER BY rowid")
    self.select_marked = self:prepare("SELECT DISTINCT message FROM marks WHERE seq > ? AND seq < ?")
    self.select_message = self:prepare("SELECT id, seq, time, sender, private, text, parts FROM messages WHERE id = ?")
    self.select_recipients = self:prepare("SELECT person FROM recipients WHERE message = ? ORDER BY rowid")
    self.select_recent = self:prepare("SELECT id, seq, time, sender, private, text, parts FROM messages WHERE id IN "
        .. "(SELECT message FROM recipients WHERE person = ?1 OR person IS NULL ORDER BY message DESC LIMIT ?2) "
        .. "ORDER BY id")
    return self
end

-- A prepared statement, which is finalized when the chat is closed
function Chat:prepare(sql)
    local statement = self.db:prepare(sql)
    if not statement then error("Preparing a query of the chat failed: " .. self.db:errmsg(), 0) end
    self.statements[#self.statements + 1] = statement
    return statement
end

-- Run a statement with some values, and return its rows, as lists
function Chat:rows(statement, ...)
    statement:reset()
    check(self.db, statement:bind_values(...), "Using the chat")
    local rows = {}
    while true do
        local code = statement:step()
        if code == sqlite3.ROW then
            rows[#rows + 1] = statement:get_values()
        else
            statement:reset()
            if code ~= sqlite3.DONE then error("Using the chat failed: " .. self.db:errmsg(), 0) end
            return rows
        end
    end
end

-- Keep the messages that entry number `seq` posted, at `time`, as a list of {text, from,
-- private, parts, to}, where `to` is a list of the IDs of the people it was posted to, or nil
-- if it was to everyone. Each message is given its number, as its id.
function Chat:post(seq, time, messages)
    for _, message in ipairs(messages) do
        self:rows(self.insert, seq, time, message.from, message.private and 1 or 0, message.text,
            message.parts and json.encode(message.parts))
        message.id = self.db:last_insert_rowid()
        if message.to == nil then
            self:rows(self.insert_recipient, message.id, nil)
        else
            for _, person in ipairs(message.to) do self:rows(self.insert_recipient, message.id, person) end
        end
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

-- The last `limit` messages that a person was sent, oldest first, as a list of {id, seq,
-- time, text, from, private, parts}, where private is true or nil, and parts is nil unless
-- it's a view
function Chat:recent(person, limit)
    local list = {}
    for i, row in ipairs(self:rows(self.select_recent, person, limit)) do
        list[i] = {id=row[1], seq=row[2], time=row[3], from=row[4], private=row[5] ~= 0 or nil, text=row[6],
            parts=row[7] and json.decode(row[7])}
    end
    return list
end

-- A message, by its number, as {id, seq, time, text, from, private, parts, to} (like
-- Chat:recent, with the IDs of the people it was posted to as `to`, which is nil if it
-- was to everyone), or nil if there's no message with that number
function Chat:message(id)
    local row = self:rows(self.select_message, id)[1]
    if not row then return nil end
    local to = {}
    for i, recipient in ipairs(self:rows(self.select_recipients, id)) do
        if recipient[1] == nil then
            to = nil
            break
        end
        to[i] = recipient[1]
    end
    return {id=row[1], seq=row[2], time=row[3], from=row[4], private=row[5] ~= 0 or nil, text=row[6],
        parts=row[7] and json.decode(row[7]), to=to}
end

-- Whether a message (as Chat:message gives it) was posted to a person
function chat.was_sent(message, person)
    if message.to == nil then return true end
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

-- What the marks on one message add up to (see Chat:marks_of)
function Chat:marks(id, spans)
    return self:marks_of({id}, spans)[id]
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
function Chat:close()
    for _, statement in ipairs(self.statements) do statement:finalize() end
    self.statements = {}
end

-- The messages that an entry of an older game posted, from what it kept as entry.said, as
-- a list for Chat:post. entry.said mapped each recipient to a list of {text, from,
-- private} that was sent to them. (Some older games have private as who it was to, or
-- only text from the game: to each recipient as text, or to everyone, with entry.said as
-- text.) The same message to many people is one message, posted to all of them.
function chat.from_said(said)
    if said == nil then return {} end
    if type(said) == "string" then return {{text=said}} end
    local people, list, found = {}, {}, {}
    for person in pairs(said) do people[#people + 1] = person end
    table.sort(people)
    for _, person in ipairs(people) do
        local sent = said[person]
        if type(sent) == "string" then sent = {{text=sent}} end
        for _, message in ipairs(sent) do
            local private = message.private ~= nil and message.private ~= false or nil
            local key = (message.from or "") .. "\0" .. tostring(private) .. "\0" .. message.text
            if not found[key] then
                found[key] = {text=message.text, from=message.from, private=private, to={}}
                list[#list + 1] = found[key]
            end
            local to = found[key].to
            if to[#to] ~= person then to[#to + 1] = person end
        end
    end
    return list
end

return chat
