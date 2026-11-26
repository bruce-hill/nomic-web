-- Code that the parts of the game's SQLite database share (see storage.lua, events.lua
-- and game_info.lua). This module checks SQLite's result codes and keeps prepared statements.
-- Each part prepares statements when it opens and finalizes them when it closes.
local sqlite3 = require("lsqlite3")

local sql = {}

-- Raises an error with SQLite's message, unless `code` is OK or `allowed`
function sql.check(db, code, what, allowed)
    if code ~= sqlite3.OK and code ~= allowed then error(what .. " failed: " .. db:errmsg(), 0) end
end

-- Gives a class the methods below. The class's objects have `db`, an lsqlite3 connection,
-- and a list of `statements`. `what` names the class's data in errors, like "the chat".
function sql.statements(class, what)
    -- A prepared statement. class:finalize finalizes the statement with the object's
    -- other statements.
    function class:prepare(text)
        local statement = self.db:prepare(text)
        if not statement then error("Preparing a query of " .. what .. " failed: " .. self.db:errmsg(), 0) end
        self.statements[#self.statements + 1] = statement
        return statement
    end

    -- The rows that a statement gives with some values, as lists. A nil value is NULL.
    -- This method resets the statement first. The limits of the running code can stop the
    -- statement's last use partway through, after a step and before the reset (see the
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
