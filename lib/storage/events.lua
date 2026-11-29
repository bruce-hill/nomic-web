-- The record of every time an event happened (see Kernel:fire). The record is kept only
-- in SQLite tables, and queries of the record run in SQLite (see the event queries in
-- kernel/actions.lua):
--   stubs: each stub that an event has had, like "1 won the game", with a number
--   events: one row for each time an event happened. A row has the event's sequence
--           number. The sequence numbers count every event in the game. A row also has
--           the number of the history entry that the event happened in (`entry`), and the
--           event's time in milliseconds since 1970, like an entry's time. A row also has
--           the number of the event's stub from `stubs`, and the event's arguments, one
--           to a column (a1 to a8). Each argument position has an index with the stub, so
--           a query that matches any argument can use an index. Every row and every index
--           has the stub, so the table keeps the stub as a number. A row's `ordinal` is
--           the number in the time's handle (see Kernel:fire). An event with a name, like
--           (Proposal $n), numbers its own times from 1. Any other event's ordinal is its
--           sequence number.
--   texts: each long argument, by the SHA-256 hash of the argument as it's kept, in hex.
--          An argument that's kept as more than INLINE bytes goes in this table, and the
--          event's row keeps "h" and the hash. So the rows and their indexes stay small,
--          and the same long text is kept once, however many events have it.
-- Each argument is kept as it was when the event happened. Later changes to the value
-- don't affect the record. The rules only ever get copies of arguments, so they can't
-- change the past. Numbers are kept as SQLite numbers, so 1 is equal to 1.0, as in Lua.
-- Other values are kept as text that starts with a letter for the value's type:
--   s: text, followed by the text
--   p: a person, followed by the person's ID
--   y or n: yes or no
--   x: a number that SQLite can't keep, like 1/0, followed by the number
--   t: a table, followed by the table as plain_data.serialize_args saves it
--   h: a long argument, followed by its hash in `texts`
-- An argument that equals another one is kept the same way, so a query can match an
-- argument by what's kept, even a long argument.
--
-- Writes to the record join the transactions of the game's sandbox (see
-- EventLog:transaction). So when a transaction is rolled back, the events that happened
-- in that transaction are rolled back too.
--
-- lsqlite3 keeps Lua tables of its own for each database and statement, and it changes
-- those tables when statements are prepared and finalized. A transaction that's rolled
-- back puts those tables back as they were. So events.open prepares every statement
-- outside any transaction, and EventLog:close finalizes them. (The fork of Lua doesn't
-- run finalizers in a transaction, so the garbage collector can safely collect a record
-- that's never closed.)
local sqlite3 = require("lsqlite3")
local digest = require("openssl.digest")
local SqliteQueries = require("storage.sqlite_queries")
local plain_data = require("plain_data")

local events = {}

-- The error for a database whose data has an older format (see Game.new)
events.OLD_DATABASE = "This database is from an older version of Nomic Web. Start a new game with a new database."

local MAX_ARGUMENTS = 8         -- arguments that an event can have
local MAX_KEPT = 64 * 1024      -- bytes of an argument as it's kept, like text or a table
local INLINE = 256              -- bytes of an argument that an event's row keeps itself
local PAGE = 64                 -- rows that (for each time ...) reads at once
events.MAX_ARGUMENTS = MAX_ARGUMENTS

local SECRET_BYTES = 32

-- Random text for a new game's secret, as hexadecimal
local function new_secret()
    local f = assert(io.open("/dev/urandom", "rb"))
    local bytes = f:read(SECRET_BYTES)
    f:close()
    return (string.gsub(bytes, ".", function(c) return string.format("%02x", string.byte(c)) end))
end

local COLUMNS = {}
for i = 1, MAX_ARGUMENTS do COLUMNS[i] = "a" .. i end
local ARGUMENTS = table.concat(COLUMNS, ", ")

local SCHEMA = {"CREATE TABLE IF NOT EXISTS stubs (id INTEGER PRIMARY KEY, stub TEXT NOT NULL UNIQUE)",
    "CREATE TABLE IF NOT EXISTS events (sequence INTEGER PRIMARY KEY, entry INTEGER, time INTEGER, "
    .. "stub INTEGER NOT NULL, " .. table.concat(COLUMNS, ", ") .. ", ordinal INTEGER NOT NULL)",
    "CREATE INDEX IF NOT EXISTS events_by_stub ON events (stub, sequence)",
    "CREATE INDEX IF NOT EXISTS events_by_ordinal ON events (stub, ordinal)",
    "CREATE INDEX IF NOT EXISTS events_by_entry ON events (entry)",
    "CREATE TABLE IF NOT EXISTS texts (hash TEXT PRIMARY KEY, kept TEXT NOT NULL) WITHOUT ROWID",
    "CREATE TABLE IF NOT EXISTS game_info (name TEXT PRIMARY KEY, value TEXT NOT NULL)"}
for i = 1, MAX_ARGUMENTS do
    SCHEMA[#SCHEMA + 1] = "CREATE INDEX IF NOT EXISTS events_by_a" .. i .. " ON events (stub, a" .. i .. ", sequence)"
end

-- The kinds of queries, as SQL that where() completes
local SELECTED = "SELECT sequence, time, " .. ARGUMENTS .. ", ordinal FROM events WHERE "
local ORDINAL = 3 + MAX_ARGUMENTS   -- the column of a selected row's ordinal
local QUERIES = {
    first=SELECTED .. "%s ORDER BY sequence LIMIT 1",
    last=SELECTED .. "%s ORDER BY sequence DESC LIMIT 1",
    count="SELECT COUNT(*) FROM events WHERE %s",
    oldest=SELECTED .. "%s ORDER BY sequence LIMIT " .. PAGE,
    newest=SELECTED .. "%s ORDER BY sequence DESC LIMIT " .. PAGE,
}

-- A query of some kind. The query's first parameters are the stub, the event number that
-- the events come after, and the event number that the events go up to. Then each
-- argument has two parameters (see query). The first is 1 if the argument has to equal a
-- value, or 0 if it doesn't. The second is that value. The query uses the index of
-- argument number `indexed`, or the index of the stub alone if `indexed` is 0.
local function where(text, indexed)
    local conditions = {"stub = (SELECT id FROM stubs WHERE stub = ?1) AND sequence > ?2 AND sequence <= ?3"}
    if indexed > 0 then conditions[2] = "a" .. indexed .. " IS ?" .. (3 + 2 * indexed) end
    for i = 1, MAX_ARGUMENTS do
        conditions[#conditions + 1] = "(?" .. (2 + 2 * i) .. " = 0 OR a" .. i .. " IS ?" .. (3 + 2 * i) .. ")"
    end
    return string.format(text, table.concat(conditions, " AND "))
end

local EventLog = SqliteQueries.subclass("the record of events")

-- The record of events in a SQLite database, given as an lsqlite3 connection. This
-- function makes the record's table and indexes if the database doesn't have them yet.
-- The record also keeps the game's facts in the same database (see EventLog:fact). Writes
-- to the facts join the record's transactions.
function events.open(db)
    -- An older record of events has no ordinals, so the new indexes can't be made
    local columns = {}
    for column in db:nrows("PRAGMA table_info(events)") do columns[column.name] = true end
    if next(columns) and not columns.ordinal then error(events.OLD_DATABASE, 0) end
    for _, statement in ipairs(SCHEMA) do
        SqliteQueries.check(db, db:exec(statement), "Setting up the record of events")
    end
    local self = setmetatable({db=db, statements={}}, EventLog)
    self.select_fact = self:prepare("SELECT value FROM game_info WHERE name = ?")
    self.insert_fact = self:prepare("INSERT OR REPLACE INTO game_info (name, value) VALUES (?, ?)")
    self.insert_stub = self:prepare("INSERT OR IGNORE INTO stubs (stub) VALUES (?)")
    self.insert = self:prepare("INSERT INTO events (sequence, entry, time, stub, ordinal, " .. ARGUMENTS
        .. ") VALUES (?, ?, ?, (SELECT id FROM stubs WHERE stub = ?), ?" .. string.rep(", ?", MAX_ARGUMENTS) .. ")")
    self.select_next_ordinal = self:prepare("SELECT COALESCE(MAX(ordinal), 0) + 1 FROM events "
        .. "WHERE stub = (SELECT id FROM stubs WHERE stub = ?)")
    self.select_by_sequence = self:prepare("SELECT s.stub, e.ordinal, e.time, e.entry FROM events e "
        .. "JOIN stubs s ON s.id = e.stub WHERE e.sequence = ?")
    -- The threads that have messages for everyone, with a summary of each one's messages
    -- for everyone (see EventLog:threads). ?1 is the message event's stub.
    local for_everyone = "m.stub = e.stub AND m.a4 IS e.a4 AND m.a3 = 'severyone' AND m.sequence <= ?2"
    self.select_threads = self:prepare("SELECT e.a4, MAX(e.ordinal), COUNT(*), MAX(e.time), "
        .. "(SELECT m.a1 FROM events m WHERE " .. for_everyone .. " ORDER BY m.sequence LIMIT 1), "
        .. "(SELECT m.a1 FROM events m WHERE " .. for_everyone .. " ORDER BY m.sequence DESC LIMIT 1) "
        .. "FROM events e WHERE e.stub = (SELECT id FROM stubs WHERE stub = ?1) AND e.a3 = 'severyone' "
        .. "AND e.sequence <= ?2 GROUP BY e.a4")
    -- Every thread that has a message, for anyone (see EventLog:thread_names)
    self.select_thread_names = self:prepare("SELECT DISTINCT a4 FROM events "
        .. "WHERE stub = (SELECT id FROM stubs WHERE stub = ?1) AND sequence <= ?2")
    self.select_by_ordinal = self:prepare("SELECT sequence FROM events "
        .. "WHERE stub = (SELECT id FROM stubs WHERE stub = ?) AND ordinal = ?")
    self.select_arguments = self:prepare("SELECT " .. ARGUMENTS .. " FROM events WHERE sequence = ?")
    self.delete_all = self:prepare("DELETE FROM events")
    self.select_latest_second = self:prepare("SELECT a2 FROM events WHERE stub = (SELECT id FROM stubs WHERE stub = ?) "
        .. "AND a1 = ? AND sequence <= ? ORDER BY sequence DESC LIMIT 1")
    self.select_firsts = self:prepare("SELECT a1 FROM events WHERE stub = (SELECT id FROM stubs WHERE stub = ?) "
        .. "AND sequence <= ? GROUP BY a1 ORDER BY MIN(sequence)")
    -- The timers that are still scheduled (see EventLog:pending). ?1 is the scheduling
    -- event's stub, ?2 the stub of the event that a timer went off, and ?3 the stub of
    -- the event that a timer was cancelled. A timer's handle is ?4, the ordinal, and ?5,
    -- as the record keeps the handle. A timer without an interval (a4) that went off
    -- isn't pending.
    local handle = "?4 || s.ordinal || ?5"
    local went_off = "SELECT %s FROM events o WHERE o.stub = (SELECT id FROM stubs WHERE stub = ?2) AND o.a1 = "
        .. handle
    self.select_pending = self:prepare("SELECT s.sequence, s.ordinal, s.entry, s.a1, s.a2, s.a3, s.a4, ("
        .. string.format(went_off, "MAX(o.a2)") .. ") FROM events s "
        .. "WHERE s.stub = (SELECT id FROM stubs WHERE stub = ?1) "
        .. "AND NOT EXISTS (SELECT 1 FROM events c WHERE c.stub = (SELECT id FROM stubs WHERE stub = ?3) "
        .. "AND c.a1 = " .. handle .. ") "
        .. "AND (s.a4 IS NOT NULL OR NOT EXISTS (" .. string.format(went_off, "1") .. ")) ORDER BY s.sequence")
    self.select_latest = self:prepare("SELECT COALESCE(MAX(sequence), 0) FROM events")
    self.select_stubs_between = self:prepare("SELECT DISTINCT s.stub FROM events e JOIN stubs s ON s.id = e.stub "
        .. "WHERE e.sequence > ? AND e.sequence <= ?")
    self.insert_text = self:prepare("INSERT OR IGNORE INTO texts (hash, kept) VALUES (?, ?)")
    self.select_text = self:prepare("SELECT kept FROM texts WHERE hash = ?")
    self.delete_after = self:prepare("DELETE FROM events WHERE entry > ?")
    -- The prepared queries (see where), by kind and by the number of the argument whose
    -- index the query uses, or 0
    self.queries = {}
    for kind, text in pairs(QUERIES) do
        self.queries[kind] = {}
        for indexed = 0, MAX_ARGUMENTS do self.queries[kind][indexed] = self:prepare(where(text, indexed)) end
    end
    if not self:fact("secret") then self:set_fact("secret", new_secret()) end
    return self
end

-- A record of events in a database of its own, for a game that isn't saved, like a test's
-- game. The record is lost when it's closed.
function events.in_memory()
    local log = events.open(sqlite3.open_memory())
    log.owns_db = true
    return log
end

-- A savepoint. Closing the savepoint releases it. If an error closes the savepoint, it's
-- rolled back first (see EventLog:transaction).
local Savepoint = {__close=function(savepoint, err)
    local db = savepoint.db
    if err ~= nil then db:exec("ROLLBACK TO events") end
    SqliteQueries.check(db, db:exec("RELEASE events"), "Saving the events")
end}
function EventLog:savepoint()
    SqliteQueries.check(self.db, self.db:exec("SAVEPOINT events"), "Starting to save the events")
    return setmetatable({db=self.db}, Savepoint)
end

-- Call fn(...) in a transaction (see vendor/lua/CHANGES-FROM-LUA.md) that the record of
-- events joins. If fn fails, the events that happened during fn are rolled back with all
-- of fn's other work. Transactions that fn opens are nested in this transaction.
local function joined(log, fn, ...)
    local _ <close> = log:savepoint()
    return fn(...)
end
function EventLog:transaction(fn, ...)
    return transaction(joined, self, fn, ...)
end

-- An argument as the record keeps it. id_of(v) is the ID of the person v, or nil if v
-- isn't a person. For a long argument, the result is "h" and the hash, and then the
-- argument as `texts` keeps it.
local NOT_KEPT = {[1/0]="x1/0", [-1/0]="x-1/0"}
local function encode(value, id_of)
    local t, kept = type(value), nil
    if t == "nil" then return nil end
    if t == "number" then
        if value ~= value then return "x0/0" end
        return NOT_KEPT[value] or value
    end
    if t == "boolean" then return value and "y" or "n" end
    local id = t == "table" and id_of(value)
    if id then return "p" .. id end
    if t == "string" then
        kept = "s" .. value
    elseif t == "table" then
        local ok, text = pcall(plain_data.serialize_args, value, id_of)
        if not ok then error("An event's arguments can only be data: " .. text, 0) end
        kept = "t" .. text
    else
        error("An event's arguments can only be data, not a " .. t .. ".", 0)
    end
    if #kept <= INLINE then return kept end
    if #kept > MAX_KEPT then
        error("An event's argument can be at most " .. MAX_KEPT .. " bytes, as text or as a table.", 0)
    end
    local hash = string.gsub(digest.new("sha256"):final(kept), ".",
        function(c) return string.format("%02x", string.byte(c)) end)
    return "h" .. hash, kept
end

-- An argument as it was, decoded from the form that the record keeps. person(id) gives
-- the person with each ID, and text(hash) gives a long argument as `texts` keeps it.
local SPECIAL = {y=true, n=false, ["x0/0"]=0/0, ["x1/0"]=1/0, ["x-1/0"]=-1/0}
local function decode(kept, person, text)
    if type(kept) ~= "string" then return kept end
    local kind, rest = string.sub(kept, 1, 1), string.sub(kept, 2)
    if kind == "h" then return decode(text(rest), person, text) end
    if kind == "s" then return rest end
    if kind == "p" then return person(rest) end
    if kind == "t" then return plain_data.deserialize_args(rest, person) end
    return SPECIAL[kept]
end

-- Record that an event happened. The record keeps the event's sequence number, the number
-- of the history entry that it happened in, its time, its stub, its ordinal, and n
-- arguments (...). `entry` is nil for an event that happens outside an entry, like in a
-- panel. A panel's changes are always undone.
function EventLog:add(sequence, entry, time, stub, ordinal, id_of, n, ...)
    if n > MAX_ARGUMENTS then error("An event can have at most " .. MAX_ARGUMENTS .. " arguments.", 0) end
    local values = {sequence, entry, time, stub, ordinal}
    for i = 1, n do
        local kept, long = encode((select(i, ...)), id_of)
        if long then self:rows(self.insert_text, string.sub(kept, 2), long) end
        values[5 + i] = kept
    end
    self:rows(self.insert_stub, stub)
    self:rows(self.insert, table.unpack(values, 1, 5 + MAX_ARGUMENTS))
end

-- Note that a query reads the events with a stub. The record calls watch(stub) if `watch`
-- is set. A sandbox sets `watch` to learn which events a view depends on (see
-- Kernel:noting_reads). Each query of the events by stub notes the stub. A query by
-- sequence number notes nothing, since an event never changes once it has happened.
function EventLog:note_read(stub)
    if self.watch then self.watch(stub) end
end

-- The stubs of the events after number `after` and up to number `upto`, as a set
function EventLog:stubs_between(after, upto)
    local stubs = {}
    for _, row in ipairs(self:rows(self.select_stubs_between, after, upto)) do stubs[row[1]] = true end
    return stubs
end

-- The ordinal of the next time of an event with a name (see the events table)
function EventLog:next_ordinal(stub)
    self:note_read(stub)
    return self:rows(self.select_next_ordinal, stub)[1][1]
end

-- The stub, ordinal, time and entry of the event with a sequence number, or nothing if
-- there's no such event
function EventLog:by_sequence(sequence)
    local row = self:rows(self.select_by_sequence, sequence)[1]
    if row then return row[1], row[2], row[3], row[4] end
end

-- A summary of the messages for everyone in each thread, by the reference that each
-- thread is about. A message is the event with the stub `sent` (see Kernel:seen). Only
-- the events up to number `upto` count. The summary format is {last, count, time,
-- first_from, last_from}. `last` is the number of the last message, and `count` is the
-- number of messages. `time` is the last message's time in milliseconds since 1970.
-- `first_from` and `last_from` are the IDs of the first and last messages' senders, or
-- nil for messages from the game.
function EventLog:threads(sent, upto)
    self:note_read(sent)
    local threads = {}
    local function sender(kept) return type(kept) == "string" and string.match(kept, "^p(.*)$") or nil end
    for _, row in ipairs(self:rows(self.select_threads, sent, upto)) do
        local summary = {last=row[2], count=row[3], time=row[4], first_from=sender(row[5]), last_from=sender(row[6])}
        if type(row[1]) == "string" and string.sub(row[1], 1, 1) == "s" then
            threads[string.sub(row[1], 2)] = summary
        end
    end
    return threads
end

-- The references that threads are about, for every thread that has a message, whoever the
-- message is for. The events are up to number `upto`.
function EventLog:thread_names(sent, upto)
    self:note_read(sent)
    local names = {}
    for _, row in ipairs(self:rows(self.select_thread_names, sent, upto)) do
        if type(row[1]) == "string" and string.sub(row[1], 1, 1) == "s" then
            names[#names + 1] = string.sub(row[1], 2)
        end
    end
    return names
end

-- The decoded arguments of the event with a sequence number. person(id) gives the person
-- with each ID.
function EventLog:arguments(sequence, person)
    local row = self:rows(self.select_arguments, sequence)[1] or {}
    local function text(hash) return self:rows(self.select_text, hash)[1][1] end
    local args = {}
    for i = 1, MAX_ARGUMENTS do args[i] = decode(row[i], person, text) end
    return table.unpack(args, 1, MAX_ARGUMENTS)
end

-- The second argument of the last event with a stub whose first argument is a person, up
-- to number `upto`, or nil. id is the person's ID. person(id) gives the person with each
-- ID. A person's profile is the second argument of their last profile event.
function EventLog:latest_second(stub, id, upto, person)
    self:note_read(stub)
    local row = self:rows(self.select_latest_second, stub, "p" .. id, upto)[1]
    if not row then return nil end
    local function text(hash) return self:rows(self.select_text, hash)[1][1] end
    return decode(row[1], person, text)
end

-- The IDs of the people who are the first argument of an event with a stub, up to number
-- `upto`, in the order of each person's first time. Everyone who has come to the game is
-- the first argument of a profile event.
function EventLog:firsts(stub, upto)
    self:note_read(stub)
    local ids = {}
    for i, row in ipairs(self:rows(self.select_firsts, stub, upto)) do ids[i] = string.sub(row[1], 2) end
    return ids
end

-- The timers that are still scheduled, in the order that they were scheduled. A timer is
-- an event with the stub `scheduled`, whose arguments are the action, the action's
-- arguments, the first due time and the interval. A timer that was cancelled isn't
-- scheduled, and neither is a timer without an interval that went off. `went_off` and
-- `cancelled` are the stubs of those events. A timer's handle is `before`, the ordinal
-- and `after`, like "(Timer " and ")". The format is {sequence, ordinal, entry, action,
-- args, due, interval, last}. `last` is the time that the timer last went off, or nil.
-- person(id) gives the person with each ID.
function EventLog:pending(scheduled, went_off, cancelled, before, after, person)
    self:note_read(scheduled)
    self:note_read(went_off)
    self:note_read(cancelled)
    local function text(hash) return self:rows(self.select_text, hash)[1][1] end
    local timers = {}
    for _, row in ipairs(self:rows(self.select_pending, scheduled, went_off, cancelled, "s" .. before, after)) do
        timers[#timers + 1] = {sequence=row[1], ordinal=row[2], entry=row[3], action=decode(row[4], person, text),
            args=decode(row[5], person, text), due=row[6], interval=row[7], last=row[8]}
    end
    return timers
end

-- The sequence number of the time of an event with an ordinal, or nil
function EventLog:by_ordinal(stub, ordinal)
    self:note_read(stub)
    local row = self:rows(self.select_by_ordinal, stub, ordinal)[1]
    return row and row[1]
end

-- The statement and parameters for a query of some kind (see QUERIES). The query picks
-- the events with a stub, with arguments that match a pattern, and with numbers after
-- `after` and up to `upto`. `mask` has a character for each argument. "=" means that the
-- argument has to equal its value in `values`. "?" means that the query captures the
-- argument. "_" means that the argument can be anything. The query uses the index of the
-- first argument that has to be equal, if there is one. The query also checks the other
-- arguments that have to be equal.
local function query(self, kind, stub, mask, values, id_of, after, upto)
    self:note_read(stub)
    local given, indexed = {stub, after, upto}, 0
    for i = 1, MAX_ARGUMENTS do
        local bound = string.sub(mask, i, i) == "="
        if bound then
            local value = values[i]
            if type(value) == "table" and not id_of(value) then
                error("An event's arguments can only be matched with text, numbers, yes or no, people or nil, "
                    .. "not a table.", 0)
            end
            given[3 + 2 * i] = encode(value, id_of)
            if indexed == 0 then indexed = i end
        end
        given[2 + 2 * i] = bound and 1 or 0
    end
    return self.queries[kind][indexed], table.unpack(given, 1, 3 + 2 * MAX_ARGUMENTS)
end

-- The decoded arguments of a row that a mask captures, with nil for the other arguments.
-- A row's arguments start at its third column.
local function captured(self, row, mask, person)
    local function text(hash) return self:rows(self.select_text, hash)[1][1] end
    local args = {}
    for i = 1, #mask do
        if string.sub(mask, i, i) == "?" then args[i] = decode(row[2 + i], person, text) end
    end
    return table.unpack(args, 1, #mask)
end

-- The last of the query's events after number `after` and up to number `upto`. Returns
-- the event's sequence number, ordinal and captured arguments, or nothing if there's no
-- such event.
function EventLog:last(stub, mask, values, id_of, person, after, upto)
    local row = self:rows(query(self, "last", stub, mask, values, id_of, after, upto))[1]
    if not row then return end
    return row[1], row[ORDINAL], captured(self, row, mask, person)
end

-- The first of the query's events after number `after` and up to number `upto`, in the
-- same format as EventLog:last
function EventLog:first(stub, mask, values, id_of, person, after, upto)
    local row = self:rows(query(self, "first", stub, mask, values, id_of, after, upto))[1]
    if not row then return end
    return row[1], row[ORDINAL], captured(self, row, mask, person)
end

-- How many of the query's events there are, after number `after` and up to `upto`
function EventLog:count(stub, mask, values, id_of, after, upto)
    return self:rows(query(self, "count", stub, mask, values, id_of, after, upto))[1][1]
end

-- An iterator over the query's events up to number `upto`, in chronological order or
-- newest first. The iterator gives each event's sequence number, ordinal and captured
-- arguments.
-- The iterator reads the events a page at a time. So the loop's body can query the events
-- too, or add more events. The iterator doesn't visit the added events.
function EventLog:each(stub, mask, values, id_of, person, upto, newest_first)
    local given = table.pack(query(self, newest_first and "newest" or "oldest", stub, mask, values, id_of, 0, upto))
    local page, i = {}, 0
    return function()
        i = i + 1
        if i > #page then
            if #page > 0 and #page < PAGE then return nil end
            local last = page[#page]
            -- (The next page starts after this page's last row. given[1] is the
            -- statement.)
            if last and newest_first then given[4] = last[1] - 1 elseif last then given[3] = last[1] end
            page, i = self:rows(table.unpack(given, 1, given.n)), 1
            if #page == 0 then return nil end
        end
        local row = page[i]
        return row[1], row[ORDINAL], captured(self, row, mask, person)
    end
end

-- The number of the last event that's kept, or 0
function EventLog:latest()
    return self:rows(self.select_latest)[1][1]
end

-- Forget the events of the history entries after entry `entry`. Replaying the entries
-- records the events again. With 0 for `entry`, the starting rules' events are forgotten
-- too, so that a new game can start (see Kernel.start).
function EventLog:forget_after(entry)
    -- The starting rules' events have no entry (see Kernel.start)
    if entry == 0 then self:rows(self.delete_all) else self:rows(self.delete_after, entry) end
end

-- The text of one of the game's facts about its database as a whole, or nil if the
-- database doesn't have the fact. The facts are:
--   secret: random text that seeds each entry's random numbers with the entry's number
--           (see Kernel:handle). So a replay gives the same random numbers, and nobody
--           can predict them without the secret. Nothing else reads the secret.
--   version: the version of the code that made the game's data (see
--            kernel/code_version.lua). The game replays the whole history when the code's
--            version changes.
--   format: the format of the game's data. The game refuses a database whose data has
--           another format.
--   head: the number of entries of the history that the game's data includes. The game
--         saves the head with each entry, and a game that starts with a longer history
--         replays the entries after the head (see Game.new).
function EventLog:fact(name)
    local row = self:rows(self.select_fact, name)[1]
    return row and row[1]
end

-- Set a fact's text
function EventLog:set_fact(name, value)
    self:rows(self.insert_fact, name, tostring(value))
end

-- Finalize the record's statements. If the record owns its database, close the database
-- too (see events.in_memory).
function EventLog:close()
    self:finalize()
    if self.owns_db then self.db:close() end
end

return events
