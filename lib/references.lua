-- References are things that text can mention. Each reference is a Nomsu expression that
-- calls an action with literal arguments, like (Person "guest:alice"), (Message 42),
-- (Timestamp 1763560000) or (Rule 6). The game keeps, sends and pastes references in this
-- form, and a reference means the same in table talk as in code. The page shows the
-- references that it knows as pills, like a person's name (see the clickable
-- actions in sandbox.lua). Text with references still works without the pills. Anyone can
-- write any reference, so a reference in text shows nothing that the text's writer
-- couldn't have shown anyway. A message reference shows only the parts of the message
-- that the server sent to the page. So a quote of a message shows the message's text only
-- to the people who were sent the message.
local references = {}

-- Whether some text can be in a reference as quoted text. Nomsu's quoted text can't have
-- quotation marks or line breaks, and Nomsu reads "$" in quoted text as a variable.
local NOT_QUOTABLE = '["\n$]'
function references.is_quotable(text)
    return type(text) == "string" and not string.find(text, NOT_QUOTABLE)
end

-- Lua patterns for a person and a message. The person pattern captures the person's ID.
references.PERSON_PATTERN = '%(Person "([^"\n$]+)"%)'
references.MESSAGE_PATTERN = "%(Message [1-9]%d*%)"

-- A person, by their ID, as text
function references.person(id)
    return '(Person "' .. id .. '")'
end

-- A message in the chat, by its number (see Sandbox:handle_of), as text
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

-- The function that gives a reference to something that's numbered from 1, by its
-- number. For example, numbered("Rule", "rule")(6) is "(Rule 6)".
local function numbered(name, what)
    return function(number)
        local whole = math.tointeger(number)
        if not whole or whole < 1 then
            error("A " .. what .. "'s number has to be a whole number, at least 1.", 0)
        end
        return "(" .. name .. " " .. whole .. ")"
    end
end

-- A rule or a proposal, by its number, as text
references.rule = numbered("Rule", "rule")
references.proposal = numbered("Proposal", "proposal")

-- A time that an event happened, by the event's number among all events, as text, like
-- "(Event 12)" (see kernel_fire in sandbox.lua)
references.event = numbered("Event", "event")

-- A call of an action with some arguments, as text, like "(Proposal 15)". `pattern` is the
-- action's pattern with "$" for each argument, like "Proposal $". Each argument has to be
-- a number or text that can be quoted.
function references.call(pattern, args)
    local i = 0
    local text = string.gsub(pattern, "%$", function()
        i = i + 1
        local arg = args[i]
        -- Nomsu has no negative numbers, since -1 is the operator "-" and 1. Nomsu's
        -- numbers also have no exponents.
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
