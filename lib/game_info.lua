-- Facts about the game's database as a whole. The facts are kept only in a SQLite table:
--   game_info: one row for each fact, with the fact's name and its text. The facts are:
--     secret: random text that the game made when it made the database. The game seeds
--             each entry's random numbers from the secret and the entry's number (see
--             Sandbox:handle). So a replay gives the same random numbers, and nobody can
--             predict them without the secret. Nothing else reads the secret.
--     version: the version of the code that made the game's data (see code_version.lua).
--              The game replays the whole history when the code's version changes.
--     format: the format of the game's data (see code_version.lua). The game refuses a
--             database whose data has another format.
--     head: the number of entries of the history that the game's data includes. The game
--           saves the head together with each entry and the entry's data, so the head is
--           usually the number of entries in the history. A game that starts with a
--           longer history replays the entries after the head (see Game.new).
-- The table is in the database of the record of events (see events.lua). So writes to the
-- table join the same transactions as events, and a rollback undoes them too.
local sql = require("sql")

local game_info = {}

local SCHEMA = "CREATE TABLE IF NOT EXISTS game_info (name TEXT PRIMARY KEY, value TEXT NOT NULL)"
local SECRET_BYTES = 32

local GameInfo = {}
GameInfo.__index = GameInfo
sql.statements(GameInfo, "the game's facts")

-- Random text for a new game's secret, as hexadecimal
local function new_secret()
    local f = assert(io.open("/dev/urandom", "rb"))
    local bytes = f:read(SECRET_BYTES)
    f:close()
    return (string.gsub(bytes, ".", function(c) return string.format("%02x", string.byte(c)) end))
end

-- The game's facts in a SQLite database, given as an lsqlite3 connection. This function
-- makes the table if the database doesn't have it yet, and makes a secret if the database
-- doesn't have one. Like events.open, this function prepares every statement, so it has to
-- run outside any transaction.
function game_info.open(db)
    sql.check(db, db:exec(SCHEMA), "Setting up the game's facts")
    local self = setmetatable({db=db, statements={}}, GameInfo)
    self.select = self:prepare("SELECT value FROM game_info WHERE name = ?")
    self.insert = self:prepare("INSERT OR REPLACE INTO game_info (name, value) VALUES (?, ?)")
    if not self:get("secret") then self:set("secret", new_secret()) end
    return self
end

-- The text of a fact, or nil if the database doesn't have the fact
function GameInfo:get(name)
    local row = self:rows(self.select, name)[1]
    return row and row[1]
end

-- Set a fact's text
function GameInfo:set(name, value)
    self:rows(self.insert, name, tostring(value))
end

return game_info
