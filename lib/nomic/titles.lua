-- This file keeps the titles of references, like a proposal or a post, which the page
-- shows wherever it shows a reference.
local Kernel = require("kernel")
local Limits = require("nomsu_limits")
local references = require("references")

local Game = {}

-- The titles of references, by the references' text. The page shows each reference's
-- title. A rule's title is a summary of its code, like "Rule 7: (winning points) means
-- 100" (see Kernel.summary), or "Rule 7" if the summary is empty. The rules title the
-- other references with events (see Kernel:titles_after). The game keeps the titles, and
-- Game:note_new_titles adds the new ones.
function Game:titles()
    local kept, sandbox = self.kept_titles, self.sandbox
    if kept and kept.sandbox == sandbox then return kept.titles end
    local titles = {}
    for reference, title in next, self:rule_titles() do titles[reference] = title end
    for reference, title in next, Limits.run_unlimited(sandbox.titles_after, sandbox, 0) do
        titles[reference] = title
    end
    self.kept_titles = {titles=titles, sandbox=sandbox, upto=sandbox.event_count, rules=sandbox:rule_count()}
    return titles
end

-- Add the titles that new events and new rules gave since the game last kept the titles,
-- and call titles_changed(titles, all) with them. A new sandbox, like after a revert, can
-- change any title. Then `all` is true, and `titles` has every title.
function Game:note_new_titles()
    local kept, sandbox = self.kept_titles, self.sandbox
    if not kept then return end
    if kept.sandbox ~= sandbox then
        self.titles_changed(self:titles(), true)
        return
    end
    local new = Limits.run_unlimited(sandbox.titles_after, sandbox, kept.upto)
    local rules, count = self:rule_titles(), sandbox:rule_count()
    for number = kept.rules + 1, count do
        local reference = references.rule(number)
        new[reference] = rules[reference]
    end
    kept.upto, kept.rules = sandbox.event_count, count
    if next(new) == nil then return end
    for reference, title in next, new do kept.titles[reference] = title end
    self.titles_changed(new, false)
end

-- The rules' titles, by the rules' references (see Game:titles). The game works out the
-- titles again only when the rules change, like Game:rule_info.
function Game:rule_titles()
    local sandbox, cached = self.sandbox, self.rule_titles_cache
    if not (cached and cached.sandbox == sandbox and cached.count == sandbox:rule_count()) then
        cached = {sandbox=sandbox, count=sandbox:rule_count(), titles={}}
        for i, code in ipairs(sandbox:rule_texts()) do
            local summary = Kernel.summary(code)
            cached.titles[references.rule(i)] = summary ~= "" and "Rule " .. i .. ": " .. summary or "Rule " .. i
        end
        self.rule_titles_cache = cached
    end
    return cached.titles
end

return Game
