-- Attestations: a person shows an event to other people with a proof that the game made.
-- An attestation is plain data, {.body, .signature}. The body is the event:
-- {.stub, .args, .attested_by, .time}. The signature is an HMAC of the body, in hex, with
-- a key from the game's secret. So the proof is for the game only. The operator, and anything
-- that can read the database, can make a proof too. The redaction command adds
-- `.redacted = (yes)` to an attestation whose text it replaced (see redaction.lua).
local hmac = require("openssl.hmac")

local attestations = {}

-- The methods that this module adds to the kernel (see kernel/init.lua)
local methods = {}
attestations.methods = methods

local function hex(bytes)
    return (string.gsub(bytes, ".", function(c) return string.format("%02x", string.byte(c)) end))
end

-- A value as text that's the same for equal values, whatever order the tables' keys were
-- added in. Each text has its length before it, so no text can look like the text of
-- another value. id_of(v) is the ID of a person v.
local function canonical(value, id_of, seen)
    local kind = type(value)
    if kind == "string" then return "s" .. #value .. ":" .. value end
    if kind == "number" then return "d" .. string.format("%.17g", value) end
    if kind == "boolean" then return value and "y" or "n" end
    local id = id_of(value)
    if id then return "p" .. #id .. ":" .. id end
    if kind ~= "table" or getmetatable(value) ~= nil then error("An attestation can only hold data.", 0) end
    seen = seen or {}
    if seen[value] then error("An attestation can't hold a table with a cycle.", 0) end
    seen[value] = true
    local fields = {}
    for k, v in pairs(value) do fields[#fields + 1] = canonical(k, id_of, seen) .. "=" .. canonical(v, id_of, seen) end
    seen[value] = nil
    table.sort(fields)
    return "{" .. table.concat(fields, ",") .. "}"
end

-- The key of the signatures, from the game's secret (see EventLog:fact)
function methods:attestation_key()
    return hmac.new(self.event_log:fact("secret"), "sha256"):final("attestation")
end

-- The signature of an attestation's body
function methods:attestation_signature(body)
    return hex(hmac.new(self:attestation_key(), "sha256"):final(canonical(body, self.id_of)))
end

-- An attestation of an event. It says that the event happened and that the person who
-- attested it could read it. Only a view can attest, and the view's viewer attests. The
-- event is a handle of an event that the viewer can read, like (Private "guest:bob" 3).
-- The body has the event's time in seconds, but no event number. A view shows the
-- attestation to its viewer, like in a button's code, and the viewer shows it to other
-- people by sending it. So a request's handler gets an attestation only as an argument of
-- the request, and it never reads a private event (the read-contexts invariant). A dry
-- run's views can't attest (see Kernel:broken_views).
function methods:attest(handle)
    local viewer = not self.handling and not self.public_views and self.viewing_for
    if not viewer then error("Only a view can attest an event.", 0) end
    local sequence, stub, time = self:occurrence(handle)
    if not sequence then error(tostring(handle) .. " isn't an event that you can read.", 0) end
    -- (A stub leaves out the arguments at the end, so the count is the last argument that
    -- isn't nil)
    local args = table.pack(self.event_log:arguments(sequence, self.person_of))
    while args.n > 0 and args[args.n] == nil do args.n = args.n - 1 end
    local list = {}
    for i = 1, args.n do
        if args[i] == nil then error("An attestation can't hold an event with a missing argument.", 0) end
        list[i] = args[i]
    end
    local body = {stub=stub, args=list, attested_by=viewer, time=time // 1000}
    return {body=body, signature=self:attestation_signature(body)}
end

-- The event in an attestation, as {stub, args, attested_by, time, text}, if the signature
-- is right. `text` is the event as code, like '(Person "bob") sent "hi" in (Post 3)'.
-- `time` is in seconds since 1970, and `attested_by` is the person who attested the
-- event. This function fails otherwise. Any code can check an attestation, since the
-- person who attested the event chose to show it.
function methods:attested(attestation)
    if type(attestation) ~= "table" or type(attestation.body) ~= "table"
        or type(attestation.signature) ~= "string" then
        error("That isn't an attestation.", 0)
    end
    if attestation.redacted then error("Some of that attestation's text was removed.", 0) end
    local body = attestation.body
    local ok, signature = pcall(self.attestation_signature, self, body)
    if not ok or signature ~= attestation.signature then error("That attestation's proof is wrong.", 0) end
    return {stub=body.stub, args=body.args, attested_by=body.attested_by, time=body.time,
        text=self:event_text(body.stub, body.args)}
end

return attestations
