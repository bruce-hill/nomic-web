-- This file has the game's threads. Each thread is about a reference that has a title,
-- like a proposal or a post. It works out the titles, lists the threads that people can
-- post in, and pages through a thread's messages.
local Kernel = require("kernel")
local Limits = require("nomsu_limits")
local plain_data = require("plain_data")
local references = require("references")

local Game = {}

local THREAD_PAGE = 50        -- messages in each page of a thread's older messages

-- The titles of references, by the references' text. The page shows each reference's
-- title. A rule's title is a summary of its code, like "Rule 7: (winning points) means
-- 100" (see Kernel.summary), or "Rule 7" if the summary is empty. The rules give titles
-- to the references that threads are about, like a proposal (see (title of $call $body)
-- in kernel.nom). Only a reference with a title has a thread (see Game:has_thread). The
-- rules work out the titles of the references in `threads`. Without `threads`, the rules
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

-- Whether people can post in the thread about a reference. Only a reference with a title
-- has a thread. So the rules decide which threads exist, and the rules can hide a thread by
-- taking away the reference's title.
function Game:has_thread(thread)
    return self:titles({thread})[thread] ~= nil
end

-- The threads that have messages for everyone, with a summary of each thread's messages
-- for everyone (see EventLog:threads), and the threads of the posts in a person's feeds.
-- The thread format is {thread, last, count, time, first_from, last_from}. `thread` is
-- the reference that the thread is about, like "(Post 7)". `last` is the number of the
-- thread's last message. The page lists the threads by `last`. A post's thread without
-- messages has a count of 0, and its `last` is the last message before the post. A thread
-- without a title isn't listed (see Game:has_thread). `titles` is from Game:titles. If
-- `titles` is nil, this function calls Game:titles.
function Game:threads(person, titles)
    titles = titles or self:titles()
    local list, listed = {}, {}
    for thread, summary in next, self.sandbox:threads() do
        if titles[thread] then
            summary.thread, listed[thread] = thread, true
            list[#list + 1] = summary
        end
    end
    local feeds = person and self.sandbox:profile(person) and Limits.run_unlimited(function()
        return self.sandbox:view_feeds({person}, self.last_time or 0)
    end)[person] or {}
    for _, feed in ipairs(feeds) do
        for _, item in ipairs(feed.items or {}) do
            local post = item.post
            if titles[post] and not listed[post] then
                listed[post] = true
                local last = Limits.run_unlimited(function() return self.sandbox:last_message_before(post) end)
                list[#list + 1] = {thread=post, last=last, count=0}
            end
        end
    end
    -- A post without messages comes before the thread of the last message before the post
    table.sort(list, function(a, b)
        if a.last ~= b.last then return a.last > b.last end
        return a.count < b.count
    end)
    return list
end

-- A page of the messages in a thread that a person sees, in chronological order (max:
-- THREAD_PAGE). `thread` is the thread's reference. If `before` is given, the page has
-- the messages before message number `before`. Otherwise, the page has the thread's
-- latest messages. The second result says whether the thread has older messages. A thread
-- without a title has no messages (see Game:has_thread). The message format is like
-- Game:recent's, and the game keeps what the person was shown in the same way.
function Game:thread_messages(person, thread, before)
    if not thread or not self:has_thread(thread) then return {}, false end
    local messages, more, problems = self:worked_out(function()
        return self.sandbox:thread_messages(person, thread, before, THREAD_PAGE)
    end)
    self:log_seeing_problems(problems)
    local list, shown = {}, self.chat_shown[person] or {}
    self.chat_shown[person] = shown
    for i = #messages, 1, -1 do
        shown[messages[i].id] = plain_data.serialize(messages[i])
        list[#list + 1] = messages[i]
    end
    return list, more
end

return Game
