-- Plays games of Nomic with the rules in tests/authority-rules/ (see harness.lua). Those
-- rules are an earlier version of the game's starting rules. They require mandates for
-- changes, with the kernel's declarations, guards and (check the enactment). These tests
-- check more of those parts of the kernel than the starting rules use.
package.path = "tests/?.lua;" .. package.path
local h = require("harness")
local Game = require("nomic")
local Sandbox = require("sandbox")

h.rules = Sandbox.starting_rules("tests/authority-rules")

local out, test, expect, has, inspect = h.out, h.test, h.expect, h.has, h.inspect
local new_game, game_with, reply = h.new_game, h.game_with, h.reply
local rendered, rule_defining, ignore, QUIET = h.rendered, h.rule_defining, h.ignore, h.QUIET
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
    -- them, or anything that they call, needs supermajority approval. So does changing
    -- when voting ends.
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

test("enactments that pass other proposals", function()
    -- An enactment that lowers the requirements can pass the other open proposals in
    -- turn.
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
    -- Enacting a proposal closes it, and a proposal becomes a rule at most once. The
    -- test's clock moves hours ahead for each request, so proposals stay open longer
    -- here.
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
    -- A proposal is closed while its code runs, so the code can't enact the proposal
    -- again.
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
    -- The game's data doesn't load without the rules in the database, and the game
    -- replays the whole history instead.
    local without_rules = copy_of_events(voting.event_log)
    without_rules.enactments:forget_all()
    out.logged = {}
    local replayed = Game.new({history=history_from(voting.history), event_log=without_rules, rules=h.rules,
        clock=hourly(), tell=ignore, record=ignore, rules_changed=ignore,
        log=function(text) out.logged[#out.logged + 1] = text end})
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
    -- meet the requirement of (anything else), unless each statement has a requirement of
    -- its own.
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
    -- Changing a mandate, a mandate's test or the requirement of (anything else) counts
    -- as changing the constitution.
    for _, code in ipairs({'mandate "majority approval" is earned when (action: $votes include a yes from alice)',
            "($votes have at least two yes votes) means (yes)", 'calling "anything else" needs {}'}) do
        prop = propose("bob", code)
        game:submit("carol", "vote yes on " .. prop, reply)
        expect(enacted(prop):match("Changing `.-` needs `everyone's approval`%."),
            "changing the constitution has to meet the constitution's requirement: " .. code)
    end
    -- Code doesn't need what (anything else) needs if each statement has a requirement of
    -- its own. Changing a panel, a menu or a listener needs what (anything else) needs.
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
    -- A rule asks for mandates for its code, and the rule's proposal has to earn them.
    -- The rule holds the earned mandates for good.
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
    -- Each version of a rule holds the mandates that its own proposal earned. A new
    -- version that asks for no mandates holds none, though the old version held some.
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
    -- A listener's action runs as the rule that declared the listener, and not as the
    -- code that made the event happen. So a listener can't borrow the mandates of that
    -- code.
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
    -- An error or a yield inside a coroutine would leave a rule on the stack of running
    -- rules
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
    -- The game announces a proposal's requirements. Voting goes on until the proposal's
    -- yes votes meet them. With seven active players, a majority is four and a
    -- supermajority is five.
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
    -- The game reuses the result of trying a proposal's code while the game stays the
    -- same. Trying the code and checking that the players could pass the proposal use one
    -- result. The proposal's events change the game. So announcing the proposal and
    -- checking the author's vote work out the needs once more.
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

h.finish("authority")
