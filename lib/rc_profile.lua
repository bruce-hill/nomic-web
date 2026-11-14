-- What the game knows about someone who logged in with the Recurse Center (see auth.lua),
-- from the profile that its API gives (/api/v1/profiles/me).
local rc_profile = {}

-- The game's username for someone, which is their full name, like "AliceAardvark",
-- without what can't be in an @name, like spaces
function rc_profile.username(me)
    local full = type(me.name) == "string" and me.name
        or table.concat({tostring(me.first_name or ""), tostring(me.last_name or "")}, " ")
    local name = string.gsub(full, "[^%w_-]", "")
    if name == "" then name = "rc" .. tostring(me.id) end
    return string.sub(name, 1, 40)
end

-- The batches someone was in, like "Fall 2, 2024; Summer 1, 2025", or nil if they
-- weren't in any
function rc_profile.batches(me)
    local names = {}
    for _, stint in ipairs(type(me.stints) == "table" and me.stints or {}) do
        local batch = type(stint) == "table" and stint.batch
        if type(batch) == "table" and type(batch.name) == "string" then names[#names + 1] = batch.name end
    end
    if #names > 0 then return table.concat(names, "; ") end
end

-- Someone's ID, like "rc:1234", and their profile (see Game:set_profile), from their
-- Recurse Center profile, or nil if it doesn't say who they are. Fields that are missing
-- or the wrong type are left out.
function rc_profile.from(me)
    -- JSON numbers are floats, like 1234.0
    local id = type(me) == "table" and math.tointeger(me.id)
    if not id then return nil end
    local profile = {username=rc_profile.username(me)}
    if type(me.name) == "string" then profile.name = me.name end
    if type(me.image_path) == "string" and string.match(me.image_path, "^https://") then
        profile.image = me.image_path
    end
    if type(me.pronouns) == "string" and me.pronouns ~= "" then profile.pronouns = me.pronouns end
    if type(me.github) == "string" and me.github ~= "" then profile.github = me.github end
    if type(me.current_location) == "table" and type(me.current_location.name) == "string" then
        profile.location = me.current_location.name
    end
    profile.batches = rc_profile.batches(me)
    return "rc:" .. id, profile
end

-- IDs used to be made from the float that JSON gives, like "rc:1234.0" for "rc:1234". This
-- is the ID as it is now
function rc_profile.fixed_id(id)
    return (string.gsub(id, "^(rc:%d+)%.0$", "%1"))
end

-- A copy of some plain data, like an entry of the game's history, with the IDs in it as
-- they are now (see rc_profile.fixed_id), including people in text, like "𓊆rc:1234.0𓊇"
function rc_profile.fixed_ids(value)
    if type(value) == "string" then
        return (string.gsub(rc_profile.fixed_id(value), "(𓊆rc:%d+)%.0𓊇", "%1𓊇"))
    end
    if type(value) ~= "table" then return value end
    local copy = {}
    for k, v in pairs(value) do copy[rc_profile.fixed_ids(k)] = rc_profile.fixed_ids(v) end
    return copy
end

return rc_profile
