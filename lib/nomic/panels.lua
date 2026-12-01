-- This file works out the panels, feeds and notifications that the page shows each
-- person. It sends each person only what changed. When the game changes, it also works
-- out the open menus again.
local Limits = require("nomsu_limits")
local plain_data = require("plain_data")

local Game = {}

local MAX_NOTIFICATIONS = 50   -- notifications shown to a person

local function note_shown(shown, person, value)
    local ok, text = pcall(plain_data.serialize, value)
    if not ok or text == shown[person] then return false end
    shown[person] = text
    return true
end

-- Work out the panels of each person who is online, if the game has changed since the
-- person was last shown panels. Call panels_changed for each person whose panels changed
-- (see Game:panels). Call menu_changed for each person whose open menu changed (see
-- Game:open_menu). Each panel was serialized when it was worked out, so the whole
-- view can be serialized too.
function Game:show_panels()
    local joined, ids = {}, {}
    for _, id in ipairs(self:everyone_ids()) do joined[id] = true end
    for _, id in ipairs(self.online()) do
        if joined[id] and self.shown_at[id] ~= self.changes then ids[#ids + 1] = id end
    end
    -- Working out people's recent messages again is slow, so the game does it only when
    -- an entry might have changed what people see of older messages (see
    -- Kernel:changed_what_people_see)
    if self.chat_stale then
        self.chat_stale = false
        self:refresh_chat(self.online())
    end
    if #ids == 0 then return end
    local views = Limits.run_unlimited(function() return self.sandbox:view(ids, self:now()) end)
    for _, id in ipairs(ids) do
        self.shown_at[id] = self.changes
        if note_shown(self.shown, id, views[id]) then self.panels_changed(id, views[id]) end
        local feeds, feeds_changed = self:feeds(id)
        if feeds_changed then self.feeds_changed(id, feeds) end
        self:show_notifications(id)
        -- A menu is worked out again only if something that the menu read might have
        -- changed (see Kernel:changed_since)
        local open = self.menus[id]
        if open and self.sandbox:changed_since(open.reads) then
            local sandbox = self.sandbox
            local worked, reads, sections, problem = xpcall(sandbox.noting_reads, debug.traceback, sandbox,
                self.menu, self, id, open.reference)
            if not worked then
                self.log("working out a menu failed: " .. tostring(reads))
                reads, sections, problem = nil, nil, "That menu couldn't be worked out."
            end
            open.reads = reads
            local shown = plain_data.serialize({sections, problem})
            if shown ~= open.shown then
                open.shown = shown
                self.menu_changed(id, open.request, sections, problem)
            end
        end
    end
end

-- A person's latest notifications, newest first, and the number that the person hasn't
-- read (see Kernel:notifications). The third result is whether the notifications changed
-- since the person was last shown them. The game keeps the reads of the work, so that it
-- works out the notifications again only after an event of a kind that the work read (see
-- Game:show_notifications).
function Game:notifications(person)
    self.notification_reads[person] = nil
    if not self.sandbox:profile(person) then return {}, 0, false end
    local sandbox = self.sandbox
    -- (The reads are made in the transaction, since the transaction undoes changes to
    -- tables that were made outside it. See Kernel:worked_out.)
    local reads, list, unread = self:worked_out(function()
        return sandbox:noting_reads(sandbox.notifications, sandbox, person, MAX_NOTIFICATIONS)
    end)
    self.notification_reads[person] = reads
    return list, unread, note_shown(self.shown_notifications, person, {list, unread})
end

-- Call notifications_changed if a person's notifications changed since the person was
-- last shown them
function Game:show_notifications(person)
    if not self.sandbox:changed_since(self.notification_reads[person]) then return end
    local list, unread, changed = self:notifications(person)
    if changed then self.notifications_changed(person, list, unread) end
end

-- A person's feeds, in order. The feed format is {name, items}, or {name, error} if
-- working out the feed failed (see Kernel:view_feed). `items` is a list of the rules'
-- tables, best first. Each item has a `post` reference. The list of feeds is empty for
-- someone who hasn't come to the game. Feeds can't change the game (see
-- Kernel:view_feeds). The second result is whether the feeds changed since the person
-- was last shown them. The sandbox keeps each feed until the feed's reads change, so this
-- is quick when nothing that a feed read has changed.
function Game:feeds(person)
    if not self.sandbox:profile(person) then return {}, false end
    local views = Limits.run_unlimited(function() return self.sandbox:view_feeds({person}, self.last_time or 0) end)
    return views[person], note_shown(self.shown_feeds, person, views[person])
end

-- The panels that a person sees now, in order. The panel format is {name, parts}, or
-- {name, error} if working out the panel failed. `parts` is a list of tables like
-- {text=...}, and it's empty if the panel is hidden. The list of panels is empty for
-- someone who hasn't come to the game. Panels can't change the game (see Kernel:view).
function Game:panels(person)
    if not self.sandbox:profile(person) then return {} end
    local views = Limits.run_unlimited(function()
        return self.sandbox:view({person}, self:now())
    end)
    note_shown(self.shown, person, views[person])
    self.shown_at[person] = self.changes
    return views[person]
end

return Game
