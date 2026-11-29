-- Facts about the game's database as a whole, in the SQLite table game_info. Each row has
-- a fact's name and text. The facts are:
--   secret: random text that seeds each entry's random numbers with the entry's number
--           (see Sandbox:handle). So a replay gives the same random numbers, and nobody
--           can predict them without the secret. Nothing else reads the secret.
--   version: the version of the code that made the game's data (see code_version.lua).
--            The game replays the whole history when the code's version changes.
--   format: the format of the game's data. The game refuses a database whose data has
--           another format.
--   head: the number of entries of the history that the game's data includes. The game
--         saves the head with each entry, and a game that starts with a longer history
--         replays the entries after the head (see Game.new).
-- The table is in the database of the record of events (see events.lua), so writes to the
-- table join the same transactions as events.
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

-- The game's facts in an lsqlite3 connection's database. This function makes the table
-- and the secret if the database doesn't have them. Like events.open, this function
-- prepares every statement, so it has to run outside any transaction.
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
