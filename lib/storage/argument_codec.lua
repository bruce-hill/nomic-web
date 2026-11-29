-- How an event's argument is kept in the record (see storage/events.lua). An argument
-- that's kept as more than INLINE bytes goes in the `texts` table, by the SHA-256 hash of
-- the argument as it's kept, in hex. The event's row keeps "h" and the hash. So the rows
-- and their indexes stay small, and the same long text is kept once, however many events
-- have it.
-- Each argument is kept as it was when the event happened. Later changes to the value
-- don't affect the record. The rules only ever get copies of arguments, so they can't
-- change the past. Numbers are kept as SQLite numbers, so 1 is equal to 1.0, as in Lua.
-- Other values are kept as text that starts with a letter for the value's type:
--   s: text, followed by the text
--   p: a person, followed by the person's ID
--   y or n: yes or no
--   x: a number that SQLite can't keep, like 1/0, followed by the number
--   t: a table, followed by the table as plain_data.serialize saves it
--   h: a long argument, followed by its hash in `texts`
-- An argument that equals another one is kept the same way, so a query can match an
-- argument by what's kept, even a long argument.
local digest = require("openssl.digest")
local plain_data = require("plain_data")

local codec = {}

codec.MAX_KEPT = 64 * 1024      -- bytes of an argument as it's kept, like text or a table
codec.INLINE = 256              -- bytes of an argument that an event's row keeps itself
local MAX_KEPT, INLINE = codec.MAX_KEPT, codec.INLINE

-- An argument as the record keeps it. id_of(v) is the ID of the person v, or nil if v
-- isn't a person. For a long argument, the result is "h" and the hash, and then the
-- argument as `texts` keeps it.
local NOT_KEPT = {[1/0]="x1/0", [-1/0]="x-1/0"}
function codec.encode(value, id_of)
    local t, kept = type(value), nil
    if t == "nil" then return nil end
    if t == "number" then
        if value ~= value then return "x0/0" end
        return NOT_KEPT[value] or value
    end
    if t == "boolean" then return value and "y" or "n" end
    local id = t == "table" and id_of(value)
    if id then return "p" .. id end
    if t == "string" then
        kept = "s" .. value
    elseif t == "table" then
        local ok, text = pcall(plain_data.serialize, value, id_of)
        if not ok then error("An event's arguments can only be data: " .. text, 0) end
        kept = "t" .. text
    else
        error("An event's arguments can only be data, not a " .. t .. ".", 0)
    end
    if #kept <= INLINE then return kept end
    if #kept > MAX_KEPT then
        error("An event's argument can be at most " .. MAX_KEPT .. " bytes, as text or as a table.", 0)
    end
    local hash = string.gsub(digest.new("sha256"):final(kept), ".",
        function(c) return string.format("%02x", string.byte(c)) end)
    return "h" .. hash, kept
end

-- An argument as it was, decoded from the form that the record keeps. person(id) gives
-- the person with each ID, and text(hash) gives a long argument as `texts` keeps it.
local SPECIAL = {y=true, n=false, ["x0/0"]=0/0, ["x1/0"]=1/0, ["x-1/0"]=-1/0}
function codec.decode(kept, person, text)
    if type(kept) ~= "string" then return kept end
    local kind, rest = string.sub(kept, 1, 1), string.sub(kept, 2)
    if kind == "h" then return codec.decode(text(rest), person, text) end
    if kind == "s" then return rest end
    if kind == "p" then return person(rest) end
    if kind == "t" then return plain_data.deserialize(rest, person) end
    local special = SPECIAL[kept]
    if special == nil then error("The record has an argument with an unknown form: " .. kept, 0) end
    return special
end

return codec
