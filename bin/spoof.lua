#!/usr/bin/env lua
-- Fill a new game's database with fake gameplay, for trying out the page. The fake game
-- has 20 proposals and 10 posts that only have discussion. Some proposals are enacted,
-- some are rejected and some are still open. Stop the server first. The command refuses
-- to add to a database that already has entries, so run `make clean` first.
--
-- Usage: vendor/lua/lua bin/spoof.lua [--database state/game.db]
--
-- The game's entries are in the last five days, and the open proposals are the newest
-- entries. The players and the text are the same on every run, but the entries' times
-- depend on the system's clock.
if not transaction then
    io.stderr:write("The command needs the fork of Lua in vendor/lua. Run it with vendor/lua/lua.\n")
    os.exit(1)
end

local root = (string.match(arg[0], "^(.*/)") or "./") .. "../"
package.path = root .. "lib/?.lua;" .. root .. "lib/?/init.lua;" .. package.path

local Storage = require("storage")
local Game = require("nomic")

local database = root .. "state/game.db"
if arg[1] == "--database" and arg[2] then
    database = arg[2]
elseif #arg > 0 then
    io.stderr:write("usage: vendor/lua/lua bin/spoof.lua [--database FILE]\n")
    os.exit(1)
end

local PLAYERS = {"alice", "bob", "carol", "dave", "erin", "frank", "grace", "heidi"}
local MINUTE, HOUR = 60 * 1000, 60 * 60 * 1000
local SPAN = 5 * 24 * HOUR
-- The newest posts are close together, so the proposals that are still open haven't
-- reached their deadline (see rules/timers.nom).
local RECENT_SPACING = 75 * MINUTE

-- The proposals. Each has a topic, a body, the code that the proposal enacts and an outcome:
-- "enacted", "rejected" or "open". The code redefines parts of the starting rules, so an
-- enacted proposal changes the game. The topics and bodies have no quotes or dollar signs,
-- so they can go in Nomsu text as they are. The code has no blank lines.
local PROPOSALS = {
    {"Add fire and eyes reactions", "Two more ways to say something without words.", [[
(the standard reaction emojis) means {
    "👍", "👎", "❤️", "😂", "🤔", "🎉", "🔥", "👀"
}]], "enacted"},
    {"Shorter previews in feeds", "Six hundred bytes of a body is too much to scroll past.", [[
(the most bytes of a body in a feed) means 300]], "enacted"},
    {"A Most Discussed feed", "Show the posts with the most replies first.", [[
feed "Most Discussed" for $viewer:
    $posts = (
        (the newest 25 posts) sorted by $post ->
        ..-(the number of times ((?) sent (?) in $post))
    )

    return (the feed items of $posts for $viewer)]], "enacted"},
    {"Require a quorum of three", "A proposal should not pass on one or two votes.", [[
(the quorum) means 3

(require a quorum for $prop) means:
    $votes = ((the number of "yes" votes on $prop) + (the number of "no" votes on $prop))
    $quorum = (the quorum)
    if ($votes < $quorum): $prop lacks "a quorum of $quorum votes"

after (proposal $prop was enacted) do (require a quorum for $prop)]], "enacted"},
    {"A bigger reward for proposals", "Writing a proposal takes work. Pay five points for it.", [[
(reward the author of $prop) means:
    give (the author of $prop) 5 points "for $prop" (this rule)]], "enacted"},
    {"A feed of open proposals", "People should find the proposals that need votes.", [[
feed "Open Proposals" for $viewer:
    $posts = ((the post of $prop) for $prop in (the open proposals))
    return (the feed items of $posts for $viewer)]], "enacted"},
    {"A shorter Top feed", "Twenty-five posts is too many to scan.", [[
(the number of posts in the Top feed) means 10]], "enacted"},
    {"Always show the heart", "Make the heart as easy to click as the thumbs.", [[
(the reactions that a post always shows) means {"👍", "👎", "❤️"}]], "enacted"},
    {"Remove the thumbs down", "Downvotes are unkind.", [[
(the standard reaction emojis) means {
    "👍", "❤️", "😂", "🤔", "🎉"
}]], "rejected"},
    {"Keep proposals open for a week", "People in other time zones need more time.", [[
(how long proposals stay open) means (7 days)]], "rejected"},
    {"Require a quorum of seven", "Nearly everyone should vote on a change.", [[
(the quorum) means 7]], "rejected"},
    {"Only the thumbs up", "One reaction is enough for anyone.", [[
(the standard reaction emojis) means {"👍"}]], "rejected"},
    {"Win at thirty points", "A game of a hundred points never ends.", [[
(winning points) means 30]], "rejected"},
    {"Start with no points", "Everyone should earn their points.", [[
(starting points) means 0]], "rejected"},
    {"A Top feed of three posts", "Only the best posts belong there.", [[
(the number of posts in the Top feed) means 3]], "rejected"},
    {"Add a prayer reaction", "Some posts call for it.", [[
(the standard reaction emojis) means {
    "👍", "👎", "❤️", "😂", "🤔", "🎉", "🙏"
}]], "open"},
    {"Rank the Top feed by hearts", "Thumbs are boring. Hearts say more.", [[
(the net score of $post) means:
    $heart = "❤️"
    $score = 0
    for $_ in times ((?) reacted $heart to $post): $score += 1
    for $_ in times ((?) took back $heart from $post): $score -= 1
    return $score]], "open"},
    {"A Discussions feed", "Some people only want to read the posts without a proposal.", [[
feed "Discussions" for $viewer:
    $posts = {}
    for $post in (the newest 50 posts):
        unless (the proposal of $post): add $post to $posts

    return (the feed items of $posts for $viewer)]], "open"},
    {"A Controversial feed", "Show the posts that people split on. Posts with many votes on both sides come first.", [[
feed "Controversial" for $viewer:
    $up = "👍"
    $down = "👎"
    $posts = {}
    $keys = {}
    for $post in (the newest 50 posts):
        $reactions = (the reactions to $post)
        $ups = (length of $reactions.$up)
        $downs = (length of $reactions.$down)
        if (($ups > 0) and ($downs > 0)):
            add $post to $posts
            $smaller = $ups
            if ($downs < $ups): $smaller = $downs
            $gap = ($ups - $downs)
            if ($gap < 0): $gap = (0 - $gap)
            # The smaller side counts first, and the gap breaks a tie
            $keys.$post = ($gap - (1000 * $smaller))

    return (the feed items of ($posts sorted by $post -> $keys.$post) for $viewer)]], "open"},
    {"Start with twenty points", "More points to spend early.", [[
(starting points) means 20]], "open"},
}

-- The posts that only have discussion: a topic and a body
local DISCUSSIONS = {
    {"Welcome to the game", "Say hello here, and tell us what you want to change first."},
    {"How should we handle ties?", "A tie in a vote does nothing right now. That seems wrong."},
    {"Favorite rule so far", "Mine is the one that hides rude replies."},
    {"Is the game too fast?", "A day for each vote is quick when people live in other time zones."},
    {"Ideas for the next season", "Post any wild ideas here. Nobody will vote on them."},
    {"Bug: a button looked stuck", "The vote buttons stayed gray for me after a reload."},
    {"What does supermajority mean?", "I read the rules page twice. Can someone explain it simply?"},
    {"Looking for allies", "I plan to propose a big change soon. I want to talk it over first."},
    {"Thanks, everyone", "This has been the friendliest game of Nomic I have played."},
    {"Why did my proposal fail?", "Two people said yes and then it was over. What happened?"},
}

local REPLIES = {
    "I like this.", "I'm not sure about it.", "Can you say more?", "That makes sense to me.",
    "Good point.", "I disagree, but I see why you'd want it.", "Let's try it and see.",
    "Has anyone checked what the code does?", "This could be abused.", "Thanks for explaining.",
    "I'll vote yes.", "I'll think about it.",
}

local storage = Storage.open(database)
if #storage:history() > 0 then
    io.stderr:write(database, " already has entries. Run `make clean` first.\n")
    os.exit(1)
end

math.randomseed(1)
local now = 0
local game
game = Game.new({
    history=storage:history(),
    tell=function() end,
    record=function(entry) storage:append(#game.history, entry) end,
    event_log=storage.events,
    rules_changed=function() end,
    clock=function() return now end,
    panels_due=function() end,
    log=function(text)
        if not text:find("has been decided", 1, true) then io.stderr:write(text, "\n") end
    end,
})

-- Moves the clock ahead by a few minutes
local function wait(minutes) now = now + math.random(1, minutes) * MINUTE end

-- A person sends code. A denial is printed, since a denial means that the script is
-- wrong. The exception is a vote on a proposal that the earlier votes already decided.
local function send(person, code)
    wait(9)
    game:submit(person, code, function(text, kind)
        if kind == "error" and not text:find("has been decided", 1, true) then
            io.stderr:write(person, ": ", text, "\n")
        end
    end)
end

-- The people other than `author`, in a random order
local function others(author)
    local list = {}
    for _, name in ipairs(PLAYERS) do
        if name ~= author then list[#list + 1] = name end
    end
    for i = #list, 2, -1 do
        local j = math.random(i)
        list[i], list[j] = list[j], list[i]
    end
    return list
end

-- The first `count` of some people reply in a post, one reply each
local function say_in(post, count, people)
    for i = 1, count do
        local person = people[i]
        send(person, string.format("say %q in %s", REPLIES[math.random(#REPLIES)], post))
    end
end

-- The latest post's reference, like "(Post 3)"
local function latest_post()
    return "(Post " .. game.event_log:next_ordinal("1 posted 2 saying") - 1 .. ")"
end

-- The latest proposal's reference, like "(Proposal 3)"
local function latest_proposal()
    return "(Proposal " .. game.event_log:next_ordinal("1 proposed 2 in") - 1 .. ")"
end

-- The thumbs come up most, so some posts are split between 👍 and 👎
local EMOJIS = {"👍", "👍", "👍", "👎", "👎", "👎", "❤️", "😂", "🤔", "🎉"}

-- Some people other than the post's author react to a post. Now and then, a person takes
-- the reaction back.
local function react_to(post, author)
    local people = others(author)
    for i = 1, math.random(0, 6) do
        local emoji = EMOJIS[math.random(#EMOJIS)]
        send(people[i], string.format("react %q to %s", emoji, post))
        if math.random(6) == 1 then send(people[i], string.format("take back %q from %s", emoji, post)) end
    end
end

-- Posts a proposal, and then people vote and reply according to the proposal's outcome
local function play_proposal(proposal)
    local topic, body, code, outcome = table.unpack(proposal)
    local author = PLAYERS[math.random(#PLAYERS)]
    send(author, string.format("start a post about %q saying %q proposing:\n    %s", topic, body,
        (code:gsub("\n", "\n    "))))
    local post, prop = latest_post(), latest_proposal()
    local people = others(author)
    -- The author's yes vote is already cast. The game decides a proposal once it passes
    -- or can't pass, so the votes that don't decide it come first.
    local votes
    if outcome == "enacted" then
        votes = {"no", "yes", "yes", "yes", "yes"}
    elseif outcome == "rejected" then
        votes = {"yes", "no", "no", "no", "no"}
    else
        votes = ({{"yes"}, {"no", "yes"}, {"no"}, {"yes", "yes", "no"}, {}})[math.random(5)]
    end
    for i, vote in ipairs(votes) do
        send(people[i], "vote " .. vote .. " on " .. prop)
        if i == 2 then say_in(post, 1, {people[i + 1]}) end
    end
    say_in(post, math.random(0, 2), others(author))
    react_to(post, author)
end

-- Posts a discussion, and then some people reply
local function play_discussion(discussion)
    local author = PLAYERS[math.random(#PLAYERS)]
    send(author, string.format("start a post about %q saying %q", discussion[1], discussion[2]))
    local post = latest_post()
    say_in(post, math.random(2, 6), others(author))
    react_to(post, author)
end

-- The order of the posts. The open proposals are the newest posts. The other posts are
-- shuffled together.
local older, open = {}, {}
for _, proposal in ipairs(PROPOSALS) do
    local list = proposal[4] == "open" and open or older
    list[#list + 1] = {play_proposal, proposal}
end
for _, discussion in ipairs(DISCUSSIONS) do older[#older + 1] = {play_discussion, discussion} end
for i = #older, 2, -1 do
    local j = math.random(i)
    older[i], older[j] = older[j], older[i]
end
-- The last two items of the shuffled list, which can be proposals or discussions, join
-- the open proposals as the newest posts.
local recent = {table.unpack(older, #older - 1)}
for _ = 1, 2 do older[#older] = nil end
for _, item in ipairs(recent) do open[#open + 1] = item end
for i = #open, 2, -1 do
    local j = math.random(i)
    open[i], open[j] = open[j], open[i]
end

-- The clock's start is chosen so that the last post is about now. The waits inside a post
-- push the clock past its schedule, so each post starts at its scheduled time or later. The
-- game never lets an entry's time go back, and the last entry can't be after now.
local older_spacing = (SPAN - #open * RECENT_SPACING) // #older
local scheduled = math.tointeger(os.time() * 1000) - SPAN - 2 * HOUR
now = scheduled
for _, person in ipairs(PLAYERS) do game:set_profile(person, {username=person}) end
-- Playing takes a few seconds, so the command shows its progress
local total, played = #older + #open, 0
local function played_one()
    played = played + 1
    io.stderr:write(string.format("Played post %d of %d.\n", played, total))
end
for _, item in ipairs(older) do
    item[1](item[2])
    played_one()
    scheduled = scheduled + older_spacing
    now = math.max(now, scheduled)
end
for _, item in ipairs(open) do
    item[1](item[2])
    played_one()
    scheduled = scheduled + RECENT_SPACING
    now = math.max(now, scheduled)
end

print("Played " .. #game.history .. " entries into " .. database .. ".")
