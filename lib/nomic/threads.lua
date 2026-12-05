-- This file works out the titles of references, like a proposal or a post, which the page
-- shows wherever it shows a reference.
local Kernel = require("kernel")
local Limits = require("nomsu_limits")
local references = require("references")

local Game = {}

-- The titles of references, by the references' text. The page shows each reference's
-- title. A rule's title is a summary of its code, like "Rule 7: (winning points) means
-- 100" (see Kernel.summary), or "Rule 7" if the summary is empty. The rules give titles
-- to the references that threads are about, like a proposal (see (title of $call $body)
-- in kernel.nom). The rules work out the titles of the references in `threads`. Without `threads`, the rules
-- work out the titles of the references in Kernel:thread_names. This function works out
-- the titles as of the last entry, so it doesn't read the clock. The game keeps the titles
-- of Kernel:thread_names while the threads stay the same and no event that the titles read
-- happens. Then the result is the same table, so callers don't change the result.
function Game:titles(threads)
    local sandbox, all = self.sandbox, threads
    if not threads then
        all = Limits.run_unlimited(sandbox.thread_names, sandbox)
        table.sort(all)
    end
    local key, kept = table.concat(all, "\n"), self.kept_titles
    if not threads and kept and kept.key == key and not sandbox:changed_since(kept.reads) then return kept.titles end
    local titles = {}
    for reference, title in next, self:rule_titles() do titles[reference] = title end
    local reads, defined = Limits.run_unlimited(function()
        return sandbox:noting_reads(function() return sandbox:titles(all, self.last_time or 0) end)
    end)
    for reference, title in next, defined do titles[reference] = title end
    if not threads then self.kept_titles = {key=key, reads=reads, titles=titles} end
    return titles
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
