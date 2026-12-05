-- Which references have threads: the times of the events with names that the rules give
-- titles to (see Game:titles)
local reading = {}

-- The methods that this module adds to the kernel (see kernel/init.lua)
local methods = {}
reading.methods = methods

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
