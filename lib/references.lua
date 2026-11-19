-- References: things that text can mention, which the page shows as they are, like a
-- person (with their name and profile) or a time (like "3 hours ago"). As text, a
-- reference is its kind and what it refers to, in an Egyptian cartouche, like
-- "𓊆person:guest:alice𓊇" or "𓊆time:1763560000𓊇". This is the only way that text shows
-- them. What a reference shows depends only on what's in it, and anyone can make any
-- reference, with (person with ID $id) or ($time as a time), so text that's written to
-- look like one shows nothing that its writer couldn't have shown anyway.
local references = {}

local OPEN, CLOSE = "𓊆", "𓊇"
references.OPEN, references.CLOSE = OPEN, CLOSE

-- A person, by their ID, as text
function references.person(id)
    return OPEN .. "person:" .. id .. CLOSE
end

-- A time, in seconds since 1970 (rounded down to a whole second), as text
function references.time(seconds)
    local whole = type(seconds) == "number" and math.tointeger(math.floor(seconds))
    if not whole then error("A time has to be a number of seconds since 1970.", 0) end
    return OPEN .. "time:" .. whole .. CLOSE
end

-- The ID of the person that some text is, like "guest:alice" for "𓊆person:guest:alice𓊇",
-- or nil if the text isn't a person
function references.person_id(text)
    return string.match(text, "^" .. OPEN .. "person:(.+)" .. CLOSE .. "$")
end

-- Some text from before references had kinds, when a person was their ID alone, like
-- "𓊆guest:alice𓊇", with each person as they're written now. The history and the chat of
-- older games have text like that.
local KINDS = {person=true, time=true}
function references.upgraded(text)
    return (string.gsub(text, OPEN .. "(.-)" .. CLOSE, function(inside)
        if KINDS[string.match(inside, "^(%l+):")] or string.find(inside, OPEN, 1, true)
            or string.find(inside, "\n") then
            return nil
        end
        return references.person(inside)
    end))
end

return references
