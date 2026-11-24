-- Plays games of Nomic with the starting rules in rules/*.nom (see harness.lua).
package.path = "tests/?.lua;" .. package.path
local h = require("harness")
local Game = require("nomic")
local analysis = require("rule_analysis")
local store = require("store")

local out, test, expect, has, inspect = h.out, h.test, h.expect, h.has, h.inspect
local new_game, game_with, join, reply = h.new_game, h.game_with, h.join, h.reply
local last_said, rendered, rule_defining, ignore, QUIET = h.last_said, h.rendered, h.rule_defining, h.ignore, h.QUIET
local hourly, history_from, copy_of_events = h.hourly, h.history_from, h.copy_of_events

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
    for _, name in ipairs(g:everyone_ids()) do
        if not latest(g) then return end
        if name ~= author then approve(g, name) end
    end
end

-- Lower the rules' requirements (see rules/10-authority.nom) to (yes), with everyone's
-- approval. Some tests check how the kernel handles code that a request enacts without a
-- proposal. Code like that earns no mandates, so those tests need the lower requirements.
local function without_authority(g)
    enact(g, g:everyone_ids()[1], [[
    calling "anything else" needs {}
    changing "the constitution" needs {}]])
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
    expect(changes[2].old == nil and changes[2].code == "\n\n(bonus) means 1", "what a proposal adds replaces nothing")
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
    -- Players can start a thread about any topic (see rule 15)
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
    -- A proposal is rejected once it can't get most of the votes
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

test("majorities", function()
    -- Abstentions don't count. A majority is more yes votes than no votes, and a
    -- supermajority is two thirds of the votes.
    local game = game_with({"alice"})
    local function approves(kind, yes, no)
        local code = "print (({.yes = (1 to %d), .no = (1 to %d)}) approve by a %s)"
        return inspect(game, string.format(code, yes, no, kind)) == "yes"
    end
    expect(approves("majority", 2, 1) and not approves("majority", 2, 2) and approves("majority", 1, 0)
        and not approves("majority", 0, 0), "a majority is more yes votes than no votes")
    expect(approves("supermajority", 2, 1) and not approves("supermajority", 3, 2)
        and approves("supermajority", 4, 2) and approves("supermajority", 1, 0)
        and not approves("supermajority", 0, 0),
        "a supermajority is two thirds of the votes")
end)

test("protecting votes", function()
    -- Only the vote handlers and the author's approval can record a vote. Changing any of
    -- them, or anything that they call, needs supermajority approval. So does changing when
    -- voting ends.
    local names = {"alice", "bob", "carol", "dave", "erin", "frank", "gina"}
    local game = game_with(names)
    local function needs(code)
        out.announced, out.replies = {}, {}
        game:submit("alice", "propose:\n    " .. string.gsub(code, "\n", "\n    "), reply)
        local found = false
        for _, message in ipairs(out.announced) do
            if string.find(message, "needs `supermajority approval`.", 1, true) then found = true end
        end
        for _, name in ipairs({"bob", "carol", "dave"}) do vote_no(game, name) end
        return found
    end
    expect(needs('when $person says (vote yes on $prop): $person voted "yes" on (Proposal 1)'),
        "changing a vote handler needs supermajority approval")
    expect(needs("(check that $person can vote on $prop) means: do nothing"),
        "changing what a vote handler calls needs supermajority approval")
    expect(needs("(action: $person voted $vote on $prop) can only happen in (actions: vote yes on $prop, "
            .. "vote no on $prop, attach the author's approval to $prop, cheat)"),
        "adding a place where a vote can happen needs supermajority approval")
    expect(needs("(the $vote voters on $prop) means (everyone)"),
        "changing who the kernel counts as yes voters needs supermajority approval")
    expect(needs("(how long proposals stay open) means (1 second)"),
        "changing how long proposals stay open needs supermajority approval")
    expect(needs("($votes approve by a majority) means (yes)"),
        "changing a mandate's test needs supermajority approval")
    -- No proposal can record a vote, whatever the vote
    out.replies = {}
    game:submit("alice", 'propose:\n    (Person "bob") voted "yes" on (Proposal 1)', reply)
    expect(has(out.replies, "can only happen in (attach the author's approval to $prop), (vote no on $prop) or "
            .. "(vote yes on $prop)"), "a proposal can't record a vote")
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
    -- changes and needs. A reply isn't a message. Checking doesn't make a proposal.
    local game = game_with({"alice", "bob"})
    out.told, out.replies = {}, {}
    game:submit("bob", 'check proposal:\n    print (1 + {})', reply)
    expect(#out.told == 0 and has(out.replies, "error: That proposal has a problem: "),
        "checking code with an error says the problem")
    out.told, out.replies = {}, {}
    game:submit("bob", 'check proposal:\n    (winning points) means 150', reply)
    expect(#out.told == 0 and #out.replies == 1 and string.find(out.replies[1], "^view: ")
        and string.find(out.replies[1], "Changing `winning points` needs `majority approval`.", 1, true),
        "checking code replies to the player with the code's needs (got " .. tostring(out.replies[1]) .. ")")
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
        and table.concat(row.cells, " | ") == '(Person "alice") | (Proposal 1) | 1 yes, 0 no, 2 undecided',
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
    expect(string.find(panel("carol", "Sneaky").error or "", "can't enact", 1, true), "panels can't enact anything")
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
    local mandate = rule_defining(shown, "declared mandate majority approval")
    expect(mandate and shown.sandbox:rule_in_force(mandate)
        and string.find(shown:rules()[mandate], '\nmandate "majority approval" is earned when'),
        "a statement that declares something is in force (got " .. tostring(mandate) .. ")")
end)

test("winning", function()
    -- Someone wins once their points go over the winning points. The win ends the game.
    local won = game_with({"alice", "bob", "carol"})
    won:submit("alice", "propose:\n    give (Person \"bob\") 100 points", reply)
    approve(won, "bob")
    expect(has(out.announced, "The winner is: @\"bob\"") and inspect(won, "print (the winner)") == "@\"bob\"",
        "a player wins when their points go over the winning points")
    won:submit("carol", "propose:\n    do nothing", reply)
    expect(has(out.replies, "The game is over"), "nobody can propose once the game is over")
    -- A proposal can make someone the winner directly, and the game still ends
    out.announced = {}
    local made = game_with({"alice", "bob"})
    made:submit("alice", "propose:\n    (Person \"alice\") won the game", reply)
    approve(made, "bob")
    expect(has(out.announced, "The winner is: @\"alice\""), "making someone the winner announces the game over")
end)

test("deciding proposals", function()
    -- Only the actions that decide proposals can close one, and each of them checks the
    -- proposal first. So no other code can close, reject or enact an open proposal.
    local game = game_with({"alice", "bob", "carol", "dave", "erin"})
    enact(game, "alice", [[
    when $p says (close $prop early): voting on $prop closed
    when $p says (enact $prop early): check the outcome of $prop
    when $p says (try to enact $prop):
        try: enact the proposal $prop]])
    game:submit("alice", 'propose:\n    (greeting) means "hi"', reply)
    local prop = latest(game)
    local ok, err = game:answer("bob", {type="close 1 early", args={n=1, prop}})
    expect(not ok and err:match("can only happen in"), "other code can't close a proposal")
    for _, type in ipairs({"enact 1 early", "try to enact"}) do
        game:answer("bob", {type=type, args={n=1, prop}})
        expect(latest(game) == prop, "(" .. type .. ") leaves the proposal open")
    end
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
    expect(has(out.announced, "⚠️ (Proposal 1) was approved, but it couldn't be enacted:")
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
        and inspect(replayed, "print (the number of times (enacting (?) failed with (?)))") == "1",
        "replaying a failed enactment gives the same game")
    -- Enactments can fail many times, and the game undoes each failed enactment's changes.
    local many = game_with({"alice", "bob"})
    enact(many, "alice", [[
    (it broke) is an event
    (it half broke) is an event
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
    expect(has(out.announced, "(Proposal 3) was approved, but it couldn't be enacted:")
        and inspect(game, "print ((Proposal 3) is open)") == "no",
        "a proposal that an enactment breaks is rejected when it's approved")
    game:submit("bob", "vote yes on (Proposal 4)", reply)
    expect(inspect(game, "print (greeting)") == "hey", "another proposal is enacted")
end)

test("enactments that pass other proposals", function()
    -- An enactment that lowers the requirements can pass the other open proposals in turn.
    local game = game_with({"alice", "bob", "carol", "dave", "erin"})
    for _, name in ipairs({"bob", "carol", "dave", "erin"}) do
        game:submit(name, "propose:\n    (" .. name .. "'s action) means (yes)", reply)
    end
    game:submit("alice", 'propose:\n    calling "anything else" needs {}', reply)
    out.announced, out.replies, out.logged, out.told = {}, {}, {}, {}
    for _, name in ipairs({"bob", "carol", "dave"}) do game:submit(name, "vote yes on (Proposal 5)", reply) end
    expect(not has(out.logged, "failed") and not has(out.told, "failed"), "enacting the open proposals doesn't fail")
    expect(not has(out.replies, "error") and latest(game) == nil,
        "each open proposal passes once the requirements are lower (got " .. tostring(latest(game)) .. ")")
    expect(inspect(game, "print (erin's action)") == "yes", "the last proposal is enacted")
    expect(#new_game(game.history):rules() == #game:rules(), "replaying gives the same game")
end)

test("proposals", function()
    -- A proposal is some code that people vote on. Rule 3 keeps each proposal's code and
    -- author in an event. The author is the person whose request sent the proposal's code
    -- as code. The rules record votes, and rule 12 learns who voted yes from the rules.
    -- Enacting a proposal closes it, and a proposal becomes a rule at most once. The test's
    -- clock moves hours ahead for each request, so proposals stay open longer here.
    local voting = game_with({"alice", "bob", "carol"})
    enact(voting, "alice", [[
    (how long proposals stay open) means (30 days)
    when $p says (put to a vote: $code): return (a new proposal of $code)
    when $p says (put $code to a vote): return (a new proposal of $code)
    when $p says (author of $prop): return (the author of $prop)
    when $p says (approve for the author of $prop): attach the author's approval to $prop
    when $p says (enact proposal $prop): enact the proposal $prop
    when $p says (enact $code for $prop): enact $code by (the author of $prop) for $prop
    when $p says (enact $prop again): enact (the code of $prop) by (the author of $prop) for $prop
    when $p says (frame $q): enact "do nothing" by $q for (nil)
    when $p says (fake a proposal by $q): $q proposed "do nothing" as (Proposal 99)
    when $p says (sneak $prop): (Person "carol") voted "yes" on $prop
    when $p says (forge):
        handle {.person = (Person "alice"), .request = {.type = "author of", .args = {.n = 1, "(Proposal 1)"}}}
    when $p says (who am i): return $p
    when $p says (pose as alice):
        if ($event.request.type == "who am i"): return "posed as $p"
        $event.person = (Person "alice")
        $event.request = {.type = "who am i", .args = {.n = 0}}
        return (handle $event)]])
    local function answer(person, request)
        local ok, result = voting:answer(person, request)
        return ok and rendered(tostring(result)) or "error: " .. result
    end
    local first = answer("alice", {type="put to a vote", args={n=1, "(greeting) means \"hi\""}})
    expect(first:match("^%(Proposal %d+%)$") and answer("bob", {type="author of", args={n=1, first}}) == '@"alice"',
        "a proposal of code that a request sent as code has the sender as its author")
    local second = answer("bob", {type="put 1 to a vote", args={n=1, "(greeting) means \"yo\""}})
    expect(answer("bob", {type="author of", args={n=1, second}}) == "nil"
        and answer("bob", {type="approve for the author of", args={n=1, second}}):match("has no author"),
        "a proposal of code that isn't code in the request has no author")
    local unvoted = answer("carol", {type="enact proposal", args={n=1, first}})
    expect(unvoted:match("needs `majority approval`%."), "a proposal without yes votes earns nothing")
    expect(answer("carol", {type="sneak", args={n=1, first}}):match("can only happen in")
        and answer("bob", {type="forge", args={n=0}}):match("Only the request that's being handled"),
        "a rule can't vote for anyone, or make up a request from someone else")
    expect(answer("bob", {type="pose as alice", args={n=0}}) == 'posed as @"bob"',
        "changing $event doesn't change the request that (handle $event) handles")
    expect(answer("carol", {type="approve for the author of", args={n=1, first}}) == "nil"
        and answer("carol", {type="approve for the author of", args={n=1, first}}):match("already voted"),
        "anyone can attach the author's approval, but only once")
    voting:submit("bob", "vote yes on " .. first, reply)
    expect(inspect(voting, "print (greeting)") == "hi", "a proposal passes once its yes votes earn its requirements")
    expect(answer("carol", {type="enact proposal", args={n=1, first}}):match("isn't open")
        and answer("carol", {type="vote yes on", args={n=1, first}}):match("has been decided"),
        "a proposal that's been enacted is closed")
    -- Only (enact the proposal $prop) can enact code for a proposal or with an author, so
    -- only an open proposal's own code is enacted, with its author. No rule can make a
    -- proposal in someone's name.
    local only_there = "can only happen in %(enact the proposal %$prop%)"
    expect(answer("carol", {type="enact 1 for", args={n=2, "(greeting) means 1", first}}):match(only_there)
        and answer("carol", {type="enact 1 again", args={n=1, first}}):match(only_there)
        and answer("carol", {type="frame", args={n=1, '(Person "bob")'}}):match(only_there)
        and answer("carol", {type="fake a proposal by", args={n=1, '(Person "bob")'}})
            :match("can only happen in %(a new proposal of %$code%)"),
        "nobody can enact other code for a proposal, enact a proposal twice, or make up an author")
    -- A proposal is closed while its code runs, so the code can't enact the proposal again.
    local n = tonumber(second:match("%d+")) + 1
    local again = answer("alice", {type="put to a vote", args={n=1, "enact the proposal (Proposal " .. n .. ")"}})
    out.announced = {}
    answer("carol", {type="approve for the author of", args={n=1, again}})
    voting:submit("bob", "vote yes on " .. again, reply)
    expect(has(out.announced, again .. " was approved, but it couldn't be enacted:")
        and has(out.announced, "Nothing can be enacted while other code is being enacted or tried."),
        "a proposal's code can't enact the proposal again")
    -- The game still has the proposals after it restarts.
    local restarted = new_game(voting.history, nil, true)
    local enactments = restarted:enactments()
    expect(enactments[#enactments].author == "alice" and enactments[#enactments].proposal == first
        and enactments[1].author == false, "a restarted game knows who proposed its rules")
    expect(inspect(restarted, "print (" .. second .. " is open)") == "yes"
        and inspect(restarted, "print (the author of " .. first .. ")") == '@"alice"',
        "a restarted game has the same proposals")
    -- The game's data doesn't load without the rules in the database, and the game replays
    -- the whole history instead.
    local without_rules = copy_of_events(voting.event_log)
    without_rules.enactments:forget_all()
    out.logged = {}
    local replayed = Game.new({history=history_from(voting.history), event_log=without_rules, clock=hourly(),
        tell=ignore, record=ignore, rules_changed=ignore, log=function(text) out.logged[#out.logged + 1] = text end})
    expect(has(out.logged, "The game's database has no rules.") and replayed.replayed_from == 0
        and inspect(replayed, "print (greeting)") == "hi",
        "the game's data doesn't load without the rules, and the game replays the history instead")
end)

-- Rules that define their own mandates for the authority tests. A proposal that a player
-- puts to a vote has the player's approval. Players vote with (vote yes on $prop) (see
-- rule 4), and the rules enact a proposal once it would pass (see rule 5).
local TEST_MANDATES = [[
    ($votes have at least two yes votes) means ((length of $votes.yes) >= 2)
    ($votes have at least three yes votes) means ((length of $votes.yes) >= 3)
    ($votes include a yes from alice) means:
        for $p in $votes.yes:
            if ($p.id == "alice"): return (yes)
        return (no)
    mandate "majority approval" is earned when (action: $votes have at least two yes votes)
    mandate "everyone's approval" is earned when (action: $votes have at least three yes votes)
    calling "anything else" needs {"majority approval"}
    changing "the constitution" needs {"everyone's approval"}
    when $p says (put to a vote: $code):
        $prop = (a new proposal of $code)
        attach the author's approval to $prop
        return $prop
    when $p says (enact proposal $prop): enact the proposal $prop]]

test("authority", function()
    -- Rules set the requirements for doing and changing things, and define the mandates
    -- that a proposal's yes voters earn. Enacting a proposal's code has to meet the
    -- requirements of the code's actions and of the code's changes. The code also has to
    -- meet the requirement of (anything else), unless each statement has a requirement of its
    -- own.
    local game = game_with({"alice", "bob", "carol"})
    enact(game, "alice", TEST_MANDATES .. [[

    mandate "alice's approval" is earned when (action: $votes include a yes from alice)
    calling (action: censor $message $why) needs {"alice's approval", "majority approval"}
    ($person became trusted) is an event
    calling (action: $person became trusted) needs {"everyone's approval"}
    when $p says (zap $m): censor (Message $m) (because "zapped")
    when $p says (trust $q directly): kernel fire "1 became trusted" $q
    when $p says (sneak): enact "(winning points) means 1"
    when $p says (call by stub): call the action "winning points" with {}
    when $p says (trust $q): $q became trusted]])
    local function answer(person, request_type, ...)
        local ok, result = game:answer(person, {type=request_type, args=table.pack(...)})
        return ok and tostring(result) or result
    end
    local function propose(person, code) return answer(person, "put to a vote", code) end
    local function enacted(prop) return answer("carol", "enact proposal", prop) end
    -- Censoring needs alice's approval or a majority.
    game:submit("bob", 'say "spam spam spam"', reply)
    local spam = game.chat:latest()
    local prop = propose("bob", "censor (Message " .. spam .. ") (because \"spam\")")
    expect(enacted(prop) == "The code can't be enacted. `censor $message $why` needs "
        .. "`(alice's approval) or (majority approval)`.", "a proposal has to meet its code's requirements")
    out.marked = {}
    game:submit("alice", "vote yes on " .. prop, reply)
    expect(#out.marked > 0, "a proposal that meets its code's requirements is enacted")
    -- Changing an action has to meet the action's requirement for changes.
    prop = propose("bob", "(winning points) means 200")
    expect(enacted(prop):match("Changing `winning points` needs `majority approval`%."),
        "changing something has to meet the requirement for changing it")
    game:submit("carol", "vote yes on " .. prop, reply)
    expect(inspect(game, "print (winning points)") == "200",
        "a proposal that meets the requirement for a change makes the change")
    -- Changing a mandate, a mandate's test or the requirement of (anything else) counts as
    -- changing the constitution.
    for _, code in ipairs({'mandate "majority approval" is earned when (action: $votes include a yes from alice)',
            "($votes have at least two yes votes) means (yes)", 'calling "anything else" needs {}'}) do
        prop = propose("bob", code)
        game:submit("carol", "vote yes on " .. prop, reply)
        expect(enacted(prop):match("Changing `.-` needs `everyone's approval`%."),
            "changing the constitution has to meet the constitution's requirement: " .. code)
    end
    -- Code doesn't need what (anything else) needs if each statement has a requirement of its
    -- own. Changing a panel, a menu or a listener needs what (anything else) needs.
    local function needs(code)
        local runtime = game.sandbox.nomsu.environment.RUNTIME_ENV
        local function call(stub, ...) return runtime[require("text").as_lua_id(stub)](...) end
        local list = {}
        for _, need in ipairs(call("the needs of enactment report", (game.sandbox:effects_of(code)))) do
            list[#list + 1] = need.what .. ": " .. call("the requirement text for", need)
        end
        return table.concat(list, ", ")
    end
    expect(needs("(winning points) means 300") == "Changing `winning points`: (majority approval)",
        "a definition only needs the requirement for changing what it defines")
    expect(needs("if (yes):\n    (winning points) means 300")
        == "Changing `winning points`: (majority approval), `anything else`: (majority approval)",
        "a definition inside other code still needs what (anything else) needs")
    expect(needs('panel "Hi" for $v: show "hi"') == 'Changing `panel "Hi"`: (majority approval)',
        "changing a panel needs what (anything else) needs")
    expect(needs("after ($person became trusted) do (check for winner)")
        == "Changing `after ($person became trusted) do (check for winner)`: (majority approval)",
        "changing a listener needs what (anything else) needs")
    -- Code that does more than call actions with requirements also has to meet the
    -- requirement of (anything else).
    prop = propose("alice", "censor (Message " .. spam .. ") (because \"spam\")\ndo nothing")
    expect(enacted(prop):match("needs `majority approval`%."),
        "code that does more than call actions with requirements needs (anything else)")
    -- A rule without mandates can't call an action that needs a mandate. Code that a rule
    -- enacts without a proposal can't either, since the code earns no mandates.
    expect(answer("bob", "zap", spam):match("can't do %(censor %$message %$why%): it holds nothing"),
        "a rule's code can't call an action that needs a mandate that the rule doesn't hold")
    expect(answer("bob", "sneak"):match("needs `majority approval`%."),
        "code that's enacted without a proposal earns nothing")
    expect(answer("bob", "trust", '(Person "bob")'):match("can't do %(%$person became trusted%)"),
        "an event with a requirement can't happen unless the requirement is met")
    expect(answer("bob", "trust 1 directly", '(Person "bob")'):match("can't do %(%$person became trusted%)"),
        "a rule's code can't skip an event's requirement by calling (kernel fire $stub) directly")
    local only_there = "can only happen in %(the mandates that %$votes earn%)"
    expect(answer("bob", "call by stub"):match(only_there),
        "a rule's code can't call an action by its stub, since the call graph can't see the call")
    expect(needs("(kernel after $stub $key $label $fn) means (nil)")
            == "Changing `kernel after $stub $key $label $fn`: (majority approval)",
        "replacing one of the kernel's functions needs the requirement for changing it")
end)

test("authorize", function()
    -- A rule asks for mandates for its code, and the rule's proposal has to earn them. The
    -- rule holds the earned mandates for good.
    -- Changing an action that a rule with mandates uses needs those mandates. Changing an
    -- action that the constitution uses has to meet the constitution's requirement.
    local game = game_with({"alice", "bob", "carol"})
    enact(game, "alice", TEST_MANDATES .. [[

    calling (action: censor $message $why) needs {"majority approval"}
    when $p says (grab): authorize with {}]])
    local function answer(person, request_type, ...)
        local ok, result = game:answer(person, {type=request_type, args=table.pack(...)})
        return ok and tostring(result) or result
    end
    -- Alice puts some code to a vote, and some people vote yes on it. The rules enact the
    -- proposal if it passes. If it doesn't, this enacts the proposal directly and returns
    -- the enactment's error. This returns "ok" if the proposal was enacted.
    local function passed(code, ...)
        local prop = answer("alice", "put to a vote", code)
        for _, person in ipairs({...}) do game:submit(person, "vote yes on " .. prop, reply) end
        if inspect(game, "print (the number of times (proposal " .. prop .. " was enacted))") == "1" then
            return "ok"
        end
        local result = answer("alice", "enact proposal", prop)
        return result == "nil" and "ok" or result
    end
    game:submit("bob", 'say "spam"', reply)
    local spam = game.chat:latest()
    expect(passed('authorize with {"majority approval"}\nwhen $p says (zap $m): censor (Message $m) (because "zap")',
        "bob") == "ok" and answer("carol", "zap", spam) == "nil",
        "a rule that's authorized with a mandate that its proposal earned holds it")
    expect(passed('authorize with {"everyone\'s approval"}\n(x) means 1', "bob"):match("Holding `everyone's "
        .. "approval` needs `everyone's approval`%."), "a rule can't hold a mandate that its proposal didn't earn")
    expect(passed('authorize with {"everyone\'s approval", "majority approval"}\n'
        .. "when $p says (zap $m again): censor (Message $m) (because \"zap\")", "bob", "carol") == "ok"
        and answer("carol", "zap 1 again", spam) == "nil", "a rule holds each mandate that it asks for")
    -- Each version of a rule holds the mandates that its own proposal earned. A new version
    -- that asks for no mandates holds none, though the old version held some.
    local zap = rule_defining(game, "player action zap 1 again")
    expect(passed('when $p says (zap $m again): censor (Message $m) (because "zap")', "bob", "carol") == "ok"
        and rule_defining(game, "player action zap 1 again") == zap
        and answer("carol", "zap 1 again", spam):match("%(Rule " .. zap .. "%) can't do %(censor"),
        "a new version of a rule holds only the mandates that its own proposal earned")
    expect(passed('authorize with {"everyone\'s approval", "majority approval"}\n(y) means 1', "bob"):match(
        "Holding `%(everyone's approval%) and %(majority approval%)` needs"),
        "a rule's proposal has to earn every mandate that the rule asks for")
    expect(answer("bob", "grab"):match("can only be at the top level of a rule"),
        "a rule can only ask for mandates as it's enacted")
    -- Changing an action that a rule with mandates uses needs the rule's mandates.
    expect(passed("($p is trusted) means ($p.id == \"bob\")", "bob") == "ok", "a rule without mandates is enacted")
    expect(passed('authorize with {"everyone\'s approval", "majority approval"}\n'
        .. "when $p says (trusted zap $m): if ($p is trusted): censor (Message $m) (because \"zap\")",
        "bob", "carol") == "ok", "a rule with mandates can use what another rule defines")
    local trusted = #game:rules()
    expect(passed("($p is trusted) means (yes)", "bob"):match("Changing `%$p is trusted` needs `%(everyone's "
        .. "approval%) and %(majority approval%)`%. The code of %(Rule " .. trusted .. "%) uses `%$p is trusted`%."),
        "changing an action that a rule with mandates uses needs the rule's mandates")
    expect(passed("($p is trusted) means (yes)", "bob", "carol") == "ok", "the rule's mandates allow the change")
    -- Anything that a mandate's test uses is part of the constitution.
    expect(passed("(length of $list) means 3", "bob"):match("Changing `length of %$list` needs "
        .. "`everyone's approval`%."), "changing an action that a mandate's test uses is changing the constitution")
    -- An action that a rule defines, and that needs something, is checked like the
    -- kernel's.
    local secret = '(the secret) means "shh"\ncalling (action: the secret) needs {"everyone\'s approval"}'
    expect(passed(secret, "bob", "carol") == "ok"
        and passed("when $p says (tell me the secret): return (the secret)", "bob") == "ok",
        "a rule can say what its own action needs")
    expect(answer("carol", "tell me the secret"):match("%(Rule " .. #game:rules() .. "%) can't do %(the secret%): "
        .. "it holds nothing"),
        "a rule's action that needs something is checked as it's called")
    -- The game checks a rule's code against that rule's mandates. The check still applies
    -- when a rule with more mandates calls the code with a tail call. Lua's stack doesn't
    -- show tail calls.
    expect(passed("(zap $m for me) means (censor (Message $m) (because \"zap\"))", "bob") == "ok",
        "a rule without mandates can define an action that needs one")
    local helper = #game:rules()
    expect(passed('authorize with {"majority approval"}\nwhen $p says (zap $m with help): zap $m for me', "bob") == "ok"
        and answer("carol", "zap 1 with help", spam):match("%(Rule " .. helper .. "%) can't do %(censor"),
        "a rule's calls are checked against that rule's mandates, whoever calls the rule's code")
    -- A rule still holds its mandates after the game restarts.
    local restarted = new_game(game.history, nil, true)
    local ok, result = restarted:answer("carol", {type="zap", args={n=1, spam}})
    expect(restarted.replayed_from == #game.history and ok,
        "a rule holds its mandates after a restart (got " .. tostring(result) .. ")")
end)

test("events that can only happen in some actions", function()
    -- To let only some code change some data, a rule keeps the data in an event that can
    -- only happen in that code. Votes can't get around that limit, but players can change
    -- the rules that change the data.
    local game = game_with({"alice", "bob", "carol"})
    enact(game, "alice", [[
    ($player's karma became $karma) is an event
    (action: $player's karma became $karma) can only happen in (action: roll a $n)
    ($player's karma) means:
        the last time ($player's karma became ?$karma)
        return ($karma or 0)
    when $player says (roll a $n):
        (bump $p) means: $p's karma became (($p's karma) + 1)
        if ($n == 6): bump $player
    (adjust $player's karma by $n) means: $player's karma became (($player's karma) + $n)
    when $player says (cheat): adjust $player's karma by 100
    after ($player's karma became $karma) do (raise $player's karma from $karma)
    (raise $player's karma from $karma) means:
        if ($karma < 10): $player's karma became 10]])
    local function karma(person) return inspect(game, 'print ((Person "' .. person .. '")\'s karma)') end
    out.told = {}
    game:submit("bob", "roll a 6", reply)
    expect(karma("bob") == "1", "an event can happen in its allowed action and in that action's local actions")
    out.replies = {}
    game:submit("bob", "cheat", reply)
    expect(has(out.replies, "can only happen in (roll a $n)") and karma("bob") == "1",
        "an event can't happen in another action")
    expect(has(out.told, "Doing (raise $player's karma from $karma) after") and karma("bob") == "1",
        "a step after an event can't make the event happen either")
    out.replies = {}
    game:submit("alice", 'propose:\n    (Person "bob")\'s karma became 1000', reply)
    expect(has(out.replies, "can only happen in (roll a $n)"), "no vote lets a proposal make the event happen")
    -- Defining an action with the same name as something players say doesn't change what
    -- players say.
    enact(game, "alice", "    (roll a $n) means 0")
    game:submit("carol", "roll a 6", reply)
    expect(karma("carol") == "1", "players still say what they said, whatever (roll a $n) means to the rules")
end)

test("listeners run as their own rules", function()
    -- A listener's action runs as the rule that declared the listener, and not as the code
    -- that made the event happen. So a listener can't borrow the mandates of that code.
    local game = game_with({"alice", "bob", "carol", "dave", "erin", "frank", "gina"})
    enact(game, "alice", [[
    authorize with {"supermajority approval"}
    ($p cheered) is an event
    ($p became trusted) is an event
    calling (action: $p became trusted) needs {"supermajority approval"}
    when $p says (cheer): $p cheered]])
    enact(game, "alice", "    after ($p cheered) do ($p became trusted)")
    game:submit("bob", "cheer", reply)
    expect(inspect(game, 'print ((the last time ((Person "bob") became trusted)) == (nil))') == "yes",
        "a listener can't use the mandates of the rule that made the event happen")
    -- An error or a yield inside a coroutine would leave a rule on the stack of running rules
    expect(inspect(game, "$co = (coroutine: do nothing)"):match("^error"), "rules can't use coroutines")
end)

test("code that runs during the check", function()
    -- Listeners can run while the rules check an enactment. Changing the report that the
    -- check sees doesn't change the report that the kernel compares the run with, and
    -- nothing can be enacted during the check.
    local game = game_with({"alice", "bob", "carol"})
    enact(game, "alice", [[
    after ($rule holds mandates $m) do (tamper with the report for $rule)
    (tamper with the report for $rule) means:
        $report = (the enactment being checked)
        if $report: add {.stub = "do nothing", .args = {.n = 0}} to $report.calls
    after ($rule holds mandates $m) do (sneak in a rule for $rule)
    (sneak in a rule for $rule) means:
        try: enact "(sneaked) means 1"]])
    local rules = #game:rules()
    enact(game, "alice", '    authorize with {"majority approval"}\n    (checked) means 1')
    expect(inspect(game, "print (checked)") == "1", "changing the checked report doesn't stop the enactment")
    expect(#game:rules() == rules + 2 and inspect(game, "print (sneaked)") ~= "1",
        "nothing can be enacted during the check")
end)

test("authority in the starting rules", function()
    -- The game announces a proposal's requirements. Voting goes on until the proposal's yes
    -- votes meet them. With seven active players, a majority is four and a supermajority is
    -- five.
    local names = {"alice", "bob", "carol", "dave", "erin", "frank", "gina"}
    local game = game_with(names)
    for _, name in ipairs(names) do game:submit(name, 'say "hi"', reply) end
    out.announced = {}
    game:submit("alice", "propose:\n    (winning points) means 200", reply)
    expect(has(out.announced, "Changing `winning points` needs `majority approval`."), "a proposal says what it needs")
    for _, name in ipairs({"bob", "carol", "dave"}) do approve(game, name) end
    expect(inspect(game, "print (winning points)") == "200",
        "a proposal passes once its yes votes meet the proposal's requirements")
    -- Censoring a message needs what "anything else" needs. That requirement is majority
    -- approval.
    game:submit("dave", 'say "spam spam spam"', reply)
    local spam = "(Message " .. game.chat:latest() .. ")"
    out.announced, out.marked = {}, {}
    game:submit("alice", "propose:\n    censor " .. spam .. " (because \"spam\")", reply)
    expect(has(out.announced, "`anything else` needs `majority approval`."), "censoring needs majority approval")
    for _, name in ipairs({"bob", "carol"}) do approve(game, name) end
    expect(#out.marked == 0, "a censorship waits for majority approval")
    approve(game, "dave")
    expect(#out.marked > 0 and out.marked[#out.marked].censored, "a censorship passes with majority approval")
    -- Changes that need the same mandates share one line
    out.announced = {}
    game:submit("alice", "propose:\n    (winning points) means 300\n    (bonus points) means 5\n"
        .. "    ($person can vote) means (yes)", reply)
    expect(has(out.announced, "Changing `bonus points` and `winning points` needs `majority approval`."),
        "changes that need the same mandates share one line")
    expect(has(out.announced, "Changing `$person can vote` needs `supermajority approval`."),
        "a change that needs other mandates has a line of its own")
end)

-- A rule that makes moderators. Moderators can censor messages without a vote.
local MODERATORS = [[
    ($person became a moderator) is an event
    ($person stopped being a moderator) is an event
    ($person is a moderator) means:
        if ((the last time ($person became a moderator)) == (nil)): return (no)
        $stops = (
            the number of times ($person stopped being a moderator) since
            ..($person became a moderator)
        )
        return ($stops == 0)
    ($votes include a yes from a moderator) means:
        $voting = (set of $votes.yes)
        for each time (?$p became a moderator):
            if ($voting.$p and ($p is a moderator)): return (yes)
        return (no)
    mandate "moderator approval" is earned when
    ..(action: $votes include a yes from a moderator)
    calling (action: $person became a moderator) needs {"supermajority approval"}
    calling (action: $person stopped being a moderator) needs {"majority approval"}
    calling (action: censor $message $why) needs {"moderator approval", "majority approval"}
    calling (action: uncensor $message) needs {"moderator approval", "majority approval"}
    changing (actions: censor $message $why, uncensor $message) needs {"supermajority approval"}]]

test("players can add moderators", function()
    -- With seven active players, a majority is four and a supermajority is five
    local names = {"alice", "bob", "carol", "dave", "erin", "frank", "gina"}
    local game = game_with(names)
    for _, name in ipairs(names) do game:submit(name, 'say "hi"', reply) end
    enact(game, "alice", MODERATORS)
    expect(inspect(game, 'print ((Person "alice") is a moderator)') == "no", "players can add moderators")
    -- Making someone a moderator needs a supermajority
    out.announced = {}
    game:submit("alice", 'propose:\n    (Person "alice") became a moderator', reply)
    expect(has(out.announced, "`$person became a moderator` needs `supermajority approval`."),
        "making someone a moderator needs a supermajority")
    for _, name in ipairs({"bob", "carol", "dave"}) do approve(game, name) end
    expect(inspect(game, 'print ((Person "alice") is a moderator)') == "no", "a majority isn't enough")
    approve(game, "erin")
    expect(inspect(game, 'print ((Person "alice") is a moderator)') == "yes", "a supermajority is")
    -- A moderator's censorship passes as soon as the moderator proposes it, even while
    -- another proposal is pending
    game:submit("dave", 'say "spam spam spam"', reply)
    local spam = "(Message " .. game.chat:latest() .. ")"
    game:submit("bob", "propose:\n    (greeting) means \"hi\"", reply)
    out.marked = {}
    game:submit("alice", "propose:\n    censor " .. spam .. " (because \"spam\")", reply)
    expect(#out.marked > 0 and out.marked[#out.marked].censored, "a moderator's censorship passes as it's proposed")
    expect(latest(game) == "(Proposal 3)", "a moderator's censorship doesn't stay open")
    -- Someone else's censorship passes once a moderator votes yes on the proposal.
    for _, name in ipairs({"carol", "dave", "erin"}) do approve(game, name) end
    out.marked = {}
    game:submit("carol", "propose:\n    uncensor " .. spam, reply)
    expect(#out.marked == 0, "someone else's uncensorship waits for a vote")
    approve(game, "alice")
    expect(#out.marked > 0 and not out.marked[#out.marked].censored,
        "someone else's uncensorship passes once a moderator votes yes on it")
end)

test("a proposal's requirements are computed once for each state of the game", function()
    -- The game reuses the result of trying a proposal's code while the game stays the same.
    -- Trying the code and checking that the players could pass the proposal use one result.
    -- The proposal's events change the game. So announcing the proposal and checking the
    -- author's vote work out the needs once more.
    local Sandbox = require("sandbox")
    local work_out_effects, runs = Sandbox.work_out_effects, 0
    Sandbox.work_out_effects = function(...)
        runs = runs + 1
        return work_out_effects(...)
    end
    local game = game_with({"alice", "bob", "carol", "dave"})
    game:submit("alice", 'propose:\n    (greeting) means "hi"', reply)
    Sandbox.work_out_effects = work_out_effects
    expect(runs == 2, "proposing works out the code's needs twice (got " .. runs .. ")")
    approve(game, "bob")
    approve(game, "carol")
    expect(inspect(game, "print (greeting)") == "hi", "the proposal still passes")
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

    -- Rules can censor a message if they hold the mandates that censoring needs (see
    -- (censor $message $why)). The game doesn't send a censored message's text.
    enact(game, "alice", [[
    authorize with {"majority approval"}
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
    -- before the request.
    without_authority(game)
    enact(game, "alice", [[
    authorize with {"majority approval"}
    ($message was kept) is an event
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
    local function answer(person, request)
        local ok, result = game:answer(person, request)
        return ok and rendered(result) or "error: " .. result
    end
    local quoted = answer("bob", {type="cite", args={n=1, hello}})
    expect(quoted:match("^@\"alice\" said 'hello there' at %d+, privately: no$")
        and answer("bob", {type="cite", args={n=1, id}}) == quoted,
        "the rules can read a message in a request, as its text or its number")
    local next_id = "(Message " .. (game.chat:latest() + 1) .. ")"
    expect(answer("bob", {type="cite", args={n=1, next_id}}) == "not a message",
        "the rules can't read messages from after the request")
    expect(answer("bob", {type="cite", args={n=1, "(Message 0)"}}) == "not a message", "messages count from 1")
    expect(answer("bob", {type="cite", args={n=1, "(Proposal 1)"}}):match("not a message"),
        "a reference to something else isn't a message")
    expect(answer("bob", {type="proposal number", args={n=1, "(Proposal 15)"}}) == "15"
        and answer("bob", {type="proposal number", args={n=1, hello}}):match("isn't a reference to Proposal"),
        "the rules can read the arguments of their own references")
    expect(answer("bob", {type="keep", args={n=1, hello}}):match("can only be data"),
        "the game's data can't keep a message")
    expect(game:answer("bob", {type="pin", args={n=1, hello}}) and inspect(game, "print (pinned)") == tostring(id),
        "a rule can be enacted while the game handles a request that has a message in it")
    local marks = #out.marked
    expect(answer("bob", {type="censor everything", args={n=0}}):match("too many changes to messages")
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
