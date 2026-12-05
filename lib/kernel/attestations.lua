-- Attestations: a person shows an event to other people with a proof that the game made
-- (see attestation_blob.lua). The proof is an HMAC with a key from the game's secret, so
-- it's for the game only. The operator, and anything that can read the database, can
-- make a proof too.
local hmac = require("openssl.hmac")
local blob = require("attestation_blob")

local attestations = {}

-- The methods that this module adds to the kernel (see kernel/init.lua)
local methods = {}
attestations.methods = methods

-- The key of the proofs, from the game's secret (see EventLog:fact)
function methods:attestation_key()
    return hmac.new(self.event_log:fact("secret"), "sha256"):final("attestation")
end

-- The person whom the running code runs for: the person whose request the game is
-- handling, or the viewer of the view that the game is working out. Nil otherwise.
function methods:running_for()
    return self.handling and self.handling.person or self.viewing_for
end

-- An attestation of an event for some people, as text (see attestation_blob.lua). Only a
-- person's request can attest, and the person is the attestation's owner. The event is a
-- handle of an event that the person can read, like "(Message 12)". `recipients` is a list
-- of people. The blob has the time of the entry, but no event number.
function methods:attest(handle, recipients)
    local owner = self.handling and self.handling.person
    if not owner then error("Only a person's request can attest an event.", 0) end
    -- The request can attest its sender's private events, like a direct message that the
    -- sender got, though its handler doesn't read them
    local _ <close> = self:in_scope(self.writer, self.writer, self.private_only)
    local sequence, stub, _, scope = self:occurrence(handle)
    if not sequence then error(tostring(handle) .. " isn't an event that you can read.", 0) end
    local reader = self.event_log.reader
    self.event_log.reader = scope or reader
    if type(recipients) ~= "table" then error("An attestation is for a list of people.", 0) end
    local ids = {}
    for i, person in ipairs(recipients) do
        ids[i] = self.people.ids[person]
        if not ids[i] then error("An attestation is for a list of people.", 0) end
    end
    -- (A stub leaves out the arguments at the end, so the count is the last argument that
    -- isn't nil)
    local args = table.pack(self.event_log:arguments(sequence, self.person_of))
    self.event_log.reader = reader
    while args.n > 0 and args[args.n] == nil do args.n = args.n - 1 end
    return blob.make(self:attestation_key(), {time=self.now // 1000, owner=self.people.ids[owner],
        recipients=ids, stub=stub, args=args}, self.id_of)
end

-- The event in an attestation, as {stub, text, args, time, owner}, if the proof is right
-- and the code runs for one of the attestation's recipients. `text` is the event as code,
-- like '(Person "bob") sent "hi" in (Post 3)'. `time` is in seconds since 1970, and
-- `owner` is the person who attested the event. This function fails otherwise.
function methods:attested(text)
    local fields, problem = blob.read(self:attestation_key(), text, self.person_of)
    if not fields then error(problem, 0) end
    local reader = self:running_for()
    local id = reader and self.people.ids[reader]
    local allowed = false
    for _, recipient in ipairs(fields.recipients) do allowed = allowed or recipient == id end
    if not allowed then error("That attestation isn't for you.", 0) end
    return {stub=fields.stub, text=self:event_text(fields.stub, fields.args), args=fields.args, time=fields.time,
        owner=self:person(fields.owner)}
end

return attestations
