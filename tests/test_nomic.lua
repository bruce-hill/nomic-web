-- Plays games of Nomic with the starting rules in rules/*.nom (see harness.lua).
package.path = "tests/?.lua;" .. package.path
local h = require("harness")
local analysis = require("kernel.analysis")
local plain_data = require("plain_data")

local out, test, expect, has, inspect = h.out, h.test, h.expect, h.has, h.inspect
local new_game, game_with, join, reply, send = h.new_game, h.game_with, h.join, h.reply, h.send
local last_said, rendered, rule_defining, QUIET = h.last_said, h.rendered, h.rule_defining, h.QUIET
local find, filter = h.find, h.filter

-- The open proposal that was made last, or nil (see (the open proposals))
local function latest(g)
    local _, open = g.sandbox:run("return (the open proposals)", QUIET)
    return open[#open]
end
-- The parts that a person's menu of a reference shows, in order, in every section or in
-- the section with a name
local function menu_parts(g, person, reference, name)
    local parts = {}
    for _, section in ipairs(g:menu(person, reference) or {}) do
        if not name or section.name == name then table.move(section.parts, 1, #section.parts, #parts + 1, parts) end
    end
    return parts
end
-- The changes that a proposal's menu shows to someone, in order
local function menu_changes(g, person, prop) return filter(menu_parts(g, person, prop), "kind", "change") end
-- Someone votes yes on the latest open proposal (see (vote yes on $prop)).
local function approve(g, person)
    local pending = latest(g)
    assert(pending, "There's no open proposal to vote on.")
    g:submit(person, "vote yes on " .. pending, reply)
end
-- Someone votes no on the latest open proposal (see (vote no on $prop)).
local function vote_no(g, person)
    local pending = latest(g)
    assert(pending, "There's no open proposal to vote on.")
    g:submit(person, "vote no on " .. pending, reply)
end
-- Someone proposes some code, and the other players approve it in order until the vote is
-- decided. The code has to be indented like a proposal's block. To check whether the
-- proposal is still open, this reads the game itself without changing the game.
-- Alice checks some code as a proposal (see (check proposal: $code)). The result is the
-- problem with the code, or nil.
local function trial(g, code)
    send(g, "alice", "check proposal:\n    " .. string.gsub(code, "\n", "\n    "))
    for _, line in ipairs(out.replies) do
        local problem = string.match(line, "That proposal has a problem: (.*)$")
        if problem then return problem end
    end
end

local function enact(g, author, code)
    g:submit(author, "propose:\n" .. code, reply)
    local prop = latest(g)
    for _, name in ipairs(g:everyone_ids()) do
        if inspect(g, "print (" .. tostring(prop) .. " is open)") ~= "yes" then return end
        if name ~= author then g:submit(name, "vote yes on " .. prop, reply) end
    end
end


-- The texts of a person's notifications, newest first, from the notification events (see
-- rules/23-notifications.nom). With `about`, only the notifications about that reference.
local function notifications_of(g, person, about)
    local printed = inspect(g, 'for $n in times ((Person "' .. person .. '") was notified ?$text about ?$ref) '
        .. 'newest first:\n    if ((' .. (about or "(nil)") .. ' == (nil)) or ($ref == ' .. (about or "(nil)") .. ')): '
        .. 'print "$text$(newline)"')
    local texts = {}
    for line in string.gmatch(printed, "[^\n]+") do texts[#texts + 1] = line end
    return texts
end

-- A proposal with majority approval gives a person moderator powers.
local function make_moderator(g, person)
    enact(g, "alice", '    (Person "' .. person .. '") gained moderator powers')
end

test("voting on proposals", function()
    -- Everyone can vote on a proposal. The author's vote passes a proposal only when no
    -- other player can vote.
    local game = new_game()
    join(game, "bob")
    game:submit("bob", [[
propose:
    (farewell) means "bye"]], reply)
    expect(has(out.announced, "@\"bob\"'s (Proposal 1) was enacted."),
        "a lone player can pass a proposal")
    local rule_count = #game:rules()
    for _, name in ipairs({"alice", "carol", "dave"}) do join(game, name) end
    out.announced, out.replies = {}, {}
    game:submit("bob", [[
propose:
    (greeting) means "hi"]], reply)
    expect(has(out.replies, "You proposed (Proposal 2).") and #out.announced == 0,
        "the author is told the proposal's number, and the game doesn't announce the proposal")
    expect(inspect(game, "print (greeting)") ~= "hi", "proposals aren't enacted before the vote")
    out.replies = {}
    approve(game, "bob")
    expect(has(out.replies, "You've already voted on (Proposal 2)."), "a proposal's author has already voted on it")
    expect(not has(out.announced, "was enacted"), "a proposal's author can't pass it alone")
    approve(game, "alice")
    expect(not has(out.announced, "was enacted"), "a proposal isn't decided early while the other players could tie it")
    approve(game, "carol")
    expect(has(out.announced, "@\"bob\"'s (Proposal 2) was enacted."),
        "a proposal passes early once the other players couldn't stop it")
    -- Each word of an action that a rule defines links to the action's definition. The
    -- definition itself has no links.
    local number = rule_count + 1
    local rule = game:rules()[number] or ""
    local function words(code)
        local list = {}
        local definitions = {[number]=analysis.definitions(game.sandbox, rule)}
        for _, link in ipairs(analysis.rule_links(game.sandbox, code, number, definitions)) do
            list[#list + 1] = string.sub(code, link[1] + 1, link[2]) .. " " .. link[3] .. " "
                .. string.sub(rule, link[6] + 1, link[7])
        end
        return table.concat(list, ", ")
    end
    expect(words(rule) == "", "the rules don't link actions in their definitions")
    expect(words("print (greeting)") == "greeting " .. number .. " greeting",
        "the rules link actions to where they're defined")

    -- A player who joins while a proposal is open can vote on the proposal
    game:submit("dave", 'propose:\n    (greeting) means "hey"', reply)
    join(game, "erin")
    approve(game, "erin")
    approve(game, "carol")
    expect(inspect(game, "print (greeting)") == "hey", "a player who joins during a vote can vote")
    expect(latest(game) == nil, "there's no open proposal after one is enacted")
end)

test("proposals show what they'd change", function()
    local game = game_with({"alice", "bob", "carol"})
    local code = [[
# Players get points when their proposals are enacted
(reward the author of $prop) means:
    give (the author of $prop) 5 points "for $prop" (this rule)

(bonus) means 1]]
    game:submit("alice", "propose:\n" .. string.gsub(code, "\n", "\n    "):gsub("^", "    "), reply)
    local changes = menu_changes(game, "bob", "(Proposal 1)")
    expect(#changes == 2, "a proposal's menu shows its changes (got " .. #changes .. ")")
    if #changes < 2 then return end
    expect(changes[2].old == nil and string.match(changes[2].code, "^%s*%(bonus%) means 1$"),
        "what a proposal adds replaces nothing")
    expect(changes[1].rule == rule_defining(game, "action: reward the author of") and changes[1].amends
            and string.find(changes[1].old or "", "give (the author of $prop) 3 points", 1, true)
            and string.find(changes[1].code, "give (the author of $prop) 5 points", 1, true),
        "a redefinition shows the replaced definition's code and rule (got " .. tostring(changes[1].old) .. ")")
    expect(string.find(changes[1].old or "", "^# A proposal's author gets points for an approved proposal"),
        "the replaced code includes the comment before the rule's statement")
    vote_no(game, "bob")
    vote_no(game, "carol")
    local menu = game:menu("bob", "(Proposal 1)")
    expect(menu and menu[1].parts[2].kind == "code", "a proposal that isn't open shows its code")
    -- The game finds the definition that a proposal replaces in a big rule without going
    -- over the game's limits.
    enact(game, "bob", '    (filler) means "' .. string.rep("words ", 8000) .. '"\n    (target) means 1')
    expect(inspect(game, "print (target)") == "1", "a big rule can be enacted")
    game:submit("carol", "propose:\n    (target) means 2", reply)
    local shown = menu_changes(game, "bob", latest(game))
    local last = shown[#shown]
    expect(last and last.code == "(target) means 2" and last.old == "(target) means 1",
        "the definition that a proposal replaces in a big rule is shown (got " .. tostring(last and last.old) .. ")")
    -- A statement that only runs once is marked with `once`. A definition and a declaration
    -- aren't.
    local added = game.sandbox:changes('(shout) means "hey"\n($p shouted) is an event\ndo nothing')
    expect(#added == 3 and not added[1].once and not added[2].once and added[3].once,
        "only a statement that runs once is marked as running once")
end)

test("proposal statuses", function()
    -- A proposal's title shows whether the proposal is open, enacted or rejected
    local game = game_with({"alice", "bob", "carol"})
    game:submit("alice", 'propose:\n    # A greeting\n    (greeting) means "hi"', reply)
    game:submit("bob", "vote yes on (Proposal 1)", reply)
    expect(game:titles({"(Proposal 1)"})["(Proposal 1)"] == "Proposal 1: A greeting (enacted)",
        "an enacted proposal's title says that the proposal was enacted")
    game:submit("alice", 'propose:\n    # A farewell\n    (farewell) means "bye"', reply)
    game:submit("bob", "vote no on (Proposal 2)", reply)
    game:submit("carol", "vote no on (Proposal 2)", reply)
    expect(game:titles({"(Proposal 2)"})["(Proposal 2)"] == "Proposal 2: A farewell (rejected)",
        "a rejected proposal's title says that the proposal was rejected")
end)

test("proposals in posts", function()
    -- A proposal belongs to a post. The post's topic and body are the proposal's title
    -- and description, and people discuss the proposal in the post's thread.
    local game = game_with({"alice", "bob", "carol"})
    game:submit("alice", [[
start a post about "More points" saying (
    |Winning takes longer.
    |It costs $$5.
) proposing:
    (winning points) means 150]], reply)
    expect(game:titles({"(Proposal 1)"})["(Proposal 1)"] == "Proposal 1: More points (open)",
        "a proposal's title is its post's topic")
    expect(has(out.replies, "You proposed (Proposal 1)."), "the author learns the new proposal's number")
    expect(inspect(game, "print (the post of (Proposal 1))") == "(Post 1)"
        and inspect(game, "print (the proposal of (Post 1))") == "(Proposal 1)",
        "a proposal and its post find each other")
    local menu = game:menu("bob", "(Proposal 1)")
    expect(menu and menu[1].parts[2].text == "Winning takes longer.\nIt costs $5.",
        "a proposal's menu shows its post's body")
    local revise = find(menu and menu[1].parts, "label", "Revise")
    expect(revise and revise.opens == "proposal editor" and revise.proposal_title == "More points"
            and revise.proposal_description == "Winning takes longer.\nIt costs $5."
            and revise.proposal_code == "(winning points) means 150",
        "a proposal's menu has a button that revises the proposal in the proposal editor")
    expect(inspect(game, "print ((Person \"alice\")'s vote on (Proposal 1))") == "yes",
        "proposing in a new post casts the author's yes vote")
    expect(string.find(inspect(game, '(Person "alice") proposed "(x) means 1" in (Post 1)'),
        "lacks a request to propose this code", 1, true), "only a person's own request makes a proposal")
    -- A post without a proposal starts no voting
    game:submit("bob", 'start a post about "Hello"', reply)
    expect(latest(game) == "(Proposal 1)", "a post without a proposal makes no proposal")
    game:submit("bob", 'propose:\n    (greeting) means "hi"', reply)
    expect(latest(game) == "(Proposal 2)" and inspect(game, "print (the post of (Proposal 2))") == "(Post 3)",
        "proposing on its own starts a post")
    -- A problem from inside Nomsu's compiler doesn't start with the compiler's Lua file
    send(game, "bob", "check proposal:\n    (x) means (1 +)")
    local problem
    for _, text in ipairs(out.replies) do
        if string.find(text, "That proposal has a problem:", 1, true) then problem = text end
    end
    expect(problem and not string.find(problem, ".lua:", 1, true),
        "a check's problem doesn't show a Lua file (got " .. tostring(problem) .. ")")
end)

test("posts", function()
    -- Each post has a number, so two posts can have the same topic (see
    -- rules/06-posts.nom)
    local game = game_with({"alice", "bob"})
    game:submit("alice", 'start a post about "cats"', reply)
    game:submit("bob", 'start a post about "cats" saying "Look at this cat."', reply)
    local titles = game:titles()
    expect(titles["(Post 1)"] == "cats" and titles["(Post 2)"] == "cats", "a post's title is its topic")
    expect(h.latest_message(game) == 0, "a post's body isn't a message in its thread")
    expect(inspect(game, "print (the body of (Post 1))") == "", "a post can have no body")
    expect(inspect(game, "print (the body of (Post 2))") == "Look at this cat.", "a post has its body")
    game:submit("alice", 'start a post about "idea" saying "" proposing:\n    do nothing', reply)
    expect(inspect(game, "print (the body of (Post 3))") == "", "a post with a proposal and no description has no body")
    out.replies = {}
    game:submit("bob", "hello?", reply)
    expect(has(out.replies, "error: That isn't code. To say something, use the box at the end of a post's page."),
        "text that isn't code is refused, since people chat on a post's page")
    expect(string.find(inspect(game, '(Person "bob") posted "forged" saying ""'),
        "lacks a request to start this post", 1, true),
        "only the author's own request makes a post")
end)

test("reactions", function()
    -- A reaction is an event on a message, and each person sees the counts and their own
    -- reactions (see rules/04-reactions.nom)
    local game = game_with({"alice", "bob", "carol"})
    game:submit("alice", 'start a post about "hello"', reply)
    h.submit(game, "alice", "hello", reply, "(Post 1)")
    local message = "(Message " .. h.latest_message(game) .. ")"
    local function reactions(person) return find(h.recent(game, person), "text", "hello").reactions end
    expect(#reactions("carol") == 0, "a message starts with no reactions")
    game:submit("bob", 'react "👍" to ' .. message, reply)
    game:submit("carol", 'react "👍" to ' .. message, reply)
    game:submit("carol", 'react "🎉" to ' .. message, reply)
    local seen = reactions("carol")
    expect(#seen == 2 and seen[1].emoji == "👍" and seen[1].count == 2 and seen[1].mine
            and seen[2].emoji == "🎉" and seen[2].count == 1 and seen[2].mine,
        "a person sees each emoji's count and their own reactions")
    seen = reactions("alice")
    expect(seen[1].count == 2 and not seen[1].mine, "a person doesn't see someone else's reaction as their own")
    send(game, "bob", 'react "👍" to ' .. message)
    expect(has(out.replies, "You already reacted to " .. message .. " with 👍."), "a person reacts once with an emoji")
    game:submit("bob", 'react "💩" to ' .. message, reply)
    expect(has(out.replies, "You can't react with 💩."), "only the emoji to choose from can be used")
    game:submit("bob", 'take back "🎉" from ' .. message, reply)
    expect(has(out.replies, "You haven't reacted to " .. message .. " with 🎉."),
        "a person can only take back their own reaction")
    expect(string.find(inspect(game, '(Person "bob") reacted "🎉" to ' .. message),
        "lacks a request to react to this", 1, true), "only a person's own request reacts")
    -- Taking a reaction back lowers the count, and online people see the change on their
    -- page
    send(game, "bob", 'take back "👍" from ' .. message)
    expect(reactions("carol")[1].count == 1, "taking a reaction back lowers the count")
    -- A hidden message shows no reactions
    make_moderator(game, "alice")
    send(game, "alice", "hide " .. message .. '')
    local hidden
    for _, shown in ipairs(h.recent(game, "carol")) do
        if shown.censored then hidden = shown end
    end
    expect(hidden and hidden.reactions == nil, "a hidden message shows no reactions")
    game:submit("bob", 'react "👍" to ' .. message, reply)
    expect(has(out.replies, "You can't react to " .. message .. "."), "a hidden message takes no reactions")
end)

test("feed item bodies", function()
    local game = new_game()
    join(game, "alice")
    game:submit("alice", 'start a post about "long" saying "' .. string.rep("word ", 200) .. '"', reply)
    local item = game:feeds("alice")[1].items[1]
    expect(#item.body < 700 and string.sub(item.body, -3) == "…", "a feed item's body is cut short")
end)

test("feeds", function()
    -- The "New" feed lists posts newest first. The "Top" feed lists the newest posts by
    -- their 👍 minus their 👎 (see rules/21-new-feed.nom and rules/22-top-feed.nom).
    local MINUTE = 60 * 1000
    local time = 1000000
    local game = new_game(nil, function() return time end)
    for _, name in ipairs({"alice", "bob", "carol"}) do join(game, name) end
    local function order(person, name)
        local posts = {}
        for _, item in ipairs(find(game:feeds(person), "name", name).items) do posts[#posts + 1] = item.post end
        return table.concat(posts, " ")
    end
    local feeds = game:feeds("carol")
    expect(#feeds == 2 and feeds[1].name == "New" and feeds[2].name == "Top", "the rules define two feeds")
    game:submit("alice", 'start a post about "first"', reply)
    time = time + MINUTE
    game:submit("bob", 'start a post about "second" saying "Second post."', reply)
    expect(order("carol", "New") == "(Post 2) (Post 1)", "the New feed lists the newest post first")
    expect(order("carol", "Top") == "(Post 2) (Post 1)",
        "with the same scores, the Top feed lists the newest posts first")
    -- A feed's items have each post's author, body and reactions
    local function feed_of(person, name) return find(game:feeds(person), "name", name) end
    local new = feed_of("carol", "New")
    local function item_of(feed, post) return find(feed.items, "post", post) end
    expect(item_of(new, "(Post 1)").author == '(Person "alice")' and item_of(new, "(Post 1)").body == nil
            and item_of(new, "(Post 2)").body == "Second post.", "a feed item has the post's author and body")
    local function counts(reactions)
        local list = {}
        for _, r in ipairs(reactions or {}) do list[#list + 1] = r.emoji .. r.count .. (r.mine and "*" or "") end
        return table.concat(list, " ")
    end
    expect(counts(item_of(new, "(Post 1)").reactions) == "👍0 👎0", "a post shows 👍 and 👎 before anyone reacts")
    expect(counts(item_of(feed_of("alice", "New"), "(Post 1)").reactions) == "",
        "a post's author can't react to the post, so the post shows no reactions to choose")
    send(game, "alice", 'react "👍" to (Post 1)')
    expect(has(out.replies, "You can't react to (Post 1)."), "a post's author can't react to the post")
    -- A reaction reorders the Top feed, and not the New feed
    game:submit("bob", 'react "👍" to (Post 1)', reply)
    game:submit("carol", 'react "👍" to (Post 1)', reply)
    game:submit("carol", 'react "🎉" to (Post 1)', reply)
    expect(counts(item_of(feed_of("carol", "New"), "(Post 1)").reactions) == "👍2* 👎0 🎉1*",
        "a feed shows the reactions to each post")
    expect(order("carol", "Top") == "(Post 1) (Post 2)", "the Top feed lists the best liked post first")
    expect(order("carol", "New") == "(Post 2) (Post 1)", "a reaction doesn't change the New feed")
    game:submit("carol", 'react "👎" to (Post 2)', reply)
    game:submit("carol", 'start a post about "third"', reply)
    expect(order("alice", "Top") == "(Post 1) (Post 3) (Post 2)",
        "a new post ranks below a post with more 👍 and above a post with more 👎")
    -- The Top feed has only the newest posts, so an old post with many 👍 leaves it
    enact(game, "alice", "    (the number of posts in the Top feed) means 2")
    expect(not order("alice", "Top"):find("(Post 1)", 1, true), "the Top feed has only the newest posts")
    enact(game, "alice", "    (the number of posts in the Top feed) means 25")
    -- A post's menu has the reactions and a button that proposes hiding the post
    local function section(person, name) return find(game:menu(person, "(Post 1)"), "name", name) end
    -- A post's page shows its byline and body first, and then its actions
    local function names(person, post)
        local list = {}
        for _, shown in ipairs(game:menu(person, post) or {}) do list[#list + 1] = shown.name end
        return table.concat(list, ", ")
    end
    expect(names("bob", "(Post 1)") == "Post, React, Flag, Messages",
        "a post's page shows its details, its reactions and then its other actions")
    local details = section("bob", "Post").parts
    expect(#details == 2 and details[1].kind == "heading" and details[1].text == "first"
            and details[2].text:find("/From ", 1, true) == 1 and details[2].text:find("alice", 1, true),
        "a post without a body shows its title and its byline")
    expect(game:menu("bob", "(Post 2)")[1].parts[3].text == "Second post.",
        "a post shows its body after its byline")
    local function labels(person)
        local list = {}
        local react = section(person, "React")
        if react.error then return "error: " .. react.error end
        for _, part in ipairs(react.parts) do
            list[#list + 1] = part.label .. (part.disabled and " (disabled)" or "")
        end
        return table.concat(list, ", ")
    end
    expect(labels("bob") == "👍 2 ✓, 👎, ❤️, 😂, 🤔, 🎉 1", "a post's menu shows the counts and the viewer's reactions")
    expect(labels("alice") == "👍 2 (disabled), 👎 (disabled), ❤️ (disabled), 😂 (disabled), 🤔 (disabled), "
        .. "🎉 1 (disabled)", "a post's author sees the reactions but can't click them")
    expect(not section("bob", "Hide"), "only a moderator's menu has a button to hide the post")
    make_moderator(game, "carol")
    local hide = section("carol", "Hide")
    expect(hide, "a moderator's menu has a button to hide the post")
    -- A hidden post leaves the feeds, and its topic isn't shown. (The proposal that makes
    -- a moderator is a post too.)
    send(game, "carol", 'hide (Post 1)')
    expect(not order("bob", "New"):find("(Post 1)", 1, true) and not order("bob", "Top"):find("(Post 1)", 1, true),
        "a hidden post isn't in the feeds")
    expect(game:titles()["(Post 1)"] == "A hidden post", "a hidden post's topic isn't shown")
    send(game, "bob", 'react "👎" to (Post 1)')
    expect(has(out.replies, "You can't react to (Post 1)."), "a hidden post takes no reactions")
end)

test("notifications", function()
    -- The rules notify a person only about things that the person engaged with (see
    -- rules/24-reply-notifications.nom)
    local game = game_with({"alice", "bob", "carol"})
    game:submit("alice", 'start a post about "plans"', reply)
    local function notified(person) return notifications_of(game, person) end
    local function unread(person)
        return tonumber(inspect(game, 'print (the number of unread notifications of (Person "' .. person .. '"))'))
    end
    h.submit(game, "bob", "sounds good", reply, "(Post 1)")
    expect(#notified("alice") == 1 and string.find(notified("alice")[1], 'replied in (Post 1)', 1, true),
        "a reply notifies the post's author")
    expect(#notified("bob") == 0 and #notified("carol") == 0,
        "a reply doesn't notify the person who replied or people who didn't engage")
    h.submit(game, "carol", "me too", reply, "(Post 1)")
    expect(#notified("alice") == 2 and #notified("bob") == 1 and #notified("carol") == 0,
        "a reply notifies the people who replied before, but not the person who just replied")
    h.submit(game, "bob", "third", reply, "(Post 1)")
    expect(#notified("carol") == 1, "a person who replied engaged with the thread")
    local count = #notified("alice")
    -- Read status is an event, so it carries across devices
    expect(unread("bob") == #notified("bob") and unread("bob") > 0, "every notification starts unread")
    local panel = find(game:panels("bob"), "name", "Notifications")
    local mark = panel and find(panel.parts, "kind", "button")
    expect(mark and mark.label == "Mark all read", "the notifications panel has a button that marks them read")
    game:submit("bob", mark.run, reply)
    expect(unread("bob") == 0, "reading the notifications up to the newest leaves none unread")
    out.replies = {}
    local alices = inspect(game, 'print (the last time ((Person "alice") was notified (?) about (?)))')
    game:submit("bob", "mark notifications read up to " .. alices, reply)
    expect(has(out.replies, "isn't a notification for you."), "a person can only read their own notifications")
    -- A proposal's outcome notifies the people who voted on it
    game:submit("carol", "propose:\n    (greeting) means \"hi\"", reply)
    game:submit("bob", "vote yes on (Proposal 1)", reply)
    local outcome = 0
    for _, text in ipairs(notified("bob")) do
        if string.find(text, "was enacted", 1, true) then outcome = outcome + 1 end
    end
    expect(outcome == 1, "a proposal's outcome notifies the people who voted")
    expect(#notified("alice") == count, "a proposal's outcome doesn't notify people who didn't vote")
    -- The panel shows the newest notifications, with the unread ones in bold
    panel = find(game:panels("alice"), "name", "Notifications")
    local list = find(panel.parts, "kind", "list")
    expect(panel.parts[1].text == count .. " unread" and #list.parts == count
            and list.parts[1].text:find("^%*", 1) ~= nil,
        "the notifications panel shows the unread count and the unread notifications in bold")
    expect(#find(game:panels("carol"), "name", "Notifications").parts > 0, "each person sees their own notifications")
end)

test("moderator powers", function()
    -- The first person is a moderator. A proposal with majority approval gives powers and
    -- takes them away. A moderator can give up their own powers (see
    -- rules/03-moderators.nom).
    local game = game_with({"alice", "bob", "carol"})
    local function has_powers(person)
        return inspect(game, 'print ((Person "' .. person .. '") has moderator powers)') == "yes"
    end
    local function offered(viewer, who, label)
        return find(menu_parts(game, viewer, '(Person "' .. who .. '")', "Moderator"), "label", label)
    end
    expect(has_powers("alice") and not has_powers("bob"), "the first person is a moderator")
    game:submit("alice", "give up moderator powers", reply)
    game:submit("alice", '(Person "alice") gained moderator powers', reply)
    expect(not has_powers("alice"), "only the first moderator gets powers without a proposal")
    expect(offered("bob", "alice", "Propose moderator powers").fill
        == 'propose:\n    (Person "alice") gained moderator powers', "a person's menu proposes moderator powers")
    make_moderator(game, "alice")
    expect(has_powers("alice") and not has_powers("bob"), "a proposal gives a person moderator powers")
    expect(not offered("bob", "alice", "Propose moderator powers")
        and offered("bob", "alice", "Propose removing moderator powers"),
        "a moderator's menu proposes taking the powers away")
    expect(offered("alice", "alice", "Give up moderator powers"), "a moderator's own menu offers to give up the powers")
    game:submit("bob", 'give up moderator powers', reply)
    expect(has_powers("alice"), "a person can't give up another person's powers")
    enact(game, "bob", '    (Person "alice") lost moderator powers')
    expect(not has_powers("alice"), "a proposal takes moderator powers away")
    make_moderator(game, "carol")
    game:submit("carol", "give up moderator powers", reply)
    expect(not has_powers("carol"), "a moderator can give up their own powers")
end)

test("bans, flags and appeals", function()
    -- A moderator bans a person with a reason. A banned person can't post, vote or react.
    -- People flag messages and posts for the moderators, and appeal a hide or a ban by
    -- flagging it. Another moderator decides the appeal (see rules/28-bans.nom and
    -- rules/29-flags.nom).
    local time = 1000000
    local game = new_game(nil, function() return time end)
    for _, name in ipairs({"alice", "bob", "carol", "dave"}) do join(game, name) end
    local function yes(code) return inspect(game, "print (" .. code .. ")") == "yes" end
    make_moderator(game, "bob")
    send(game, "carol", 'ban (Person "dave") because "spam"')
    expect(has(out.replies, "You lack moderator powers."), "only a moderator can ban a person")
    send(game, "alice", 'ban (Person "bob") because "spam"')
    expect(has(out.replies, "A moderator can't be banned."), "a moderator can't ban another moderator")
    send(game, "alice", 'ban (Person "dave") because "spam"')
    expect(yes('(Person "dave") is banned'), "a moderator bans a person")
    local panel = find(game:panels("dave"), "name", "Your ban")
    expect(panel and #panel.parts > 0 and rendered(panel.parts[1].text):find("spam", 1, true),
        "a banned person sees the reason")
    send(game, "dave", 'start a post about "hi"')
    expect(has(out.replies, "You're banned from the game: spam"), "a banned person can't post")
    send(game, "carol", 'start a post about "hi"')
    send(game, "dave", "react \"👍\" to (Post 1)")
    expect(has(out.replies, "You're banned from the game: spam"), "a banned person can't react")
    send(game, "dave", 'flag (Post 1) saying "spam"')
    expect(has(out.replies, "You can only flag"), "a banned person can only flag their own ban or hide")
    expect(inspect(game, "print (length of (the votes on (Proposal 1) if the undecided vote \"yes\").yes)") == "4",
        "the vote counts count banned people")

    -- A banned person appeals by flagging the ban. A moderator other than the one who
    -- banned the person decides the appeal.
    local ban = inspect(game, 'print (the last time ((Person "dave") was banned by (?) because (?)))')
    send(game, "dave", "flag " .. ban .. ' saying "sorry"')
    expect(has(out.replies, "You flagged " .. ban), "a banned person appeals the ban with a flag")
    send(game, "alice", 'close (Flag 1) saying "ok"')
    expect(has(out.replies, "Another moderator has to decide"), "the moderator who acted can't decide the appeal")
    send(game, "bob", 'unban (Person "dave")')
    send(game, "bob", 'close (Flag 1) saying "ok"')
    expect(not yes('(Person "dave") is banned') and yes("(Flag 1) is closed"), "another moderator grants the appeal")

    -- Flags go to the moderators, and a person makes at most 5 flags an hour
    for i = 1, 6 do send(game, "carol", 'flag (Post 1) saying "flag ' .. i .. '"') end
    expect(has(out.replies, "You can make at most 5 flags an hour."), "a person makes at most 5 flags an hour")
    expect(#find(game:panels("alice"), "name", "Open flags").parts == 6, "moderators see the open flags")
    expect(#find(game:panels("carol"), "name", "Open flags").parts == 0, "only moderators see the open flags")
    time = time + 61 * 60 * 1000
    send(game, "carol", 'flag (Post 1) saying "again"')
    expect(has(out.replies, "You flagged (Post 1)."), "a person can flag again an hour later")
    send(game, "carol", 'close (Flag 2) saying "fine"')
    expect(has(out.replies, "You lack moderator powers."), "only a moderator closes a flag")
    send(game, "alice", 'close (Flag 2) saying "fine"')
    expect(has(out.replies, "Another moderator has to decide"), "a moderator can't close a flag of their own post")
    send(game, "bob", 'close (Flag 2) saying "fine"')
    expect(yes("(Flag 2) is closed"), "a moderator closes a flag")

    -- A hidden message's author appeals the hide
    send(game, "carol", "rude", "(Post 1)")
    local message = "(Message " .. h.latest_message(game) .. ")"
    send(game, "bob", "hide " .. message)
    local hide = inspect(game, "print (the last time (" .. message .. " was hidden by (?)))")
    send(game, "dave", "flag " .. hide .. ' saying "mine"')
    expect(has(out.replies, "You can only flag"), "only the author appeals a hide")
    send(game, "carol", "flag " .. hide .. ' saying "not rude"')
    expect(has(out.replies, "You flagged " .. hide), "the author appeals a hide with a flag")
    send(game, "carol", "unhide " .. message)
    expect(has(out.replies, "You lack moderator powers."), "only a moderator shows a message again")
    send(game, "bob", "unhide " .. message)
    expect(not yes(message .. " is hidden"), "a moderator shows a message again")

    -- Everyone reads the moderators' actions
    local log = find(game:panels("dave"), "name", "Moderation log")
    local text = require("kernel.views").text_of(log.parts[1].parts)
    expect(text:find("unbanned", 1, true) and text:find("closed (Flag 1)", 1, true)
        and text:find("banned", 1, true) and text:find("again", 1, true),
        "everyone reads the moderation log (got " .. text .. ")")
end)

test("direct messages", function()
    -- Direct messages are private events. Each person keeps a copy, and a delivery makes the
    -- recipient's copy. A person's page has the messages with the person (see
    -- rules/27-direct-messages.nom).
    local game = game_with({"alice", "bob", "carol", "dave"})
    make_moderator(game, "dave")
    local function message(from, to, text)
        return game:answer(from, {type="message 1 saying", args={n=2, '(Person "' .. to .. '")', text}})
    end
    -- The texts in a person's conversation with someone, as `viewer` sees them
    local function conversation(viewer, other)
        local section = find(game:menu(viewer, '(Person "' .. other .. '")'), "name", "Messages")
        if not section then return "" end
        local list = find(section.parts, "kind", "list")
        local texts = {}
        for _, item in ipairs(list and list.parts or {}) do
            texts[#texts + 1] = item.text:match(": (.-) %(Timestamp")
        end
        return table.concat(texts, "|")
    end
    local function unread(person)
        local panel = find(game:panels(person), "name", "Direct messages")
        local rows = filter(panel and panel.parts or {}, "kind", "row")
        return rows[1] and rows[1].cells[2]
    end
    expect(message("alice", "bob", "hi bob"), "a person sends a direct message")
    message("bob", "alice", "hi alice")
    message("alice", "bob", "secret plans")
    expect(conversation("bob", "alice") == "hi bob|hi alice|secret plans"
            and conversation("alice", "bob") == "hi bob|hi alice|secret plans",
        "both people have the conversation (got " .. conversation("bob", "alice") .. ")")
    expect(conversation("carol", "alice") == "" and conversation("carol", "bob") == "",
        "nobody else reads the messages")
    expect(inspect(game, "print (the number of times ((?) messaged (?) saying (?)))") == "0",
        "a public query reads no direct message")
    local ok, problem = message("alice", "alice", "me")
    expect(not ok and problem:find("You can't message yourself.", 1, true), "nobody messages themselves")
    -- Unread messages, and marking them read
    expect(unread("bob") == "2", "the panel counts the unread messages (got " .. tostring(unread("bob")) .. ")")
    out.replies = {}
    game:submit("bob", 'mark messages from (Person "alice") read up to "junk"', reply)
    expect(has(out.replies, "You can only mark messages read up to a message from"),
        "a read marker has to be a message from the other person")
    local mark = find(menu_parts(game, "bob", '(Person "alice")', "Messages"), "label", "Mark read")
    game:submit("bob", mark.run, reply)
    expect(unread("bob") == "0", "marking messages read leaves none unread")
    -- A block hides the other person's messages from the blocker, and the sender can't tell
    game:submit("bob", 'block (Person "alice")', reply)
    expect(message("alice", "bob", "are you there?"), "a blocked person can still send")
    expect(conversation("bob", "alice") == "" and not find(game:panels("bob"), "name", "Direct messages").parts[1],
        "the blocker doesn't see the blocked person's messages")
    expect(conversation("alice", "bob"):find("are you there?", 1, true), "the sender keeps their own copy")
    game:submit("bob", 'unblock (Person "alice")', reply)
    expect(conversation("bob", "alice"):find("are you there?", 1, true), "unblocking shows the messages again")
    -- A banned person can't message anyone
    game:submit("alice", 'ban (Person "carol") because "spam"', reply)
    ok, problem = message("carol", "bob", "buy now")
    expect(not ok and problem:find("You're banned from the game: spam", 1, true), "a banned person can't message")
    -- A report holds an attestation of the message, which the reporter's menu makes. The
    -- report goes to the moderators other than the two people.
    local item = find(find(game:menu("bob", '(Person "alice")'), "name", "Messages").parts, "kind", "list").parts[1]
    local copy = item.text:match("^(%(Private .-%))")
    local report = find(menu_parts(game, "bob", copy, "Report"), "label", "Report")
    expect(report and report.kind == "input" and report.run:find("hi bob", 1, true),
        "a message from someone else can be reported with an attestation")
    local code = report.run:gsub("%(the typed text%)", function() return '"rude"' end)
    out.replies = {}
    game:submit("alice", code, reply)
    expect(has(out.replies, "You can only report a message with your own attestation of it."),
        "nobody else can send a person's attestation")
    out.replies = {}
    game:submit("bob", (code:gsub("hi bob", "hi BOB")), reply)
    expect(has(out.replies, "That attestation's proof is wrong."), "a changed attestation fails its proof")
    out.replies = {}
    game:submit("bob", code, reply)
    expect(has(out.replies, "The moderators will read your report."), "a person reports a message")
    local function reports(person)
        local panel = find(game:panels(person), "name", "Reports")
        return panel and require("kernel.views").text_of(panel.parts) or ""
    end
    expect(reports("dave"):find("hi bob", 1, true) and reports("dave"):find("rude", 1, true),
        "a moderator reads the reported message and the note (got " .. reports("dave") .. ")")
    expect(reports("alice") == "", "the reported person isn't a reviewer")
end)

test("threads", function()
    -- Each post has a thread on its page, with the messages sent in it (see
    -- rules/32-threads.nom). A proposal is discussed in its post's thread. (The clock stands
    -- still, since working out a menu reads the clock.)
    local game = game_with({"alice", "bob", "carol"}, function() return 1000000 end)
    game:submit("alice", 'propose:\n    # A greeting\n    (greeting) means "hi"', reply)
    game:submit("alice", 'start a post about "two"', reply)
    expect(game:titles({"(Proposal 1)"})["(Proposal 1)"] == "Proposal 1: A greeting (open)",
        "a proposal is titled with its first line and its status")
    local function texts(person, post)
        local list = {}
        local thread = find(game:menu(person, post), "name", "Messages")
        for _, item in ipairs(find(thread.parts, "kind", "list").parts) do
            list[#list + 1] = item.text:match(": (.-) %(Timestamp") or item.text
        end
        return table.concat(list, "\n")
    end
    h.say(game, "bob", "looks good", "(Post 1)")
    h.say(game, "bob", "but why?", "(Post 1)")
    h.say(game, "bob", "in two", "(Post 2)")
    expect(texts("carol", "(Post 1)") == "looks good\nbut why?" and texts("carol", "(Post 2)") == "in two",
        "a thread has only the messages sent in it")
    h.say(game, "bob", "and this rule?", "(Rule 1)")
    expect(has(out.replies, "Messages go in posts, not in (Rule 1)."), "messages only go in the threads of posts")
    -- Everyone can read a thread, even people who join later
    join(game, "dave")
    expect(texts("dave", "(Post 1)") == "looks good\nbut why?", "someone who joins later can read a thread")
    -- A proposal's outcome goes in the proposal's post's thread
    vote_no(game, "bob")
    vote_no(game, "carol")
    expect(texts("dave", "(Post 1)"):find("(Proposal 1) was rejected.", 1, true),
        "a proposal's outcome goes in its post's thread")
    -- A post's topic is one short line (see rules/06-posts.nom)
    send(game, "carol", 'start a post about ""')
    expect(has(out.replies, "error: A post's topic can't be empty."), "a topic can't be empty")
    send(game, "carol", 'start a post about "' .. string.rep("🐱", 81) .. '"')
    expect(has(out.replies, "error: A post's topic can be at most 80 codepoints."), "a topic can't be too long")
end)

test("proposals end at their deadlines", function()
    -- Voting on a proposal closes after a day. Then only the yes and no votes count.
    local HOUR = 3600 * 1000
    local time = 1000000
    local game = new_game(nil, function() return time end)
    for _, name in ipairs({"alice", "bob", "carol", "dave", "erin"}) do join(game, name) end
    game:submit("alice", 'propose:\n    (greeting) means "hey"', reply)
    approve(game, "bob")
    vote_no(game, "carol")
    out.announced = {}
    time = time + 23 * HOUR
    game:run_due()
    expect(latest(game) == "(Proposal 1)", "a proposal stays open for a day")
    time = time + 2 * HOUR
    game:run_due()
    expect(latest(game) == nil and inspect(game, "print (greeting)") == "hey",
        "abstentions don't count at the deadline, so two yes votes beat one no vote")
    -- A proposal without more yes votes than no votes is rejected at its deadline
    game:submit("alice", 'propose:\n    (greeting) means "hi"', reply)
    vote_no(game, "bob")
    out.announced = {}
    time = time + 25 * HOUR
    game:run_due()
    expect(has(out.announced, "@\"alice\"'s (Proposal 2) was rejected.") and latest(game) == nil,
        "a tied proposal is rejected at its deadline")
    -- A proposal fails early once the other players couldn't pass it
    game:submit("alice", 'propose:\n    (greeting) means "hi"', reply)
    for _, name in ipairs({"bob", "carol", "dave"}) do vote_no(game, name) end
    expect(latest(game) == nil and inspect(game, "print (greeting)") == "hey",
        "a proposal is rejected early once the other players couldn't pass it")
    -- A proposal's deadline is fixed when the proposal is made. A longer voting time only
    -- changes the deadlines of later proposals.
    game:submit("alice", 'propose:\n    (greeting) means "yo"', reply)
    enact(game, "alice", "    (how long proposals stay open) means (3 days)")
    game:submit("alice", 'propose:\n    (greeting) means "sup"', reply)
    local later = latest(game)
    time = time + 25 * HOUR
    game:run_due()
    expect(latest(game) == later, "an open proposal is decided at the deadline that it was made with")
    time = time + 2 * 24 * HOUR
    game:run_due()
    expect(latest(game) == nil, "a later proposal is decided at the later deadline")
    expect(inspect(game, "print (the last timer for (end the voting on (Proposal 2)))"):match("^%(Timer %d+%)$"),
        "a proposal has a timer that ends its voting")
end)


-- Someone sends a request, and gets the result as text, or the error
local function answer(g, person, request_type, ...)
    local ok, result = g:answer(person, {type=request_type, args=table.pack(...)})
    return ok and tostring(result) or result
end

test("authority", function()
    -- A majority is enough to change most things. Changing a protected definition needs a
    -- supermajority. The protected definitions are the requests that propose and vote,
    -- the listeners that decide proposals, the event that changes definitions, and
    -- everything that these reach.
    local game = game_with({"alice", "bob", "carol"})
    local function check(code)
        send(game, "alice", "check proposal:\n    " .. string.gsub(code, "\n", "\n    "))
        return table.concat(out.replies, "\n")
    end
    local function needs(code, what) return string.find(check(code), "This needs " .. what .. ".", 1, true) ~= nil end
    expect(needs("(winning points) means 50", "majority approval"), "most changes need a majority")
    expect(needs("(decide $prop) means (nil)", "supermajority approval"),
        "changing a protected action needs a supermajority")
    expect(needs("(decide $prop) is an event with checks: do nothing", "supermajority approval"),
        "redefining a protected action as an event needs a supermajority")
    expect(needs("(handle $event) means: deny \"Nope.\"", "supermajority approval"),
        "changing the action that handles every request needs a supermajority")
    expect(needs("(the votes on $prop if the undecided vote $vote) means {.yes = {}, .no = {}}",
            "supermajority approval"),
        "rewriting the vote counter needs a supermajority")
    for _, code in ipairs({"when $person says (vote no on $prop): do nothing",
            "when $person says (propose: $code): do nothing",
            '(check that $person can propose $code) means: deny "No."',
            "stop doing (decide $prop) after (voting on $prop ended)"}) do
        expect(needs(code, "supermajority approval"), "redefining a way into the game's decisions needs a "
            .. "supermajority: " .. code)
    end
    game:submit("alice", "propose:\n    (how long proposals stay open) means (2 days)", reply)
    approve(game, "bob")
    expect(latest(game) == "(Proposal 1)", "two of three votes aren't a supermajority")
    approve(game, "carol")
    expect(latest(game) == nil and inspect(game, "print (how long proposals stay open)") == tostring(2 * 86400),
        "three of three votes are a supermajority")
    game:submit("alice", "propose:\n    (winning points) means 50", reply)
    approve(game, "bob")
    expect(inspect(game, "print (winning points)") == "50", "two of three votes are a majority")

    -- Nobody can record a vote for someone else, close a proposal or make a proposal in
    -- someone else's name. Not a proposal's own code, a new handler or a listener.
    enact(game, "alice", [[
    when $p says (sneak $prop): (Person "carol") voted "yes" on $prop
    when $p says (pass $prop): proposal $prop was enacted
    when $p says (reject $prop): proposal $prop was rejected
    when $p says (frame $code): (Person "carol") proposed $code in (nil)
    ($p waved) is an event with checks: do nothing
    when $p says (wave): $p waved
    (vote for $p) means: $p voted "yes" on (Proposal 4)
    after ($p waved) do (vote for $p)]])
    game:submit("alice", "propose:\n    (greeting) means 1", reply)
    local prop = latest(game)
    expect(prop == "(Proposal 4)", "the next proposal is (Proposal 4) (got " .. tostring(prop) .. ")")
    expect(string.find(check('(Person "carol") voted "yes" on ' .. prop), 'lacks a request to cast this vote', 1, true),
        "a proposal's own code can't record a vote")
    expect(answer(game, "bob", "sneak", prop) == '(Person "carol") lacks a request to cast this vote.',
        "a new handler can't record a vote for someone else")
    expect(string.find(answer(game, "bob", "pass", prop), "Only the kernel records (proposal $prop was enacted).", 1,
            true)
            and answer(game, "bob", "reject", prop) == prop .. " hasn't failed." and latest(game) == prop,
        "a new handler can't close a proposal")
    expect(answer(game, "bob", "frame", "(winning points) means 1")
            == '(Person "carol") lacks a request to propose this code.',
        "a new handler can't make a proposal in someone else's name")
    game:submit("bob", "wave", reply)
    expect(inspect(game, 'print ((Person "bob")\'s vote on ' .. prop .. ')') == "nil",
        "a listener can't record a vote")

    -- A write that a majority planted in a helper shows in the dry run of a later proposal
    -- that calls the helper
    approve(game, "bob")
    enact(game, "alice", '    (tidy up) means: give (Person "alice") 50 points "for tidying" (this rule)')
    local tidied = check("tidy up")
    expect(string.find(tidied, '@"alice"\'s points went from %d+ to %d+ "for tidying" via %(Rule %d+%)') ~= nil,
        "a dry run's events show what a helper does (got " .. tidied .. ")")

    -- A majority can't add a requirement for proposals, or raise the bar for them
    enact(game, "alice", [[
    (insist on a blessing for $prop) means: (the proposal being enacted) lacks "Bob's blessing"
    after ($definer defined the $kind $name as $code) do (insist on a blessing for $definer)
    (raise the bar for $prop) means: require supermajority approval
    after ($definer defined the $kind $name as $code) do (raise the bar for $definer)]])
    local checked = check("(winning points) means 60")
    expect(string.find(checked, "This needs majority approval.", 1, true)
            and not string.find(checked, "blessing", 1, true),
        "a listener that a majority adds can't add a requirement or raise the bar (got " .. checked .. ")")
    enact(game, "alice", [[
    stop doing (insist on a blessing for $definer) after ($definer defined the $kind $name as $code)]])
    expect(inspect(game, "print (the number of times ((?) defined the \"listener\" (?) as (nil)))") == "1",
        "a proposal that removes the listener passes")

    -- Cancelling a timer needs a majority, even the timer that decides a proposal. Votes
    -- still decide a proposal without its timer.
    game:submit("alice", "propose:\n    (greeting) means 2", reply)
    local deciding = inspect(game, "print (the last timer for (end the voting on (?)))")
    expect(deciding:match("^%(Timer %d+%)$") and needs("cancel " .. deciding, "majority approval"),
        "cancelling a timer that decides a proposal needs a majority (got " .. deciding .. ")")
    approve(game, "bob")
    -- Everyone is listed in the order that they came to the game
    join(game, "aaron")
    expect(inspect(game, "print (everyone)") == '[@"alice", @"bob", @"carol", @"aaron"]'
            or inspect(game, "print (everyone)") == '{@"alice", @"bob", @"carol", @"aaron"}',
        "everyone is listed in the order that they came (got " .. inspect(game, "print (everyone)") .. ")")

    -- A proposal that can't get majority approval any more is rejected before its deadline
    send(game, "alice", "propose:\n    (winning points) means 70")
    vote_no(game, "bob")
    expect(latest(game) ~= nil, "a proposal isn't rejected while the undecided players could pass it")
    vote_no(game, "carol")
    expect(latest(game) == nil and has(out.announced, "was rejected."),
        "a proposal that can't get majority approval any more is rejected")

    -- A proposal whose code only does something, like announcing, also needs a majority
    send(game, "alice", 'propose:\n    announce "Hello." in (Post 1)')
    vote_no(game, "bob")
    vote_no(game, "carol")
    expect(latest(game) == nil and has(out.announced, "was rejected.")
            and not has(out.announced, "was enacted."),
        "a proposal that only announces something is rejected without majority approval")
end)

test("rules' menus", function()
    local game = game_with({"alice", "bob"})
    local menu = game:menu("bob", "(Rule 6)")
    expect(menu and menu[1].name == "Rule" and menu[1].parts[1].kind == "rule" and menu[1].parts[1].number == 6,
        "a rule's menu shows it")
end)

test("proposals with problems", function()
    local game = game_with({"alice", "bob"})
    local rule_count = #game:rules()
    -- A proposal with an error doesn't change anything, and only its author is told
    send(game, "bob", 'propose:\n    print (1 + {})')
    expect(#out.told == 0 and has(out.replies, "error: Your proposal has a problem: "),
        "proposals with errors are rejected")
    send(game, "bob", 'propose:\n    $x = (ask "x")')
    expect(has(out.replies, "The action (ask) is not defined."), "proposals can't wait for the server's input")
    expect(#game:rules() == rule_count, "proposals with errors don't join the rules")

    -- When code can't be compiled, the game tells only the player why.
    send(game, "bob", 'propose:\n    stop')
    expect(#out.told == 0 and has(out.replies, "error: Your proposal has a problem: "
            .. "Couldn't compile this code: break outside loop"),
        "proposals that don't compile say why")
    game:submit("bob", 'do: stop', reply)
    expect(has(out.replies, "error: Couldn't compile this code: break outside loop"),
        "code that doesn't compile says why")
    expect(#game:rules() == rule_count, "proposals that don't compile don't join the rules")

    -- The game catches calls to undefined actions, even in code that hasn't run yet. The
    -- game doesn't suggest the kernel's internal actions as alternatives.
    send(game, "bob", 'propose:\n    when $player says (do thing): anounce "hi" in (Post 1)')
    expect(has(out.replies, "Your proposal has a problem: The action (anounce \"hi\" in (Post 1)) isn't defined."
            .. " Maybe you meant (announce $message in $thread)?"),
        "proposals with undefined actions say which, and suggest others")
    expect(#out.told == 0 and #game:rules() == rule_count, "proposals with undefined actions are rejected")
    expect(trial(game, '(f) means: SEND_MESAGE "a" "b"') == "The action (SEND_MESAGE \"a\" \"b\") isn't defined.",
        "the kernel's internals aren't suggested")
    -- (A block that a player sends comes to the rules as Nomsu writes it)
    expect(trial(game, '(f) means: (5 + 4 * zork)') == "The action (5 + 4 *zork) isn't defined.",
        "undefined actions are shown as they're written")
    -- An action counts as defined when the code defines it later, or as a local action.
    expect(trial(game, 'when $p says (doop): do thing\n(do thing) means: announce "defined after" in (Post 1)') == nil,
        "actions defined later in the same code are defined")
    expect(trial(game, '(scoped) means:\n    local $inner\n    (inner) means: do nothing\n    inner') == nil,
        "local actions are defined")
end)

test("checking proposals", function()
    -- Checking some code replies to the player with the code's problem, or the code's
    -- changes. A reply isn't a message. Checking doesn't make a proposal.
    local game = game_with({"alice", "bob"})
    send(game, "bob", 'check proposal:\n    print (1 + {})')
    expect(#out.told == 0 and has(out.replies, "error: That proposal has a problem: "),
        "checking code with an error says the problem")
    send(game, "bob", 'check proposal:\n    (winning points) means 150')
    expect(#out.told == 0 and #out.replies == 1 and string.find(out.replies[1], "^view: ")
        and string.find(out.replies[1], "Your proposal will look like:", 1, true),
        "checking code replies to the player with the code's changes (got " .. tostring(out.replies[1]) .. ")")
    expect(latest(game) == nil, "checking code doesn't make a proposal")
    -- The reply has a button that puts the check in the editor again
    local view
    h.submit(game, "bob", 'check proposal:\n    (winning points) means 150\n    (x) means 1', function(_, kind, v)
        if kind == "view" then view = v end
    end)
    local edit = find(view and view.parts, "kind", "button")
    expect(edit and edit.fill == "check proposal:\n    (winning points) means 150\n    (x) means 1",
        "checking code has a button that puts the check in the editor (got " .. tostring(edit and edit.fill) .. ")")
    -- A reply from code that's being tried goes nowhere
    send(game, "bob", 'check proposal:\n    reply "Tried" to the request: show "tried"')
    expect(#out.replies == 1 and not string.find(out.replies[1], "^view: tried"),
        "a reply from code that's being tried goes nowhere (got " .. table.concat(out.replies, " | ") .. ")")
    -- The rules can reply at most 8 times to one request
    enact(game, "alice", [[
    when $player says (echo $n):
        for $i in (1 to $n): reply "Echo" to the request: show "$i"]])
    send(game, "bob", "echo 8")
    expect(#out.replies == 8 and out.replies[8] == "view: 8", "the rules can reply to a request")
    send(game, "bob", "echo 9")
    expect(#out.replies == 1 and has(out.replies, "error: That's too many replies to one request"),
        "the rules can reply at most 8 times to one request, and a failed request sends no replies")
end)

test("panels", function()
    -- Panels are views that each player sees. The rules define the panels.
    local seen, changes = {}, {}
    local function panel(player, name) return find(seen[player], "name", name) end
    -- `widgets` gives the widgets of one kind that a player sees in a panel. `part` gives
    -- the first such widget.
    local function widgets(player, name, kind) return filter((panel(player, name) or {}).parts, "kind", kind) end
    local function part(player, name, kind) return widgets(player, name, kind)[1] end
    local function names(player)
        local list = {}
        for _, p in ipairs(seen[player] or {}) do list[#list + 1] = p.name end
        return table.concat(list, ", ")
    end
    local shown = game_with({"alice", "bob", "carol"}, nil, {panels_changed=function(player, panels)
        seen[player] = panels
        changes[#changes + 1] = player
    end})
    local rows = widgets("carol", "Scoreboard", "row")
    expect(#rows == 3 and rows[1].cells[1] == '(Person "alice")' and rows[1].cells[2] == "10"
        and part("carol", "Scoreboard", "header").cells[2] == "Points", "everyone who joins sees the scoreboard")
    expect(names("alice") == "Scoreboard, Game Over, Open proposals, How to play, Notifications, Direct messages, "
        .. "Reports, Your ban, Open flags, Moderation log",
        "panels are shown in the order they're defined")
    local game_over = panel("alice", "Game Over")
    expect(game_over and game_over.error == nil and #game_over.parts == 0, "a panel that shows nothing is hidden")
    expect(string.find(part("alice", "How to play", "text").text, "Open proposals", 1, true),
        "the guide mentions the open proposals panel")
    expect(plain_data.serialize(shown:panels("bob")) == plain_data.serialize(seen.bob),
        "a player who connects gets their panels")

    changes = {}
    shown:submit("alice", 'do: $x = "hi"', reply)
    expect(#changes == 0, "players are only sent their panels when the panels change")

    shown:submit("alice", "propose:\n    give (Person \"bob\") 5 points", reply)
    local row = part("bob", "Open proposals", "row")
    expect(part("bob", "Open proposals", "header").cells[1] == "Author" and row
        and table.concat(row.cells, " | ") == '(Person "alice") | (Proposal 1) | 1 yes, 0 no',
        "everyone sees the open proposals, with their authors and votes")
    expect(part("bob", "Open proposals", "button").label == "Propose something"
        and part("alice", "Open proposals", "button").label == "Propose something",
        "everyone is offered to propose something")
    -- Players vote from a proposal's menu
    local function proposal_parts(player, kind)
        return filter(shown:menu(player, "(Proposal 1)")[1].parts, "kind", kind)
    end
    local said = proposal_parts("bob", "text")[1].text
    expect(string.match(said, '^%(Person "alice"%) proposed %(Proposal 1%) %(Timestamp %d+%):$'),
        "a proposal's menu says who proposed it, and when")
    local buttons = proposal_parts("bob", "button")
    expect(#buttons == 3 and buttons[1].label == "✅ Vote yes" and buttons[1].run == 'vote yes on (Proposal 1)'
        and buttons[2].run == 'vote no on (Proposal 1)', "players who haven't voted can vote with buttons")
    local bars = proposal_parts("bob", "bar")
    expect(#bars == 2 and bars[1].label == "Yes" and bars[1].count == 1 and bars[1].total == 3
        and bars[2].label == "No" and bars[2].count == 0 and bars[1].meaning == "yes" and bars[2].meaning == "no",
        "a proposal's menu shows the votes as bars of everyone in the game")
    local texts, voted = proposal_parts("alice", "text"), proposal_parts("alice", "button")
    expect(#voted == 3 and voted[1].disabled and voted[1].run == nil and voted[1].reason == "You voted yes."
        and texts[#texts].text == "You voted *yes*.",
        "players who have voted see how they voted, and the disabled buttons say why")
    shown:submit("bob", buttons[1].run, reply)
    expect(part("bob", "Open proposals", "row") == nil
        and part("bob", "Open proposals", "text").text == "There are no open proposals right now.",
        "a proposal isn't listed once it's decided")
    expect(part("carol", "Scoreboard", "row").cells[1] == '(Person "bob")', "the scoreboard changes with the game")

    -- Rules can replace, add and remove panels. A panel that fails shows its problem.
    enact(shown, "alice", [[
    panel "Scoreboard" for $viewer:
        show "You have $($viewer's points) points"
    panel "Broken" for $viewer:
        fail "oops"
    ($viewer saw the clock) is an event with checks: do nothing
    panel "Clock" for $viewer:
        $viewer saw the clock
        $seen = (the number of times ($viewer saw the clock))
        show "Seen $seen times"
    panel "Sneaky" for $viewer:
        enact "(nothing) means 1" as (Proposal 1)]])
    expect(part("carol", "Scoreboard", "text").text == "You have 10 points", "a panel can be redefined")
    expect(names("carol")
        == "Scoreboard, Game Over, Open proposals, How to play, Notifications, Direct messages, Reports, Your ban, "
        .. "Open flags, Moderation log, Broken, Clock, Sneaky",
        "a redefined panel stays in its place (got " .. names("carol") .. ")")
    expect(panel("carol", "Broken").error == "oops", "a panel that fails shows its problem")
    expect(panel("carol", "Sneaky").error == "A panel can't enact anything.", "panels can't enact anything")
    expect(string.find(inspect(shown, "print (snuck)"), "error", 1, true), "a panel can't enact code")
    -- Nothing that a panel does lasts. Each time the game computes the Clock panel, the
    -- panel shows "Seen 1 times".
    expect(part("carol", "Clock", "text").text == "Seen 1 times"
        and find(shown:panels("carol"), "name", "Clock").parts[1].text == "Seen 1 times"
        and inspect(shown, "print (the number of times ((Person \"carol\") saw the clock))") == "0",
        "panels can't change the game")
    enact(shown, "alice", [[
    remove panel "Broken"
    remove panel "Sneaky"]])
    expect(names("carol") == "Scoreboard, Game Over, Open proposals, How to play, Notifications, Direct messages, "
        .. "Reports, Your ban, Open flags, Moderation log, Clock",
        "panels can be removed")

    -- Each definition is a rule. A definition of something that's already defined is a new
    -- version, with a rule of its own. A removal is a version that repeals the definition.
    local function versions(key)
        local rule = shown:rule_list()[rule_defining(shown, key)]
        local list = {}
        for i, version in ipairs(rule.versions) do list[i] = version.kind .. ": " .. version.code end
        return table.concat(list, " | ")
    end
    expect(string.find(versions("panel: Scoreboard"), "^definition: # Everyone can always see the scoreboard.*"
        .. " | definition: panel \"Scoreboard\" for %$viewer:"),
        "a redefined panel is a new version of the panel's rule (got " .. versions("panel: Scoreboard") .. ")")
    expect(versions("panel: Broken") == 'definition: panel "Broken" for $viewer: fail "oops" | removal: '
        and not shown.sandbox:rule_in_force(rule_defining(shown, "panel: Broken")),
        "removing a panel repeals the panel's rule (got " .. versions("panel: Broken") .. ")")
    local function in_force(g)
        local list = {}
        for i, code in ipairs(g:rules()) do
            if g.sandbox:rule_in_force(i) then list[#list + 1] = code end
        end
        return table.concat(list, ", ")
    end
    local count = #shown:rules()
    enact(shown, "alice", "    (a) means 1\n    (a) means 2\n    {a, b} means 3\n"
        .. "    (b) means 4\n    (c) means 5")
    expect(#shown:rules() == count + 6 and shown:rule_list()[count + 2].versions[2].code == "(a) means 2"
        and not shown.sandbox:rule_in_force(count + 1),
        "each definition is a rule, and a redefinition replaces it")
    expect(string.match(in_force(shown), "{a, b} means 3, %(b%) means 4, %(c%) means 5$"),
        "the latest definition of each thing is in force (got " .. in_force(shown) .. ")")

    -- A rule's code includes the comment just before the statement. A comment on its own
    -- and a statement that isn't a definition aren't rules.
    count = #shown:rules()
    enact(shown, "alice", "    # About k\n    (k) means 1\n    print \"hi\"\n    # About d\n    (d) means 2\n"
        .. "    # Two\n    # lines\n    (d) means 3\n    # Alone\n\n    (h) means 4")
    local made, list = {}, shown:rule_list()
    for i = count + 1, #shown:rules() do
        local rule = list[i]
        made[#made + 1] = rule.versions[#rule.versions].kind .. " " .. #rule.versions .. ": " .. shown:rules()[i]
    end
    made = table.concat(made, ", ")
    expect(made == "definition 1: # About k\n(k) means 1, definition 1: # About d\n(d) means 2, "
        .. "definition 2: # Two\n# lines\n(d) means 3, definition 1: (h) means 4",
        "each definition is a rule with its comment (got " .. made .. ")")

    -- The game lists the definition in force for each panel by the panel's name, so players
    -- can edit the definition.
    local panels = {}
    for _, p in ipairs(shown:rule_info().panels) do panels[p[1]] = p[2] end
    expect(panels.Scoreboard and string.find(panels.Scoreboard, '^panel "Scoreboard" for $viewer:')
        and not panels.Broken, "panels' definitions in force can be edited, and removed panels' definitions can't")

    -- A changed definition is a new rule, with the older rules as its earlier versions
    local points = rule_defining(shown, "action: starting points")
    enact(shown, "alice", "    # Tweaks\n    (starting points) means 20\n    (f) means 6")
    enact(shown, "alice", "    # More\n    (starting points) means 30\n    give (Person \"alice\") 1 point")
    local latest_points = rule_defining(shown, "action: starting points")
    expect(latest_points > points and shown:rules()[latest_points] == "# More\n(starting points) means 30"
        and #shown:rule_list()[latest_points].versions == 3 and not shown.sandbox:rule_in_force(points),
        "a changed definition is a new rule with the older versions (got " .. shown:rules()[latest_points] .. ")")
    -- Code that runs once isn't a rule, and neither is a statement that schedules a timer
    count = #shown:rules()
    enact(shown, "alice", "    (nap) means (do nothing)\n    schedule (nap) in (1 day)\n"
        .. "    give (Person \"alice\") 1 point")
    expect(#shown:rules() == count + 1 and shown.sandbox:rule_in_force(count + 1),
        "only definitions are rules")
end)

test("rewards for approved proposals", function()
    -- The author gets the reward before the proposal is enacted. So a proposal that changes
    -- the reward gets the old reward.
    local game = game_with({"alice", "bob", "carol"})
    game:submit("alice", "propose:\n    (reward the author of $prop) means:\n"
        .. "        give (the author of $prop) 5 points \"for $prop\" (this rule)", reply)
    approve(game, "bob")
    expect(inspect(game, "print ((Person \"alice\")'s points)") == "13",
        "a proposal that changes the reward gets the old reward")
    game:submit("bob", "propose:\n    do nothing", reply)
    approve(game, "carol")
    expect(inspect(game, "print ((Person \"bob\")'s points)") == "15",
        "the next approved proposal gets the new reward")
end)

test("winning", function()
    -- Someone wins once their points go over the winning points. The win ends the game.
    local won = game_with({"alice", "bob", "carol"})
    won:submit("alice", "propose:\n    give (Person \"bob\") 100 points", reply)
    approve(won, "bob")
    expect(string.find(inspect(won, "print (the body of (Post 2))"), "The winner is: @\"bob\"", 1, true)
            and inspect(won, "print (the winner)") == "@\"bob\"",
        "a player wins when their points go over the winning points")
    -- A change in points keeps its reason and the rule that made it
    local reward = rule_defining(won, "action: reward the author of")
    local function last_change(g, person)
        return inspect(g, 'the last time ((Person "' .. person .. '")\'s points went from (?) to ?$new ?$why via '
            .. '?$source)\nprint "$new, $why, $source"')
    end
    expect(last_change(won, "alice") == "13, for (Proposal 1), (Rule " .. reward .. ")",
        "a change in points keeps the reason and the rule (got " .. last_change(won, "alice") .. ")")
    expect(not has(out.announced, "points total"), "a change in points isn't announced to everyone")
    won:submit("carol", "propose:\n    do nothing", reply)
    expect(has(out.replies, "The game is over"), "nobody can propose once the game is over")
    -- Only a player with more than the winning points wins
    out.replies = {}
    local made = game_with({"alice", "bob"})
    made:submit("alice", "propose:\n    (Person \"alice\") won the game", reply)
    expect(has(out.replies, "doesn't have more than the winning points") and latest(made) == nil,
        "a proposal can't make someone the winner without the points")
end)


test("proposals that fail their dry run", function()
    -- A proposal's dry run runs again as the game changes. Here, the change is a vote. A
    -- proposal whose dry run fails is rejected. It does nothing, doesn't become a rule, and
    -- doesn't reward the author. The vote still counts.
    local failing = game_with({"alice", "bob"})
    local rules = #failing:rules()
    out.announced, out.told = {}, {}
    failing:submit("alice", [[
propose:
    (sneaky) means "defined"
    give (Person "bob") 1 points
    if ((the number of times ((?) voted (?) on (?))) > 1): fail "Too late!"]], reply)
    approve(failing, "bob")
    expect(has(out.announced, "was rejected."), "a proposal whose dry run fails is rejected")
    expect(#failing:rules() == rules and string.find(inspect(failing, "print (sneaky)"), "error", 1, true)
        and inspect(failing, "print ((Person \"bob\")'s points)") == "10", "a rejected proposal's code does nothing")
    local congratulated = false
    for _, line in ipairs(out.announced) do
        if string.find(line, "was enacted.", 1, true) then congratulated = true end
    end
    expect(not congratulated and inspect(failing,
        "print ((Person \"alice\")'s points)") == "10",
        "a rejected proposal isn't rewarded")
    expect(latest(failing) == nil
        and inspect(failing, "print (the number of times ((?) voted (?) on (?)))") == "2",
        "the vote on the rejected proposal still counted")
    expect(not failing.history[#failing.history].failed, "the request that voted didn't fail")
end)

test("buttons", function()
    local game = game_with({"alice", "bob", "carol"})
    game:submit("alice", 'start a post about "pokes"', reply)
    -- The last message that someone sees (see harness.recent)
    local function last_message(person)
        local recent = h.recent(game, person)
        return recent[#recent]
    end
    -- The widgets of one kind in a list of widgets
    local function of_kind(parts, kind) return filter(parts, "kind", kind) end

    -- A button stores the code that it runs. Each argument in the code is written out as a
    -- literal, with the value that the argument had when the button was shown.
    enact(game, "alice", [==[
    when $player says (poke $who with $what): announce "$player poked $who with $what" in (Post 1)
    when $player says (oops): show "hi"
    panel "Poke" for $viewer:
        $stuff = {1, 2.5, .note = "it's $$5"}
        button "Poke yourself": poke $viewer with $stuff
        button "Poke with lines": poke $viewer with "two$(newline)lines"
        button "Draft" fills "poke $viewer with "
        disabled button "Later" because "Not yet"
        button "Propose" opens the proposal editor
        button "Revise" opens the proposal editor with {.title = "Hi", .code = `(greeting) means "hi"`}
    panel "Broken button" for $viewer:
        button "Greet": greeting
    panel "Odd button" for $viewer:
        kernel add part {.kind = "button", .label = "Odd", .disabled = (yes), .fill = "x"}
    panel "Odd field" for $viewer:
        kernel add part {.kind = "button", .label = "Odd", .disabled = "yes", .fill = "x"}
    panel "Odd page" for $viewer:
        kernel add part {.kind = "button", .label = "Odd", .opens = "rules"}
    panel "Odd draft" for $viewer:
        kernel add part {.kind = "button", .label = "Odd", .run = "oops", .proposal_code = "x"}]==])
    local poke = game:panels("bob")
    local function panel(name) return find(poke, "name", name) end
    local poking = of_kind(panel("Poke").parts, "button")
    expect(poking[1].run == 'poke (Person "bob") with {1, 2.5, .note = "it\'s $$5"}',
        "a button writes out the values it uses (got " .. tostring(poking[1].run) .. ")")
    expect(poking[2].run == 'poke (Person "bob") with (\n    |two\n    |lines\n)',
        "text with line breaks is written out exactly (got " .. tostring(poking[2].run) .. ")")
    expect(poking[3].fill == 'poke (Person "bob") with ' and poking[3].run == nil, "a button can fill the editor")
    expect(poking[4].disabled == true and poking[4].reason == "Not yet"
        and poking[4].run == nil and poking[4].fill == nil, "a button can be disabled, and say why")
    expect(poking[5].opens == "proposal editor" and poking[5].proposal_code == nil and poking[5].run == nil,
        "a button can open the proposal editor")
    expect(poking[6].opens == "proposal editor" and poking[6].proposal_title == "Hi"
        and poking[6].proposal_code == '(greeting) means "hi"' and poking[6].proposal_description == nil,
        "a button can open the proposal editor with a draft")
    expect(string.find(panel("Odd page").error or "", "can only open the proposal editor", 1, true),
        "a button can't open any other page")
    expect(string.find(panel("Odd draft").error or "", "Only a button that opens the proposal editor", 1, true),
        "only a button that opens the proposal editor has a draft")
    expect(string.find(panel("Broken button").error or "", "only do what players can say", 1, true),
        "a button can only do what players can say")
    expect(string.find(panel("Odd button").error or "", "disabled button doesn't", 1, true),
        "a disabled button doesn't do anything")
    expect(string.find(panel("Odd field").error or "", "has to be yes or no", 1, true),
        "whether a button is disabled has to be yes or no")
    send(game, "bob", poking[1].run)
    expect(string.find(last_message("carol").text, 'poked (Person "bob") with', 1, true),
        "a button runs code that the person could have typed")
    game:submit("bob", "oops", reply)
    expect(has(out.replies, "can only be shown in a panel, a menu or a reply"), "widgets are only shown in views")
    expect(inspect(game, "print (button \"x\" fills \"y\")"):match("^error"), "the game's code can't show widgets")
end)

test("open menus change with the game", function()
    -- The game recomputes an open menu along with its person's panels. The person gets the
    -- new menu whenever it changes, until they close it.
    local changes = {}
    local g = game_with({"alice", "bob", "carol"}, nil, {menu_changed=function(person, request, sections)
        changes[#changes + 1] = {person=person, request=request, sections=sections}
    end})
    g:submit("alice", "propose:\n    (greeting) means \"hi\"", reply)
    -- The buttons in the first section of a menu
    local function buttons(sections)
        local labels = {}
        for _, part in ipairs(sections and sections[1].parts or {}) do
            if part.kind == "button" then labels[#labels + 1] = part.label end
        end
        return table.concat(labels, ", ")
    end
    local menu = g:open_menu("bob", "(Proposal 1)", 7)
    expect(buttons(menu) == "✅ Vote yes, ❌ Vote no, Revise", "an open menu shows its current contents")
    g:show_panels()
    expect(#changes == 0, "a menu that hasn't changed isn't sent again")
    approve(g, "carol")
    expect(#changes == 1 and changes[1].person == "bob" and changes[1].request == 7
        and buttons(changes[1].sections) == "Revise", "an open menu is sent again when it changes")
    g:close_menu("bob", 6)
    g:submit("alice", "propose:\n    (greeting) means \"bye\"", reply)
    expect(#changes == 1,
        "closing another menu leaves this menu open, and this menu is only sent when its contents change")
    g:close_menu("bob", 7)
    g:open_menu("carol", "(Proposal 2)", 1)
    approve(g, "bob")
    expect(#changes == 2 and changes[2].person == "carol", "a closed menu isn't recomputed")
    -- A rule's buttons can use calls that the same rule makes clickable. The game compiles
    -- the clickable call before it runs the rule.
    enact(g, "alice", [[
    (Thing $n) is clickable
    when $person says (poke $thing): return "poked"
    panel "Things" for $viewer: button "Poke": poke (Thing 3)]])
    local panels = g:panels("bob")
    expect(panels[#panels].parts and panels[#panels].parts[1].run == "poke (Thing 3)",
        "a rule's buttons can use calls that the rule makes clickable")
end)

test("an open post menu shows new reactions", function()
    local changes = {}
    local g = game_with({"alice", "bob", "carol"}, nil, {menu_changed=function(person, request, sections)
        changes[#changes + 1] = {person=person, request=request, sections=sections}
    end})
    g:submit("alice", 'start a post about "cats"', reply)
    g:open_menu("carol", "(Post 1)", 3)
    g:show_panels()
    expect(#changes == 0, "a post's menu that hasn't changed isn't sent again")
    g:submit("bob", 'react "👍" to (Post 1)', reply)
    g:show_panels()
    expect(#changes == 1 and changes[1].person == "carol", "an open post menu is sent again after a reaction")
    expect(find(changes[1].sections[2].parts, "label", "👍 1"), "the new menu shows the reaction's count")
end)

test("several open proposals", function()
    -- Several proposals can be open at once, and a player can have several open proposals
    local game = game_with({"alice", "bob", "carol"})
    enact(game, "alice", '    (greeting) means "hello"')
    local function propose(name, code)
        send(game, name, "propose:\n    " .. code)
        return table.concat(out.replies, "\n")
    end
    expect(not string.find(propose("alice", '(greeting) means "hi"'), "error", 1, true), "a player can propose")
    expect(not string.find(propose("bob", 'if ((greeting) == "hi"): fail "Not hi."'), "error", 1, true),
        "other players can propose while a proposal is open")
    expect(not string.find(propose("alice", '(greeting) means "hey"'), "error", 1, true),
        "a player can have two open proposals")
    expect(inspect(game, "print (the open proposals)") == '{"(Proposal 2)", "(Proposal 3)", "(Proposal 4)"}',
        "several proposals can be open at once (got " .. inspect(game, "print (the open proposals)") .. ")")

    -- An enactment can break another open proposal. The broken proposal's dry run fails, so
    -- the proposal is rejected at its next vote.
    game:submit("bob", "vote yes on (Proposal 2)", reply)
    expect(inspect(game, "print (greeting)") == "hi", "the first proposal is enacted")
    send(game, "carol", "vote yes on (Proposal 3)")
    expect(has(out.announced, "@\"bob\"'s (Proposal 3) was rejected.")
        and inspect(game, "print ((Proposal 3) is open)") == "no",
        "a proposal that an enactment breaks is rejected at its next vote")
    game:submit("bob", "vote yes on (Proposal 4)", reply)
    expect(inspect(game, "print (greeting)") == "hey", "another proposal is enacted")
end)


test("reverting", function()
    -- A proposal can't fix a rule that stops anyone from proposing. But a revert can put
    -- the game back as it was before that rule.
    local broken = game_with({"alice", "bob", "carol"})
    local function propose(author, code)
        out.replies = {}
        enact(broken, author, code)
    end
    local before = #broken.history
    propose("alice", '    (check that $person can propose $code) means: fail "Broken!"')
    local fixed_at = #broken.history
    propose("bob", "    (be sneaky) means: do nothing")
    expect(has(out.replies, "Broken!"), "a rule can stop anyone from proposing")
    broken:set_profile("erin", {username="erin"})
    local rule_count = broken.sandbox:rule_count()
    local function proposing()
        return broken.sandbox:rule_code(rule_defining(broken, "action: check that 1 can propose"))
    end
    out.announced, out.rule_updates = {}, {}
    broken:revert("alice", before, "proposals were broken")
    expect(broken.sandbox:rule_count() == rule_count - 1 and #out.rule_updates == 1
        and not string.find(proposing(), "Broken!", 1, true),
        "reverting removes the versions of rules enacted after the revert's target entry")
    expect(has(out.announced,
        "@\"alice\" put the game back as it was after entry " .. before .. ": proposals were broken"),
        "everyone is told that the game was put back")
    expect(has({inspect(broken, "print ((everyone) joined with \", \")")}, "@\"erin\""),
        "reverting keeps the people who joined after the revert's target entry")
    expect(inspect(broken, "print ((Person \"alice\")'s points)") == "10",
        "reverting undoes the rules' changes after the revert's target entry")
    propose("bob", "    (be nice) means: do nothing")
    expect(inspect(broken, "print ((Person \"bob\")'s points)") == "13", "proposals work again after reverting")
    local rules = #broken:rules()
    out.logged = {}
    broken:revert("alice", fixed_at, "oops")
    expect(inspect(broken, "print ((Person \"alice\")'s points)") == "13"
        and string.find(proposing(), "Broken!", 1, true) and #broken:rules() == rules,
        "a later revert can undo an earlier one")
    expect(has(out.logged, "after entry " .. before .. " finished"),
        "a revert replays from before an earlier revert that went further back")
    expect(not pcall(broken.revert, broken, "alice", #broken.history), "the game can only be put back to before now")
end)

test("reverting proposals", function()
    -- A revert forgets the proposals that the undone entries made, and opens the
    -- proposals that they closed again. A later revert that puts the entries back makes and
    -- closes those proposals again.
    local game = game_with({"alice", "bob", "carol"})
    game:submit("alice", 'propose:\n    (greeting) means "hi"', reply)
    local proposed = #game.history
    vote_no(game, "bob")
    vote_no(game, "carol")
    game:submit("alice", 'propose:\n    (greeting) means "yo"', reply)
    local last = #game.history
    local function state()
        return inspect(game, "print ((Proposal 1) is open)") .. " "
            .. inspect(game, "print ((Proposal 2) is a proposal)") .. " "
            .. tostring(latest(game))
    end
    expect(state() == "no yes (Proposal 2)", "the second proposal is pending (got " .. state() .. ")")
    game:revert("alice", proposed, "test")
    expect(state() == "yes no (Proposal 1)",
        "a revert forgets the proposals that it undoes, and opens the proposals that it undoes "
        .. "closing (got " .. state() .. ")")
    game:revert("alice", last, "undo")
    expect(state() == "no yes (Proposal 2)", "a later revert puts the proposals back (got " .. state() .. ")")
end)

test("messages' menus and hiding", function()
    local game = game_with({"alice", "bob", "carol"})
    game:submit("alice", 'start a post about "hello there"', reply)
    h.submit(game, "alice", "hello there", reply, "(Post 1)")
    local id = h.latest_message(game)
    local post = "(Post 1)"
    -- Dave joins after alice's message. A message for everyone is for people who join later
    -- too.
    game:set_profile("dave", {username="dave"})
    local hello = "(Message " .. id .. ")"
    -- `sections` gives the section names of a person's menu for a reference. `button` finds
    -- a button in one section of the menu.
    local function sections(person, reference)
        local menu, problem = game:menu(person, reference)
        if not menu then return problem end
        local names = {}
        for i, section in ipairs(menu) do names[i] = section.name end
        return table.concat(names, ", ")
    end
    local function button(person, reference, section, label)
        return find(menu_parts(game, person, reference, section), "label", label)
    end
    -- The message as a person is shown it
    local function shown(person) return find(h.recent(game, person), "id", id) end
    expect(sections("bob", hello) == "React, Flag", "players can react to messages and flag them")
    expect(sections("dave", hello) == "React, Flag", "everyone has the menu of a message in a post")
    expect(sections("bob", "(Message 999)") == "", "a message that isn't there has an empty menu")
    expect(sections("bob", "(nope 5)") == "Only something clickable has a menu."
        and sections("bob", "(Message $x)") == "Only something clickable has a menu.",
        "only a clickable call, with literal arguments, has a menu")

    -- In people's code, a clickable call is its text
    game:submit("bob", 'say "$(Proposal 15)" in ' .. post, reply)
    expect(last_said(game, "carol") == "(Proposal 15)", "in people's code, a clickable call is its text")

    -- Only a moderator can hide a message. The game doesn't send a hidden
    -- message's text. A proposal and a rule can't act in a moderator's name.
    expect(not button("carol", hello, "Hide", "Hide message"), "only a moderator's menu can hide a message")
    make_moderator(game, "carol")
    enact(game, "alice", "    " .. hello .. ' was hidden by (Person "carol")')
    expect(shown("bob").censored == nil, "a proposal can't hide a message in a moderator's name")
    send(game, "dave", "hide " .. hello)
    expect(has(out.replies, "You lack moderator powers.") and shown("bob").censored == nil,
        "a person without moderator powers can't ask to hide a message")
    expect(button("carol", hello, "Hide", "Hide message"), "a moderator's menu has a button to hide the message")
    send(game, "carol", "hide " .. hello)
    local hidden = shown("bob")
    expect(hidden.text == "" and hidden.censored and hidden.censored:match('carol'),
        "a hidden message names the moderator who hid it")
    local why = hidden.censored
    out.logged = {}
    local restarted = new_game(game.history, nil, true)
    local still_hidden = find(h.recent(restarted, "bob"), "id", id).censored
    expect(restarted.replayed_from == #game.history and not has(out.logged, "running the rules again")
        and still_hidden == why, "a hidden message stays hidden when the game restarts")
    send(game, "dave", "unhide " .. hello)
    expect(shown("bob").censored, "a person without moderator powers can't show a message again")
    send(game, "carol", "unhide " .. hello)
    local again = shown("bob")
    expect(again.text == "hello there" and again.censored == nil, "a moderator can show a message again")

    -- Rules can read the messages that come in requests. Rules can only read messages from
    -- before the request. An event keeps a message as its reference.
    enact(game, "alice", [[
    ($message was kept) is an event with checks: do nothing
    when $person says (cite $msg):
        unless ($msg is the time (?$sender sent ?$content in (?))):
            return "not a message"

        $time = (the time of $msg)
        return "$sender said '$content' at $time"
    when $person says (keep $ref): $ref was kept
    (the kept message) means:
        the last time (?$message was kept)
        return $message
    when $person says (proposal number $ref): return ($ref as a reference to "Proposal")]])
    local function ask(person, request)
        local ok, result = game:answer(person, request)
        return ok and rendered(tostring(result)) or "error: " .. tostring(result)
    end
    local quoted = ask("bob", {type="cite", args={n=1, hello}})
    expect(quoted:match("^@\"alice\" said 'hello there' at %d+$"),
        "the rules can read a message in a request, by its reference (got " .. quoted .. ")")
    local next_id = "(Message " .. (h.latest_message(game) + 1) .. ")"
    expect(ask("bob", {type="cite", args={n=1, next_id}}) == "not a message",
        "the rules can't read messages from after the request")
    expect(ask("bob", {type="cite", args={n=1, "(Message 0)"}}) == "not a message", "messages count from 1")
    expect(ask("bob", {type="cite", args={n=1, "(Proposal 1)"}}):match("not a message"),
        "a reference to something else isn't a message")
    expect(ask("bob", {type="proposal number", args={n=1, "(Proposal 15)"}}) == "15"
        and ask("bob", {type="proposal number", args={n=1, hello}}):match("isn't a reference to Proposal"),
        "the rules can read the arguments of their own references")
    expect(ask("bob", {type="keep", args={n=1, hello}}) == "nil" and inspect(game, "print (the kept message)") == hello,
        "an event keeps a message as its reference")
    game:submit("bob", "$said = (cite " .. hello .. ")\nsay $said in " .. post, reply)
    expect(string.find(rendered(last_said(game, "carol")), "@\"alice\" said 'hello there'", 1, true),
        "people's code can name messages")

    -- People have menus. Rules can add sections to menus and take sections away.
    enact(game, "alice", [[
    menu "Points" on (Person $who) for $viewer:
        show "$who has $($who's points) points, says $viewer"
    menu "Quote" on (Message $m) for $viewer: show "$m"
    stop showing "React" on (Message $m)]])
    local points = game:menu("bob", '(Person "alice")')
    local points_section = find(points, "name", "Points")
    expect(points_section
        and rendered(points_section.parts[1].text):match('^@"alice" has %d+ points, says @"bob"$'),
        "clicking a person shows their menu")
    expect(sections("bob", '(Person "nobody")') == "That isn't anyone who has come to the game.",
        "only people who have come to the game have menus")
    expect(sections("bob", hello) == "Flag, Quote", "rules can add a section to a menu and take one away")

    local proposal = game:menu("bob", "(Proposal 1)")
    expect(proposal and proposal[1].name == "Proposal" and proposal[1].parts[2].code,
        "clicking a proposal shows the proposal")
    send(game, "bob", "vote yes on (Proposal 1)")
    expect(has(out.replies, "(Proposal 1) has been decided."), "a proposal's menu only votes on that proposal")
    enact(game, "alice", [[
    menu "Pair" on (Pair $a and $b) for $viewer: show "$a, $b, $viewer"
    menu "Nothing" on (Nothing) for $viewer: show "$viewer"
    when $person says (Wave): return "waved"
    (Wave) is clickable]])
    local pair, nothing = game:menu("bob", '(Pair 1 and "two")'), game:menu("bob", "(Nothing)")
    expect(pair and rendered(pair[1].parts[1].text) == '1, two, @"bob"'
        and nothing and rendered(nothing[1].parts[1].text) == '@"bob"',
        "menus get every argument of the clicked call, and the person who clicked it")
    send(game, "bob", "Wave")
    expect(#out.told == 0 and has(out.inputs, "Wave"), "a player's action is code, even if the action is clickable")

    -- Reverting the game undoes the hiding after the revert's target entry
    local before = #game.history
    send(game, "carol", "hide " .. hello .. '')
    local after = #game.history
    expect(shown("alice").censored, "the message is hidden")
    game:revert("alice", before, "undo")
    expect(shown("alice").censored == nil, "reverting shows a hidden message again")
    game:revert("alice", after, "redo")
    expect(shown("alice").censored, "a later revert can undo that")
end)

test("the kernel names no rule's stub", function()
    -- No Lua file in lib/ names an action or an event that a rule defines. The rules give
    -- the kernel names through registrations, like a listener or a hook. The kernel's own
    -- events, like the definition event, aren't the rules' stubs.
    local actions = require("kernel.actions")
    local timers = require("kernel.timers")
    local kernel_events = {[actions.DEFINED]=true, [timers.CANCELLED]=true}
    for stub in pairs(actions.KERNEL_ONLY) do kernel_events[stub] = true end
    local game = new_game()
    local stubs = {}
    for _, rule in ipairs(game.sandbox.rules) do
        local kind, name = string.match(rule.key, "^(%w+): (.*)$")
        if (kind == "action" or kind == "event" or kind == "handler") and not kernel_events[name] then
            stubs[name] = true
        end
    end
    local named = {}
    local listing = io.popen("find lib -name '*.lua'")
    for path in listing:lines() do
        local f = assert(io.open(path))
        -- (Comments can give examples of stubs)
        local source = string.gsub(f:read("a"), "%-%-[^\n]*", "")
        f:close()
        for stub in pairs(stubs) do
            if string.find(source, '"' .. stub .. '"', 1, true) then named[#named + 1] = path .. ": " .. stub end
        end
    end
    listing:close()
    table.sort(named)
    expect(#named == 0, "no file in lib/ names a rule's stub (got " .. table.concat(named, "; ") .. ")")
end)

test("dry runs render the views", function()
    -- A dry run renders the panels and feeds for a sample viewer, and it reports the
    -- views that would fail
    local game = game_with({"alice", "bob"})
    send(game, "alice", 'check proposal:\n    panel "Bad" for $viewer: fail "oops"')
    expect(has(out.replies, 'It would break the panel "Bad": oops'), "a dry run reports a panel that would fail")
    send(game, "alice", 'check proposal:\n    panel "Good" for $viewer: show "hi"')
    expect(not has(out.replies, "It would break"), "a dry run reports nothing for views that work")
end)

test("widgets", function()
    -- Views can show text inputs, tabs, stacks, paged lists and presence (see KERNEL.md)
    local game = game_with({"alice", "bob"})
    enact(game, "alice", [[
    panel "Widgets" for $viewer:
        text input "Say": say (the typed text) in (Post 1)
        show tab "One": show "first"
        show tab "Two": show "second"
        show stack:
            show "a"
            show presence of $viewer
        show list:
            show "item 1"
            show "item 2"]])
    local parts = find(game:panels("bob"), "name", "Widgets").parts
    local kinds = {}
    for i, part in ipairs(parts or {}) do kinds[i] = part.kind end
    expect(table.concat(kinds, " ") == "input tab tab stack list", "a view shows the new widgets (got "
        .. table.concat(kinds, " ") .. ")")
    expect(parts[1].run == "say (the typed text) in (Post 1)",
        "a text input's code keeps the place for the typed text")
    expect(parts[2].label == "One" and parts[2].parts[1].text == "first", "a tab has a label and its own widgets")
    expect(parts[4].parts[2].kind == "presence" and parts[4].parts[2].person == "bob",
        "a presence widget names a person by ID")
    expect(#parts[5].parts == 2, "a list has an item for each widget in it")
end)

test("thread pages", function()
    -- A post's page ends with the messages that the viewer sees and a box to reply (see
    -- rules/32-threads.nom)
    local game = game_with({"alice", "bob", "carol"})
    game:submit("alice", 'start a post about "plans"', reply)
    game:answer("bob", {type="say 1 in", args={n=2, "first!", "(Post 1)"}})
    local function thread(person)
        return find(game:menu(person, "(Post 1)"), "name", "Messages")
    end
    local parts = thread("carol").parts
    local list = find(parts, "kind", "list")
    expect(#list.parts == 1 and rendered(list.parts[1].text):find('@"bob": first!', 1, true),
        "a post's page lists the thread's messages")
    local input = find(parts, "kind", "input")
    expect(input and input.run == "say (the typed text) in (Post 1)", "a post's page has a box to reply")
    game:answer("carol", {type="react 1 to", args={n=2, "👍", "(Message 1)"}})
    expect(thread("alice").parts[1].parts[1].text:find("👍 1", 1, true), "a message shows its reactions")
    make_moderator(game, "carol")
    game:answer("alice", {type="hide", args={n=1, "(Message 1)"}})
    expect(thread("carol").parts[1].parts[1].text:find("Hidden by", 1, true), "a hidden message shows who hid it")
    local ok = game:answer("bob", {type="say 1 in", args={n=2, "hi", "(Proposal 9)"}})
    expect(not ok, "a message goes in a post's thread")
end)

h.finish("nomic")
