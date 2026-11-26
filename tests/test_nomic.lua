-- Plays games of Nomic with the starting rules in rules/*.nom (see harness.lua).
package.path = "tests/?.lua;" .. package.path
local h = require("harness")
local Game = require("nomic")
local analysis = require("rule_analysis")
local store = require("store")

local out, test, expect, has, inspect = h.out, h.test, h.expect, h.has, h.inspect
local new_game, game_with, join, reply = h.new_game, h.game_with, h.join, h.reply
local last_said, rendered, rule_defining, ignore, QUIET = h.last_said, h.rendered, h.rule_defining, h.ignore, h.QUIET
local hourly, history_from = h.hourly, h.history_from

-- The open proposal that was made last, or nil (see (the open proposals))
local function latest(g)
    local _, open = g.sandbox:run("return (the open proposals)", QUIET)
    return open[#open]
end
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
local function enact(g, author, code)
    g:submit(author, "propose:\n" .. code, reply)
    local prop = latest(g)
    for _, name in ipairs(g:everyone_ids()) do
        if inspect(g, "print (" .. tostring(prop) .. " is open)") ~= "yes" then return end
        if name ~= author then g:submit(name, "vote yes on " .. prop, reply) end
    end
end


test("voting on proposals", function()
    -- Everyone can vote on a proposal. The author's vote passes a proposal only when no
    -- other player can vote.
    local game = new_game()
    join(game, "bob")
    game:submit("bob", [[
propose:
    (farewell) means "bye"]], reply)
    expect(has(out.announced, "Congratulations @\"bob\"! Your proposal has been accepted!"),
        "a lone player can pass a proposal")
    local rule_count = #game:rules()
    for _, name in ipairs({"alice", "carol", "dave"}) do join(game, name) end
    out.announced, out.replies = {}, {}
    game:submit("bob", [[
propose:
    (greeting) means "hi"]], reply)
    expect(has(out.announced, "@\"bob\" proposed (Proposal 2):"), "proposals are announced, with their numbers")
    expect(inspect(game, "print (greeting)") ~= "hi", "proposals aren't enacted before the vote")
    out.replies = {}
    approve(game, "bob")
    expect(has(out.replies, "You've already voted on (Proposal 2)."), "a proposal's author has already voted on it")
    expect(not has(out.announced, "accepted"), "a proposal's author can't pass it alone")
    approve(game, "alice")
    expect(not has(out.announced, "accepted"), "a proposal isn't decided early while the other players could tie it")
    approve(game, "carol")
    expect(has(out.announced, "Congratulations @\"bob\"! Your proposal has been accepted!"),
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
    give (the author of $prop) 5 points (because "a successful proposal")

(bonus) means 1]]
    game:submit("alice", "propose:\n" .. string.gsub(code, "\n", "\n    "):gsub("^", "    "), reply)
    local changes
    for _, message in ipairs(game:recent("bob")) do
        for _, part in ipairs(message.parts or {}) do
            if part.kind == "change" then changes = changes or {} changes[#changes + 1] = part end
        end
    end
    expect(changes and #changes == 2, "a proposal is announced as its changes (got " .. #(changes or {}) .. ")")
    if not changes then return end
    expect(changes[2].old == nil and string.match(changes[2].code, "^%s*%(bonus%) means 1$"),
        "what a proposal adds replaces nothing")
    expect(changes[1].rule == rule_defining(game, "action reward the author of") and changes[1].amends
            and string.find(changes[1].old or "", "give (the author of $prop) 3 points", 1, true)
            and string.find(changes[1].code, "give (the author of $prop) 5 points", 1, true),
        "a redefinition shows the replaced definition's code and rule (got " .. tostring(changes[1].old) .. ")")
    expect(string.find(changes[1].old or "", "^# A proposal's author gets points for a successful proposal"),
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
    local last
    for _, message in ipairs(game:recent("bob")) do
        for _, part in ipairs(message.parts or {}) do
            if part.kind == "change" then last = part end
        end
    end
    expect(last and last.code == "(target) means 2" and last.old == "(target) means 1",
        "the definition that a proposal replaces in a big rule is shown (got " .. tostring(last and last.old) .. ")")
    -- A statement that only runs once is marked with `once`. A definition and a declaration
    -- aren't.
    local added = game.sandbox:changes('(shout) means "hey"\n($p shouted) is an event\ndo nothing')
    expect(#added == 3 and not added[1].once and not added[2].once and added[3].once,
        "only a statement that runs once is marked as running once")
end)

test("threads", function()
    -- Each thread is about something clickable, like a proposal. A thread starts with its
    -- first message, and the game starts a proposal's thread.
    local game = game_with({"alice", "bob", "carol"})
    game:submit("alice", 'propose:\n    # A greeting\n    (greeting) means "hi"', reply)
    local threads = game:threads("carol")
    expect(#threads == 1 and threads[1].thread == "(Proposal 1)", "a proposal's thread starts as voting opens")
    expect(game:titles()["(Proposal 1)"] == "Proposal 1: A greeting", "a proposal is titled with its first line")
    -- Table talk from a thread's page goes in the thread, not in the general chat.
    local function texts(person, thread)
        local list = {}
        for _, message in ipairs(game:recent(person)) do
            if message.thread == thread then list[#list + 1] = message.text end
        end
        return table.concat(list, "\n")
    end
    game:submit("bob", "looks good", reply, "(Proposal 1)")
    local first = game.chat:latest()
    game:submit("bob", "but why?", reply, "(Proposal 1)")
    expect(texts("carol", "(Proposal 1)") == "Voting on (Proposal 1) is open. Discuss it here.\nlooks good\nbut why?",
        "table talk from a thread goes in the thread")
    expect(not string.find(texts("carol"), "looks good", 1, true), "table talk from a thread isn't in the general chat")
    threads = game:threads("carol")
    expect(#threads == 1 and threads[1].thread == "(Proposal 1)" and threads[1].last > first,
        "each thread says when someone last spoke in it")
    game:submit("bob", "and this rule?", reply, "(Rule 1)")
    expect(game:threads("carol")[1].thread == "(Rule 1)", "the most recently active thread comes first")
    -- Everyone can read a thread, even people who join later. Private messages in the
    -- thread are only for their recipients.
    game:submit("bob", '(Person "alice"): just between us', reply, "(Proposal 1)")
    join(game, "dave")
    expect(string.find(texts("dave", "(Proposal 1)"), "looks good", 1, true)
        and not string.find(texts("dave", "(Proposal 1)"), "just between us", 1, true)
        and string.find(texts("alice", "(Proposal 1)"), "just between us", 1, true),
        "someone who joins later can read a thread, but not its private messages")
    expect(game:threads("dave")[1].last > 0, "someone who joins later sees when someone last spoke in a thread")
    local in_thread
    for _, message in ipairs(game:recent("dave")) do
        if message.thread == "(Proposal 1)" then in_thread = message end
    end
    expect(game:menu("dave", "(Message " .. in_thread.id .. ")") ~= nil,
        "someone who joins later has menus for a thread's messages")
    out.replies = {}
    game:submit("bob", "hi", reply, "(Nothing 9)")
    expect(has(out.replies, "error: There's no thread about (Nothing 9)"), "only something clickable has a thread")
    out.replies = {}
    game:submit("bob", "hi", reply, "(Proposal 1 2)")
    expect(has(out.replies, "error: There's no thread about (Proposal 1 2)"),
        "a thread's reference has as many arguments as the clickable action")
    expect(string.find(inspect(game, 'post (system message "hi") to (everyone) in "hello"'),
        "has to be about something clickable", 1, true), "the rules can only post in threads about clickable things")
    -- A proposal's outcome goes in the general chat and in the proposal's thread
    vote_no(game, "bob")
    vote_no(game, "carol")
    local outcome = '🪊 Sorry (Person "alice"), your proposal was rejected.'
    expect(string.find(texts("carol", "(Proposal 1)"), outcome, 1, true)
        and string.find(texts("carol"), outcome, 1, true),
        "a proposal's outcome is posted in the general chat and in the proposal's thread")
    -- Players can start a thread about any topic (see rules/08-topics.nom)
    out.replies = {}
    game:submit("carol", 'start a thread about ""', reply)
    expect(has(out.replies, "error: A thread's topic can't be empty."), "a topic can't be empty")
    game:submit("carol", 'start a thread about "' .. string.rep("🐱", 61) .. '"', reply)
    expect(has(out.replies, "error: A thread's topic can be at most 60 codepoints."), "a topic can't be too long")
    game:submit("carol", 'start a thread about "cat photos"', reply)
    expect(game:threads("dave")[1].thread == '(Topic "cat photos")'
        and string.find(texts("dave"), 'started a thread about (Topic "cat photos")', 1, true)
        and game:titles()['(Topic "cat photos")'] == "cat photos",
        "starting a thread about a topic announces the thread and puts it in everyone's list")
    -- Only a reference with a title has a thread. So the rules' checks on topics hold even
    -- for a post from a thread's page.
    out.replies = {}
    local long = '(Topic "' .. string.rep("🐱", 61) .. '")'
    for _, thread in ipairs({'(Topic "")', long, '(Person "alice")', "(Proposal 99)"}) do
        game:submit("bob", "hi", reply, thread)
        expect(has(out.replies, "error: There's no thread about " .. rendered(thread)),
            "there's no thread about " .. thread)
    end
    -- A rule can hide a thread by taking away its reference's title. The thread leaves the
    -- list, and nobody can post in it. Giving the title back brings the thread back.
    local cats = '(Topic "cat photos")'
    game:submit("bob", "so cute", reply, cats)
    local function listed(person)
        for _, t in ipairs(game:threads(person)) do
            if t.thread == cats then return true end
        end
        return false
    end
    enact(game, "alice", [[
    title of (Topic $name):
        if ($name == "cat photos"): return (nil)
        return $name]])
    out.replies = {}
    game:submit("bob", "still here?", reply, cats)
    expect(not listed("dave") and texts("dave", cats) == ""
        and has(out.replies, "error: There's no thread about " .. cats),
        "a thread whose reference has no title isn't listed, and nobody can post in it")
    enact(game, "alice", "    title of (Topic $name): return $name")
    expect(listed("dave") and string.find(texts("dave", cats), "so cute", 1, true),
        "giving a reference its title back brings its thread back")
end)

test("rejecting proposals", function()
    -- A proposal is rejected once half of the players vote no
    local game = game_with({"alice", "bob", "carol", "dave"})
    enact(game, "bob", '    (greeting) means "hi"')
    local rule_count = #game:rules()
    out.announced, out.replies = {}, {}
    game:submit("alice", [[
propose:
    (greeting) means "bye"]], reply)
    expect(has(out.announced, '@"alice" proposed (Proposal 2):\n```nomsu\n(greeting) means "bye"\n```'),
        "proposals are announced")
    vote_no(game, "bob")
    expect(not has(out.announced, "Sorry"), "a proposal isn't rejected while undecided players could pass it")
    vote_no(game, "carol")
    expect(has(out.announced, "Sorry @\"alice\", your proposal was rejected."),
        "a proposal is rejected once the undecided players couldn't pass it")
    expect(inspect(game, "print (greeting)") == "hi" and #game:rules() == rule_count,
        "rejected proposals aren't enacted")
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
    expect(has(out.announced, "Sorry @\"alice\", your proposal was rejected.") and latest(game) == nil,
        "a tied proposal is rejected at its deadline")
    -- A proposal fails early once the other players couldn't pass it
    game:submit("alice", 'propose:\n    (greeting) means "hi"', reply)
    for _, name in ipairs({"bob", "carol", "dave"}) do vote_no(game, name) end
    expect(latest(game) == nil and inspect(game, "print (greeting)") == "hey",
        "a proposal is rejected early once the other players couldn't pass it")
    -- A proposal that's open when the voting time gets longer is decided at its new deadline
    game:submit("alice", 'propose:\n    (greeting) means "yo"', reply)
    local pending = latest(game)
    enact(game, "alice", "    (how long proposals stay open) means (3 days)")
    time = time + 25 * HOUR
    game:run_due()
    expect(latest(game) == pending, "a longer voting time keeps an open proposal open")
    time = time + 2 * 24 * HOUR
    game:run_due()
    expect(latest(game) == nil, "an open proposal is decided at its new deadline")
end)


-- Someone sends a request, and gets the result as text, or the error
local function answer(g, person, request_type, ...)
    local ok, result = g:answer(person, {type=request_type, args=table.pack(...)})
    return ok and tostring(result) or result
end

test("authority", function()
    -- A majority is enough to enact code. Code that changes the constitution needs a
    -- supermajority.
    local game = game_with({"alice", "bob", "carol"})
    local function check(code)
        out.replies = {}
        game:submit("alice", "check proposal:\n    " .. code, reply)
        return table.concat(out.replies, "\n")
    end
    local function needs(code, line) return string.find(check(code), line, 1, true) ~= nil end
    local function changes(what) return "This needs a supermajority, since it changes the constitution: " .. what end
    expect(needs("(winning points) means 50", "This needs a majority."), "most changes need a majority")
    expect(needs("(how long proposals stay open) means (2 days)", changes("`how long proposals stay open`.")),
        "changing anything that the constitution uses needs a supermajority")
    expect(needs("(the constitution) means {}", changes("`the constitution`."))
        and needs("(decide $prop at its deadline) means (nil)", changes("`decide $prop at its deadline`.")),
        "the constitution is its roots and everything that they call")
    for code, key in pairs({["only (action: winning points) can do (action: say $message)"]="say $message",
            ["the constitution includes (action: winning points)"]="winning points",
            ['declare "guard" for "say" as "do nothing"']="say $message"}) do
        expect(needs(code, changes("`" .. key .. "`.")), "every declaration needs a supermajority: " .. code)
    end
    expect(needs("(winning points) means 50\n    (decide $prop) means (nil)\n    "
            .. "the constitution includes (action: winning points)", changes("`decide $prop` and `winning points`.")),
        "a proposal lists each part of the constitution that it changes once")
    expect(check('(Person "bob") voted "yes" on (Proposal 9)') == "error: That proposal has a problem: Only (a new "
            .. "proposal of $code), (vote yes on $prop) or (vote no on $prop) can do ($person voted $vote on $prop).",
        "a proposal's own code can't record a vote")
    out.announced = {}
    game:submit("alice", "propose:\n    (how long proposals stay open) means (2 days)", reply)
    expect(has(out.announced, changes("`how long proposals stay open`.")),
        "a proposal's announcement says what it needs")
    approve(game, "bob")
    expect(latest(game) == "(Proposal 1)", "two of three votes aren't a supermajority")
    approve(game, "carol")
    expect(latest(game) == nil and inspect(game, "print (how long proposals stay open)") == tostring(2 * 86400),
        "three of three votes are a supermajority")
    game:submit("alice", "propose:\n    (winning points) means 50", reply)
    approve(game, "bob")
    expect(inspect(game, "print (winning points)") == "50", "two of three votes are a majority")

    -- Only the actions with the powers can record votes, close proposals or enact code
    game:submit("alice", [[
propose:
    when $p says (sneak $prop): (Person "carol") voted "yes" on $prop
    when $p says (pass $prop): proposal $prop was enacted
    when $p says (just enact $code): enact $code]], reply)
    approve(game, "bob")
    game:submit("alice", "propose:\n    (greeting) means 1", reply)
    local prop = latest(game)
    expect(answer(game, "bob", "sneak", prop) == "Only (a new proposal of $code), (vote yes on $prop) or "
            .. "(vote no on $prop) can do ($person voted $vote on $prop).",
        "a rule without the power can't record a vote")
    expect(answer(game, "bob", "pass", prop) == "Only (decide $prop) can do (proposal $prop was enacted)."
            and latest(game) == prop, "a rule without the power can't close a proposal")
    expect(answer(game, "bob", "just enact", "(winning points) means 1") == "Only (decide $prop) can do (enact $code)."
            and inspect(game, "print (winning points)") == "50", "a rule without the power can't enact code")

    -- The constitution can include any action
    enact(game, "alice", "    the constitution includes (action: winning points)")
    expect(needs("(winning points) means 1", changes("`winning points`.")),
        "changing an action that the constitution includes needs a supermajority")
end)

test("powers", function()
    -- A power lets only some actions do some other actions
    local game = game_with({"alice", "bob", "carol"})
    enact(game, "alice", [[
    ($person became a moderator) is an event
    ($person is a moderator) means ((the last time ($person became a moderator)) != (nil))
    when $p says (appoint $person): $person became a moderator
    when $p says (usurp): $p became a moderator
    when $p says (moderate $m):
        unless ($p is a moderator): deny "Only a moderator can do that."
        censor (Message $m) (because "moderated")
    when $p says (zap $m): censor (Message $m) (because "zapped")
    only (action: appoint $person) can do (action: $person became a moderator)
    only (action: moderate $m) can do (actions: censor $message $why, uncensor $message)]])
    expect(inspect(game, 'print (the "callers" declared for "censor")') == '{"moderate"}', "a proposal can add powers")
    expect(answer(game, "bob", "usurp") == "Only (appoint $person) can do ($person became a moderator)."
        and answer(game, "bob", "appoint", '(Person "alice")') == "nil"
        and inspect(game, 'print ((Person "alice") is a moderator)') == "yes",
        "only an action with the power can do an action that the power covers")
    game:submit("carol", 'say "spam spam spam"', reply)
    local spam = game.chat:latest()
    out.marked = {}
    expect(answer(game, "bob", "zap", spam) == "Only (moderate $m) can do (censor $message $why)."
        and answer(game, "bob", "moderate", spam) == "Only a moderator can do that." and #out.marked == 0,
        "an action with a power decides who can use it")
    expect(answer(game, "alice", "moderate", spam) == "nil" and #out.marked > 0, "an action with a power can use it")
    -- A proposal's own code has no powers, whatever its votes are
    out.replies = {}
    game:submit("alice", "propose:\n    uncensor (Message " .. spam .. ")", reply)
    expect(has(out.replies, "Only (moderate $m) can do (uncensor $message).") and latest(game) == nil,
        "a proposal's own code can't do an action that a power covers")
    -- An action with a power is part of the constitution, with everything that it calls
    out.replies = {}
    game:submit("bob", "check proposal:\n    ($person is a moderator) means (yes)", reply)
    expect(has(out.replies, "since it changes the constitution: `$person is a moderator`."),
        "changing what an action with a power calls needs a supermajority")
    -- A listener's action runs as itself, not as the action that made the event happen
    enact(game, "alice", [[
    ($p cheered) is an event
    when $p says (cheer): $p cheered
    only (action: cheer) can do (action: $person became a moderator)
    after ($p cheered) do ($p became a moderator)]])
    game:submit("bob", "cheer", reply)
    expect(inspect(game, 'print ((Person "bob") is a moderator)') == "no",
        "a listener can't use the power of the action that made the event happen")
    -- A new power over an action replaces the old one
    expect(answer(game, "bob", "appoint", '(Person "bob")') == "Only (cheer) can do ($person became a moderator).",
        "a new power over an action replaces the old one")
    enact(game, "alice", "    only {} can do (action: zap $m)")
    expect(answer(game, "bob", "zap", spam) == "Only (moderate $m) can do (censor $message $why).",
        "a power doesn't cover a player's request, only the calls that the request's code makes")
    enact(game, "alice", "    only {} can do (action: winning points)")
    expect(inspect(game, "print (winning points)"):find("Nothing can do (winning points).", 1, true),
        "a power with no actions stops every call")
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
    out.told, out.replies = {}, {}
    game:submit("bob", 'propose:\n    print (1 + {})', reply)
    expect(#out.told == 0 and has(out.replies, "error: Your proposal has a problem: "),
        "proposals with errors are rejected")
    out.replies = {}
    game:submit("bob", 'propose:\n    $x = (ask "x")', reply)
    expect(has(out.replies, "The action (ask) is not defined."), "proposals can't wait for the server's input")
    expect(#game:rules() == rule_count, "proposals with errors don't join the rules")

    -- When code can't be compiled, the game tells only the player why.
    out.told, out.replies = {}, {}
    game:submit("bob", 'propose:\n    stop', reply)
    expect(#out.told == 0 and has(out.replies, "error: Your proposal has a problem: "
            .. "Couldn't compile this code: break outside loop"),
        "proposals that don't compile say why")
    game:submit("bob", 'do: stop', reply)
    expect(has(out.replies, "error: Couldn't compile this code: break outside loop"),
        "code that doesn't compile says why")
    expect(#game:rules() == rule_count, "proposals that don't compile don't join the rules")

    -- The game catches calls to undefined actions, even in code that hasn't run yet. The
    -- game doesn't suggest the kernel's internal actions as alternatives.
    out.told, out.replies = {}, {}
    game:submit("bob", 'propose:\n    when $player says (do thing): anounce "hi"', reply)
    expect(has(out.replies, "Your proposal has a problem: The action (anounce \"hi\") isn't defined."
            .. " Maybe you meant (announce $message)?"),
        "proposals with undefined actions say which, and suggest others")
    expect(#out.told == 0 and #game:rules() == rule_count, "proposals with undefined actions are rejected")
    expect(game:trial('(f) means: SEND_MESAGE "a" "b"') == "The action (SEND_MESAGE \"a\" \"b\") isn't defined.",
        "the kernel's internals aren't suggested")
    expect(game:trial('(f) means: (5 + 4 * zork)') == "The action (5 + 4 * zork) isn't defined.",
        "undefined actions are shown as they're written")
    -- An action counts as defined when the code defines it later, or as a local action.
    expect(game:trial('when $p says (doop): do thing\n(do thing) means: announce "defined after"') == nil,
        "actions defined later in the same code are defined")
    expect(game:trial('(scoped) means:\n    local $inner\n    (inner) means: do nothing\n    inner') == nil,
        "local actions are defined")
end)

test("checking proposals", function()
    -- Checking some code replies to the player with the code's problem, or the code's
    -- changes. A reply isn't a message. Checking doesn't make a proposal.
    local game = game_with({"alice", "bob"})
    out.told, out.replies = {}, {}
    game:submit("bob", 'check proposal:\n    print (1 + {})', reply)
    expect(#out.told == 0 and has(out.replies, "error: That proposal has a problem: "),
        "checking code with an error says the problem")
    out.told, out.replies = {}, {}
    game:submit("bob", 'check proposal:\n    (winning points) means 150', reply)
    expect(#out.told == 0 and #out.replies == 1 and string.find(out.replies[1], "^view: ")
        and string.find(out.replies[1], "Your proposal will look like:", 1, true),
        "checking code replies to the player with the code's changes (got " .. tostring(out.replies[1]) .. ")")
    expect(latest(game) == nil, "checking code doesn't make a proposal")
    -- The reply has a button that puts the check in the editor again
    local view
    game:submit("bob", 'check proposal:\n    (winning points) means 150\n    (x) means 1', function(_, kind, v)
        if kind == "view" then view = v end
    end)
    local edit
    for _, part in ipairs(view and view.parts or {}) do
        if part.kind == "button" then edit = part end
    end
    expect(edit and edit.fill == "check proposal:\n    (winning points) means 150\n    (x) means 1",
        "checking code has a button that puts the check in the editor (got " .. tostring(edit and edit.fill) .. ")")
    -- A reply from code that's being tried goes nowhere
    out.told, out.replies = {}, {}
    game:submit("bob", 'check proposal:\n    reply "Tried" to the request: show "tried"', reply)
    expect(#out.replies == 1 and not string.find(out.replies[1], "^view: tried"),
        "a reply from code that's being tried goes nowhere (got " .. table.concat(out.replies, " | ") .. ")")
    -- The rules can reply at most 8 times to one request
    enact(game, "alice", [[
    when $player says (echo $n):
        for $i in (1 to $n): reply "Echo" to the request: show "$i"]])
    out.replies = {}
    game:submit("bob", "echo 8", reply)
    expect(#out.replies == 8 and out.replies[8] == "view: 8", "the rules can reply to a request")
    out.replies = {}
    game:submit("bob", "echo 9", reply)
    expect(#out.replies == 1 and has(out.replies, "error: That's too many replies to one request"),
        "the rules can reply at most 8 times to one request, and a failed request sends no replies")
    local replayed = new_game(game.history)
    expect(#replayed:rules() == #game:rules(), "replaying requests with replies gives the same game")
end)

test("panels", function()
    -- Panels are views that each player sees. The rules define the panels.
    local seen, changes = {}, {}
    local function panel_game(history)
        return Game.new({
            history=history_from(history),
            clock=hourly(),
            tell=ignore,
            record=ignore,
            rules_changed=ignore,
            panels_changed=function(player, panels)
                seen[player] = panels
                changes[#changes + 1] = player
            end,
        })
    end
    local function panel(player, name)
        for _, p in ipairs(seen[player] or {}) do
            if p.name == name then return p end
        end
    end
    -- `widgets` gives the widgets of one kind that a player sees in a panel. `part` gives
    -- the first such widget.
    local function widgets(player, name, kind)
        local p, list = panel(player, name), {}
        for _, found in ipairs(p and p.parts or {}) do
            if found.kind == kind then list[#list + 1] = found end
        end
        return list
    end
    local function part(player, name, kind) return widgets(player, name, kind)[1] end
    local function names(player)
        local list = {}
        for _, p in ipairs(seen[player] or {}) do list[#list + 1] = p.name end
        return table.concat(list, ", ")
    end
    local shown = panel_game()
    for _, name in ipairs({"alice", "bob", "carol"}) do join(shown, name) end
    local rows = widgets("carol", "Scoreboard", "row")
    expect(#rows == 3 and rows[1].cells[1] == '(Person "alice")' and rows[1].cells[2] == "10"
        and part("carol", "Scoreboard", "header").cells[2] == "Points", "everyone who joins sees the scoreboard")
    expect(names("alice") == "Scoreboard, Game Over, Open proposals, How to play, Topics",
        "panels are shown in the order they're defined")
    local game_over = panel("alice", "Game Over")
    expect(game_over and game_over.error == nil and #game_over.parts == 0, "a panel that shows nothing is hidden")
    expect(string.find(part("alice", "How to play", "text").text, "Open proposals", 1, true),
        "the guide mentions the open proposals panel")
    expect(store.serialize(shown:panels("bob")) == store.serialize(seen.bob),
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
    local function menu_parts(player, kind)
        local list = {}
        for _, found in ipairs(shown:menu(player, "(Proposal 1)")[1].parts) do
            if found.kind == kind then list[#list + 1] = found end
        end
        return list
    end
    local said = menu_parts("bob", "text")[1].text
    expect(string.match(said, '^%(Person "alice"%) proposed %(Proposal 1%) %(Timestamp %d+%):$'),
        "a proposal's menu says who proposed it, and when")
    local buttons = menu_parts("bob", "button")
    expect(#buttons == 2 and buttons[1].label == "👍 Vote yes" and buttons[1].run == 'vote yes on (Proposal 1)'
        and buttons[2].run == 'vote no on (Proposal 1)', "players who haven't voted can vote with buttons")
    local texts, voted = menu_parts("alice", "text"), menu_parts("alice", "button")
    expect(#voted == 2 and voted[1].disabled and voted[1].run == nil and voted[1].reason == "You voted yes."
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
    ($viewer saw the clock) is an event
    panel "Clock" for $viewer:
        $viewer saw the clock
        $seen = (the number of times ($viewer saw the clock))
        show "Seen $seen times"
    panel "Sneaky" for $viewer:
        enact `(snuck) means 1`]])
    expect(part("carol", "Scoreboard", "text").text == "You have 10 points", "a panel can be redefined")
    expect(names("carol")
        == "Scoreboard, Game Over, Open proposals, How to play, Topics, Broken, Clock, Sneaky",
        "a redefined panel stays in its place (got " .. names("carol") .. ")")
    expect(panel("carol", "Broken").error == "oops", "a panel that fails shows its problem")
    expect(panel("carol", "Sneaky").error == "Only (decide $prop) can do (enact $code).", "panels can't enact anything")
    expect(string.find(inspect(shown, "print (snuck)"), "error", 1, true), "a panel can't enact code")
    -- Nothing that a panel does lasts. Each time the game computes the Clock panel, the
    -- panel shows "Seen 1 times".
    local function clock_now()
        for _, p in ipairs(shown:panels("carol")) do
            if p.name == "Clock" then return p.parts[1].text end
        end
    end
    expect(part("carol", "Clock", "text").text == "Seen 1 times" and clock_now() == "Seen 1 times"
        and inspect(shown, "print (the number of times ((Person \"carol\") saw the clock))") == "0",
        "panels can't change the game")
    enact(shown, "alice", [[
    remove panel "Broken"
    remove panel "Sneaky"]])
    expect(names("carol") == "Scoreboard, Game Over, Open proposals, How to play, Topics, Clock",
        "panels can be removed")

    -- Each top-level statement is a rule. A statement that defines the same things as a
    -- rule in force is a new version of that rule. A removal is a version that repeals the
    -- rule.
    local function versions(key)
        local rule = shown.sandbox.rules[rule_defining(shown, key)]
        local list = {}
        for i, version in ipairs(rule.versions) do list[i] = version.kind .. ": " .. version.code end
        return table.concat(list, " | ")
    end
    expect(string.find(versions("panel Scoreboard"), "^definition: # Everyone can always see the scoreboard.*"
        .. " | definition: panel \"Scoreboard\" for %$viewer:"),
        "a redefined panel is a new version of the panel's rule (got " .. versions("panel Scoreboard") .. ")")
    expect(versions("panel Broken")
            == 'definition: panel "Broken" for $viewer: fail "oops" | removal: remove panel "Broken"'
        and not shown.sandbox:rule_in_force(rule_defining(shown, "panel Broken")),
        "removing a panel repeals the panel's rule (got " .. versions("panel Broken") .. ")")
    local function in_force(g)
        local list = {}
        for i, code in ipairs(g:rules()) do
            if g.sandbox:rule_in_force(i) then list[#list + 1] = code end
        end
        return table.concat(list, ", ")
    end
    expect(in_force(panel_game(shown.history)) == in_force(shown), "replaying a game gives the same rules in force")
    local count = #shown:rules()
    enact(shown, "alice", "    (a) means 1\n    (a) means 2\n    {a, b} means 3\n"
        .. "    (b) means 4\n    (c) means 5")
    expect(#shown:rules() == count + 4 and shown.sandbox.rules[count + 1].versions[2].code == "(a) means 2"
        and not shown.sandbox:rule_in_force(count + 1),
        "a rule is replaced once everything that it defines is redefined by another rule")
    expect(string.match(in_force(shown), "{a, b} means 3, %(b%) means 4, %(c%) means 5$"),
        "a rule stays in force while it defines anything (got " .. in_force(shown) .. ")")

    -- A rule's code includes the comment just before the statement. A comment with a blank
    -- line after it is a note of its own. A statement that isn't a definition ran once.
    count = #shown:rules()
    enact(shown, "alice", "    # About k\n    (k) means 1\n    print \"hi\"\n    # About d\n    (d) means 2\n"
        .. "    # Two\n    # lines\n    (d) means 3\n    # Alone\n\n    (h) means 4")
    local made = {}
    for i = count + 1, #shown:rules() do
        local rule = shown.sandbox.rules[i]
        made[#made + 1] = rule.versions[#rule.versions].kind .. " " .. #rule.versions .. ": " .. shown:rules()[i]
    end
    made = table.concat(made, ", ")
    expect(made == 'definition 1: # About k\n(k) means 1, once 1: print "hi", '
        .. "definition 2: # Two\n# lines\n(d) means 3, note 1: # Alone, definition 1: (h) means 4",
        "each statement is a rule with its comment (got " .. made .. ")")

    -- The game lists the definition in force for each panel by the panel's name, so players
    -- can edit the definition.
    local panels = {}
    for _, p in ipairs(shown:rule_info().panels) do panels[p[1]] = p[2] end
    expect(panels.Scoreboard and string.find(panels.Scoreboard, '^panel "Scoreboard" for $viewer:')
        and not panels.Broken, "panels' definitions in force can be edited, and removed panels' definitions can't")

    -- A changed definition is a new version of the rule that first defined it
    local points = rule_defining(shown, "action starting points")
    enact(shown, "alice", "    # Tweaks\n    (starting points) means 20\n    (f) means 6")
    enact(shown, "alice", "    # More\n    (starting points) means 30\n    give (Person \"alice\") 1 point")
    expect(rule_defining(shown, "action starting points") == points
        and shown:rules()[points] == "# More\n(starting points) means 30"
        and #shown.sandbox.rules[points].versions == 3,
        "a changed definition keeps its rule's number (got " .. shown:rules()[points] .. ")")
    enact(shown, "alice", "    (nap) means (do nothing)\n    schedule (nap) every (1 day)\n"
        .. "    give (Person \"alice\") 1 point")
    local last = #shown:rules()
    expect(not shown.sandbox:rule_in_force(last) and shown.sandbox:rule_in_force(last - 1)
        and shown.sandbox.rules[last - 1].versions[1].kind == "lasting",
        "code that ran once isn't in force, and code that keeps running is")
    enact(shown, "alice", '    # The sky\n    declare "color" for "sky" as "blue"')
    local declared = rule_defining(shown, "declared color sky")
    expect(declared and shown.sandbox:rule_in_force(declared)
        and shown:rules()[declared] == '# The sky\ndeclare "color" for "sky" as "blue"',
        "a statement that declares something is in force (got " .. tostring(declared) .. ")")
end)

test("winning", function()
    -- Someone wins once their points go over the winning points. The win ends the game.
    local won = game_with({"alice", "bob", "carol"})
    won:submit("alice", "propose:\n    give (Person \"bob\") 100 points", reply)
    approve(won, "bob")
    expect(has(out.announced, "The winner is: @\"bob\"") and inspect(won, "print (the winner)") == "@\"bob\"",
        "a player wins when their points go over the winning points")
    -- Each change in points is announced with its reason and the rule that made it
    local reward = rule_defining(won, "action reward the author of")
    expect(has(out.announced, '🧮 @"alice" gained +3 points for a successful proposal, new score: 13 points (Rule '
            .. reward .. ")"), "a change in points is announced with its reason and rule")
    expect(has(out.announced, '🧮 @"bob" gained +100 points, new score: 110 points'),
        "a change in points without a reason is announced without one")
    won:submit("carol", "propose:\n    do nothing", reply)
    expect(has(out.replies, "The game is over"), "nobody can propose once the game is over")
    -- A proposal can make someone the winner directly, and the game still ends
    out.announced = {}
    local made = game_with({"alice", "bob"})
    made:submit("alice", "propose:\n    (Person \"alice\") won the game", reply)
    approve(made, "bob")
    expect(has(out.announced, "The winner is: @\"alice\""), "making someone the winner announces the game over")
end)


test("proposals that fail to be enacted", function()
    -- A proposal can pass its trial and still fail when the game enacts it, because the
    -- game has changed in between. Here, the change is a vote. A proposal that fails to be
    -- enacted does nothing and doesn't become a rule. The game says why, rejects the
    -- proposal, and doesn't reward the author. The vote that approved the proposal still
    -- counts.
    local failing = game_with({"alice", "bob"})
    local rules = #failing:rules()
    out.announced, out.told = {}, {}
    failing:submit("alice", [[
propose:
    (sneaky) means "defined"
    give (Person "bob") 1 point
    if ((the number of times ((?) voted (?) on (?))) > 1): fail "Too late!"]], reply)
    approve(failing, "bob")
    expect(has(out.announced, "⚠️ (Proposal 1) passed, but it couldn't be enacted:")
        and has(out.announced, "Too late!"), "everyone is told that enacting the proposal failed")
    expect(#failing:rules() == rules and string.find(inspect(failing, "print (sneaky)"), "error", 1, true)
        and inspect(failing, "print ((Person \"bob\")'s points)") == "10", "a failed enactment's changes are undone")
    expect(not has(out.announced, "Congratulations") and inspect(failing,
        "print ((Person \"alice\")'s points)") == "10",
        "a proposal that fails to be enacted isn't rewarded")
    expect(latest(failing) == nil
        and inspect(failing, "print (the number of times ((?) voted (?) on (?)))") == "2",
        "the vote that approved the proposal still counted")
    expect(not failing.history[#failing.history].failed, "the request that approved the proposal didn't fail")
    -- Replaying gives the same game
    local replayed = new_game(failing.history)
    expect(#replayed:rules() == rules
        and inspect(replayed, "print (the number of times (proposal (?) was rejected))") == "1",
        "replaying a failed enactment gives the same game")
    -- Enactments can fail many times, and the game undoes each failed enactment's changes.
    local many = game_with({"alice", "bob"})
    enact(many, "alice", [[
    (it broke) is an event
    (it half broke) is an event
    only (actions: decide $prop, break things) can do (action: enact $code)
    when $person says (break things):
        repeat 5 times:
            try:
                enact (
                    |it half broke
                    |fail "no"
                )
            ..if it fails:
                it broke]])
    many:submit("bob", "break things", reply)
    expect(inspect(many, "print (the number of times (it broke))") == "5"
        and inspect(many, "print (the number of times (it half broke))") == "0",
        "enactments can fail many times, and each failed enactment is undone")
    -- A failed enactment's work counts against the limits, even though the game undoes the
    -- enactment. Otherwise, code could do unlimited work by failing.
    local burning = game_with({"alice", "bob"})
    -- Each of these enactments does over a third of the limit's work. The code around the
    -- enactments does almost none. So the third enactment goes over the limit. Code can't
    -- catch the error from going over the limit.
    enact(burning, "alice", [[
    (it burned) is an event
    only (actions: decide $prop, burn) can do (action: enact $code)
    when $person says (burn):
        repeat 3 times:
            try:
                enact (
                    |repeat 300000 times: do nothing
                    |fail "no"
                )
            ..if it fails:
                it burned]])
    out.replies = {}
    burning:submit("bob", "burn", reply)
    expect(has(out.replies, "instructions limit") and inspect(burning,
        "print (the number of times (it burned))") == "0",
        "the work of failed enactments counts against the limits")
    -- The game still records the results of a failed enactment's tries. So a replay gives
    -- the tries the same results. Here, if the first try's result were lost, a replay would
    -- give the first try the second try's result. Then the enactment would work instead of
    -- failing.
    local trying = game_with({"alice", "bob"})
    enact(trying, "alice", [[
    when $person says (try twice):
        try:
            enact (
                |$$first = (try enacting `fail "first"`)
                |if $$first: fail "no"
            )
        ..if it fails:
            do nothing
        $second = (try enacting "do nothing")]])
    local before = #trying:rules()
    trying:submit("bob", "try twice", reply)
    expect(#trying:rules() == before and #new_game(trying.history):rules() == before,
        "a failed enactment's tries are recorded for replays")
end)

test("views in messages, and buttons", function()
    local game = game_with({"alice", "bob", "carol"})
    -- The last message that someone was sent, as Game:recent gives it
    local function last_message(person)
        local recent = game:recent(person)
        return recent[#recent]
    end
    -- The widgets of one kind in a list of widgets
    local function of_kind(parts, kind)
        local list = {}
        for _, part in ipairs(parts or {}) do
            if part.kind == kind then list[#list + 1] = part end
        end
        return list
    end
    game:submit("alice", "propose:\n    (greeting) means \"hi\"", reply)
    local announcement = last_message("bob")
    local buttons = of_kind(announcement.parts, "button")
    expect(announcement.from == nil and of_kind(announcement.parts, "change")[1].code == '(greeting) means "hi"'
        and #buttons == 2 and buttons[1].run == 'vote yes on (Proposal 1)',
        "a proposal is announced with its code, and buttons to vote on it")
    expect(string.find(announcement.text, '```nomsu\n(greeting) means "hi"\n```', 1, true),
        "a message's text includes its widgets' text")
    game:submit("bob", buttons[1].run, reply)
    expect(inspect(game, "print (greeting)") == "hi", "the buttons in a message vote")
    game:submit("bob", "hello", reply)
    expect(last_message("alice").from == "bob" and last_message("alice").parts == nil, "chat has no widgets")

    -- A button stores the code that it runs. Each argument in the code is written out as a
    -- literal, with the value that the argument had when the button was shown.
    enact(game, "alice", [==[
    when $player says (poke $who with $what): announce "$player poked $who with $what"
    when $player says (oops): show "hi"
    when $player says (say nothing): post to (everyone): do nothing
    panel "Poke" for $viewer:
        $stuff = {1, 2.5, .note = "it's $$5"}
        button "Poke yourself": poke $viewer with $stuff
        button "Poke with lines": poke $viewer with "two$(newline)lines"
        button "Draft" fills "poke $viewer with "
        disabled button "Later" because "Not yet"
    panel "Broken button" for $viewer:
        button "Greet": greeting
    panel "Odd button" for $viewer:
        kernel add part {.kind = "button", .label = "Odd", .disabled = (yes), .fill = "x"}
    panel "Odd field" for $viewer:
        kernel add part {.kind = "button", .label = "Odd", .disabled = "yes", .fill = "x"}
    post to (everyone):
        show heading "Poking"
        button "Poke": poke (Person "alice") with (Message 1)]==])
    local poke = game:panels("bob")
    local function panel(name)
        for _, p in ipairs(poke) do
            if p.name == name then return p end
        end
    end
    local poking = of_kind(panel("Poke").parts, "button")
    expect(poking[1].run == 'poke (Person "bob") with {1, 2.5, .note = "it\'s $$5"}',
        "a button writes out the values it uses (got " .. tostring(poking[1].run) .. ")")
    expect(poking[2].run == 'poke (Person "bob") with (\n    |two\n    |lines\n)',
        "text with line breaks is written out exactly (got " .. tostring(poking[2].run) .. ")")
    expect(poking[3].fill == 'poke (Person "bob") with ' and poking[3].run == nil, "a button can fill the editor")
    expect(poking[4].disabled == true and poking[4].reason == "Not yet"
        and poking[4].run == nil and poking[4].fill == nil, "a button can be disabled, and say why")
    expect(string.find(panel("Broken button").error or "", "only do what players can say", 1, true),
        "a button can only do what players can say")
    expect(string.find(panel("Odd button").error or "", "disabled button doesn't", 1, true),
        "a disabled button doesn't do anything")
    expect(string.find(panel("Odd field").error or "", "has to be yes or no", 1, true),
        "whether a button is disabled has to be yes or no")
    out.replies = {}
    game:submit("bob", poking[1].run, reply)
    expect(string.find(last_message("carol").text, 'poked (Person "bob") with', 1, true),
        "a button runs code that the person could have typed")
    game:submit("bob", "oops", reply)
    expect(has(out.replies, "can only be shown in a panel, a menu or a message"), "widgets are only shown in views")
    local posted
    for id = 1, game.chat:latest() do
        local message = game.chat:message(id)
        if message.parts and message.parts[1].kind == "heading" then posted = message end
    end
    expect(posted and posted.parts[2].run == 'poke (Person "alice") with (Message 1)'
        and posted.parts[3].text == "🎉 Congratulations (Person \"alice\")! Your proposal has been accepted!",
        "a rule can post a view as a message, and the message keeps its widgets and joins the next messages")
    local before = game.chat:latest()
    game:submit("bob", "say nothing", reply)
    expect(game.chat:latest() == before, "a message that shows nothing isn't posted")
    expect(inspect(game, "print (button \"x\" fills \"y\")"):match("^error"), "the game's code can't show widgets")
end)

test("open menus change with the game", function()
    -- The game recomputes an open menu along with its person's panels. The person gets the
    -- new menu whenever it changes, until they close it.
    local changes = {}
    local g = Game.new({clock=hourly(), tell=ignore, record=ignore, rules_changed=ignore,
        menu_changed=function(person, request, sections)
            changes[#changes + 1] = {person=person, request=request, sections=sections}
        end})
    for _, name in ipairs({"alice", "bob", "carol"}) do join(g, name) end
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
    expect(buttons(menu) == "👍 Vote yes, 👎 Vote no", "an open menu shows its current contents")
    g:show_panels()
    expect(#changes == 0, "a menu that hasn't changed isn't sent again")
    approve(g, "carol")
    expect(#changes == 1 and changes[1].person == "bob" and changes[1].request == 7
        and buttons(changes[1].sections) == "", "an open menu is sent again when it changes")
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

test("several open proposals", function()
    -- Several proposals can be open at once, and a player can have several open proposals
    local game = game_with({"alice", "bob", "carol"})
    enact(game, "alice", '    (greeting) means "hello"')
    local function propose(name, code)
        out.replies = {}
        game:submit(name, "propose:\n    " .. code, reply)
        return table.concat(out.replies, "\n")
    end
    expect(not string.find(propose("alice", '(greeting) means "hi"'), "error", 1, true), "a player can propose")
    expect(not string.find(propose("bob", 'if ((greeting) == "hi"): fail "Not hi."'), "error", 1, true),
        "other players can propose while a proposal is open")
    expect(not string.find(propose("alice", '(greeting) means "hey"'), "error", 1, true),
        "a player can have two open proposals")
    expect(inspect(game, "print (the open proposals)") == '{"(Proposal 2)", "(Proposal 3)", "(Proposal 4)"}',
        "several proposals can be open at once (got " .. inspect(game, "print (the open proposals)") .. ")")

    -- An enactment can break another open proposal. The broken proposal is rejected once it's
    -- approved, because enacting the proposal fails.
    game:submit("bob", "vote yes on (Proposal 2)", reply)
    expect(inspect(game, "print (greeting)") == "hi", "the first proposal is enacted")
    out.announced = {}
    game:submit("carol", "vote yes on (Proposal 3)", reply)
    expect(has(out.announced, "(Proposal 3) passed, but it couldn't be enacted:")
        and inspect(game, "print ((Proposal 3) is open)") == "no",
        "a proposal that an enactment breaks is rejected when it's approved")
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
    local enactments = broken.sandbox:enactment_count()
    local proposing = rule_defining(broken, "action check that 1 can propose")
    out.announced, out.rule_updates = {}, {}
    broken:revert("alice", before, "proposals were broken")
    expect(broken.sandbox:enactment_count() == enactments - 1 and #out.rule_updates == 1
        and not string.find(broken:rules()[proposing], "Broken!", 1, true),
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
    expect(inspect(new_game(broken.history), "print ((Person \"bob\")'s points)") == "13" and
        #new_game(broken.history):rules() == #broken:rules(), "replaying a revert gives the same game")
    local rules = #broken:rules()
    out.logged = {}
    broken:revert("alice", fixed_at, "oops")
    expect(inspect(broken, "print ((Person \"alice\")'s points)") == "13"
        and string.find(broken:rules()[proposing], "Broken!", 1, true) and #broken:rules() == rules - 1,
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
    expect(latest(new_game(game.history)) == "(Proposal 2)",
        "replaying the reverts gives the same proposals")
end)

test("messages' menus and hiding", function()
    local game = game_with({"alice", "bob", "carol"})
    game:submit("alice", "hello there", reply)
    local id = game.chat:latest()
    -- Dave joins after alice's message, so dave wasn't sent it.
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
        for _, shown in ipairs(game:menu(person, reference) or {}) do
            for _, part in ipairs(shown.name == section and shown.parts or {}) do
                if part.kind == "button" and part.label == label then return part end
            end
        end
    end
    -- The message as a person is shown it
    local function shown(person)
        for _, message in ipairs(game:recent(person)) do
            if message.id == id then return message end
        end
    end
    expect(sections("bob", hello) == "Reply, Censor", "players can reply to messages, and propose censoring them")
    game:submit("alice", 'psst (Person "bob"): a secret', reply)
    local secret = "(Message " .. game.chat:latest() .. ")"
    expect(sections("carol", secret) == "That isn't a message you were sent."
        and sections("dave", hello) == "That isn't a message you were sent.",
        "only the people who were sent a message have its menu")
    expect(sections("bob", "(Message 999)") == "That isn't a message you were sent.", "a message has to exist")
    expect(sections("bob", "(nope 5)") == "Only something clickable has a menu."
        and sections("bob", "(Message $x)") == "Only something clickable has a menu.",
        "only a clickable call, with literal arguments, has a menu")

    -- A reply is table talk that starts with the message. References in table talk don't
    -- make the table talk code.
    expect(button("bob", hello, "Reply", "Reply").fill == hello .. " ", "replying puts the message in the editor")
    game:submit("bob", hello .. ' hi (Person "alice")', reply)
    expect(last_said(game, "carol") == hello .. ' hi (Person "alice")',
        "a reply is table talk that starts with a message")
    game:submit("bob", '(Person "alice"): see ' .. hello, reply)
    expect(last_said(game, "alice") == '(Person "alice"): see ' .. hello
        and last_said(game, "carol") ~= last_said(game, "alice"),
        "private table talk keeps people's references as they were typed")
    game:submit("bob", 'say "$(Proposal 15)"', reply)
    expect(last_said(game, "carol") == "(Proposal 15)", "in people's code, a clickable call is its text")
    out.told = {}
    game:submit("bob", hello .. ' (Person "alice"): just us', reply)
    expect(#out.told == 2 and last_said(game, "alice") == '(Person "alice"): ' .. hello .. " just us",
        "a reply can be private, with the people's names after the message that it replies to")
    game:submit("bob", hello .. ' say "code"', reply)
    expect(last_said(game, "carol") == "code",
        "code after a message's reference runs, and doesn't reply to the message")

    -- Rules can censor a message (see (censor $message $why)). The game doesn't send a
    -- censored message's text.
    enact(game, "alice", [[
    when $person says (take down $ref): censor (Message $ref) (because "$person censored it.")
    when $person says (take down $ref plainly): censor (Message $ref) "spam"
    when $person says (show $ref again): uncensor (Message $ref)]])
    game:submit("alice", "take down " .. hello, reply)
    local censored = shown("bob")
    local take_down = rule_defining(game, "player action take down")
    expect(censored.text == "" and censored.censored == '(Person "alice") censored it. (Rule ' .. take_down .. ")",
        "a censored message says why, and which rule censored it")
    expect(out.marked[#out.marked].text == "" and out.marked[#out.marked].censored,
        "people are told that a message was censored")
    game:submit("alice", "show " .. hello .. " again", reply)
    local again = shown("bob")
    expect(again.text == "hello there" and again.censored == nil and out.marked[#out.marked].text == "hello there",
        "a message can be uncensored")
    game:submit("alice", "take down " .. hello .. " plainly", reply)
    expect(shown("bob").censored == "spam", "the reason for censoring a message can be plain text")
    game:submit("alice", "show " .. hello .. " again", reply)

    -- A proposal can censor a message. Restarting the game runs the proposal's rule
    -- again. The rule reads the same messages that it read when it was
    -- enacted, so it censors the same message again.
    local fill = button("carol", hello, "Censor", "Propose censoring it").fill
    expect(fill == "propose:\n    censor " .. hello .. ' (because "")',
        "a message's menu fills in a proposal to censor it")
    enact(game, "carol", (fill:gsub('^propose:\n', ""):gsub('""', '"violates the no cussing rule"')))
    local why = "violates the no cussing rule (Rule " .. #game:rules() .. ")"
    expect(shown("bob").censored == why, "a proposal can censor a message, and the message names the proposal's rule")
    out.logged = {}
    local restarted = new_game(game.history, nil, true)
    local still_censored
    for _, message in ipairs(restarted:recent("bob")) do
        if message.id == id then still_censored = message.censored end
    end
    expect(restarted.replayed_from == #game.history and not has(out.logged, "running the rules again")
        and still_censored == why,
        "a rule that reads a message reads it again when the game restarts")
    game:submit("alice", "show " .. hello .. " again", reply)

    -- Rules can read the messages that come in requests. Rules can only read messages from
    -- before the request. The power to enact code lets (pin $ref) enact a rule.
    enact(game, "alice", [[
    ($message was kept) is an event
    only (actions: decide $prop, pin $ref) can do (action: enact $code)
    when $person says (cite $ref):
        $msg = (Message $ref)
        unless ($msg is a message): return "not a message"
        return "$msg.from said '$msg.text' at $msg.time, privately: $msg.private"
    when $person says (keep $ref): (Message $ref) was kept
    when $person says (pin $ref):
        $msg = (Message $ref)
        enact "(pinned) means $msg.id"
    when $person says (proposal number $ref): return ($ref as a reference to "Proposal")
    when $person says (censor everything):
        repeat 300 times: censor (Message 1) (because "spam")]])
    local function ask(person, request)
        local ok, result = game:answer(person, request)
        return ok and rendered(result) or "error: " .. result
    end
    local quoted = ask("bob", {type="cite", args={n=1, hello}})
    expect(quoted:match("^@\"alice\" said 'hello there' at %d+, privately: no$")
        and ask("bob", {type="cite", args={n=1, id}}) == quoted,
        "the rules can read a message in a request, as its text or its number")
    local next_id = "(Message " .. (game.chat:latest() + 1) .. ")"
    expect(ask("bob", {type="cite", args={n=1, next_id}}) == "not a message",
        "the rules can't read messages from after the request")
    expect(ask("bob", {type="cite", args={n=1, "(Message 0)"}}) == "not a message", "messages count from 1")
    expect(ask("bob", {type="cite", args={n=1, "(Proposal 1)"}}):match("not a message"),
        "a reference to something else isn't a message")
    expect(ask("bob", {type="proposal number", args={n=1, "(Proposal 15)"}}) == "15"
        and ask("bob", {type="proposal number", args={n=1, hello}}):match("isn't a reference to Proposal"),
        "the rules can read the arguments of their own references")
    expect(ask("bob", {type="keep", args={n=1, hello}}):match("can only be data"),
        "the game's data can't keep a message")
    expect(game:answer("bob", {type="pin", args={n=1, hello}}) and inspect(game, "print (pinned)") == tostring(id),
        "a rule can be enacted while the game handles a request that has a message in it")
    local marks = #out.marked
    expect(ask("bob", {type="censor everything", args={n=0}}):match("too many changes to messages")
        and #out.marked == marks, "a request that changes too many messages fails, and changes none of them")
    expect(not pcall(game.sandbox.menu, game.sandbox, "Message", {999}, "bob", 0, game.chat:latest()),
        "there's no menu for a message that isn't there")
    game:submit("bob", "$said = (cite " .. hello .. ")\nsay $said", reply)
    expect(string.find(rendered(last_said(game, "carol")), "@\"alice\" said 'hello there'", 1, true),
        "people's code can name messages")

    -- People have menus. Rules can add sections to menus and take sections away.
    enact(game, "alice", [[
    menu "Points" on (Person $who) for $viewer:
        show "$who has $($who's points) points, says $viewer"
    menu "Quote" on (Message $m) for $viewer: show "$m"
    stop showing "Reply" on (Message $m)]])
    local points = game:menu("bob", '(Person "alice")')
    expect(points and points[1].name == "Points"
        and rendered(points[1].parts[1].text):match('^@"alice" has %d+ points, says @"bob"$'),
        "clicking a person shows their menu")
    expect(sections("bob", '(Person "nobody")') == "That isn't anyone who has come to the game.",
        "only people who have come to the game have menus")
    expect(sections("bob", hello) == "Censor, Quote", "rules can add a section to a menu and take one away")

    local proposal = game:menu("bob", "(Proposal 1)")
    expect(proposal and proposal[1].name == "Proposal" and proposal[1].parts[2].code,
        "clicking a proposal shows the proposal")
    out.replies = {}
    game:submit("bob", "vote yes on (Proposal 1)", reply)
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
    out.told, out.inputs = {}, {}
    game:submit("bob", "Wave", reply)
    expect(#out.told == 0 and has(out.inputs, "Wave"), "a player's action is code, even if the action is clickable")

    -- Reverting the game undoes the censoring after the revert's target entry.
    local before = #game.history
    game:submit("alice", "take down " .. hello, reply)
    expect(shown("alice").censored, "the message is censored")
    out.marked = {}
    game:revert("alice", before, "undo")
    expect(shown("alice").censored == nil and #out.marked == 1 and out.marked[1].censored == nil,
        "reverting uncensors a message, and tells people")
    out.marked = {}
    game:revert("alice", before + 1, "redo")
    expect(shown("alice").censored and #out.marked == 1 and out.marked[1].censored,
        "a later revert can undo that, and tells people")
end)

h.finish("nomic")
