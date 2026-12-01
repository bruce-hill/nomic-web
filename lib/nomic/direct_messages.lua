-- This file has the methods for direct messages between people. They list, send and read
-- messages, block and unblock people, and report messages. The rules decide who may
-- message whom. The messages are stored in storage/direct_messages.lua, and
-- evidence_section shows reported messages to the people who may read them.
local errors = require("errors")
local short, is_denial = errors.short, errors.is_denial
local direct_messages = require("storage.direct_messages")
local references = require("references")
local mention = references.person

local Game = {}

local MAX_NOTE = 1000         -- bytes in the note of a report of direct messages
local MAX_REPORTS = 5         -- reports that one person can make in an hour

-- The people that a person has exchanged direct messages with, the latest conversation
-- first (see DirectMessages:list). The format is {with, last, unread}.
function Game:dm_list(person)
    return self.direct_messages:list(person)
end

-- The IDs of the people that a person blocked from direct messages, in sorted order (see
-- Game:dm_block)
function Game:dm_blocks(person)
    return self.direct_messages:blocks(person)
end

-- Block or unblock direct messages between a person and another person. `blocked` is true
-- to block, or false to unblock. Only the person who blocked knows about a block, so the
-- block is in the server's tables and not in the game (see the sealed-dms invariant). The
-- result is true, or nil and the problem that the person sees.
function Game:dm_block(person, other, blocked)
    if type(other) ~= "string" or not self.sandbox:profile(other) then
        return nil, "That isn't anyone who has come to the game."
    end
    if person == other then return nil, "You can't block yourself." end
    self.direct_messages:block(person, other, blocked == true)
    return true
end

-- Send a direct message from a person to another person. The person has to have come to
-- the game. Neither person can have blocked the other, and the rules have to allow the
-- message (see Kernel:may_message). The refusal for a block doesn't say who blocked whom.
-- The rules answer in a transaction that's always rolled back, and they never see the
-- message or the blocks. The result is the message as {seq, sender, time, text}. If the
-- message isn't sent, the result is nil and the problem that the sender sees. A direct
-- message isn't an entry of the history, so a replay doesn't send it again.
function Game:dm_send(person, other, text)
    local problem = direct_messages.problem_with(text)
    if problem then return nil, problem end
    if type(other) ~= "string" or not self.sandbox:profile(other) then
        return nil, "That isn't anyone who has come to the game."
    end
    if person == other then return nil, "You can't message yourself." end
    local time = self:now()
    if self.direct_messages:is_too_fast(person, time) then
        return nil, "You're sending messages too fast. Wait a moment, and then try again."
    end
    if self.direct_messages:is_blocked_between(person, other) then
        return nil, "You can't message " .. mention(other) .. "."
    end
    local allowed, reason, bug = self:worked_out(function() return self.sandbox:may_message(person, other) end)
    if bug then self.log("working out whether " .. person .. " may message " .. other .. " failed: " .. bug) end
    if not allowed then return nil, reason end
    return self.direct_messages:send(person, other, (string.match(text, "^%s*(.-)%s*$")), time)
end

-- Report a direct message that a person was sent. The kernel keeps the report's evidence:
-- the reported message, up to 5 messages before it, and the reporter's note (see
-- DirectMessages:evidence). The report is an entry of the history, and the kernel records
-- ($reporter reported $sender with evidence $number) (see Kernel:handle). Neither the
-- entry nor the event has the messages or the note. The kernel shows the evidence only to
-- the people that the rules allow (see Game:menu). The rules define the event and its
-- checks. The result is true, or nil and the problem that the reporter sees.
function Game:dm_report(person, other, seq, note)
    seq = math.tointeger(seq)
    if type(other) ~= "string" or person == other or not seq or seq < 1 then
        return nil, "You can only report a message that someone sent you."
    end
    if note == nil then note = "" end
    if type(note) ~= "string" or #note > MAX_NOTE or not utf8.len(note) then
        return nil, "The note has to be text of at most " .. MAX_NOTE .. " bytes."
    end
    local time = self:now()
    if self.direct_messages:is_too_fast("report " .. person, time, MAX_REPORTS, 3600000) then
        return nil, "You've made " .. MAX_REPORTS .. " reports in the last hour. Wait a while, and then try again."
    end
    local evidence = self.direct_messages:add_report(person, other, seq, (string.match(note, "^%s*(.-)%s*$")), time)
    if not evidence then return nil, "You can only report a message that someone sent you." end
    self:run_due()
    -- The rules' checks of the report event can deny the report
    local saved, err = pcall(self.commit_kernel_entry, self,
        {person=person, report={sender=other, evidence=evidence}, time=self:now()})
    if not saved then
        self.direct_messages:remove_report(evidence)
        if is_denial(err) then return nil, short(err) end
        error(err, 0)
    end
    return true
end

-- The section of a report's menu that shows the report's evidence, or nil if the person
-- can't read it (see Kernel:can_read_evidence). The section is like a panel (see
-- Kernel:view_panel). This function has to run in a transaction like a panel's (see
-- Kernel:worked_out).
function Game:evidence_section(person, reference)
    local number = self.sandbox:evidence_number(reference)
    local evidence = number and self.direct_messages:evidence(number)
    if not (evidence and self.sandbox:can_read_evidence(person, reference)) then return nil end
    local parts = {}
    if evidence.note ~= "" then parts[1] = {kind="text", text="Note: " .. evidence.note} end
    for _, quote in ipairs(evidence.quotes) do
        parts[#parts + 1] = {kind="text", text=mention(quote.sender) .. ": " .. quote.text}
    end
    return {name="Reported messages", parts=parts}
end

-- A page of the direct messages between a person and another person, in chronological
-- order, and whether there are older messages (see DirectMessages:history). `before` is the
-- number of a message, or nil for the latest page.
function Game:dm_history(person, other, before)
    if type(other) ~= "string" then return {}, false end
    return self.direct_messages:history(person, other, math.tointeger(before))
end

-- Record that a person has read the direct messages from another person up to the message
-- numbered `seq` (see DirectMessages:read)
function Game:dm_read(person, other, seq)
    if type(other) ~= "string" then return end
    self.direct_messages:read(person, other, math.tointeger(seq))
end

return Game
