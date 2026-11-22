-- People's profiles (see Game:set_profile). The profiles are kept only in a SQLite table:
--   profiles: one row for each time that a person's profile was set. A row has the
--             person's ID, the number of the history entry that set the profile
--             (`set_in_entry`), and the profile as store.serialize saves it. A person's
--             profile is the one in their row with the latest entry. A person has come to
--             the game if they have a row.
-- The table is in the database of the record of events (see events.lua). So writes to the
-- table join the same transactions as events, and a rollback undoes them too. A revert
-- keeps people's profiles as they are, because the game replays the profile entries that
-- the revert undoes (see `effective` in nomic.lua).
local sql = require("sql")
local store = require("store")

local profile_log = {}

local SCHEMA = [[
CREATE TABLE IF NOT EXISTS profiles (
    person TEXT NOT NULL,
    set_in_entry INTEGER NOT NULL,
    profile TEXT NOT NULL,
    PRIMARY KEY (person, set_in_entry)
);
CREATE INDEX IF NOT EXISTS profiles_by_set_in_entry ON profiles (set_in_entry);
]]

-- Each person's latest profile, as SQL
local LATEST = "SELECT p.person, p.profile FROM profiles p WHERE p.set_in_entry = "
    .. "(SELECT MAX(set_in_entry) FROM profiles WHERE person = p.person)"

local ProfileLog = {}
ProfileLog.__index = ProfileLog
sql.statements(ProfileLog, "the profiles")

-- The profiles in a SQLite database, given as an lsqlite3 connection. This function makes
-- the table if the database doesn't have it yet. Like events.open, this function prepares
-- every statement, so it has to run outside any transaction.
function profile_log.open(db)
    sql.check(db, db:exec(SCHEMA), "Setting up the profiles")
    local self = setmetatable({db=db, statements={}}, ProfileLog)
    self.insert = self:prepare("INSERT OR REPLACE INTO profiles (person, set_in_entry, profile) VALUES (?, ?, ?)")
    self.select = self:prepare("SELECT profile FROM profiles WHERE person = ? ORDER BY set_in_entry DESC LIMIT 1")
    self.select_all = self:prepare(LATEST .. " ORDER BY p.person")
    self.select_count = self:prepare("SELECT COUNT(DISTINCT person) FROM profiles")
    self.delete_after = self:prepare("DELETE FROM profiles WHERE set_in_entry > ?")
    return self
end

-- Set a person's profile in history entry `entry`. `profile` is a table of text fields.
function ProfileLog:set(person, entry, profile)
    self:rows(self.insert, person, entry, store.serialize(profile))
end

-- A person's profile, or nil if the person hasn't come to the game
function ProfileLog:get(person)
    local row = self:rows(self.select, person)[1]
    return row and store.deserialize(row[1])
end

-- Everyone's profile, by their ID
function ProfileLog:all()
    local profiles = {}
    for _, row in ipairs(self:rows(self.select_all)) do profiles[row[1]] = store.deserialize(row[2]) end
    return profiles
end

-- The IDs of everyone who has come to the game, sorted
function ProfileLog:ids()
    local ids = {}
    for i, row in ipairs(self:rows(self.select_all)) do ids[i] = row[1] end
    return ids
end

-- The number of people who have come to the game
function ProfileLog:count()
    return self:rows(self.select_count)[1][1]
end

-- Forget the profiles that the history entries after entry `entry` set. Replaying the
-- entries sets them again.
function ProfileLog:forget_after(entry)
    self:rows(self.delete_after, entry)
end

return profile_log
