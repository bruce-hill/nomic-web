-- This file works out the messages that each person sees, and it sends new messages to
-- people. It marks the messages whose reactions changed. It also sends the changes to
-- messages that a person was shown before.
local plain_data = require("plain_data")
local references = require("references")

local Game = {}

local MAX_RECENT = 100        -- messages shown to people when they connect

-- Some messages as each of some people sees them, by the people's IDs, in a transaction
-- that's always rolled back (see Kernel:seen). `handles` lists the messages' handles. The
-- game logs the problems with the rules' (what $player sees of $message).
function Game:seen_by(ids, handles)
    local seen, problems = self:worked_out(function()
        local seen, problems = {}, {}
        for _, id in ipairs(ids) do
            local list = {}
            for _, handle in ipairs(handles) do
                local message, problem = self.sandbox:seen(id, handle)
                if message then list[#list + 1] = message end
                if problem then problems[#problems + 1] = problem end
            end
            seen[id] = list
        end
        return seen, problems
    end)
    self:log_seeing_problems(problems)
    return seen
end

-- The most recent messages that a person sees, in chronological order (max: MAX_RECENT).
-- The messages are from every thread that has a title (see Game:has_thread). A person
-- sees these messages on connecting. The message format is {id, seq, time, text, from,
-- private, parts, thread, censored} (see Kernel:seen). The game keeps what the person was
-- shown, so it can tell when the messages change (see Game:refresh_chat).
function Game:recent(person)
    local messages, problems = self:worked_out(function()
        return self.sandbox:recent_messages(person, MAX_RECENT)
    end)
    self:log_seeing_problems(problems)
    local titles, list, shown = self:titles(), {}, {}
    for i = #messages, 1, -1 do
        local message = messages[i]
        if titles[message.thread] then
            list[#list + 1], shown[message.id] = message, plain_data.serialize(message)
        end
    end
    self.chat_shown[person] = shown
    return list
end

-- Work out again the messages that each person was shown, and tell them what changed (see
-- Game:recent). A message changes when it's hidden, for example. A message that a person
-- no longer sees is removed, like the messages of the entries that a revert undid. The
-- game works out the person's recent messages again, and then the older messages that the
-- person was shown, like a thread's older messages (see Game:thread_messages). `ids`
-- lists the people's IDs.
function Game:refresh_chat(ids)
    local titles
    for _, id in ipairs(ids) do
        local before = self.chat_shown[id]
        if before then
            local messages, oldest = self:recent(id), math.huge
            for _, message in ipairs(messages) do oldest = math.min(oldest, message.id) end
            -- Game:recent forgot the older messages, so the game keeps the ones that the
            -- person still sees
            local older, now = {}, self.chat_shown[id]
            for message_id in next, before do
                if message_id < oldest then older[#older + 1] = references.message(message_id) end
            end
            if #older > 0 then
                titles = titles or self:titles()
                for _, message in ipairs(self:seen_by({id}, older)[id]) do
                    if titles[message.thread] then
                        now[message.id], messages[#messages + 1] = plain_data.serialize(message), message
                    end
                end
            end
            local changed, removed = {}, {}
            for _, message in ipairs(messages) do
                if before[message.id] and before[message.id] ~= now[message.id] then
                    message.to = {id}
                    changed[#changed + 1] = message
                end
            end
            for message_id in next, before do
                if not now[message_id] then removed[#removed + 1] = message_id end
            end
            table.sort(removed)
            if #removed > 0 then self.removed(id, removed) end
            if #changed > 0 then self.marked(changed) end
        end
    end
end

-- Tell the people who are online about the messages after the event numbered `before`
-- (see Game:seen_by). Each person is told the new messages that the person sees. A message
-- that a person was shown and whose reactions changed is marked on the person's page (see
-- Game:refresh_chat). A reaction marks only its own message, so one reaction doesn't send a
-- whole thread again. If the entry might have changed what people see of older messages,
-- the game works out their messages again later (see Game:show_panels).
function Game:tell_messages(before)
    if self.sandbox:changed_what_people_see(before) then self.chat_stale = true end
    local new, reacted = self.sandbox:message_handles(before, false), self.sandbox:reacted_messages(before)
    if #new + #reacted == 0 then return end
    local ids, joined = {}, {}
    for _, id in ipairs(self:everyone_ids()) do joined[id] = true end
    for _, id in ipairs(self.online()) do
        if joined[id] then ids[#ids + 1] = id end
    end
    local seen = #new > 0 and self:seen_by(ids, new) or {}
    local marks = #reacted > 0 and self:seen_by(ids, reacted) or {}
    local changed = {}
    for _, id in ipairs(ids) do
        local shown = self.chat_shown[id] or {}
        self.chat_shown[id] = shown
        for _, message in ipairs(seen[id] or {}) do
            shown[message.id] = plain_data.serialize(message)
            self.tell(id, message)
        end
        for _, message in ipairs(marks[id] or {}) do
            local text = plain_data.serialize(message)
            if shown[message.id] and shown[message.id] ~= text then
                shown[message.id], message.to = text, {id}
                changed[#changed + 1] = message
            end
        end
    end
    if #changed > 0 then self.marked(changed) end
end

return Game
