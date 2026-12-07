-- The titles of references, from the events that title things (see (titles are recorded
-- by $call) in kernel.nom)
local reading = {}

-- The methods that this module adds to the kernel (see kernel/init.lua)
local methods = {}
reading.methods = methods

-- The titles that the times of the titles hook's event after the event number `after`
-- gave, by the references' text. A later title of a reference replaces an earlier one, so
-- with 0 for `after`, the result has each reference's latest title. A title is text of at
-- most MAX_FIELD bytes. The result is empty if no rule registered the hook or the hook's
-- stub isn't an event.
function methods:titles_after(after)
    local titles, stub = {}, self.hooks.titles
    if not (stub and self.events[stub]) then return titles end
    local each = self.event_log:each(stub, "??", {n=2}, self.id_of, self.person_of, self.event_count, false, after)
    for _, _, thing, title in each do
        if type(thing) == "string" and type(title) == "string" and #title <= self.MAX_FIELD then
            titles[thing] = title
        end
    end
    return titles
end

return reading
