-- The base class of the parts of the game's SQLite database (see storage/init.lua,
-- storage/events.lua and storage/direct_messages.lua). It checks SQLite's result codes
-- and keeps prepared statements. An object of a subclass has `db`, an lsqlite3
-- connection, and a list of `statements`.
local sqlite3 = require("lsqlite3")

local SqliteQueries = {}
SqliteQueries.__index = SqliteQueries

-- A class that inherits the methods below. `what` names the class's data in errors, like
-- "the chat".
function SqliteQueries.subclass(what)
    local class = setmetatable({what=what}, {__index=SqliteQueries})
    class.__index = class
    return class
end

-- Raises an error with SQLite's message, unless `code` is OK or `allowed`
function SqliteQueries.check(db, code, what, allowed)
    if code ~= sqlite3.OK and code ~= allowed then error(what .. " failed: " .. db:errmsg(), 0) end
end

-- A prepared statement, which SqliteQueries:finalize finalizes
function SqliteQueries:prepare(text)
    local statement = self.db:prepare(text)
    if not statement then error("Preparing a query of " .. self.what .. " failed: " .. self.db:errmsg(), 0) end
    self.statements[#self.statements + 1] = statement
    return statement
end

-- The rows that a statement gives with some values, as lists. A nil value is NULL. If
-- the only value is a table, the statement has named parameters (like :after), and the
-- table has each parameter's value by the name without the colon. A parameter that the
-- table leaves out is NULL. This method resets the statement first. The limits of the
-- running code can stop the statement's last use partway through, after a step and before
-- the reset (see the event queries in kernel/actions.lua).
function SqliteQueries:rows(statement, ...)
    statement:reset()
    local values = table.pack(...)
    if type(values[1]) == "table" then
        SqliteQueries.check(self.db, statement:bind_names(values[1]), "Using " .. self.what)
    else
        for i = 1, values.n do SqliteQueries.check(self.db, statement:bind(i, values[i]), "Using " .. self.what) end
    end
    local rows = {}
    while true do
        local code = statement:step()
        if code == sqlite3.ROW then
            rows[#rows + 1] = statement:get_values()
        else
            statement:reset()
            if code ~= sqlite3.DONE then error("Using " .. self.what .. " failed: " .. self.db:errmsg(), 0) end
            return rows
        end
    end
end

function SqliteQueries:finalize()
    for _, statement in ipairs(self.statements) do statement:finalize() end
    self.statements = {}
end

return SqliteQueries
