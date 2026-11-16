-- The record that the game keeps of each time an event happened (see FIRE in sandbox.lua).
-- A record keeps a frozen copy of the event's arguments, as they were when it happened,
-- which later changes to them don't touch, and rules only ever get copies of it, so
-- they can't change the past either.
local events = {}

-- A copy of some data, which can share tables and have cycles (copied the same way),
-- with people (for whom is_person(v) is true) as they are. Raises an error, which says
-- `what`, if it has anything else, like a function, since a record has to be saved.
local function copy(value, is_person, what, copies)
    if type(value) ~= "table" then
        local t = type(value)
        if t == "string" or t == "number" or t == "boolean" or t == "nil" then return value end
        error(what .. " can only be data, not a " .. t .. ".", 0)
    end
    if is_person(value) then return value end
    if copies[value] then return copies[value] end
    if getmetatable(value) ~= nil then error(what .. " can only be plain tables, not one with a metatable.", 0) end
    local result = {}
    copies[value] = result
    for k, v in next, value do
        result[copy(k, is_person, what, copies)] = copy(v, is_person, what, copies)
    end
    return result
end

-- A record of an event happening, with arguments ... (as a frozen copy):
-- {n=the number of arguments, [1]=..., sequence, time, entry}
function events.record(is_person, sequence, time, entry, ...)
    local args = table.pack(...)
    local copies = {}
    local record = {n=args.n, sequence=sequence, time=time, entry=entry}
    for i = 1, args.n do
        record[i] = copy(args[i], is_person, "An event's arguments", copies)
    end
    return record
end

-- A copy of a record's arguments, for the rules (which can change it as they like)
function events.arguments(is_person, record)
    local copies, args = {}, {}
    for i = 1, record.n do args[i] = copy(record[i], is_person, "An event's arguments", copies) end
    return table.unpack(args, 1, record.n)
end

return events
