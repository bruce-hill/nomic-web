-- The record of every time an event happened (see FIRE in sandbox.lua), which is kept
-- only in a SQLite table, and queried there (see the event queries in sandbox.lua):
--   events: one row for each time an event happened, with its sequence number (counting
--           every event in the game), the number of the entry that it happened in, its
--           time (in milliseconds since 1970, like an entry's), its stub (like
--           "1 voted 2"), and its arguments, one to a column (a1 to a8). Each argument
--           position has an index, with the stub, so a query that matches any argument
--           can use one.
-- An argument is kept as it was when the event happened, which later changes to it don't
-- touch, and rules only ever get copies of it, so they can't change the past. Numbers are
-- kept as SQLite numbers (so 1 is equal to 1.0, as in Lua), and the rest as text that
-- starts with what it is: "s" and the text, "p" and a person's ID, "y" or "n" for yes or
-- no, "x" and a number that SQLite can't keep (like 1/0), or "t" and a table, saved with
-- store.serialize_state.
--
-- What's written joins the transactions of the game's sandbox (see EventLog:transaction),
-- so when one is rolled back, the events that happened in it are too.
--
-- lsqlite3 keeps Lua tables of its own for each database and statement, which it changes
-- as they're prepared and finalized, and which a transaction that's rolled back puts back
-- as they were. So every statement is prepared when the record is opened, outside any
-- transaction, and they're finalized when it's closed. (The fork of Lua doesn't run
-- finalizers in a transaction, so a record that's never closed is safe to collect.)
local sqlite3 = require("lsqlite3")
local store = require("store")

local events = {}

local MAX_ARGUMENTS = 8         -- arguments that an event can have
local MAX_TEXT = 1024           -- bytes of text that an argument can be (a table can be more)
local PAGE = 64                 -- rows that (for each time ...) reads at once
events.MAX_ARGUMENTS = MAX_ARGUMENTS

local COLUMNS = {}
for i = 1, MAX_ARGUMENTS do COLUMNS[i] = "a" .. i end
local ARGUMENTS = table.concat(COLUMNS, ", ")

local SCHEMA = {"CREATE TABLE IF NOT EXISTS events (sequence INTEGER PRIMARY KEY, entry INTEGER, time INTEGER, "
    .. "stub TEXT NOT NULL, " .. table.concat(COLUMNS, ", ") .. ")",
    "CREATE INDEX IF NOT EXISTS events_by_stub ON events (stub, sequence)"}
for i = 1, MAX_ARGUMENTS do
    SCHEMA[#SCHEMA + 1] = "CREATE INDEX IF NOT EXISTS events_by_a" .. i .. " ON events (stub, a" .. i .. ", sequence)"
end

-- The kinds of queries, as SQL that's completed by where()
local SELECTED = "SELECT sequence, time, " .. ARGUMENTS .. " FROM events WHERE "
local QUERIES = {
    last=SELECTED .. "%s ORDER BY sequence DESC LIMIT 1",
    count="SELECT COUNT(*) FROM events WHERE %s",
    oldest=SELECTED .. "%s ORDER BY sequence LIMIT " .. PAGE,
    newest=SELECTED .. "%s ORDER BY sequence DESC LIMIT " .. PAGE,
}

-- A query of some kind, which is given the stub, the numbers that the events are after and
-- up to, and then, for each argument, 1 if it has to be equal to a value, and that value
-- (see query). It uses the index of the argument numbered `indexed`, or of the stub alone
-- if that's 0.
local function where(sql, indexed)
    local conditions = {"stub = ?1 AND sequence > ?2 AND sequence <= ?3"}
    if indexed > 0 then conditions[2] = "a" .. indexed .. " IS ?" .. (3 + 2 * indexed) end
    for i = 1, MAX_ARGUMENTS do
        conditions[#conditions + 1] = "(?" .. (2 + 2 * i) .. " = 0 OR a" .. i .. " IS ?" .. (3 + 2 * i) .. ")"
    end
    return string.format(sql, table.concat(conditions, " AND "))
end

local EventLog = {}
EventLog.__index = EventLog

local function check(db, code, what, allowed)
    if code ~= sqlite3.OK and code ~= allowed then error(what .. " failed: " .. db:errmsg(), 0) end
end

-- Whether a database has a table of events from before they were kept one argument to a
-- column
local function is_old(db)
    local old = false
    local statement = db:prepare("SELECT name FROM pragma_table_info('events')")
    while statement:step() == sqlite3.ROW do
        if statement:get_value(0) == "arguments" then old = true end
    end
    statement:finalize()
    return old
end

-- The record of events in a SQLite database (an lsqlite3 connection), which is made there
-- if it isn't
function events.open(db)
    if is_old(db) then
        error("The database is from an older version of the game, which kept events another way. "
            .. "Start a new game with: make clean", 0)
    end
    for _, statement in ipairs(SCHEMA) do check(db, db:exec(statement), "Setting up the record of events") end
    local self = setmetatable({db=db, statements={}}, EventLog)
    self.insert = self:prepare("INSERT INTO events (sequence, entry, time, stub, " .. ARGUMENTS
        .. ") VALUES (?, ?, ?, ?" .. string.rep(", ?", MAX_ARGUMENTS) .. ")")
    self.select_latest = self:prepare("SELECT COALESCE(MAX(sequence), 0) FROM events")
    self.delete_after = self:prepare("DELETE FROM events WHERE sequence > ?")
    -- The queries (see where), by kind, and by the argument whose index they use (or 0)
    self.queries = {}
    for kind, sql in pairs(QUERIES) do
        self.queries[kind] = {}
        for indexed = 0, MAX_ARGUMENTS do self.queries[kind][indexed] = self:prepare(where(sql, indexed)) end
    end
    return self
end

-- A record of events of its own, for a game that isn't saved (like a test's), which is
-- lost when it's closed
function events.in_memory()
    local log = events.open(sqlite3.open_memory())
    log.owns_db = true
    return log
end

-- A prepared statement, which is finalized when the record is closed
function EventLog:prepare(sql)
    local statement = self.db:prepare(sql)
    if not statement then error("Preparing a query of the events failed: " .. self.db:errmsg(), 0) end
    self.statements[#self.statements + 1] = statement
    return statement
end

-- The rows that a statement gives with some values, as lists. It's reset first, since the
-- limits of the code that's running can stop it partway through its last use, between
-- the time it was stepped and the time it was reset (see the event queries in
-- sandbox.lua).
function EventLog:rows(statement, ...)
    statement:reset()
    local values = table.pack(...)
    for i = 1, values.n do check(self.db, statement:bind(i, values[i]), "Querying the events") end
    local rows = {}
    while true do
        local code = statement:step()
        if code == sqlite3.ROW then
            rows[#rows + 1] = statement:get_values()
        else
            statement:reset()
            if code ~= sqlite3.DONE then error("Querying the events failed: " .. self.db:errmsg(), 0) end
            return rows
        end
    end
end

-- A savepoint, which is released when it's closed, or rolled back if that's because of an
-- error (see EventLog:transaction)
local Savepoint = {__close=function(savepoint, err)
    local db = savepoint.db
    if err ~= nil then db:exec("ROLLBACK TO events") end
    check(db, db:exec("RELEASE events"), "Saving the events")
end}
function EventLog:savepoint()
    check(self.db, self.db:exec("SAVEPOINT events"), "Starting to save the events")
    return setmetatable({db=self.db}, Savepoint)
end

-- Call fn(...) in a transaction (see vendor/lua/CHANGES-FROM-LUA.md), which the record of
-- events joins: if fn fails, the events that happened in it are rolled back with
-- everything else that it did. Transactions that are opened in fn are nested in it.
local function joined(log, fn, ...)
    local _ <close> = log:savepoint()
    return fn(...)
end
function EventLog:transaction(fn, ...)
    return transaction(joined, self, fn, ...)
end

-- An argument as it's kept. id_of(v) is the ID of a person, or nil if v isn't one.
local NOT_KEPT = {[1/0]="x1/0", [-1/0]="x-1/0"}
local function encode(value, id_of)
    local t = type(value)
    if t == "nil" then return nil end
    if t == "number" then
        if value ~= value then return "x0/0" end
        return NOT_KEPT[value] or value
    end
    if t == "string" then
        if #value > MAX_TEXT then
            error("An event's arguments can only be text of at most " .. MAX_TEXT .. " bytes (or a table).", 0)
        end
        return "s" .. value
    end
    if t == "boolean" then return value and "y" or "n" end
    local id = id_of(value)
    if id then return "p" .. id end
    if t ~= "table" then error("An event's arguments can only be data, not a " .. t .. ".", 0) end
    local ok, text = pcall(store.serialize_state, value, id_of)
    if not ok then error("An event's arguments can only be data: " .. text, 0) end
    return "t" .. text
end

-- An argument as it was, from how it's kept, with person(id) for each person
local SPECIAL = {y=true, n=false, ["x0/0"]=0/0, ["x1/0"]=1/0, ["x-1/0"]=-1/0}
local function decode(kept, person)
    if type(kept) ~= "string" then return kept end
    local kind, rest = string.sub(kept, 1, 1), string.sub(kept, 2)
    if kind == "s" then return rest end
    if kind == "p" then return person(rest) end
    if kind == "t" then return store.deserialize_state(rest, person) end
    return SPECIAL[kept]
end

-- Keep a record of an event happening: its sequence number, its entry's number, its time,
-- its stub, and its n arguments (...)
function EventLog:add(sequence, entry, time, stub, id_of, n, ...)
    if n > MAX_ARGUMENTS then error("An event can have at most " .. MAX_ARGUMENTS .. " arguments.", 0) end
    local values = {sequence, entry, time, stub}
    for i = 1, n do values[4 + i] = encode((select(i, ...)), id_of) end
    local statement = self.insert
    statement:reset()  -- (see EventLog:rows)
    for i = 1, 4 + MAX_ARGUMENTS do check(self.db, statement:bind(i, values[i]), "Saving an event") end
    local code = statement:step()
    statement:reset()
    check(self.db, code, "Saving an event", sqlite3.DONE)
end

-- Which events a query is about: the ones with some stub, and arguments that match a
-- pattern. `mask` has a character for each argument: "=" for one that has to be equal to
-- its value in `values`, "?" for one that's captured, and "_" for any. Returns the
-- statement for a kind of query (see QUERIES) that picks them, and the values it's given,
-- with the events numbered after `after` and up to `upto`. It uses the index of the first
-- argument that has to be equal (if one does), and checks the others too.
local function query(self, kind, stub, mask, values, id_of, after, upto)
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

-- The arguments of a row (from its third column on) that a mask captures, decoded, and
-- nil for the rest
local function captured(row, mask, person)
    local args = {}
    for i = 1, #mask do
        if string.sub(mask, i, i) == "?" then args[i] = decode(row[2 + i], person) end
    end
    return table.unpack(args, 1, #mask)
end

-- The last of the query's events up to number `upto`, as its sequence number, its time,
-- and its captured arguments, or nothing if there isn't one
function EventLog:last(stub, mask, values, id_of, person, upto)
    local row = self:rows(query(self, "last", stub, mask, values, id_of, 0, upto))[1]
    if not row then return end
    return row[1], row[2], captured(row, mask, person)
end

-- How many of the query's events there are, after number `after` and up to `upto`
function EventLog:count(stub, mask, values, id_of, after, upto)
    return self:rows(query(self, "count", stub, mask, values, id_of, after, upto))[1][1]
end

-- An iterator over the query's events up to number `upto`, in order, or the newest first,
-- which gives each one's sequence number and its captured arguments. It reads them a page
-- at a time, so the code it's used for can query the events too, or add more (which it
-- doesn't visit).
function EventLog:each(stub, mask, values, id_of, person, upto, newest_first)
    local given = table.pack(query(self, newest_first and "newest" or "oldest", stub, mask, values, id_of, 0, upto))
    local page, i = {}, 0
    return function()
        i = i + 1
        if i > #page then
            if #page > 0 and #page < PAGE then return nil end
            local last = page[#page]
            -- (the next page starts after the last one: given[1] is the statement)
            if last and newest_first then given[4] = last[1] - 1 elseif last then given[3] = last[1] end
            page, i = self:rows(table.unpack(given, 1, given.n)), 1
            if #page == 0 then return nil end
        end
        local row = page[i]
        return row[1], captured(row, mask, person)
    end
end

-- The number of the last event that's kept, or 0
function EventLog:latest()
    return self:rows(self.select_latest)[1][1]
end

-- Forget the events after number `sequence`, which replaying the history keeps again
function EventLog:forget_after(sequence)
    self:rows(self.delete_after, sequence)
end

-- Finalize the record's statements, and close its database if it's its own (see
-- events.in_memory)
function EventLog:close()
    for _, statement in ipairs(self.statements) do statement:finalize() end
    self.statements = {}
    if self.owns_db then self.db:close() end
end

return events
