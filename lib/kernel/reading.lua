-- What people can read that the rules decide in the kernel: who may send a direct message
-- to whom, who can read a report's evidence, and which references have titles. The rules
-- say who sees what, and these methods ask the rules.
local Text = require("text")
local errors = require("errors")
local actions = require("kernel.actions")
local short, describe = errors.short, errors.describe
local REPORTED = actions.REPORTED

-- The rules' actions that say whether a person may message another person, and whether a
-- person can read the evidence of a report (see Kernel:permits)
local MAY_MESSAGE, CAN_READ_EVIDENCE = "1 may message", "1 can read the evidence of"

local reading = {}

-- The methods that this module adds to the kernel (see kernel/init.lua)
local methods = {}
reading.methods = methods

-- Whether the rules allow something that the kernel asks about with an action of theirs.
-- `action` is the action's stub, and `args` are the action's arguments. The action
-- returns yes, or it denies with a reason. The result is true if the rules allow it.
-- Otherwise, the result is false and the reason that the person sees. If the rules don't
-- define the action, the result is `default`. If the action fails for another reason than
-- a denial, the third result is the problem for the server's log. This function has to
-- run in a transaction like a panel's (see Kernel:worked_out), so the question leaves
-- nothing in the game.
function methods:permits(action, args, default)
    local fn = rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(action))
    if type(fn) ~= "function" then return default end
    local ok, result = self:run_view(function() return fn(table.unpack(args)) end)
    if ok and result then return true end
    if ok then return false, "The rules don't allow that." end
    if errors.is_denial(result) then return false, short(result) end
    return false, "The rules couldn't say whether that's allowed.", describe(result)
end

-- Whether the rules let a person send a direct message to another person, with ($sender
-- may message $recipient) (see Kernel:permits). `sender` and `recipient` are the people's
-- IDs. If the rules don't define the action, people may message each other.
function methods:may_message(sender, recipient)
    return self:permits(MAY_MESSAGE, {self:person(sender), self:person(recipient)}, true)
end

-- The number of a report's evidence (see DirectMessages:evidence), if a handle is the
-- handle of a time that someone reported someone, like "(Report 3)". Otherwise, nil.
function methods:evidence_number(handle)
    local sequence, stub = self:occurrence(handle)
    if stub ~= REPORTED then return nil end
    local _, _, evidence = self.event_log:arguments(sequence, self.person_of)
    return math.tointeger(evidence)
end

-- Whether the rules let a person read the evidence of a report, with ($person can read
-- the evidence of $report) (see Kernel:permits). `person` is the person's ID, and
-- `handle` is the report's handle. If the rules don't define the action, nobody can read
-- the evidence.
function methods:can_read_evidence(person, handle)
    return self:permits(CAN_READ_EVIDENCE, {self:person(person), handle}, false)
end

-- The handle of every time of an event with a name that the rules give titles to, like
-- "(Post 3)". Each of them has a thread (see Game:titles).
function methods:thread_names()
    local names = {}
    for name, stub in next, self.named_events do
        local clickable = self.clickables[name]
        if clickable and clickable.title and self.events[stub] then
            for ordinal = 1, self.event_log:next_ordinal(stub) - 1 do
                names[#names + 1] = self:handle_of(stub, nil, ordinal)
            end
        end
    end
    return names
end

return reading
