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
-- reached their deadline (see rules/10-timers.nom).
local RECENT_SPACING = 75 * MINUTE

-- The proposals. Each has a topic, a body, and the name and value of a number that the
-- proposal's rule defines. `outcome` is "enacted", "rejected" or "open". The texts have
-- no quotes or dollar signs, so they can go in Nomsu text as they are.
local PROPOSALS = {
    {"Double the winning bonus", "Wins should matter more.", "the winning bonus", 2, "enacted"},
    {"Shorter voting windows", "A day is too long to wait for a vote.", "the voting window in hours", 12, "enacted"},
    {"Add a welcome message", "New players should feel noticed.", "the welcome length", 40, "enacted"},
    {"Raise the reply limit", "Four thousand codepoints is cramped.", "the reply limit", 6000, "enacted"},
    {"Name the first rule", "Let us give rule one a name.", "the name of the first rule length", 9, "enacted"},
    {"Weekly reset day", "Pick a day when scores start over.", "the weekly reset day", 7, "enacted"},
    {"A cap on proposals per day", "Slow down the flood of proposals.", "the daily proposal cap", 3, "enacted"},
    {"Reward kind replies", "Kindness should score.", "the kindness reward", 1, "enacted"},
    {"Ban all emoji reactions", "They clutter the feed.", "the emoji limit", 0, "rejected"},
    {"Make every vote public", "Secret votes hide the truth.", "the public vote flag", 1, "rejected"},
    {"Triple the winning bonus", "If double is good, triple is better.", "the triple bonus", 3, "rejected"},
    {"Remove the voting deadline", "People need more time.", "the deadline in days", 365, "rejected"},
    {"Players lose points for silence", "Quiet players cost us votes.", "the silence penalty", 5, "rejected"},
    {"Only the oldest player may propose", "Experience matters.", "the oldest player rank", 1, "rejected"},
    {"Hourly points for logging in", "Reward the faithful.", "the login reward", 4, "rejected"},
    {"A second tab for moderation", "Moderators need room.", "the moderation tab count", 2, "open"},
    {"Point decay after one week", "Old points should fade.", "the decay in days", 7, "open"},
    {"Let anyone rename a post", "Titles drift. People can fix them.", "the rename limit", 1, "open"},
    {"A mascot for the game", "Every game needs a mascot.", "the mascot count", 1, "open"},
    {"Quiet hours at night", "Let people sleep.", "the quiet hour start", 23, "open"},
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
    log=function(text) io.stderr:write(text, "\n") end,
})

-- Moves the clock ahead by a few minutes
local function wait(minutes) now = now + math.random(1, minutes) * MINUTE end

-- A person sends code. A denial is printed, since a denial means that the script is
-- wrong.
local function send(person, code)
    wait(9)
    game:submit(person, code, function(text, kind)
        if kind == "error" then io.stderr:write(person, ": ", text, "\n") end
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

local EMOJIS = {"👍", "👎", "❤️", "😂", "🤔", "🎉"}

-- Some people other than the post's author react to a post. Now and then, a person takes
-- the reaction back.
local function react_to(post, author)
    local people = others(author)
    for i = 1, math.random(0, 4) do
        local emoji = EMOJIS[math.random(#EMOJIS)]
        send(people[i], string.format("react %q to %s", emoji, post))
        if math.random(6) == 1 then send(people[i], string.format("take back %q from %s", emoji, post)) end
    end
end

-- Posts a proposal, and then people vote and reply according to the proposal's outcome
local function play_proposal(proposal)
    local topic, body, name, value, outcome = table.unpack(proposal)
    local author = PLAYERS[math.random(#PLAYERS)]
    send(author, string.format("start a post about %q saying %q proposing:\n    (%s) means %d", topic, body,
        name, value))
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
    local list = proposal[5] == "open" and open or older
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

-- The clock's start is chosen so that the last post is about now
local older_spacing = (SPAN - #open * RECENT_SPACING) // #older
now = math.tointeger(os.time() * 1000) - SPAN - 5 * MINUTE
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
    now = now + older_spacing
end
for _, item in ipairs(open) do
    item[1](item[2])
    played_one()
    now = now + RECENT_SPACING
end

print("Played " .. #game.history .. " entries into " .. database .. ".")
