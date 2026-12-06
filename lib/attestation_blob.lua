-- The text of an attestation: an event that a person shows to other people, with a proof
-- (see Kernel:attest). The blob is text, so it can be an argument of any event. Nothing
-- in this file depends on the kernel, so the redaction command reads blobs too (see
-- redaction.lua).
--
-- A blob is lines of fields. A field of text is its length in bytes, a colon and the
-- text, so each text argument is kept verbatim and redaction can find it:
--   Attestation 1
--   <time in seconds>
--   <the owner's ID>
--   <the number of recipients>, then each recipient's ID
--   <the event's stub>
--   <the number of arguments>, then each argument
--   removed <0 or 1>
--   <the proof, as hex>
-- An argument is "-" for nil, "y" or "n" for yes or no, "d" and a number, or a letter and
-- a field of text: "s" for text, "p" for a person's ID, "t" for a table (see
-- plain_data.lua). The proof is an HMAC of everything before the "removed" line. The
-- redaction command replaces removed text and sets "removed 1", so the proof fails and
-- the game can say that the text was removed.
local hmac = require("openssl.hmac")
local plain_data = require("plain_data")

local blob = {}

local HEADER = "Attestation 1\n"
blob.HEADER = HEADER

local function hex(bytes)
    return (string.gsub(bytes, ".", function(c) return string.format("%02x", string.byte(c)) end))
end

local function field(text) return #text .. ":" .. text .. "\n" end

-- An argument as a field (see the format above). id_of(v) is the ID of a person v.
local function argument(value, id_of)
    if value == nil then return "-\n" end
    if type(value) == "boolean" then return value and "y\n" or "n\n" end
    if type(value) == "number" then return "d" .. string.format("%.17g", value) .. "\n" end
    local id = id_of(value)
    if id then return "p" .. field(id) end
    if type(value) == "string" then return "s" .. field(value) end
    return "t" .. field(plain_data.serialize(value, id_of))
end

-- The blob's text before the "removed" line, from the attestation's fields. The format of
-- `fields` is {time, owner, recipients, stub, args}. `owner` and `recipients` are IDs.
local function body(fields, id_of)
    local parts = {HEADER, tostring(fields.time), "\n", field(fields.owner), tostring(#fields.recipients), "\n"}
    for _, id in ipairs(fields.recipients) do parts[#parts + 1] = field(id) end
    parts[#parts + 1] = field(fields.stub)
    parts[#parts + 1] = tostring(fields.args.n) .. "\n"
    for i = 1, fields.args.n do parts[#parts + 1] = argument(fields.args[i], id_of) end
    return table.concat(parts)
end

-- A new blob with a proof made with `key`
function blob.make(key, fields, id_of)
    local text = body(fields, id_of)
    return text .. "removed 0\n" .. hex(hmac.new(key, "sha256"):final(text))
end

-- The fields of a blob, with the arguments as their kept forms, like {"s", "hello"}, or
-- nil and the problem. The result also has `body`, the text that the proof covers, and
-- `removed` and `proof`.
local function parse(text)
    if type(text) ~= "string" or string.sub(text, 1, #HEADER) ~= HEADER then
        return nil, "That isn't an attestation."
    end
    local at = #HEADER + 1
    local function line()
        local stop = string.find(text, "\n", at, true)
        if not stop then error("short", 0) end
        local value = string.sub(text, at, stop - 1)
        at = stop + 1
        return value
    end
    local function text_field()
        local colon = string.find(text, ":", at, true)
        local length = colon and math.tointeger(tonumber(string.sub(text, at, colon - 1)))
        if not length or length < 0 then error("bad length", 0) end
        local value = string.sub(text, colon + 1, colon + length)
        if #value ~= length or string.sub(text, colon + length + 1, colon + length + 1) ~= "\n" then
            error("bad field", 0)
        end
        at = colon + length + 2
        return value
    end
    local ok, fields = pcall(function()
        local f = {time=tonumber(line()), owner=text_field(), recipients={}}
        for i = 1, math.tointeger(tonumber(line())) or -1 do f.recipients[i] = text_field() end
        f.stub = text_field()
        f.args = {n=math.tointeger(tonumber(line())) or -1}
        for i = 1, f.args.n do
            local kind = string.sub(text, at, at)
            at = at + 1
            if kind == "s" or kind == "p" or kind == "t" then f.args[i] = {kind, text_field()}
            else f.args[i] = {kind, line()} end
        end
        f.body = string.sub(text, 1, at - 1)
        f.removed = line()
        f.proof = string.sub(text, at)
        return f
    end)
    if not ok or not fields.time or fields.args.n < 0 then return nil, "That attestation is damaged." end
    return fields
end

-- The fields of a blob whose proof is right, with the arguments decoded. person(id) gives
-- the person with each ID. The result is nil and the problem if the blob is damaged, if
-- its text was removed, or if the proof is wrong.
function blob.read(key, text, person)
    local fields, problem = parse(text)
    if not fields then return nil, problem end
    if fields.removed ~= "removed 0" then return nil, "Some of that attestation's text was removed." end
    if hex(hmac.new(key, "sha256"):final(fields.body)) ~= fields.proof then
        return nil, "That attestation's proof is wrong."
    end
    local args = {n=fields.args.n}
    for i = 1, args.n do
        local kind, value = fields.args[i][1], fields.args[i][2]
        if kind == "s" then args[i] = value
        elseif kind == "p" then args[i] = person(value)
        elseif kind == "t" then args[i] = plain_data.deserialize(value, person)
        elseif kind == "d" then args[i] = tonumber(value)
        elseif kind == "y" or kind == "n" then args[i] = kind == "y"
        end
    end
    fields.args = args
    return fields
end

-- A blob with its text fields replaced as replace(kind, text) says, and "removed 1" if any
-- text changed. The result is the same text if nothing changed, or nil if the text isn't a
-- blob. The kind is "t" for a table argument, and "s" for every other text field: the
-- owner's ID, the recipients' IDs, the stub, and the text and person arguments.
-- replace(kind, text) gives the new text, or nil. The proof stays as it was, so it fails.
function blob.redact(text, replace)
    local fields = parse(text)
    if not fields then return nil end
    local changed = false
    local function scrub(value, kind)
        local new = replace(kind or "s", value)
        if new then changed = true end
        return field(new or value)
    end
    local parts = {HEADER, tostring(fields.time), "\n", scrub(fields.owner), tostring(#fields.recipients), "\n"}
    for _, id in ipairs(fields.recipients) do parts[#parts + 1] = scrub(id) end
    parts[#parts + 1] = scrub(fields.stub)
    parts[#parts + 1] = tostring(fields.args.n) .. "\n"
    for i = 1, fields.args.n do
        local kind, value = fields.args[i][1], fields.args[i][2]
        if kind == "s" or kind == "p" then parts[#parts + 1] = kind .. scrub(value)
        elseif kind == "t" then parts[#parts + 1] = kind .. scrub(value, "t")
        else parts[#parts + 1] = kind .. value .. "\n" end
    end
    if not changed then return text end
    return table.concat(parts) .. "removed 1\n" .. fields.proof
end

return blob
