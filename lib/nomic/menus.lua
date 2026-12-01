-- This file works out the menus that open when a person clicks something on the page.
-- It also keeps track of the menu that each person has open.
local Limits = require("nomsu_limits")
local plain_data = require("plain_data")

local Game = {}

-- The menu that a person sees on clicking something. `reference` names the clicked thing
-- (see references.lua). The reference can be like "(Proposal 15)", or it can name a
-- message that the person was sent, like "(Message 42)". The reference can also name a
-- person who has come to the game, like '(Person "guest:alice")'. The menu is a list of
-- the sections that show something, and each section is like a panel (see Kernel:menu).
-- The kernel adds the evidence of a report for the people who can read it (see
-- Game:evidence_section).
-- Returns nil and the problem if the clicked thing has no menu. Menus can't change the
-- game.
function Game:menu(person, reference)
    local stub, args = self.sandbox:reference(reference)
    if not stub then return nil, "Only something clickable has a menu." end
    if stub == "Message" then
        local seen = self:seen_by({person}, {reference})[person]
        if #seen == 0 then return nil, "That isn't a message you were sent." end
    elseif stub == "Person" and not self.sandbox:profile(args[1]) then
        return nil, "That isn't anyone who has come to the game."
    end
    if not self.sandbox:profile(person) then return nil, "Only people who have come to the game have menus." end
    local time = self:now()
    return Limits.run_unlimited(function()
        local sections, menu_reads = self.sandbox:menu(stub, args, person, time)
        local evidence, evidence_reads = self.sandbox:worked_out_noting_reads(time, function()
            return self:evidence_section(person, reference)
        end)
        self.sandbox:add_reads(menu_reads)
        self.sandbox:add_reads(evidence_reads)
        if evidence then sections[#sections + 1] = evidence end
        return sections
    end)
end

-- Open a menu for a person (see Game:menu). Whenever the game changes, it works out
-- the menu again with the person's panels (see Game:show_panels). The game stops when the
-- person closes the menu or opens another one. `request` is the page's name for the menu.
-- The game sends `request` to the page with each change. Returns the menu, or nil and the
-- problem, like Game:menu.
function Game:open_menu(person, reference, request)
    local reads, sections, problem = self.sandbox:noting_reads(self.menu, self, person, reference)
    self.menus[person] = {reference=reference, request=request, shown=plain_data.serialize({sections, problem}),
        reads=reads}
    return sections, problem
end

-- Close the menu that a person has open if `request` opened that menu. If `request` is
-- nil, close any menu that the person has open.
function Game:close_menu(person, request)
    local open = self.menus[person]
    if open and (request == nil or open.request == request) then self.menus[person] = nil end
end

return Game
