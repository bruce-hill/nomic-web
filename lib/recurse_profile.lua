-- The game's data about someone who logged in with the Recurse Center (see bin/auth.lua). The
-- data comes from the profile that the Recurse Center's API gives at /api/v1/profiles/me.
local recurse_profile = {}

-- The game's username for someone. The username is the person's full name, like "Alice
-- Aardvark". The username keeps only letters, digits, "_", "-" and spaces, and it has one
-- space between words.
function recurse_profile.username(me)
    local full = type(me.name) == "string" and me.name
        or table.concat({tostring(me.first_name or ""), tostring(me.last_name or "")}, " ")
    local name = string.gsub(string.gsub(full, "[^%w_%- ]", ""), " +", " ")
    name = string.match(name, "^ *(.-) *$")
    if name == "" then name = "rc" .. tostring(me.id) end
    return string.sub(name, 1, 40)
end

-- The batches someone was in, like "Fall 2, 2024; Summer 1, 2025", or nil if the person
-- wasn't in any batch
function recurse_profile.batches(me)
    local names = {}
    for _, stint in ipairs(type(me.stints) == "table" and me.stints or {}) do
        local batch = type(stint) == "table" and stint.batch
        if type(batch) == "table" and type(batch.name) == "string" then names[#names + 1] = batch.name end
    end
    if #names > 0 then return table.concat(names, "; ") end
end

-- Someone's ID, like "rc:1234", and game profile (see Game:set_profile), from the person's
-- Recurse Center profile. The result is nil if the Recurse Center profile doesn't say who
-- the person is. The game profile leaves out fields that are missing or have the wrong
-- type.
function recurse_profile.from(me)
    -- JSON numbers are floats, like 1234.0
    local id = type(me) == "table" and math.tointeger(me.id)
    if not id then return nil end
    local function text(v) return type(v) == "string" and v or nil end
    local function filled(v) return text(v) ~= "" and text(v) or nil end
    local location = type(me.current_location) == "table" and me.current_location.name
    return "rc:" .. id, {username=recurse_profile.username(me), name=text(me.name), pronouns=filled(me.pronouns),
        image=text(me.image_path) and string.match(me.image_path, "^https://") and me.image_path or nil,
        github=filled(me.github), location=text(location), batches=recurse_profile.batches(me)}
end

return recurse_profile
