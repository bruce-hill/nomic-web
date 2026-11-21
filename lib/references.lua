-- References: things that text can mention, which are each a Nomsu expression that's a
-- call of an action with literal arguments, like (Person "guest:alice"), (Message 42) or
-- (Timestamp 1763560000) or (Rule 8). That's how they're kept, sent and pasted, and it means the
-- same in table talk as in code. The page shows the ones it knows (see the clickable
-- actions in sandbox.lua) as pills, like a person's name, but the text works without
-- that. Anyone can write any reference, so text that has one shows nothing that its
-- writer couldn't have shown anyway. A message shows what the page was sent of it, so a
-- quote of a message shows only the people who were sent it what it says.
local references = {}

-- Whether some text can be in a reference as quoted text, which Nomsu's text can't have
-- quotation marks or line breaks in, and where "$" would be read as a variable
local NOT_QUOTABLE = '["\n$]'
function references.is_quotable(text)
    return type(text) == "string" and not string.find(text, NOT_QUOTABLE)
end

-- Lua patterns for a person, which captures their ID, and a message
references.PERSON_PATTERN = '%(Person "([^"\n$]+)"%)'
references.MESSAGE_PATTERN = "%(Message [1-9]%d*%)"

-- A person, by their ID, as text
function references.person(id)
    return '(Person "' .. id .. '")'
end

-- A message in the chat, by its number (see chat.lua), as text
function references.message(id)
    local whole = math.tointeger(id)
    if not whole or whole < 1 then error("A message's ID has to be a whole number, at least 1.", 0) end
    return "(Message " .. whole .. ")"
end

-- A time, in seconds since 1970 (rounded down to a whole second), as text
function references.timestamp(seconds)
    local whole = type(seconds) == "number" and math.tointeger(math.floor(seconds))
    if not whole then error("A time has to be a number of seconds since 1970.", 0) end
    return "(Timestamp " .. whole .. ")"
end

-- A rule, by its number, as text
function references.rule(number)
    local whole = math.tointeger(number)
    if not whole or whole < 1 then
        error("A rule's number has to be a whole number, at least 1.", 0)
    end
    return "(Rule " .. whole .. ")"
end

-- A call of an action, by its pattern (with "$" for each argument, like "Proposal $"), with
-- some arguments, which have to be numbers or text that can be quoted, as text, like
-- "(Proposal 15)"
function references.call(pattern, args)
    local i = 0
    local text = string.gsub(pattern, "%$", function()
        i = i + 1
        local arg = args[i]
        -- Nomsu has no negative numbers (-1 is the operator "-" and 1), and numbers are
        -- written without exponents
        local number = type(arg) == "number" and arg >= 0 and arg < math.huge
            and (math.tointeger(arg) and tostring(math.tointeger(arg)) or string.format("%.14g", arg))
        if number and not string.find(number, "e") then return number end
        if references.is_quotable(arg) then return '"' .. arg .. '"' end
        error("A reference's arguments have to be numbers that are at least 0, or text without quotation marks, "
            .. "line breaks or $.", 0)
    end)
    return "(" .. text .. ")"
end

-- The ID of the person that some text is, like "guest:alice" for '(Person "guest:alice")',
-- or nil if the text isn't a person
function references.person_id(text)
    return string.match(text, "^" .. references.PERSON_PATTERN .. "$")
end

return references
