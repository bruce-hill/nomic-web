-- What the parts of the game's SQLite database (see storage.lua, events.lua and chat.lua)
-- share: checking what SQLite says, and prepared statements, which each part prepares
-- when it's opened and finalizes when it's closed.
local sqlite3 = require("lsqlite3")

local sql = {}

-- Raises an error that says what SQLite said, unless code is OK (or `allowed`)
function sql.check(db, code, what, allowed)
    if code ~= sqlite3.OK and code ~= allowed then error(what .. " failed: " .. db:errmsg(), 0) end
end

-- Gives a class whose objects have `db` (an lsqlite3 connection) and a list of
-- `statements` the methods below, where `what` is what it is, like "the chat", for errors
function sql.statements(class, what)
    -- A prepared statement, which is finalized with the others
    function class:prepare(text)
        local statement = self.db:prepare(text)
        if not statement then error("Preparing a query of " .. what .. " failed: " .. self.db:errmsg(), 0) end
        self.statements[#self.statements + 1] = statement
        return statement
    end

    -- The rows that a statement gives with some values (where nil is NULL), as lists. It's
    -- reset first, since the limits of the code that's running can stop it partway through
    -- its last use, between the time it was stepped and the time it was reset (see the
    -- event queries in sandbox.lua).
    function class:rows(statement, ...)
        statement:reset()
        local values = table.pack(...)
        for i = 1, values.n do sql.check(self.db, statement:bind(i, values[i]), "Using " .. what) end
        local rows = {}
        while true do
            local code = statement:step()
            if code == sqlite3.ROW then
                rows[#rows + 1] = statement:get_values()
            else
                statement:reset()
                if code ~= sqlite3.DONE then error("Using " .. what .. " failed: " .. self.db:errmsg(), 0) end
                return rows
            end
        end
    end

    -- Finalize the statements
    function class:finalize()
        for _, statement in ipairs(self.statements) do statement:finalize() end
        self.statements = {}
    end
end

return sql
