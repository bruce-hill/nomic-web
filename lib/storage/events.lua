-- The record of every time an event happened (see Kernel:fire). The record is kept only
-- in SQLite tables, and queries of the record run in SQLite (see the event queries in
-- kernel/actions.lua):
--   stubs: each stub that an event has had, like "1 won the game", with a number
--   events: one row for each time an event happened. A row has the event's sequence
--           number. The sequence numbers count every event in the game. A row also has
--           the number of the history entry that the event happened in (`entry`), and the
--           event's time in milliseconds since 1970, like an entry's time. A row also has
--           the number of the event's stub from `stubs`, and the event's arguments, one
--           to a column (a1 to a6). Each argument position has an index with the stub, so
--           a query that matches any argument can use an index. Every row and every index
--           has the stub, so the table keeps the stub as a number. A row's `scope` is the
--           ID of the one person who can read a private event, or NULL for a public event.
--           A row's `ordinal` is the number in the time's handle (see Kernel:fire). A
--           public event with a name, like (Proposal $n), numbers its own times from 1.
--           Any other public event's ordinal is its number among the public events. Each
--           person's private events are numbered from 1.
--   texts: each long argument, by its hash (see storage/argument_codec.lua, which also
--          says how each argument is kept)
--   blocked_texts: the SHA-256 hashes of the text values that the operator removed (see
--                  redaction.lua). The game refuses a new request with one of the values.
--
-- Every query of the events reads the public events and the private events of
-- EventLog.reader, the ID of the person whose private events the running code may read.
-- With no reader, a query reads only public events. The kernel sets the reader (see
-- Kernel:in_scope).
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
local SqliteQueries = require("storage.sqlite_queries")
local codec = require("storage.argument_codec")
local hex = require("hex")

local events = {}

local MAX_ARGUMENTS = 6         -- arguments that an event can have
local PAGE = 64                 -- rows that (for each time ...) reads at once
events.MAX_ARGUMENTS = MAX_ARGUMENTS

local SECRET_BYTES = 32

-- Random text for a new game's secret, as hexadecimal
local function new_secret()
    local f = assert(io.open("/dev/urandom", "rb"))
    local bytes = f:read(SECRET_BYTES)
    f:close()
    return hex.encode(bytes)
end

local COLUMNS = {}
for i = 1, MAX_ARGUMENTS do COLUMNS[i] = "a" .. i end
local ARGUMENTS = table.concat(COLUMNS, ", ")

local SCHEMA = {"CREATE TABLE IF NOT EXISTS stubs (id INTEGER PRIMARY KEY, stub TEXT NOT NULL UNIQUE)",
    "CREATE TABLE IF NOT EXISTS events (sequence INTEGER PRIMARY KEY, entry INTEGER, time INTEGER, "
    .. "stub INTEGER NOT NULL, " .. table.concat(COLUMNS, ", ") .. ", ordinal INTEGER NOT NULL, scope TEXT)",
    "CREATE INDEX IF NOT EXISTS events_by_scope ON events (scope, sequence)",
    "CREATE INDEX IF NOT EXISTS events_by_scope_ordinal ON events (scope, ordinal)",
    "CREATE INDEX IF NOT EXISTS events_by_stub ON events (stub, sequence)",
    "CREATE INDEX IF NOT EXISTS events_by_ordinal ON events (stub, ordinal)",
    "CREATE INDEX IF NOT EXISTS events_by_entry ON events (entry)",
    "CREATE TABLE IF NOT EXISTS texts (hash TEXT PRIMARY KEY, kept TEXT NOT NULL) WITHOUT ROWID",
    "CREATE TABLE IF NOT EXISTS game_info (name TEXT PRIMARY KEY, value TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS blocked_texts (hash TEXT PRIMARY KEY) WITHOUT ROWID"}
for i = 1, MAX_ARGUMENTS do
    SCHEMA[#SCHEMA + 1] = "CREATE INDEX IF NOT EXISTS events_by_a" .. i .. " ON events (stub, a" .. i .. ", sequence)"
end

-- The kinds of queries, as SQL that where() completes
local SELECTED = "SELECT sequence, time, " .. ARGUMENTS .. ", ordinal FROM events WHERE "
local ORDINAL = 3 + MAX_ARGUMENTS   -- the column of a selected row's ordinal
local QUERIES = {
    last=SELECTED .. "%s ORDER BY sequence DESC LIMIT 1",
    count="SELECT COUNT(*) FROM events WHERE %s",
    oldest=SELECTED .. "%s ORDER BY sequence LIMIT " .. PAGE,
    newest=SELECTED .. "%s ORDER BY sequence DESC LIMIT " .. PAGE,
}

-- A query of some kind. The query's parameters are :stub, :after and :upto, which pick
-- the events with a stub, after one event number and up to another. Each argument i also
-- has :bound<i>, which is 1 if the argument has to equal a value or 0 if it doesn't, and
-- :value<i>, which is that value (see query). The query uses the index of argument number
-- `indexed`, or the index of the stub alone if `indexed` is 0.
--
-- SQLite is built with STAT4. With STAT4, a statement is prepared again after each bind
-- of a parameter that the planner could use to pick an index, and preparing this
-- statement takes ten times longer than running it. The planner can use :reader to pick
-- the scope's index and the indexed argument's :value to pick that argument's index. So
-- the unary + keeps the planner from using :reader, and the unary + in front of the
-- indexed :value keeps the planner from reading the value. The other parameters don't
-- make a new preparation.
local function where(text, indexed)
    -- Without the unary +, SQLite picks the stub's index for the sequence range, and a
    -- query for an argument that few events have scans every event with the stub.
    local range = indexed > 0 and "+sequence" or "sequence"
    -- A query reads the public events and the private events of its reader (see
    -- EventLog.reader)
    local conditions = {"stub = (SELECT id FROM stubs WHERE stub = :stub) AND " .. range .. " > :after AND "
        .. range .. " <= :upto AND (+scope IS NULL OR +scope IS :reader)"}
    if indexed > 0 then conditions[2] = string.format("a%d IS +:value%d", indexed, indexed) end
    for i = 1, MAX_ARGUMENTS do
        conditions[#conditions + 1] = string.format("(:bound%d = 0 OR a%d IS :value%d)", i, i, i)
    end
    return string.format(text, table.concat(conditions, " AND "))
end

-- The kinds of queries (see QUERIES), as SQL
function events.query_sql(kind, indexed) return where(QUERIES[kind], indexed) end

local EventLog = SqliteQueries.subclass("the record of events")

-- The record of events in a SQLite database, given as an lsqlite3 connection. This
-- function makes the record's table and indexes if the database doesn't have them yet.
-- The record also keeps the game's facts in the same database (see EventLog:fact). Writes
-- to the facts join the record's transactions.
function events.open(db)
    for i, statement in ipairs(SCHEMA) do
        SqliteQueries.check(db, db:exec(statement), "Setting up the record of events")
        -- (A database from before private events gets the scope column)
        if i == 2 then
            local has_scope = false
            for _, name in db:urows("PRAGMA table_info(events)") do has_scope = has_scope or name == "scope" end
            if not has_scope then
                SqliteQueries.check(db, db:exec("ALTER TABLE events ADD COLUMN scope TEXT"), "Adding the scope column")
            end
        end
    end
    local self = setmetatable({db=db, statements={}}, EventLog)
    self.select_fact = self:prepare("SELECT value FROM game_info WHERE name = ?")
    self.insert_fact = self:prepare("INSERT OR REPLACE INTO game_info (name, value) VALUES (?, ?)")
    self.insert_stub = self:prepare("INSERT OR IGNORE INTO stubs (stub) VALUES (?)")
    self.insert = self:prepare("INSERT INTO events (sequence, entry, time, stub, ordinal, scope, " .. ARGUMENTS
        .. ") VALUES (?, ?, ?, (SELECT id FROM stubs WHERE stub = ?), ?, ?" .. string.rep(", ?", MAX_ARGUMENTS) .. ")")
    self.select_next_ordinal = self:prepare("SELECT COALESCE(MAX(ordinal), 0) + 1 FROM events "
        .. "WHERE stub = (SELECT id FROM stubs WHERE stub = ?) AND scope IS NULL")
    self.select_next_private = self:prepare("SELECT COALESCE(MAX(ordinal), 0) + 1 FROM events WHERE scope = ?")
    self.select_public_count = self:prepare("SELECT COUNT(*) FROM events WHERE scope IS NULL")
    self.select_by_sequence = self:prepare("SELECT s.stub, e.ordinal, e.time, e.entry, e.scope FROM events e "
        .. "JOIN stubs s ON s.id = e.stub WHERE e.sequence = ?")
    self.select_public_number = self:prepare("SELECT e.sequence, s.stub FROM events e JOIN stubs s ON s.id = e.stub "
        .. "WHERE e.scope IS NULL AND e.ordinal = ?")
    self.select_private_number = self:prepare("SELECT sequence FROM events WHERE scope = ? AND ordinal = ?")
    self.select_by_ordinal = self:prepare("SELECT sequence FROM events "
        .. "WHERE stub = (SELECT id FROM stubs WHERE stub = ?) AND ordinal = ? AND scope IS NULL")
    self.select_arguments = self:prepare("SELECT " .. ARGUMENTS .. " FROM events WHERE sequence = ?")
    self.delete_all = self:prepare("DELETE FROM events")
    self.select_latest_second = self:prepare("SELECT a2 FROM events WHERE stub = (SELECT id FROM stubs WHERE stub = ?) "
        .. "AND a1 = ? AND sequence <= ? ORDER BY sequence DESC LIMIT 1")
    self.select_firsts = self:prepare("SELECT a1 FROM events WHERE stub = (SELECT id FROM stubs WHERE stub = ?) "
        .. "AND sequence <= ? GROUP BY a1 ORDER BY MIN(sequence)")
    -- The time and the entry of the latest alarm before entry ?2 that ran a timer. ?1 is
    -- the stub of the event that a timer went off.
    self.select_last_alarm = self:prepare("SELECT a2, entry FROM events "
        .. "WHERE stub = (SELECT id FROM stubs WHERE stub = ?1) AND entry < ?2 ORDER BY sequence DESC LIMIT 1")
    -- The timers that are still scheduled (see EventLog:pending). ?1 is the scheduling
    -- event's stub, ?2 the stub of the event that a timer went off, and ?3 the stub of
    -- the event that a timer was cancelled. A timer's handle is ?4, the ordinal, and ?5,
    -- as the record keeps the handle. A timer's due time is a6. ?6 and ?7 are the time
    -- and the entry of the latest alarm before the current entry. That alarm ran each
    -- timer that earlier entries scheduled and that was due by then. So the query only
    -- looks at the timers that are due after the alarm, and at the timers that the
    -- alarm's entry or a later entry scheduled. Each half of the union reads its own
    -- index. (Without the unary + in +s.stub, SQLite reads the index of a6 for the second
    -- half too.)
    local pending = "NOT EXISTS (SELECT 1 FROM events o WHERE o.stub IN (SELECT id FROM stubs WHERE stub IN (?2, ?3)) "
        .. "AND o.a1 = ?4 || s.ordinal || ?5)"
    local scheduled = "(SELECT id FROM stubs WHERE stub = ?1)"
    local timer = "SELECT s.sequence, s.ordinal, s.entry, s.a6, s.a1, s.a2, s.a3, s.a4, s.a5 FROM events s "
    self.select_pending = self:prepare(timer .. "WHERE s.stub = " .. scheduled .. " AND s.a6 > ?6 AND " .. pending
        .. " UNION " .. timer .. "WHERE s.entry >= ?7 AND +s.stub = " .. scheduled .. " AND " .. pending
        .. " ORDER BY 4, 1")
    self.select_latest = self:prepare("SELECT COALESCE(MAX(sequence), 0) FROM events")
    self.select_between = self:prepare("SELECT s.stub, e.ordinal, " .. ARGUMENTS
        .. " FROM events e JOIN stubs s ON s.id = e.stub WHERE e.sequence > ? AND e.sequence <= ?")
    self.insert_text = self:prepare("INSERT OR IGNORE INTO texts (hash, kept) VALUES (?, ?)")
    self.select_text = self:prepare("SELECT kept FROM texts WHERE hash = ?")
    -- A long argument as `texts` keeps it, by its hash (see codec.decode)
    self.long_text = function(hash)
        local row = self:rows(self.select_text, hash)[1]
        if not row then error("The record has no text with hash " .. hash .. ".", 0) end
        return row[1]
    end
    self.delete_after = self:prepare("DELETE FROM events WHERE entry > ?")
    self.insert_blocked = self:prepare("INSERT OR IGNORE INTO blocked_texts (hash) VALUES (?)")
    self.select_blocked = self:prepare("SELECT 1 FROM blocked_texts WHERE hash = ?")
    self.blocked_count = self:rows(self:prepare("SELECT COUNT(*) FROM blocked_texts"))[1][1]
    -- The prepared queries (see where), by kind and by the number of the argument whose
    -- index the query uses, or 0
    self.queries = {}
    for kind in pairs(QUERIES) do
        self.queries[kind] = {}
        for indexed = 0, MAX_ARGUMENTS do
            self.queries[kind][indexed] = self:prepare(events.query_sql(kind, indexed))
        end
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

-- Record that an event happened. The record keeps the event's sequence number, the number
-- of the history entry that it happened in, its time, its stub, its ordinal, its scope,
-- and n arguments (...). The scope is the ID of the one person who can read a private
-- event, or nil for a public event. `entry` is nil for an event that happens outside an entry, like in a
-- panel. A panel's changes are always undone.
function EventLog:add(sequence, entry, time, stub, ordinal, scope, id_of, n, ...)
    if n > MAX_ARGUMENTS then error("An event can have at most " .. MAX_ARGUMENTS .. " arguments.", 0) end
    local values = {sequence, entry, time, stub, ordinal, scope}
    for i = 1, n do
        local kept, long = codec.encode((select(i, ...)), id_of)
        if long then self:rows(self.insert_text, string.sub(kept, 2), long) end
        values[6 + i] = kept
    end
    self:rows(self.insert_stub, stub)
    self:rows(self.insert, table.unpack(values, 1, 6 + MAX_ARGUMENTS))
end

-- The key of a read that only depends on the events with a stub whose argument number
-- `position` is kept as `kept`, or whose ordinal is `kept` if `position` is "o" (see
-- EventLog:note_read). Numbers that are equal have the same key, like 1 and 1.0.
function events.read_key(position, kept)
    if type(kept) == "number" then kept = "#" .. string.format("%.17g", kept) end
    return position .. ":" .. tostring(kept)
end
local read_key = events.read_key

-- Note that a query reads the events with a stub. The record calls watch(stub, key) if
-- `watch` is set. A sandbox sets `watch` to learn which events a view depends on (see
-- Kernel:noting_reads). `key` is nil if the query reads every event with the stub. A query
-- that needs an argument to equal a value gives the key of that argument and its kept
-- value (see events.read_key), since a new event with another value can't change the
-- query's result. A query by sequence number notes nothing, since an event never changes
-- once it has happened.
function EventLog:note_read(stub, position, kept)
    if self.watch then self.watch(stub, position and read_key(position, kept)) end
end

-- The events after number `after` and up to number `upto`, as a list of {stub, ordinal,
-- a1, ..., a6} with the arguments as they're kept. Kernel:changed_since compares them with
-- the keys of reads.
function EventLog:between(after, upto)
    return self:rows(self.select_between, after, upto)
end

-- The ordinal of the next public time of an event with a name (see the events table)
function EventLog:next_ordinal(stub)
    self:note_read(stub)
    return self:rows(self.select_next_ordinal, stub)[1][1]
end

-- The ordinal of the next private event in a scope. A person's private events are
-- numbered from 1, so public events have no gaps that private events made.
function EventLog:next_private(scope)
    return self:rows(self.select_next_private, scope)[1][1]
end

-- The number of public events. A public event without a name has the next number as its
-- ordinal, like 12 for (Event 12).
function EventLog:public_count()
    return self:rows(self.select_public_count)[1][1]
end

-- The sequence number of the public event without a name whose number is `number`, or nil.
-- is_named(stub) says whether a stub's event has a name, since an event with a name has
-- ordinals of its own.
function EventLog:by_public_number(number, is_named)
    for _, row in ipairs(self:rows(self.select_public_number, number)) do
        if not is_named(row[2]) then return row[1] end
    end
end

-- The sequence number of the private event in a scope with an ordinal, or nil
function EventLog:by_private_number(scope, number)
    local row = self:rows(self.select_private_number, scope, number)[1]
    return row and row[1]
end

-- The stub, ordinal, time, entry and scope of the event with a sequence number, or nothing
-- if there's no such event
function EventLog:by_sequence(sequence)
    local row = self:rows(self.select_by_sequence, sequence)[1]
    if row then return row[1], row[2], row[3], row[4], row[5] end
end

-- The decoded arguments of the event with a sequence number. person(id) gives the person
-- with each ID.
function EventLog:arguments(sequence, person)
    local row = self:rows(self.select_arguments, sequence)[1] or {}
    local args = {}
    for i = 1, MAX_ARGUMENTS do args[i] = codec.decode(row[i], person, self.long_text) end
    return table.unpack(args, 1, MAX_ARGUMENTS)
end

-- The second argument of the last event with a stub whose first argument is a person, up
-- to number `upto`, or nil. id is the person's ID. person(id) gives the person with each
-- ID. A person's profile is the second argument of their last profile event.
function EventLog:latest_second(stub, id, upto, person)
    self:note_read(stub, 1, "p" .. id)
    local row = self:rows(self.select_latest_second, stub, "p" .. id, upto)[1]
    if not row then return nil end
    return codec.decode(row[1], person, self.long_text)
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

-- The timers that are still scheduled, in the order of their due times, and then in the
-- order that they were scheduled. A timer is an event with the stub `scheduled`, whose
-- arguments are the action, the action's arguments and the due time. A timer that went
-- off or was cancelled isn't scheduled. `went_off` and `cancelled` are the stubs of those
-- events. A timer's handle is `before`, the ordinal and `after`, like "(Timer " and ")".
-- The format is {sequence, ordinal, entry, action, args, due}. `args` has the event's
-- arguments between the action and the due time. `entry` is the number of the entry that
-- the game is handling, or nil. person(id) gives the person with each ID.
function EventLog:pending(scheduled, went_off, cancelled, before, after, entry, person)
    self:note_read(scheduled)
    self:note_read(went_off)
    self:note_read(cancelled)
    -- Before the first alarm, every timer might be pending, and the first half of the query
    -- finds them all, since due times are never negative. The second half then finds
    -- nothing, so it doesn't scan every event.
    local alarm = self:rows(self.select_last_alarm, went_off, entry or math.maxinteger)[1] or {-1, math.maxinteger}
    local timers = {}
    local rows = self:rows(self.select_pending, scheduled, went_off, cancelled, "s" .. before, after,
        alarm[1], alarm[2])
    for _, row in ipairs(rows) do
        local args = {}
        for i = 1, MAX_ARGUMENTS - 2 do args[i] = codec.decode(row[5 + i], person, self.long_text) end
        timers[#timers + 1] = {sequence=row[1], ordinal=row[2], entry=row[3],
            action=codec.decode(row[5], person, self.long_text), args=args, due=row[4]}
    end
    return timers
end

-- The sequence number of the time of an event with an ordinal, or nil
function EventLog:by_ordinal(stub, ordinal)
    self:note_read(stub, "o", ordinal)
    local row = self:rows(self.select_by_ordinal, stub, ordinal)[1]
    return row and row[1]
end

-- The statement and its parameters for a query of some kind (see QUERIES and where). The
-- query picks the events with a stub, with arguments that match a pattern, and with
-- numbers after `after` and up to `upto`. `mask` has a character for each argument. "="
-- means that the argument has to equal its value in `values`. "?" means that the query
-- captures the argument. "_" means that the argument can be anything. The query uses the
-- index of the last argument that has to be equal, if there is one. The query also checks
-- the other arguments that have to be equal. Events are named like sentences, with the
-- person first and the target last, and the target has fewer events than the person.
local function query(self, kind, stub, mask, values, id_of, after, upto, unnoted)
    local params, indexed = {stub=stub, after=after, upto=upto, reader=self.reader}, 0
    for i = 1, MAX_ARGUMENTS do
        local bound = string.sub(mask, i, i) == "="
        if bound then
            local value = values[i]
            if type(value) == "table" and not id_of(value) then
                error("An event's arguments can only be matched with text, numbers, yes or no, people or nil, "
                    .. "not a table.", 0)
            end
            params["value" .. i] = codec.encode(value, id_of)
            indexed = i
        end
        params["bound" .. i] = bound and 1 or 0
    end
    if not unnoted then
        if indexed > 0 then self:note_read(stub, indexed, params["value" .. indexed]) else self:note_read(stub) end
    end
    return self.queries[kind][indexed], params
end

-- The decoded arguments of a row that a mask captures, with nil for the other arguments.
-- A row's arguments start at its third column.
local function captured(self, row, mask, person)
    local args = {}
    for i = 1, #mask do
        if string.sub(mask, i, i) == "?" then args[i] = codec.decode(row[2 + i], person, self.long_text) end
    end
    return table.unpack(args, 1, #mask)
end

-- The last of the query's events after number `after` and up to number `upto`. Returns
-- the event's sequence number, ordinal and captured arguments, or nothing if there's no
-- such event. If `unnoted` is true, the query notes no read, like a query of one event that
-- has already happened.
function EventLog:last(stub, mask, values, id_of, person, after, upto, unnoted)
    local row = self:rows(query(self, "last", stub, mask, values, id_of, after, upto, unnoted))[1]
    if not row then return end
    return row[1], row[ORDINAL], captured(self, row, mask, person)
end

-- How many of the query's events there are, after number `after` and up to `upto`
function EventLog:count(stub, mask, values, id_of, after, upto)
    return self:rows(query(self, "count", stub, mask, values, id_of, after, upto))[1][1]
end

-- An iterator over the query's events after number `after` (or 0) and up to number
-- `upto`, in chronological order or newest first. The iterator gives each event's
-- sequence number, ordinal and captured arguments.
-- The iterator reads the events a page at a time. So the loop's body can query the events
-- too, or add more events. The iterator doesn't visit the added events.
function EventLog:each(stub, mask, values, id_of, person, upto, newest_first, after)
    local statement, params = query(self, newest_first and "newest" or "oldest", stub, mask, values, id_of,
        after or 0, upto)
    local page, i = {}, 0
    return function()
        i = i + 1
        if i > #page then
            if #page > 0 and #page < PAGE then return nil end
            local last = page[#page]
            -- The next page starts after this page's last row.
            if last and newest_first then params.upto = last[1] - 1 elseif last then params.after = last[1] end
            page, i = self:rows(statement, params), 1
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

-- Add the hash of a removed text value to the blocklist (see redaction.lua)
function EventLog:block(hash)
    self:rows(self.insert_blocked, hash)
    self.blocked_count = self.blocked_count + 1
end

-- Whether some plain data has a text value whose hash is on the blocklist. The check
-- hashes nothing while the blocklist is empty.
function EventLog:has_blocked_text(value)
    if self.blocked_count == 0 then return false end
    local seen = {}
    local function blocked(v)
        if type(v) == "string" then
            return self:rows(self.select_blocked, hex.sha256(v))[1] ~= nil
        end
        if type(v) ~= "table" or seen[v] then return false end
        seen[v] = true
        for _, item in pairs(v) do
            if blocked(item) then return true end
        end
        return false
    end
    return blocked(value)
end

-- The text of one of the game's facts about its database as a whole, or nil if the
-- database doesn't have the fact. The facts are:
--   secret: random text that seeds each entry's random numbers with the entry's number
--           (see Kernel:handle). So a replay gives the same random numbers, and nobody
--           can predict them without the secret. The key of attestations' proofs comes
--           from the secret too (see kernel/attestations.lua).
--   version: the version of the code that made the game's data (see
--            kernel/code_version.lua). The game replays the whole history when the code's
--            version changes.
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
