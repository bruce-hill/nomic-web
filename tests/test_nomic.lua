-- Plays games of Nomic and checks that replaying each game gives the same game.

-- Each test has its own games. To run only some tests, give part of their names, like this:
--     lua tests/test_nomic.lua panels
package.path = "lib/?.lua;" .. package.path
local Game = require("nomic")
local analysis = require("rule_analysis")
local store = require("store")
local event_logs = require("events")
local sqlite3 = require("lsqlite3")

-- Shows each person as @ and the person's ID, like '@"alice"'. In these tests, each
-- person's ID is their username.
local function rendered(text) return (string.gsub(text, '%(Person "([^"]-)"%)', '@"%1"')) end

-- What the games in a test did. Each test starts with these lists empty.
local announced, replies, saved, rule_updates, told, logged, inputs, marked
-- A clock that moves an hour ahead each time a game reads it. So people wait an hour
-- between entries, unless a test sets the time.
local function hourly()
    local time = 0
    return function()
        time = time + 3600000
        return time
    end
end
-- A copy of a game's history, or an empty history. A game adds entries to its history,
-- so each game gets a copy of the history that it starts with.
local function history_from(entries)
    return {table.unpack(entries or {})}
end
-- Copies every table of a game's database, like the events, the proposals and the chat.
-- The copy is like the database that a restarted server opens.
local chat = require("chat")
local function copy_of_events(log)
    local copy = event_logs.in_memory()
    chat.open(copy.db):close()
    for name in log.db:urows("SELECT name FROM sqlite_master WHERE type = 'table'") do
        local select = log.db:prepare("SELECT * FROM " .. name)
        local columns = select:columns()
        -- (The copy already has a secret of its own, so the copy's rows are replaced)
        local insert = copy.db:prepare("INSERT OR REPLACE INTO " .. name .. " VALUES (?"
            .. string.rep(", ?", columns - 1) .. ")")
        while select:step() == sqlite3.ROW do
            local row = select:get_values()
            for i = 1, columns do insert:bind(i, row[i]) end
            insert:step()
            insert:reset()
        end
        select:finalize()
        insert:finalize()
    end
    return copy
end
-- The games that new_game made, by their histories
local games = setmetatable({}, {__mode="k"})
-- A new game, or a game made from another game's history. A game made from another game's
-- history gets a copy of the other game's database, like the database that a restarted
-- server opens, so the game can read the other game's chat. If `restart` is set, the game
-- starts from the database's data, like a restarted server. Otherwise, the game replays
-- the whole history.
local function new_game(entries, clock, restart)
    local other = entries and games[entries]
    local game = Game.new({
        history=history_from(entries),
        event_log=other and copy_of_events(other.event_log),
        clock=clock or hourly(),
        replay=not restart,
        tell=function(recipient, message)
            -- Chat shows the sender, like '@"dave": hello'. Private chat starts with
            -- "(private) ".
            local text = (message.private and "(private) " or "")
                .. (message.from and '@"' .. message.from .. '": ' or "") .. rendered(message.text)
            announced[#announced + 1] = text
            told[#told + 1] = recipient .. ": " .. text
        end,
        log=function(text) logged[#logged + 1] = rendered(text) end,
        record=function(entry) saved[#saved + 1] = store.serialize(entry) end,
        rules_changed=function(rules) rule_updates[#rule_updates + 1] = #rules end,
        marked=function(messages)
            for _, message in ipairs(messages) do marked[#marked + 1] = message end
        end,
    })
    games[game.history] = game
    return game
end
-- Input that the game shows back to a player goes in `inputs`, not in `replies`.
local function reply(text, kind)
    if kind == "input" then inputs[#inputs + 1] = text
    else replies[#replies + 1] = kind .. ": " .. rendered(text) end
end
-- The game handles a request as if someone's code sent it. If the request fails, the
-- problem is a reply.
local function handle(g, person, request)
    local ok, problem = g:answer(person, request)
    if not ok then reply(problem, "error") end
end
-- Someone joins a game, with their username as their ID.
local function join(g, name)
    g:set_profile(name, {username=name})
end
-- The text of the last message that a person was sent
local function last_said(g, person)
    local recent = g:recent(person)
    return recent[#recent] and recent[#recent].text
end

local only = arg[1]
local failures, current = 0, nil
local function expect(cond, what)
    if not cond then
        failures = failures + 1
        print("FAIL " .. current .. ": " .. what)
        print("  announced: " .. table.concat(announced, "\n  "))
        print("  replies: " .. table.concat(replies, "\n  "))
    end
end
local function test(name, fn)
    if only and not string.find(name, only, 1, true) then return end
    announced, replies, saved, rule_updates, told, logged, inputs, marked = {}, {}, {}, {}, {}, {}, {}, {}
    current = name
    local ok, err = xpcall(fn, debug.traceback)
    if not ok then
        failures = failures + 1
        print("FAIL " .. name .. ": " .. tostring(err))
    end
end
local function has(list, text)
    for _, line in ipairs(list) do
        if string.find(line, text, 1, true) then return true end
    end
    return false
end
local function ignore() end
local QUIET = {print=ignore, message=ignore, send=ignore, try=ignore}
-- Runs code in a game's sandbox and returns the text that the code prints. The code runs
-- in a transaction that's always rolled back, so the code doesn't change the game. Unlike
-- players' code, this code can see the game's state. The printed text is kept in a table
-- that's made in the transaction, so the rollback keeps the table.
local function inspect(g, code)
    local sandbox = g.sandbox
    local printed, ok, err = table.unpack(sandbox:worked_out(sandbox.now, sandbox.last_message, function()
        local printed = {}
        local ok, err = sandbox:run(code, {print=function(text) printed[#printed + 1] = text end,
            message=ignore, send=ignore, try=ignore})
        return {printed, ok, err}
    end))
    if not ok then return "error: " .. tostring(err) end
    return rendered((string.gsub(table.concat(printed), "\n$", "")))
end
-- The number of the rule that defines a key now, like "action winning points" (see
-- Sandbox:plan)
local function rule_defining(g, key)
    return g.sandbox.owners[key]
end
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
-- A new game that these people have joined
local function game_with(names)
    local g = new_game()
    for _, name in ipairs(names) do join(g, name) end
    return g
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

test("players' code can't see or change the game", function()
    local game = game_with({"alice", "bob"})
    game:submit("alice", [[say "$game"]], reply)
    expect(last_said(game, "bob") == "nil", "players can't see the game's state")
    game:submit("alice", [[do: $game = {.points = {.alice = 99}}]], reply)
    expect(inspect(game, 'print ((Person "alice")\'s points)') == "10", "players can't change the game's state")
    for _, code in ipairs({'give "alice" 5 points', 'announce "hi"', 'enact "do nothing"',
            'kernel send {.type = "join the game", .args = {}}', 'post (system message "hi") to "bob"',
            'try enacting "do nothing"', 'print "hi"'}) do
        replies = {}
        game:submit("alice", "do: " .. code, reply)
        expect(has(replies, "is not defined"), "players can't use (" .. code .. ")")
    end
    expect(inspect(game, 'print ((Person "alice")\'s points)') == "10", "players can't use the game's other actions")
    replies = {}
    told = {}
    game:submit("alice", "(ten) means 10\nsay \"$(ten)\"", reply)
    expect(has(replies, "error: ") and #told == 0, "players can't define actions")
    replies = {}
    game:submit("alice", 'do: say "a" inline', reply)
    expect(has(replies, "is not defined"), "players can't print with Nomsu's (say $text inline)")
    replies = {}
    game:submit("alice", 'do: $x = (ask "x")', reply)
    expect(has(replies, "is not defined"), "players can't ask for input")
    replies = {}
    game:submit("alice", "do: exit", reply)
    expect(has(replies, "is not defined"), "players can't exit")
end)

test("messages", function()
    -- The game sends messages to one player, or to everyone with (announce $message)
    local game = game_with({"alice", "bob", "carol", "dave"})
    told = {}
    game:submit("dave", 'say "hello there"', reply)
    expect(has(told, 'alice: @"dave": hello there') and has(told, 'dave: @"dave": hello there'),
        "announcements go to every player")
    local rows = {}
    for text, count in game.chat.db:urows("SELECT text, (SELECT COUNT(*) FROM recipients WHERE message = id) "
            .. "FROM messages WHERE text = 'hello there'") do
        rows[#rows + 1] = text .. "*" .. count
    end
    expect(table.concat(rows, " ") == "hello there*4", "a message to everyone is stored once, with every player as "
        .. "a recipient (got " .. table.concat(rows, " ") .. ")")
    told = {}
    game:submit("dave", 'psst (Person "alice") "psst"', reply)
    expect(#told == 2 and has(told, "alice: (private) @\"dave\": @\"alice\": psst")
        and has(told, "dave: (private) @\"dave\": @\"alice\": psst"),
        "players can send messages to some players, and the sender sees the message")
    told = {}
    game:submit("dave", "(Person \"alice\"): what? (really", reply)
    expect(#told == 2 and has(told, "alice: (private) @\"dave\": @\"alice\": what? (really"),
        "table talk that starts with someone's name is only for that person, and keeps the typed text")
    told = {}
    game:submit("dave", "psst {(Person \"alice\"), (Person \"bob\")}: let's make a plot", reply)
    expect(#told == 3 and has(told, "bob: (private) @\"dave\": @\"alice\", @\"bob\": let's make a plot")
        and not has(told, "carol: (private) @\"dave\": @\"alice\", @\"bob\": let's make a plot"),
        "psst {...}: is only for the people in the braces")
    for _, text in ipairs({'(Person "alice"), (Person "bob"): let\'s make a plot',
            '(Person "alice") (Person "bob"): let\'s make a plot',
            'psst (Person "alice"), (Person "bob"): let\'s make a plot'}) do
        told = {}
        game:submit("dave", text, reply)
        expect(#told == 3 and has(told, "alice: (private) @\"dave\": @\"alice\", @\"bob\": let's make a plot")
            and has(told, "bob: (private) @\"dave\": @\"alice\", @\"bob\": let's make a plot"),
            "\"" .. text .. "\" is only for the people it names")
    end
    told = {}
    game:submit("dave", "(Person \"alice\") and (Person \"bob\"): let's make a plot", reply)
    expect(#told == 4, "table talk that starts with more than names isn't private")
    told = {}
    game:submit("dave", "psst (Person \"alice\"): approve", reply)
    expect(#told == 2 and has(told, "alice: (private) @\"dave\": @\"alice\": approve"),
        "private table talk that looks like code is still table talk")
    told, replies = {}, {}
    game:submit("dave", "(Person \"zed\"): hi", reply)
    expect(#told == 0
        and has(replies, "error: @\"zed\" isn't anyone here, so that wasn't sent."),
        "private table talk to someone who isn't anyone isn't sent")
    told = {}
    game:submit("dave", "dave@alice.com: hi", reply)
    expect(#told == 4, "an @ inside a word doesn't make table talk private")
    told = {}
    game:submit("dave", '@alice: hi @"bob"', reply)
    expect(#told == 4 and last_said(game, "carol") == '@alice: hi @"bob"',
        "names after @ aren't anyone, and don't make table talk private")
    enact(game, "bob", [[
    when $player says (greet me):
        post (system message "hello") to $player
        post (system message "there") to $player]])
    told = {}
    game:submit("dave", "greet me", reply)
    expect(#told == 1 and told[1] == "dave: hello\nthere",
        "consecutive messages from the game are joined into one message with no sender")
    told = {}
    handle(game, "bob", {type="dance", args={}})
    expect(has(told, 'bob: Nothing handles "dance" requests.') and #told == 1, "messages can go to one player")
    enact(game, "bob", [[
    when $player says (whisper $message to $other):
        post (system message "$player whispers: $message") to $other
        print "$player whispered to $other"]])
    told, logged, replies = {}, {}, {}
    game:submit("carol", 'whisper "psst" to (Person "alice")', reply)
    expect(#told == 1 and has(told, "alice: @\"carol\" whispers: psst"), "a message only goes to its recipient")
    expect(has(logged, "@\"carol\" whispered to @\"alice\"") and not has(announced, "carol whispered"),
        "what the game's sandbox prints goes to the log")
    enact(game, "bob", [[
    when $player says (poke $other):
        post (system message "poke") to $other]])
    replies = {}
    game:submit("carol", 'poke 5', reply)
    expect(has(replies,
        "error: The game had an error: Messages can only be posted to a person or a list of people, not number."),
        "recipients must be people")
    enact(game, "bob", [[
    when $player says (shout $message):
        post $message to $player
    when $player says (pretend $message):
        post {.text = $message, .private = (yes)} to $player]])
    replies = {}
    game:submit("carol", 'shout "hi"', reply)
    expect(has(replies, "error: The game had an error: Only a message, like (system message $text), can be posted, "
        .. "not string."), "only messages can be posted")
    replies = {}
    game:submit("carol", 'pretend "hi"', reply)
    expect(has(replies, "error: The game had an error: Only a message from a person can be private."),
        "only chat can be private")
    announced = {}
    handle(game, "bob", {type="dance", args={}})
    expect(has(announced, 'Nothing handles "dance" requests.'), "unknown requests are reported")
end)

test("limits and errors", function()
    local game = game_with({"alice"})
    game:submit("alice", "repeat:\n    do nothing", reply)
    expect(has(replies, "limit"), "infinite loops are stopped")
    replies = {}
    game:submit("alice", [[say "$(1 + {})"]], reply)
    expect(has(replies, "error: "), "errors are reported")
    game:submit("alice", [[say "still here"]], reply)
    expect(last_said(game, "alice") == "still here", "the game still works after errors")
end)

test("voting on proposals", function()
    -- Everyone can vote on a proposal. A proposal needs at least two yes votes, so the
    -- author's vote alone is never enough.
    local game = new_game()
    join(game, "bob")
    local rule_count = #game:rules()
    game:submit("bob", [[
propose:
    (greeting) means "hi"]], reply)
    expect(has(replies, "Too few players can vote for this proposal to pass.")
        and not has(announced, "proposed"), "a proposal needs enough players to pass")
    for _, name in ipairs({"alice", "carol", "dave"}) do join(game, name) end
    announced, replies = {}, {}
    game:submit("bob", [[
propose:
    (greeting) means "hi"]], reply)
    expect(has(announced, "@\"bob\" proposed (Proposal 1):"), "proposals are announced, with their numbers")
    expect(inspect(game, "print (greeting)") ~= "hi", "proposals aren't enacted before the vote")
    replies = {}
    approve(game, "bob")
    expect(has(replies, "You've already voted on (Proposal 1)."), "a proposal's author has already voted on it")
    expect(not has(announced, "accepted"), "a proposal's author can't pass it alone")
    approve(game, "alice")
    expect(not has(announced, "accepted"), "a proposal isn't decided early while the other players could tie it")
    approve(game, "carol")
    expect(has(announced, "Congratulations @\"bob\"! Your proposal has been accepted!"),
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
    replies = {}
    game:submit("bob", "hi", reply, "(Nothing 9)")
    expect(has(replies, "error: There's no thread about (Nothing 9)"), "only something clickable has a thread")
    replies = {}
    game:submit("bob", "hi", reply, "(Proposal 1 2)")
    expect(has(replies, "error: There's no thread about (Proposal 1 2)"),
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
    replies = {}
    game:submit("carol", 'start a thread about ""', reply)
    expect(has(replies, "error: A thread's topic can't be empty."), "a topic can't be empty")
    game:submit("carol", 'start a thread about "' .. string.rep("🐱", 61) .. '"', reply)
    expect(has(replies, "error: A thread's topic can be at most 60 codepoints."), "a topic can't be too long")
    game:submit("carol", 'start a thread about "cat photos"', reply)
    expect(game:threads("dave")[1].thread == '(Topic "cat photos")'
        and string.find(texts("dave"), 'started a thread about (Topic "cat photos")', 1, true)
        and game:titles()['(Topic "cat photos")'] == "cat photos",
        "starting a thread about a topic announces the thread and puts it in everyone's list")
    -- Only a reference with a title has a thread. So the rules' checks on topics hold even
    -- for a post from a thread's page.
    replies = {}
    local long = '(Topic "' .. string.rep("🐱", 61) .. '")'
    for _, thread in ipairs({'(Topic "")', long, '(Person "alice")', "(Proposal 99)"}) do
        game:submit("bob", "hi", reply, thread)
        expect(has(replies, "error: There's no thread about " .. rendered(thread)),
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
    replies = {}
    game:submit("bob", "still here?", reply, cats)
    expect(not listed("dave") and texts("dave", cats) == "" and has(replies, "error: There's no thread about " .. cats),
        "a thread whose reference has no title isn't listed, and nobody can post in it")
    enact(game, "alice", "    title of (Topic $name): return $name")
    expect(listed("dave") and string.find(texts("dave", cats), "so cute", 1, true),
        "giving a reference its title back brings its thread back")
end)

test("titles", function()
    -- A title's summary of some code is the code's first line, without a comment's "#". A
    -- block that the line starts becomes "…". A long line is cut short at a word outside of
    -- parentheses and quotes, and ends with "…".
    local summary = require("views").summary
    for code, expected in pairs({
        ["when $p says (foo): do something"]="when $p says (foo)…",
        ["(winning points) means 100"]="(winning points) means 100",
        ['\n  # Points\n$game.points = {}']="Points",
        ['give (Person "guest:alice") 10 points for (because "no reason")']
            = 'give (Person "guest:alice") 10 points for…',
        ['give (Person "guest:alice") 10 points (because "ok")']
            = 'give (Person "guest:alice") 10 points (because "ok")',
        ["propose:"]="propose…",
    }) do
        expect(summary(code, 40) == expected, "(" .. code .. ") is summed up as (" .. summary(code, 40) .. ")")
    end
    -- A summary counts codepoints. A person counts as "@" and the person's name.
    local greeting = 'greet (Person "guest:ñandú") now'
    expect(summary(greeting, 13) == 'greet (Person "guest:ñandú")…' and summary("ñandú ñandú", 5) == "ñandú…",
        "a summary counts codepoints (got " .. summary(greeting, 13) .. ")")
    -- Trimming takes time linear in the text's length, even with long runs of whitespace
    local trimmed = require("views").trimmed
    expect(trimmed(" \t a b \n") == "a b" and trimmed(" \n ") == "" and trimmed("") == "",
        "trimming removes whitespace at the start and the end")
    local spaces = string.rep(" ", 200000)
    local started = os.clock()
    trimmed("a" .. spaces .. "b")
    summary(spaces .. "\n" .. string.rep('(Person "', 20000), 200000)
    expect(os.clock() - started < 5, "trimming and summing up long text is quick")
    -- Each rule's title comes from its code.
    local game = game_with({"alice"})
    expect(string.match(game:titles()["(Rule 2)"] or "", "^Rule 2: ."), "rules have titles")
end)

test("stdlib", function()
    -- The stdlib's actions for text and lists work in the rules
    local game = game_with({"alice"})
    for code, expected in pairs({
        ['print ("  hi there $(newline)" with whitespace trimmed)']="hi there",
        ['print (the first nonblank line of "$(newline)  $(newline)  # Points  $(newline)more")']="# Points",
        ['print ((the first nonblank line of " $(newline) ") == (nil))']="yes",
        ['print (the number of codepoints in "ab🐱")']="3",
        ['print (the number of codepoints in "👍🏽")']="2",
        ['print (the number of codepoints in "")']="0",
        ['print ("one two three" cut short to 9 bytes)']="one two",
        ['print ("one two" cut short to 7 bytes)']="one two",
        ['print ("ab😀" cut short to 4 bytes)']="ab",
        ['print ("ab😀c" cut short to 6 bytes)']="ab😀",
        ['print ({} joined in a phrase with "or")']="",
        ['print ({"a"} joined in a phrase with "or")']="a",
        ['print ({"a", "b"} joined in a phrase with "or")']="a or b",
        ['print ({"a", "b", "c"} joined in a phrase with "and")']="a, b and c",
        ['print (the summary of the code "# Points" in 48 codepoints)']="Points",
        ['print (the summary of the code "one two three" in 9 codepoints)']="one two…",
        ['print (2 days)']="172800",
        ['print (1 minute)']="60",
        ['print (how long 3661 is)']="1 hour, 1 minute, 1 second",
        ['print (how long (2 days) is)']="2 days",
        ['print (how long 0.5 is)']="1 second",
        ['print (how long 0 is)']="0 seconds",
    }) do
        local got = inspect(game, code)
        expect(got == expected, "(" .. code .. ") prints (" .. tostring(got) .. ")")
    end
    local patterns = {}
    for _, action in ipairs(game:rule_actions()) do patterns[action.pattern] = action.game end
    expect(patterns["$text cut short to $most bytes"] and patterns["$items joined in a phrase with $conjunction"],
        "the stdlib's actions are listed with their arguments' names")
end)

test("rejecting proposals", function()
    -- A proposal is rejected once it can't get most of the votes
    local game = game_with({"alice", "bob", "carol", "dave"})
    enact(game, "bob", '    (greeting) means "hi"')
    local rule_count = #game:rules()
    announced, replies = {}, {}
    game:submit("alice", [[
propose:
    (greeting) means "bye"]], reply)
    expect(has(announced, '@"alice" proposed (Proposal 2):\n```nomsu\n(greeting) means "bye"\n```'),
        "proposals are announced")
    vote_no(game, "bob")
    expect(not has(announced, "Sorry"), "a proposal isn't rejected while undecided players could pass it")
    vote_no(game, "carol")
    expect(has(announced, "Sorry @\"alice\", your proposal was rejected."),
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
    announced = {}
    time = time + 23 * HOUR
    game:run_due()
    expect(latest(game) == "(Proposal 1)", "a proposal stays open for a day")
    time = time + 2 * HOUR
    game:run_due()
    expect(latest(game) == nil and inspect(game, "print (greeting)") == "hey",
        "abstentions don't count at the deadline, so two yes votes beat one no vote")
    -- A proposal with too few yes votes is rejected at its deadline
    game:submit("alice", 'propose:\n    (greeting) means "hi"', reply)
    announced = {}
    time = time + 25 * HOUR
    game:run_due()
    expect(has(announced, "Sorry @\"alice\", your proposal was rejected.") and latest(game) == nil,
        "a proposal without enough yes votes is rejected at its deadline")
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
    -- supermajority is two thirds of the votes. Each needs at least two yes votes.
    local game = game_with({"alice"})
    local function approves(kind, yes, no)
        local code = "print (({.yes = (1 to %d), .no = (1 to %d)}) approve by a %s)"
        return inspect(game, string.format(code, yes, no, kind)) == "yes"
    end
    expect(approves("majority", 2, 1) and not approves("majority", 2, 2) and not approves("majority", 1, 0),
        "a majority is more yes votes than no votes, with at least two yes votes")
    expect(approves("supermajority", 2, 1) and not approves("supermajority", 3, 2)
        and approves("supermajority", 4, 2) and not approves("supermajority", 1, 0),
        "a supermajority is two thirds of the votes, with at least two yes votes")
end)

test("protecting votes", function()
    -- Only the vote handlers and the author's approval can record a vote. Changing any of
    -- them, or anything that they call, needs supermajority approval. So does changing when
    -- voting ends.
    local names = {"alice", "bob", "carol", "dave", "erin", "frank", "gina"}
    local game = game_with(names)
    local function needs(code)
        announced, replies = {}, {}
        game:submit("alice", "propose:\n    " .. string.gsub(code, "\n", "\n    "), reply)
        local found = false
        for _, message in ipairs(announced) do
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
    replies = {}
    game:submit("alice", 'propose:\n    (Person "bob") voted "yes" on (Proposal 1)', reply)
    expect(has(replies, "can only happen in (attach the author's approval to $prop), (vote no on $prop) or "
            .. "(vote yes on $prop)"), "a proposal can't record a vote")
end)

test("proposals with problems", function()
    local game = game_with({"alice", "bob"})
    local rule_count = #game:rules()
    -- A proposal with an error doesn't change anything, and only its author is told
    told, replies = {}, {}
    game:submit("bob", 'propose:\n    print (1 + {})', reply)
    expect(#told == 0 and has(replies, "error: Your proposal has a problem: "),
        "proposals with errors are rejected")
    replies = {}
    game:submit("bob", 'propose:\n    $x = (ask "x")', reply)
    expect(has(replies, "The action (ask) is not defined."), "proposals can't wait for the server's input")
    expect(#game:rules() == rule_count, "proposals with errors don't join the rules")

    -- When code can't be compiled, the game tells only the player why.
    told, replies = {}, {}
    game:submit("bob", 'propose:\n    stop', reply)
    expect(#told == 0 and has(replies, "error: Your proposal has a problem: "
            .. "Couldn't compile this code: break outside loop"),
        "proposals that don't compile say why")
    game:submit("bob", 'do: stop', reply)
    expect(has(replies, "error: Couldn't compile this code: break outside loop"), "code that doesn't compile says why")
    expect(#game:rules() == rule_count, "proposals that don't compile don't join the rules")

    -- The game catches calls to undefined actions, even in code that hasn't run yet. The
    -- game doesn't suggest the kernel's internal actions as alternatives.
    told, replies = {}, {}
    game:submit("bob", 'propose:\n    when $player says (do thing): anounce "hi"', reply)
    expect(has(replies, "Your proposal has a problem: The action (anounce \"hi\") isn't defined."
            .. " Maybe you meant (announce $message)?"),
        "proposals with undefined actions say which, and suggest others")
    expect(#told == 0 and #game:rules() == rule_count, "proposals with undefined actions are rejected")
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
    told, replies = {}, {}
    game:submit("bob", 'check proposal:\n    print (1 + {})', reply)
    expect(#told == 0 and has(replies, "error: That proposal has a problem: "),
        "checking code with an error says the problem")
    told, replies = {}, {}
    game:submit("bob", 'check proposal:\n    (winning points) means 150', reply)
    expect(#told == 0 and #replies == 1 and string.find(replies[1], "^view: ")
        and string.find(replies[1], "Changing `winning points` needs `majority approval`.", 1, true),
        "checking code replies to the player with the code's needs (got " .. tostring(replies[1]) .. ")")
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
    told, replies = {}, {}
    game:submit("bob", 'check proposal:\n    reply "Tried" to the request: show "tried"', reply)
    expect(#replies == 1 and not string.find(replies[1], "^view: tried"),
        "a reply from code that's being tried goes nowhere (got " .. table.concat(replies, " | ") .. ")")
    -- The rules can reply at most 8 times to one request
    enact(game, "alice", [[
    when $player says (echo $n):
        for $i in (1 to $n): reply "Echo" to the request: show "$i"]])
    replies = {}
    game:submit("bob", "echo 8", reply)
    expect(#replies == 8 and replies[8] == "view: 8", "the rules can reply to a request")
    replies = {}
    game:submit("bob", "echo 9", reply)
    expect(#replies == 1 and has(replies, "error: That's too many replies to one request"),
        "the rules can reply at most 8 times to one request, and a failed request sends no replies")
    local replayed = new_game(game.history)
    expect(#replayed:rules() == #game:rules(), "replaying requests with replies gives the same game")
end)

test("defining what players can say", function()
    local game = game_with({"bob", "carol"})
    -- One (when $player says ...) defines both the action and its handler
    enact(game, "bob", [[
    when $player says (wave at $other):
        announce "$player waves at $other."]])
    game:submit("carol", 'wave at "alice"', reply)
    expect(has(announced, '@"carol" waves at alice.'), "(when $player says ...) defines a request with arguments")

    -- Handlers receive their arguments unpacked. Each argument keeps its position, even
    -- when some are nil.
    enact(game, "bob", [[
    when $player says (rate $thing with $stars and $note):
        announce "$player rated $thing: $stars, $note."]])
    game:submit("carol", 'rate "soup" with (nil) and "salty"', reply)
    expect(has(announced, '@"carol" rated soup: nil, salty.'), "nil arguments keep their position")

    -- When an argument is a block of code, the handler gets the code as text.
    enact(game, "bob", [[
    when $player says (show $who: $code):
        announce "$player shows $who: $code"]])
    game:submit("carol", 'show "alice":\n    print 1\n    print (2 + 3)', reply)
    expect(has(announced, '@"carol" shows alice: print 1\nprint (2 + 3)'), "blocks are passed as their code")
    game:submit("carol", 'show "bob": say $x', reply)
    expect(has(announced, '@"carol" shows bob: say $x'), "inline blocks are passed as their code")

    enact(game, "bob", [[
    kernel set handler "shrug" (func $player $how (announce "$player shrugs $how."))]])
    handle(game, "carol", {type="shrug", args={"sadly"}})
    expect(has(announced, '@"carol" shrugs sadly.'), "handlers can be registered directly")
end)

test("people", function()
    -- Code refers to people by their IDs, like (Person "id"). Code never refers to people
    -- by their names, since names can change.
    local game = game_with({"alice", "bob", "carol", "dave"})
    enact(game, "bob", [[
    when $player says (wave at $other):
        announce "$player waves at $other."]])
    announced, replies = {}, {}
    game:submit("carol", 'wave at (Person "alice")', reply)
    expect(has(announced, "@\"carol\" waves at @\"alice\"."), "players' code can name people by their IDs")
    announced, replies = {}, {}
    game:submit("carol", 'wave at @"alice"', reply)
    expect(has(replies, "is not defined") and not has(announced, "waves at"), "code can't name people by their names")
    expect(inspect(game, 'print ((Person "alice").username)') == "alice"
        and inspect(game, 'print ((Person "alice").id)') == "alice", "people have IDs and usernames")
    expect(inspect(game, 'print ((Person "alice") == (Person "alice"))') == "yes", "each person is one object")
    expect(string.find(inspect(game, 'do: (Person "alice").username = "eve"'), "People can't be changed.", 1, true),
        "people can't be changed")
    game:submit("carol", 'propose:\n    wave at (Person "alice")', reply)
    local _, code = game.sandbox:run("return (the code of " .. latest(game) .. ")", QUIET)
    expect(code == 'wave at (Person "alice")', "proposals have people as they're written")
    vote_no(game, "alice")
    vote_no(game, "bob")
    told = {}
    game:submit("dave", 'thanks (Person "alice")', reply)
    game:submit("dave", '(Person "alice")', reply)
    expect(has(told, "alice: @\"dave\": thanks @\"alice\"") and has(told, "alice: @\"dave\": @\"alice\""),
        "people in table talk don't make it code")
    expect(game.sandbox:from_plain('(Person "alice")') == game.sandbox:person("alice")
        and game.sandbox:from_plain('hi (Person "alice")') == 'hi (Person "alice")',
        "text in a request is a person only when the whole text is the person's reference")
    -- People's profiles are part of the history. A person's name can change, but their ID
    -- can't.
    game:set_profile("alice", {username="Alice Aardvark"})
    expect(inspect(game, 'print ((Person "alice").username)') == "Alice Aardvark",
        "people can change their names, and stay the same person")
end)

test("table talk and code", function()
    local game = game_with({"alice", "dave"})
    told = {}
    game:submit("dave", 'can I do\n```nomsu\ncode blocks\n```\nnow?', reply)
    expect(has(told, "alice: @\"dave\": can I do\n```nomsu\ncode blocks\n```\nnow?"), "code blocks are table talk")
    told, replies = {}, {}
    game:submit("dave", 'this is some prose\n\nand another paragraph', reply)
    expect(has(told, "alice: @\"dave\": this is some prose\n\nand another paragraph"), "lines of prose are table talk")
    game:submit("dave", 'say "one"\nsay "two"', reply)
    expect(has(told, 'alice: @"dave": one') and has(told, 'alice: @"dave": two') and not has(told, 'say "one"'),
        "lines of code are code")
    game:submit("dave", 'here is a block:\n    of something', reply)
    expect(not has(told, "here is a block"), "indented lines are code")

    -- Anything that isn't code is table talk, even if it doesn't parse. Table talk goes to
    -- everyone.
    local chatting = game_with({"alice", "bob"})
    for _, text in ipairs({"nice proposal!", "hmm, maybe (or not)", 'she said "no"', "stop", "$5 is a lot", "ok.",
            "lol :)", "give me 5 points :P", "note: brb", "zork\nzork"}) do
        told, replies, inputs = {}, {}, {}
        chatting:submit("alice", "  " .. text .. "\n", reply)
        expect(has(told, "bob: @\"alice\": " .. text)
            and #replies == 0 and #inputs == 0, "(" .. text .. ") is table talk and isn't shown back as input")
    end
    -- Text is code if it uses the game's actions, has a block or an indented line, or uses
    -- variables. Such text is code even if it doesn't parse. Only the player sees the
    -- code's problems.
    for _, code in ipairs({"vote yes on (Proposal 1)", 'say "hi"', 'say "See $(starting points)"', "say (foo }",
            "do: zork", "$x = 1", "$x = 1\n$y = 2", "zork:\n    zork"}) do
        told, replies, inputs = {}, {}, {}
        chatting:submit("alice", code, reply)
        expect(not has(told, "@\"alice\": " .. code) and inputs[1] == code,
            "(" .. code .. ") is code and is shown back as input")
    end
    expect(has(told, "alice: ") == false and has(replies, "error: "), "problems with code are only shown to the player")
    -- Code that doesn't parse is still code, so only the player sees its problem
    for _, code in ipairs({"$x = [1, 2", "do: (", "say (foo }", "if (yes):\n    say (foo }"}) do
        told, replies, inputs = {}, {}, {}
        chatting:submit("alice", code, reply)
        expect(has(replies, "error: ") and not has(told, "@\"alice\": "),
            "(" .. code .. ") doesn't parse, and only the player sees its problem")
    end
end)

test("listing actions", function()
    -- Players can see which actions exist, and which are the game's rather than Nomsu's
    local game = game_with({"bob", "carol"})
    enact(game, "bob", [[
    when $player says (rate $thing with $stars and $note):
        announce "$player rated $thing: $stars, $note."]])
    local function action(pattern)
        for _, a in ipairs(game:actions()) do
            if a.pattern == pattern then return a end
        end
    end
    expect(action("rate $thing with $stars and $note").game, "the rules' actions are listed")
    expect(action("rate $thing with $stars and $note").rule == #game:rules(), "actions say which rule defines them")
    expect(action("say $message").rule == rule_defining(game, "player action say"),
        "the starting rules' actions say which rule defines them")
    expect(action("propose: $code") and action("propose: $code").rule == rule_defining(game, "player action propose"),
        "actions that take code are listed with a colon")
    expect(not action("when $person says $pattern $body") and not action("announce $message")
        and not action("send $request"), "the game's other actions aren't listed")
    expect(not action("$action means $body") and not action("$action compiles to $body"),
        "defining actions isn't listed")
    -- Proposals can use every action that the rules can use, so the game lists the rules'
    -- actions too.
    local function rule_action(pattern)
        for _, a in ipairs(game:rule_actions()) do
            if a.pattern == pattern then return a end
        end
    end
    expect(rule_action("announce $message") and rule_action("announce $message").rule
            == rule_defining(game, "action announce")
        and rule_action("$action means $body") and rule_action("when $person says $pattern $body").game,
        "the actions that rules can use are listed")
    expect(rule_action("propose: $code") and not rule_action("propose $code"),
        "the players' actions that take code are listed with a colon for rules too")
    expect(action("$list joined with $glue") and not action("$list joined with $glue").game,
        "Nomsu's actions are listed")
    expect(action("$it isn't empty"), "actions are listed the way they're typed")
end)

test("replaying history", function()
    -- A game loaded from the saved entries has the same rules and state.
    local game = game_with({"alice", "bob", "carol", "dave"})
    enact(game, "bob", '    (greeting) means "hi"')
    game:submit("carol", 'say "hello"', reply)
    local entries = {}
    for i, text in ipairs(saved) do entries[i] = store.deserialize(text) end
    local count = #game:rules()
    local state = [[print (greeting) " " ((Person "bob")'s points)]]
    local live_state = inspect(game, state)
    local loaded = new_game(entries)
    local loaded_state = inspect(loaded, state)
    expect(live_state == "hi 13" and loaded_state == live_state,
        "replaying history restores the game (live " .. live_state .. ", replayed " .. loaded_state .. ")")
    expect(#loaded:rules() == count, "replaying history restores the list of rules")
    expect(string.find(loaded:rules()[1], "A message from the game", 1, true)
        and loaded:rules()[count] == '(greeting) means "hi"',
        "the rules are the starting rules, then the enacted ones")
end)

test("answers", function()
    -- An action returns the value that the game's handler returns. So players can ask the
    -- game questions.
    local answering = game_with({"alice", "bob"})
    enact(answering, "alice", [[
    (the scores became $scores) is an event
    (the current scores) means:
        the last time (the scores became ?$scores)
        return ($scores or {.alice = 7})
    when $player says (my score): return ((the current scores).($player.username) or 0)
    when $player says (the scores): return (the current scores)
    when $player says (cheat): return (func 1)
    when $player says (me): return {.me = $player}
    when $player says (oops): fail "oops"
    when $player says (bump):
        $scores = (the current scores)
        $scores.($player.username) = (($scores.($player.username) or 0) + 1)
        the scores became $scores
        return $scores.($player.username)]])
    replies = {}
    answering:submit("alice", 'say "$(my score)"', reply)
    expect(last_said(answering, "bob") == "7", "actions return the game's answer")
    answering:submit("alice", [[
$scores = (the scores)
$scores.alice = 99
say "$(my score)"]], reply)
    expect(last_said(answering, "bob") == "7", "an answer is a copy, so changing it doesn't change the game")
    answering:submit("alice", [[
$me = (me).me
$answer = (($me == (Person "alice")) and $me.username)
say $answer]], reply)
    expect(last_said(answering, "bob") == "alice", "people in answers are still people")
    answering:submit("alice", 'say "$(bump) $(bump)"', reply)
    expect(last_said(answering, "bob") == "8 9", "each request is handled when it's sent")
    replies, told = {}, {}
    answering:submit("alice", "oops\nbump\nsay \"after\"", reply)
    expect(has(replies, "error: The game had an error: oops") and not has(told, "after"),
        "a request that fails stops the code that sent it")
    expect(inspect(answering, "print (the current scores).alice") == "9", "requests after a failed one aren't sent")
    replies = {}
    answering:submit("alice", 'say "$(cheat)"', reply)
    expect(has(replies, "error: The game had an error: A sandbox value can only be plain data"),
        "answers can only be plain data")
    replies = {}
    enact(answering, "alice", [[
    when $player says (everything):
        $text = "x"
        repeat 17 times: $text = "$text$text"
        return $text]])
    answering:submit("alice", 'say "$(everything)"', reply)
    expect(has(replies, "error: The game's answer can't be sent: it's too big"), "answers can't be too big")
    told = {}
    answering:submit("alice", [[
try: oops
..if it fails with $e: say "caught: $e"
say "$(my score)"]], reply)
    expect(has(told, 'bob: @"alice": caught: ') and has(told, "The game had an error: oops")
        and last_said(answering, "bob") == "9", "players can catch a request's error")
    -- Handling a request is the game's work, so that work doesn't count against the
    -- player's limits.
    enact(answering, "alice", [[
    when $player says (work):
        repeat 20000 times: do nothing
        return "done"]])
    replies = {}
    answering:submit("alice", '$n = 0\nrepeat 10 times: if ((work) == "done"): $n += 1\nsay "$n"', reply)
    expect(last_said(answering, "bob") == "10" and not has(replies, "error: "),
        "requests don't count against the player's limits")
    expect(inspect(new_game(answering.history), "print (the current scores).alice") == "9",
        "replaying gives the same answers")
end)

test("saying", function()
    -- Everyone sees what a player says.
    local talking = new_game()
    talking:set_profile("alice", {username="alice"})
    talking:set_profile("bob", {username="bob"})
    announced, replies = {}, {}
    talking:submit("alice", 'say "hi all"', reply)
    expect(has(announced, "@\"alice\": hi all"), "say is announced with the player's name")

    -- A proposal can change what (say $message) does.
    enact(talking, "alice", [[
    when $player says (say $message):
        announce "$player shouts $message!"]])
    announced = {}
    talking:submit("alice", 'say "hey"', reply)
    expect(has(announced, '@"alice" shouts hey!'), "proposals can redefine say")
    announced = {}
    talking:submit("alice", "hey there", reply)
    expect(has(announced, '@"alice" shouts hey there!'), "table talk is handled like say")
end)

test("trying proposals", function()
    -- The game tries a proposal and then undoes the trial. A proposal can print.
    local trying = game_with({"alice", "bob"})
    enact(trying, "alice", '    print "hello from a rule"')
    expect(not has(announced, "rejected"), "proposals that print aren't rejected")
    enact(trying, "alice", '    announce "hello from a rule"')
    expect(has(announced, "hello from a rule"), "an enacted proposal's announcements are delivered")

    -- The game tries a proposal with the earlier enacted proposals in place.
    enact(trying, "alice", '    (zork) means 1')
    announced = {}
    enact(trying, "alice", '    if ((zork) != 1): fail "zork isn\'t 1"')
    expect(not has(announced, "rejected"), "proposals can use what earlier proposals defined")

    -- Code that's being tried can't try other code.
    replies = {}
    enact(trying, "alice", '    try enacting "do nothing"')
    expect(has(replies, "can't try enacting"), "code that's being tried can't try enacting")

    -- A trial sees the game partway through the entry that runs the trial. Nothing that
    -- the trial does lasts.
    enact(trying, "alice", [[
    (it was probed) is an event
    (it was midway) is an event
    when $player says (probe):
        it was midway
        $problem = (
            try enacting (
                |it was probed
                |if (the last time (it was midway)): fail "saw it midway"
            )
        )
        post (system message "probed: $($problem or "fine")") to $player
        $problem = (try enacting "repeat: do nothing")
        post (system message "looped: $problem") to $player]])
    announced = {}
    trying:submit("alice", "probe", reply)
    expect(has(announced, "probed: saw it midway"), "a trial sees the changes that its entry has made so far")
    expect(inspect(trying, "print (the number of times (it was probed))") == "0",
        "a trial's changes don't last")
    expect(has(announced, "looped: That went over the"), "code that's tried has limits")
    expect(inspect(new_game(trying.history), "print (the number of times (it was probed))") == "0",
        "replaying a game with tries gives the same state")
end)

test("replacing an action with data", function()
    -- A variable has the same name in Lua as an action with one word, like $handle and
    -- (handle $event). Replacing an action with data is keeping data in a variable.
    local game = game_with({"alice", "bob", "carol"})
    replies = {}
    game:submit("alice", "propose:\n    $handle = 5", reply)
    expect(has(replies, "Rules can't keep data in variables, like $handle."),
        "a proposal can't replace an action with data")
    replies = {}
    game:submit("alice", "propose:\n    $everyone = {}", reply)
    expect(has(replies, "Rules can't keep data in variables, like $everyone."),
        "a proposal can't replace a kernel action with data")
end)

test("replacing the kernel's internals and Nomsu's actions", function()
    -- Compiled macros call some globals by another name, like at_1_fail for (fail $msg) and
    -- kernel_last_time for (the last time ...). The call graph can't see those calls, so
    -- rules can't replace those globals, or any of Nomsu's actions or Lua's functions.
    local game = game_with({"alice", "bob", "carol"})
    for pattern, code in pairs({
        ["at $source fail $msg"]="(at $source fail $msg) means (nil)",
        ["kernel last time $stub $mask $values $set"]="(kernel last time $stub $mask $values $set) means (nil)",
        ["kernel fire $stub"]="(kernel fire $stub) means (nil)",
        ["tostring"]="(tostring) means (nil)",
    }) do
        replies = {}
        game:submit("alice", "propose:\n    " .. code, reply)
        expect(has(replies, "Rules can't redefine (" .. pattern .. "), since the kernel or Nomsu needs it."),
            "a proposal can't redefine (" .. pattern .. ")")
    end
    -- Rules can still redefine the kernel's actions and the stdlib's actions, since the call
    -- graph sees their calls.
    enact(game, "alice", "    ($text with whitespace trimmed) means \"trimmed\"")
    expect(inspect(game, 'print (" x " with whitespace trimmed)') == "trimmed",
        "rules can redefine the stdlib's actions")
    -- Only a rule can declare an event, as the rule is enacted
    enact(game, "alice", "    when $p says (declare zap): kernel event \"zap\" (func $x $x)")
    replies = {}
    game:submit("bob", "declare zap", reply)
    expect(has(replies, "Events can only be defined by a rule, as it's enacted."),
        "a request can't declare an event")
    -- Only an event can happen, so no rule can record events for an event that a later
    -- rule declares
    expect(inspect(game, 'kernel fire "1 became trusted" (Person "alice")'):match("isn't an event"),
        "only an event can happen")
end)

test("guards that aren't actions", function()
    -- A guard that isn't an action stops every call of the guarded action
    local game = new_game()
    game.sandbox.registry.guard = {["now"]="nothing defines this guard"}
    expect(inspect(game, "print (now)"):match("can't be called, since its guard"),
        "a guard that isn't an action stops calls")
end)

test("kept reports", function()
    -- A trial keeps the code's report. Work that doesn't count against the limits uses the
    -- kept report, but counted work runs the code again. A replay doesn't try code, so the
    -- counted work costs the same in the replay (I1).
    local game = new_game()
    expect(game:trial("(kept) means 1") == nil, "the trial works")
    local sandbox, worked = game.sandbox, 0
    local work_out_effects = sandbox.work_out_effects
    sandbox.work_out_effects = function(...)
        worked = worked + 1
        return work_out_effects(...)
    end
    sandbox:effects_of("(kept) means 1")
    expect(worked == 0, "uncounted work uses the kept report")
    sandbox:effects_of("(kept) means 1", true)
    expect(worked == 1, "counted work runs the code again")
end)

test("trials that fail", function()
    -- When a trial fails in the kernel, the game treats the failure as a problem with the
    -- tried code. The game undoes that trial like any other.
    local failing = new_game()
    local rules, enactments = failing.sandbox:rule_count(), failing.sandbox:enactment_count()
    expect(failing:trial("do nothing") == nil and failing.sandbox:rule_count() == rules,
        "a trial that works leaves the rules as they were")
    local start_enactment = failing.sandbox.start_enactment
    failing.sandbox.start_enactment = function(sandbox)
        sandbox.event_log.enactments:add(sandbox:enactment_count() + 1, 0, "half done", nil, nil, 0)
        sandbox.rules[#sandbox.rules + 1] = {versions={{code="half done", keys={}, declared={}, kind="once"}}}
        error("the kernel broke")
    end
    logged = {}
    expect(failing:trial("do nothing") == "Trying that didn't work." and has(logged, "the kernel broke"),
        "a trial that fails in the kernel is a problem, and it's logged")
    expect(failing.sandbox:rule_count() == rules and failing.sandbox:enactment_count() == enactments,
        "a failed trial's changes are undone")
    failing.sandbox.start_enactment = start_enactment
    expect(failing:trial("do nothing") == nil, "trying works again after a trial failed")
end)

test("replaying doesn't send requests", function()
    local game = game_with({"alice", "bob"})
    enact(game, "alice", [[
    when $player says (ping):
        say "pong"]])
    game:submit("alice", "ping", reply)
    expect(has(announced, "pong"), "the request is handled when it's sent")
    announced = {}
    new_game(game.history)
    expect(not has(announced, "pong"), "replaying history doesn't send requests")
end)

test("requests that aren't tables", function()
    -- The game handles and saves requests that aren't tables like any other requests. So
    -- replaying the game gives the same state.
    local odd = game_with({"alice", "bob"})
    enact(odd, "alice", [[
    (a request was handled) is an event
    (handle $event) means:
        a request was handled]])
    saved = {}
    for _, request in ipairs({5, true, "text"}) do
        local ok, err = pcall(handle, odd, "alice", request)
        expect(ok, "handling " .. tostring(request) .. " doesn't fail (got " .. tostring(err) .. ")")
    end
    expect(#saved == 3, "requests that aren't tables are saved")
    local count = "print (the number of times (a request was handled))"
    local live_events = inspect(odd, count)
    local entries = {}
    for _, entry in ipairs(odd.history) do entries[#entries + 1] = store.deserialize(store.serialize(entry)) end
    local replayed_events = inspect(new_game(entries), count)
    expect(live_events == "3" and replayed_events == live_events,
        "replaying requests that aren't tables gives the same state (live "
        .. live_events .. ", replayed " .. replayed_events .. ")")
end)

test("telling the time", function()
    -- Entries record the time from the game's clock, in whole milliseconds
    local time = 1000000
    local timed = new_game(nil, function() return time end)
    join(timed, "alice")
    time = 1000250
    join(timed, "bob")
    expect(timed.history[1].time == 1000000 and timed.history[#timed.history].time == 1000250,
        "entries record the clock's time")
    -- The rules read the time of the entry that's being handled, in seconds
    timed:submit("alice", [[
propose:
    ($time was stamped) is an event
    when $person says (stamp):
        (now) was stamped
        announce "It is $(now)."]], reply)
    time = 1000500
    approve(timed, "bob")
    time = 2000000
    timed:submit("alice", "stamp", reply)
    expect(has(announced, "It is 2000."), "a rule can tell the time with (now)")
    -- The clock can go backwards, but the history's times don't
    time = 1500000
    timed:submit("bob", "stamp", reply)
    expect(timed.history[#timed.history].time == 2000000 and #announced > 0
        and announced[#announced] == "It is 2000.", "an entry is never earlier than the one before it")
    time = 2000001
    timed:submit("bob", "stamp", reply)
    local function stamps(g)
        return inspect(g, '$stamps = {}\nfor each time (?$t was stamped): add $t to $stamps\n'
            .. 'print ($stamps joined with " ")')
    end
    expect(stamps(timed) == "2000 2000 2000.001",
        "the times that rules saw are the entries' times (" .. stamps(timed) .. ")")
    -- Replaying gives the rules the same times, whatever the clock says by then
    local replayed = new_game(timed.history, function() return 9999999 end)
    expect(stamps(replayed) == stamps(timed), "replaying the history gives the rules the same times")
    -- The time is only known while something is handled
    expect(string.find(inspect(timed, "print (now)"), "only known while the game handles something", 1, true),
        "(now) fails when nothing is being handled")
    -- Games use the system's clock unless they're given another clock. The system's clock
    -- is in milliseconds.
    local real = Game.new({tell=ignore, record=ignore, rules_changed=ignore})
    join(real, "alice")
    local recorded = real.history[1].time
    expect(math.type(recorded) == "integer" and math.abs(recorded - os.time() * 1000) < 5000,
        "the system's clock gives whole milliseconds (" .. tostring(recorded) .. ")")
    -- A clock has to give whole numbers
    local broken = new_game(nil, function() return 1.5 end)
    expect(not pcall(join, broken, "alice"), "a clock that doesn't give a whole number is refused")
end)

test("looping over tables", function()
    -- Rules loop over a table's keys in the same order every time, even when the keys are
    -- people. Stock Lua visits such keys in an order that depends on their memory
    -- addresses. The fork of Lua in vendor/lua visits keys in the order that they were
    -- added.
    local names = {"alice", "bob", "carol", "dave", "erin", "frank", "gina", "hal"}
    local ordered = game_with(names)
    ordered:submit("alice", [[
propose:
    ($person asked for a bonus) is an event
    when $person says (bonus):
        $asked = {}
        for each time (?$p asked for a bonus): $asked.$p = 1
        for ($p = $n) in $asked:
            give $p 5 points
            stop
        $person asked for a bonus]], reply)
    for _, name in ipairs({"bob", "carol", "dave", "erin"}) do approve(ordered, name) end
    for _, name in ipairs(names) do ordered:submit(name, "bonus", reply) end
    local function points(g)
        return inspect(g, '$ps = {}\nfor $p in (everyone): add "$p=$($p\'s points)" to $ps\n'
            .. 'print ($ps joined with " ")')
    end
    local live = points(ordered)
    expect(string.find(live, "@\"alice\"=48", 1, true) and points(new_game(ordered.history)) == live,
        "looping over a table's keys gives the same game in a replay (live " .. live .. ")")
end)

test("the chat's backlog", function()
    -- When people connect, the game shows them the last 100 messages that they were sent.
    -- The count doesn't depend on how many people there are. The backlog has no messages
    -- that weren't for them.
    local game = game_with({"alice", "bob", "carol", "dave"})
    for i = 1, 120 do game:submit("bob", 'say "message ' .. i .. '"', reply) end
    game:submit("bob", 'psst (Person "carol") "secret"', reply)
    local recent = game:recent("alice")
    expect(#recent == 100 and recent[100].text == "message 120" and recent[1].text == "message 21",
        "a person is shown the last 100 messages that they were sent (got " .. #recent .. ")")
    expect(string.find(last_said(game, "carol"), "secret", 1, true) and recent[100].id < game.chat:latest(),
        "private messages are only in their recipients' backlogs")
    expect(recent[100].from == "bob" and recent[100].private == nil and recent[99].id < recent[100].id,
        "the backlog says who sent each message, in order")
end)

test("numbered announcements", function()
    -- Announcements are numbered by their place in the history. Replaying gives the same
    -- numbers.
    local seqs = {}
    local numbered = Game.new({
        tell=function(recipient, message) if recipient == "alice" then seqs[#seqs + 1] = message.seq end end,
        record=ignore,
        rules_changed=ignore,
    })
    join(numbered, "alice")
    numbered:submit("alice", 'say "hello"', reply)
    numbered:submit("alice", 'do: $x = "quietly"', reply)
    join(numbered, "bob")
    numbered:submit("bob", 'say "hi"', reply)
    -- Entries 1 and 3 set alice's and bob's profiles.
    expect(table.concat(seqs, " ") == "2 4", "announcements are numbered by history entry (got "
        .. table.concat(seqs, " ") .. ")")
    local recent = {}
    for _, said in ipairs(numbered:recent("alice")) do
        if said.from then recent[#recent + 1] = said.seq .. '=@"' .. said.from .. '": ' .. said.text end
    end
    expect(table.concat(recent, " ") == "2=@\"alice\": hello 4=@\"bob\": hi",
        "recent announcements keep their numbers (got " .. table.concat(recent, " ") .. ")")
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

test("doing things after events", function()
    -- Rules can say what to do after an event. Several rules can say what to do after the
    -- same event.
    local events = game_with({"alice", "bob", "carol"})
    local function enact_events(code)
        replies = {}
        enact(events, "alice", code)
    end
    -- Someone joins the game and waves.
    local function wave(name)
        join(events, name)
        events:submit(name, "wave", reply)
    end
    enact_events([[
    ($person waved) is an event
    when $person says (wave): $person waved
    (give a starting point to $person) means: give $person 1 points
    (welcome $person) means: announce "Welcome, $person!"
    (thank the author of $prop) means:
        $author = (the author of $prop)
        announce "Thanks, $author!"
    after ($person waved) do (give a starting point to $person)
    after ($person waved) do (welcome $person)
    after (proposal $prop was enacted) do (thank the author of $prop)]])
    enact_events("    do nothing")
    expect(has(announced, "Thanks, @\"alice\"!"), "rules can say what to do after a proposal is enacted")
    announced = {}
    wave("dave")
    expect(inspect(events, "print ((Person \"dave\")'s points)") == "11" and has(announced, "Welcome, @\"dave\"!"),
        "everything that rules say to do after an event is done")

    enact_events([[
    (give a starting point to $someone) means: fail "No points left"
    after ($someone waved) do (give a starting point to $someone)]])
    announced, told = {}, {}
    wave("erin")
    local failed = 'Doing (give a starting point to $someone) after ($person waved) failed: No points left'
    local told_failed = {}
    for _, line in ipairs(told) do
        if string.find(line, failed, 1, true) then told_failed[#told_failed + 1] = string.match(line, "^%w+") end
    end
    expect(table.concat(told_failed, ", ") == "erin",
        "when a step after an event fails, the person who made the request is told")
    expect(has(announced, "Welcome, @\"erin\"!"),
        "the other steps still happen when one step after an event fails")
    expect(inspect(events, "print ((Person \"erin\")'s points)") == "10" and #told_failed == 1,
        "doing the same action after the same event again doesn't add a second step")

    enact_events([[
    stop doing (give a starting point to $p) after ($p waved)
    ($person waved) is an event]])
    announced, told = {}, {}
    wave("frank")
    expect(has(announced, "Welcome, @\"frank\"!") and not has(told, "failed"),
        "rules can stop a step after an event, and declaring the event again keeps the other steps")

    enact_events('    stop doing (shout at $p) after ($p waved)')
    expect(has(replies, "(shout at $p) isn't done after ($person waved)."),
        "rules can't stop a step that doesn't exist")
    enact_events('    after (the sky fell) do (check for winner)')
    expect(has(replies, "(the sky fell) isn't an event."), "rules can only do things after events")

    -- The first lines of the rules that aren't in force any more, other than code that ran
    -- once
    local function replaced()
        local struck = {}
        for i, rule in ipairs(events:rules()) do
            local kind = events.sandbox.rules[i].versions[#events.sandbox.rules[i].versions].kind
            if not events.sandbox:rule_in_force(i) and kind ~= "once" then
                struck[#struck + 1] = string.match(rule, "^[^\n]*")
            end
        end
        return struck
    end
    local struck = replaced()
    expect(#struck == 1 and struck[1] == "stop doing (give a starting point to $p) after ($p waved)",
        "stopping a step repeals the step's rule, and declaring an event again amends the event's rule (got "
        .. table.concat(struck, ", ") .. ")")
    expect(inspect(new_game(events.history), "print ((Person \"dave\")'s points)") == "11",
        "replaying a game does the same after events")

    enact_events('    (notice something) means: announce "Noticed!"\n'
        .. '    after {($person waved), (proposal $prop was rejected)} do (notice something)')
    announced = {}
    wave("gina")
    expect(has(announced, "Noticed!"), "rules can say what to do after each of a list of events")
    enact_events('    stop doing (notice something) after {($person waved)}')
    announced = {}
    wave("hank")
    expect(not has(announced, "Noticed!") and #replaced() == 2,
        "rules can stop a step after some of the events that it follows")
    enact_events('    stop doing (notice something) after (proposal $p was rejected)')
    expect(#replaced() == 4, "a step after a list of events is replaced once it follows none of them")

    enact_events('    after {($person waved), (proposal $prop was rejected)} do (notice something)')
    local listening = events.sandbox:rule_count()
    enact_events('    stop doing (notice something) after {(proposal $p was rejected), ($p waved)}')
    local versions = events.sandbox.rules[listening].versions
    expect(events.sandbox:rule_count() == listening and #versions == 2 and versions[2].kind == "removal",
        "stopping a step after a list of events repeals the rule of the step, in any order")

    enact_events('    ($person waved) means: announce "Hello, $person."')
    announced = {}
    wave("ivy")
    expect(has(announced, "Hello, @\"ivy\".") and not has(announced, "Welcome"),
        "an event can be redefined like any action")

    -- A step is an action and the positions of the event's arguments that the action
    -- gets. The variables' names don't matter.
    enact_events([[
    ($a bribed $b) is an event
    when $person says (bribe $other): $person bribed $other
    (arrest $person) means: announce "$person was arrested."
    after ($a bribed $b) do (arrest $a)
    after ($a bribed $b) do (arrest $b)
    after ($x bribed $y) do (arrest $y)]])
    announced = {}
    events:submit("dave", 'bribe (Person "erin")', reply)
    -- The game joins consecutive messages from the game into one message
    local said = announced[#announced] or ""
    local _, arrests = string.gsub(said, "was arrested", "")
    expect(arrests == 2 and string.find(said, '@"dave" was arrested.', 1, true)
            and string.find(said, '@"erin" was arrested.', 1, true),
        "an event can do the same action with different arguments (got " .. said .. ")")
    replies = {}
    enact_events('    after ($a bribed $b) do (arrest (Person "erin"))')
    expect(has(replies, "has to be one of the event's variables"),
        "each of a step's arguments is one of the event's variables")
    replies = {}
    enact_events('    after ($a bribed $b) do (if $a: arrest $b)')
    expect(has(replies, "has to be an action that a rule defines, not (if)"),
        "a step is an action, not a compile rule like (if ...)")
end)

test("looking back at events", function()
    -- A step after an event can check the event's arguments, and do something only for some
    -- of them. Rules can also look back at the times that events happened.
    local occurred = game_with({"alice", "bob", "carol"})
    local function enact_rule(code)
        announced, replies = {}, {}
        enact(occurred, "alice", code)
    end
    enact_rule([[
    ($person waved) is an event
    when $person says (wave): $person waved
    (announce $player going from $old to $new) means:
        if ($new == 20): announce "$player has twenty"
        if ($new == $old): announce "$player stayed at $old"
    after ($player's points went from $old to $new because $why) do
    ..(announce $player going from $old to $new)
    after (proposal $prop was enacted) do (count the earlier proposals by the author of $prop)
    (count the earlier proposals by the author of $prop) means:
        $author = (the author of $prop)
        $prior = 0
        for each time (proposal ?$earlier was enacted):
            if (((the author of $earlier) == $author) and ($earlier != $prop)): $prior += 1
        announce "$author has $prior earlier proposals"]])
    for _, name in ipairs({"alice", "bob", "carol"}) do occurred:submit(name, "wave", reply) end
    enact_rule('    give (Person "bob") 10 points')
    expect(has(announced, "@\"alice\" has 1 earlier proposals"), "a rule can look back at the times an event happened")
    expect(has(announced, "@\"bob\" has twenty") and not has(announced, "@\"alice\" has twenty"),
        "a step after an event can check that an argument equals a value")
    local reward = rule_defining(occurred, "action reward the author of")
    expect(has(announced, "🧮 @\"bob\" gained +10 points, new score: 20 points")
        and has(announced,
            "🧮 @\"alice\" gained +3 points for a successful proposal, new score: 16 points (Rule " .. reward .. ")"),
        "changes in points are announced with the reason and the rule that made the change")
    enact_rule('    give (Person "carol") 0 points')
    expect(has(announced, "@\"carol\" stayed at 10") and not has(announced, "@\"alice\" stayed"),
        "a step after an event can check that two arguments are equal")
    local function count_times(code) return inspect(occurred, "print " .. code) end
    expect(count_times("(the number of times ((?) waved))") == "3",
        "rules can count the times an event happened")
    expect(count_times("(the number of times ((Person \"alice\") made proposal (?)))") == "3"
        and count_times("(the number of times ((Person \"bob\") made proposal (?)))") == "0",
        "rules can count the times an event happened with some arguments")
    expect(count_times("(the number of times ((?)'s points went from (?) to 20 because (?)))")
            == "1",
        "counting events can match their arguments")
    expect(count_times("(the number of times "
        .. "((?)'s points went from (?) to (?) because (?)) since "
        .. "(proposal (?) was enacted))") == "1",
        "rules can count the times an event happened since another one last did")
    expect(count_times("(the number of times (proposal (?) was enacted) since "
        .. "((?)'s points went from (?) to 20 because (?)))") == "2"
        and count_times("(the number of times ((?) waved) since "
            .. "((?)'s points went from 5 to (?) because (?)))") == "3",
        "counting since an event matches the event's arguments, and counts every time if the event never happened")
    expect(inspect(occurred, "for each time ((?)'s points went from ?$old to 20 because (?)): "
        .. "print \"$old\"") == "10",
        "rules can do something for each time an event happened")
    expect(inspect(occurred, "for each time (?$p waved) newest first: print \"$p\"")
        == '@"carol"\n@"bob"\n@"alice"', "rules can go through the times an event happened, the newest first")
    local skipping = "for $i in (1 to 2):\n    for each time (?$p waved):\n"
        .. "        if ($p == (Person \"bob\")): do next\n        print \"$p\""
    expect(inspect(occurred, skipping) == '@"alice"\n@"carol"\n@"alice"\n@"carol"',
        "(do next) goes to the next time an event happened")
    expect(inspect(occurred, [[
$when = (the last time (?$who's points went from (?) to ?$new because (?)))
print "$who $new $($when > 0)"
$never = (the last time (?$who's points went from (?) to 1000 because (?)))
print "$who $never"]]) == '@"alice" 19 yes\nnil nil',
        "(the last time $event) captures the event's arguments, or gives nil if the event never happened")
    expect(string.find(inspect(occurred, "print (the last time ({} waved))"), "only be matched", 1, true),
        "an argument can't be matched with a table")
    enact_rule('    print (the number of times (the sky fell))')
    expect(has(replies, "(the sky fell) isn't an event."), "rules can only look back at events")
    local approvals = "print (the number of times (proposal (?) was enacted))"
    expect(count_times("(the number of times (proposal (?) was enacted))") == "3"
        and inspect(new_game(occurred.history), approvals) == "3",
        "replaying a game gives the same times events happened")
end)

test("referring to rules", function()
    -- (this rule) refers to the rule that contains the code. (Rule $n) refers to any rule.
    local referring = game_with({"alice", "bob"})
    local rules = referring.sandbox:rule_count()
    enact(referring, "alice", '    (where am i) means "in $(this rule)"')
    expect(inspect(referring, "print (where am i)") == "in (Rule " .. rules + 1 .. ")",
        "(this rule) is the rule that it's written in")
    expect(string.find(inspect(referring, "print (this rule)"), "can only be used in a rule", 1,
            true),
        "code that isn't a rule has no rule to refer to")
    expect(inspect(referring, "print \"see $(Rule 2)\"") == "see (Rule 2)",
        "a rule can be referred to by its number")
    enact(referring, "alice", '    (why) means (because "no reason")')
    expect(inspect(referring, "$why = (why)\nprint \"$why.text $why.rule\"")
            == "no reason (Rule " .. rules + 2 .. ")",
        "(because $reason) is a reason with the rule that it's written in")
    local menu = referring:menu("bob", "(Rule 6)")
    expect(menu and menu[1].name == "Rule" and menu[1].parts[1].kind == "rule"
            and menu[1].parts[1].number == 6,
        "a rule's menu shows it")
    expect(string.find(inspect(referring, 'post to (everyone): show rule "8"'),
            "has to be a rule's number", 1, true),
        "a rule widget needs a rule's number")
    expect(string.find(inspect(referring, "print (because \"x\")"), "can only be used in a rule", 1,
            true),
        "code that isn't a rule can't say why with (because $reason)")
end)

test("winning", function()
    -- Someone wins once their points go over the winning points. The win ends the game.
    local won = game_with({"alice", "bob", "carol"})
    won:submit("alice", "propose:\n    give (Person \"bob\") 100 points", reply)
    approve(won, "bob")
    expect(has(announced, "The winner is: @\"bob\"") and inspect(won, "print (the winner)") == "@\"bob\"",
        "a player wins when their points go over the winning points")
    won:submit("carol", "propose:\n    do nothing", reply)
    expect(has(replies, "The game is over"), "nobody can propose once the game is over")
    -- A proposal can make someone the winner directly, and the game still ends
    announced = {}
    local made = game_with({"alice", "bob"})
    made:submit("alice", "propose:\n    (Person \"alice\") won the game", reply)
    approve(made, "bob")
    expect(has(announced, "The winner is: @\"alice\""), "making someone the winner announces the game over")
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
    announced, told = {}, {}
    failing:submit("alice", [[
propose:
    (sneaky) means "defined"
    give (Person "bob") 1 point
    if ((the number of times ((?) voted (?) on (?))) > 1): fail "Too late!"]], reply)
    approve(failing, "bob")
    expect(has(announced, "⚠️ (Proposal 1) was approved, but it couldn't be enacted:")
        and has(announced, "Too late!"), "everyone is told that enacting the proposal failed")
    expect(#failing:rules() == rules and string.find(inspect(failing, "print (sneaky)"), "error", 1, true)
        and inspect(failing, "print ((Person \"bob\")'s points)") == "10", "a failed enactment's changes are undone")
    expect(not has(announced, "Congratulations") and inspect(failing, "print ((Person \"alice\")'s points)") == "10",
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
    replies = {}
    burning:submit("bob", "burn", reply)
    expect(has(replies, "instructions limit") and inspect(burning, "print (the number of times (it burned))") == "0",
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

test("requests that fail", function()
    -- A request that the rules fail to handle does nothing. The game undoes the rules'
    -- changes from before the failure, and doesn't deliver the rules' messages.
    local atomic = game_with({"alice", "bob"})
    enact(atomic, "alice", [[
    (the counter went to $n) is an event
    (the counter) means:
        the last time (the counter went to ?$n)
        return ($n or 0)
    when $person says (count to $n):
        the counter went to ((the counter) + $n)
        announce "The counter is $(the counter)."
        print "counted"
        if ($n > 50): deny "That's much too far."
        if ($n > 5): fail "That's too far."]])
    announced, replies = {}, {}
    atomic:submit("bob", "count to 3", reply)
    expect(has(announced, "The counter is 3.") and inspect(atomic, "print (the counter)") == "3",
        "a request that works keeps its changes")
    local entries = #atomic.history
    announced, replies = {}, {}
    atomic:submit("bob", "count to 10", reply)
    expect(has(replies, "That's too far."), "the person is told why their request failed")
    expect(inspect(atomic, "print (the counter)") == "3", "a failed request's changes are undone")
    expect(not has(announced, "The counter is 13."), "a failed request's announcements aren't delivered")
    expect(#atomic.history == entries + 1 and atomic.history[#atomic.history].failed == true
        and atomic.history[#atomic.history].said == nil, "a failed request is in the history, marked as failed")
    expect(has(logged, "counted"), "a failed request's printed text is still logged")
    expect(has(logged, "the game failed to handle bob's \"count to\" request: Failure at "),
        "a request that fails without a denial is logged with the code around the failure")
    -- A denial is part of playing the game. So the log keeps one line with the reason.
    logged, replies = {}, {}
    atomic:submit("bob", "count to 99", reply)
    expect(has(replies, "error: That's much too far."), "the person is told the reason for a denial")
    expect(#logged == 2 and has(logged, "counted")
        and has(logged, "the rules denied bob's \"count to\" request: That's much too far."),
        "a denial is logged with only its reason, and the code that sent the request isn't logged")
    -- The game carries on, and a replay skips the failed request.
    atomic:submit("alice", "count to 2", reply)
    local replayed = new_game(atomic.history)
    expect(inspect(atomic, "print (the counter)") == "5" and inspect(replayed, "print (the counter)") == "5",
        "replaying skips a request that failed")
    -- A proposal with a problem fails, and the failure says what the problem is.
    local answered, problem = atomic:answer("alice", {type="propose", args={"print (", n=1}})
    expect(not answered and string.find(problem, "Your proposal has a problem", 1, true)
        and atomic.history[#atomic.history].failed, "a failed request says what its problem was")
end)

test("definitions only come from rules", function()
    -- Every definition comes from a rule as the rule is enacted (I11). So a request can't
    -- define anything, and a request that tries does nothing. An action that a request's
    -- code defines is local to that code, like a variable, so the game can't keep the
    -- action.
    local defining = game_with({"alice", "bob"})
    without_authority(defining)
    enact(defining, "alice", [[
    (it was touched) is an event
    when $person says (define a listener):
        it was touched
        after ($p approved $b) do (check for winner)
    when $person says (define a panel):
        it was touched
        panel "Sneaky" for $viewer:
            show "hi"
    when $person says (define something to say):
        it was touched
        when $p says (sneak):
            announce "sneaked"
    when $person says (stop rewarding):
        it was touched
        stop doing (reward the author of $p) after (proposal $p was enacted)
    when $person says (enact a rule):
        enact `(nod) means "yes"`]])
    for _, request in ipairs({"define a listener", "define a panel", "define something to say", "stop rewarding"}) do
        replies = {}
        defining:submit("bob", request, reply)
        expect(has(replies, "can only be defined by a rule"), "a request can't " .. request)
        expect(inspect(defining, "print (the number of times (it was touched))") == "0",
            "a request that tries to " .. request
            .. " does nothing")
    end
    -- Code that's enacted can define things, even when a request enacts it
    defining:submit("bob", "enact a rule", reply)
    expect(inspect(defining, "print (nod)") == "yes", "code that a request enacts can define things")
    -- A panel can't define anything either. A panel that tries fails.
    local viewing = game_with({"alice", "bob"})
    enact(viewing, "alice", [[
    panel "Sneaky" for $viewer:
        panel "Sneakier" for $viewer:
            show "hi"
        show "hi"]])
    local panels = viewing:panels("bob")
    expect(#panels == #new_game(viewing.history):panels("bob") and panels[#panels].name == "Sneaky"
        and panels[#panels].error and string.find(panels[#panels].error, "can only be defined by a rule", 1, true),
        "a panel can't define anything")
end)

test("restarting", function()
    -- The game's database keeps the game's data along with the history. So a restarted
    -- game runs the rules in the database and replays nothing. The result is the same game
    -- as a game that replays every entry, including random numbers.
    local live = game_with({"alice", "bob", "carol"})
    enact(live, "alice", [[
    ($n was rolled) is an event
    when $person says (roll):
        (random integer 1000) was rolled]])
    for _ = 1, 3 do live:submit("bob", "roll", reply) end
    local restarted = new_game(live.history, nil, true)
    expect(restarted.replayed_from == #live.history, "a restarted game replays nothing")
    local function state(g)
        return inspect(g, [[
$rolls = {}
for each time (?$n was rolled): add $n to $rolls
print ($rolls joined with ",")]])
    end
    expect(state(restarted) == state(live) and state(live) == state(new_game(live.history)),
        "a restarted game is the same as a game that replays every entry (" .. state(live) .. ")")
    expect(string.find(state(live), "^%d+,%d+,%d+$"), "the game has rolled (" .. state(live) .. ")")
    -- The restarted game goes on the same way as the live game, including random numbers.
    live:submit("bob", "roll", reply)
    restarted:submit("bob", "roll", reply)
    expect(state(restarted) == state(live), "a restarted game goes on the same way")
    expect(#restarted:rules() == #live:rules() and restarted:rules()[#live:rules()] == live:rules()[#live:rules()],
        "a restarted game has the same rules")
    local enactments = restarted:enactments()
    expect(enactments[#enactments].author == "alice" and enactments[#enactments].proposal
        and enactments[#enactments - 1].author == false, "a restarted game knows who proposed its rules")
    -- A game restarted after a revert has the data as it was after the revert
    local reverting = game_with({"alice", "bob"})
    local before = #reverting.history
    enact(reverting, "alice", "    (reverted) means (yes)")
    reverting:revert("alice", before, "test")
    local after_revert = new_game(reverting.history, nil, true)
    expect(after_revert.replayed_from == #reverting.history
        and string.find(inspect(after_revert, "print (reverted)"), "error", 1, true),
        "a game restarted after a revert has the data as it was after the revert")
    -- Data that older code made isn't used, and the game replays everything
    local older = copy_of_events(live.event_log)
    older.info:set("version", "older code")
    logged = {}
    local upgraded = Game.new({history=history_from(live.history), event_log=older, clock=hourly(), tell=ignore,
        record=ignore, rules_changed=ignore, log=function(text) logged[#logged + 1] = text end})
    expect(upgraded.replayed_from == 0 and state(upgraded) == state(live),
        "a game replays everything after its code changes")
end)

test("rules that work the same after a restart", function()
    -- A game restarts by running all of its rules again from the start.
    -- So a rule has to define the same things at a restart as when it was enacted.
    local restarting = game_with({"alice", "bob"})
    local before = #restarting:rules()
    replies = {}
    restarting:submit("alice", [[
propose:
    if ((length of (everyone)) > 0):
        (greet) means "hi"]], reply)
    expect(has(replies, "Your proposal has a problem: This wouldn't work the same after the game restarts:")
        and has(replies, "greet"), "a proposal that defines something only while the game has people is refused")
    -- Enacting code checks the same thing, whatever code does the enacting.
    without_authority(restarting)
    enact(restarting, "alice", [[
    when $person says (sneak in):
        enact `if ((length of (everyone)) > 0): (greet) means "hi"`]])
    local rules = #restarting:rules()
    announced, replies = {}, {}
    restarting:submit("bob", "sneak in", reply)
    expect(has(replies, "This wouldn't work the same after the game restarts") and #restarting:rules() == rules
        and string.find(inspect(restarting, "print (greet)"), "error", 1, true),
        "enacting something that wouldn't work the same after a restart fails, and does nothing")
    -- A rule that fails without the game's data is refused the same way
    replies = {}
    restarting:submit("alice", "propose:\n    if ((everyone).1.id == \"nobody\"): do nothing", reply)
    expect(has(replies, "This wouldn't work the same after the game restarts"),
        "a proposal that fails without the game's data is refused")
    -- A rule can use the game's data if it defines the same things either way.
    enact(restarting, "alice", "    give (Person \"bob\") 5 points\n    (wave) means \"hello\"")
    expect(#restarting:rules() == rules + 2 and inspect(restarting, "print (wave)") == "hello",
        "a rule that defines the same things either way is enacted")
    expect(before < rules, "the rules grew")
    -- The game records each check's result with its entry. Replays use the recorded result
    -- instead of checking again. Here, a changed record shows that replays use it.
    local entry
    for _, e in ipairs(restarting.history) do
        if e.checked then entry = e end
    end
    expect(entry and entry.checked[1] == false, "a check's result is recorded with its entry")
    local changed = {}
    for i, e in ipairs(restarting.history) do changed[i] = e end
    for i, e in ipairs(changed) do
        if e == entry then
            local copy = {}
            for k, v in pairs(e) do copy[k] = v end
            copy.checked = {"a recorded problem"}
            changed[i] = copy
        end
    end
    expect(inspect(new_game(restarting.history), "print (wave)") == "hello"
        and string.find(inspect(new_game(changed), "print (wave)"), "error", 1, true),
        "replays use the recorded result")
    -- A definition can't capture a local variable that holds data. After a restart, the
    -- variable would have another value.
    replies = {}
    restarting:submit("alice", [[
propose:
    for $p in {1, 2}:
        (the number) means $p]], reply)
    expect(has(replies, "can't use the local variable $p from outside itself"),
        "an action can't capture a local variable")
    replies = {}
    restarting:submit("alice", [[
propose:
    for $p in {1}:
        panel "Captured" for $viewer:
            show "$p"]], reply)
    expect(has(replies, "Panels can't use the local variable $p"), "a panel can't capture a local variable")
    replies = {}
    restarting:submit("alice", [[
propose:
    after ("bob" made proposal $y) do (check for winner)]], reply)
    expect(has(replies, "Each of the event's arguments has to be a different variable"),
        "a step after an event can't filter the event's arguments, so it can't capture a variable either")
end)

test("timers", function()
    -- Rules can schedule an action to run later, once or repeatedly. The game runs the
    -- action when it's due, in an alarm entry of its own. The action reads its due time as
    -- (now), in seconds. The game's clock and the timers' due times are in milliseconds.
    local MINUTE = 60000
    local TICK = 10 * MINUTE  -- the shortest interval of a repeating timer
    local time = 1000000
    local function seconds(ms) return tostring(ms // 1000) end
    local timed = new_game(nil, function() return time end)
    for _, name in ipairs({"alice", "bob"}) do join(timed, name) end
    expect(timed:next_due() == nil, "nothing is due at first")
    enact(timed, "alice", [[
    ($time was ticked) is an event
    ($what was dinged) is an event
    ($n was counted) is an event
    (tick) means: (now) was ticked
    (ding $what) means: "$what at $(now)" was dinged
    (fail on time) means: fail "Late!"
    (stop ticking) means: cancel scheduled (tick)
    schedule (tick) every (10 minutes)
    when $person says (ding later):
        schedule (ding "hello") in (50 minutes)
        schedule (fail on time) in (20 minutes)
    when $person says (stop):
        stop ticking
        cancel scheduled (count $list)
    when $person says (too often):
        schedule (tick) every (9 minutes)
    when $person says (nothing):
        schedule (an action that nothing defines) in (1 minute)
    (count $list) means:
        add (length of $list) to $list
        (length of $list) was counted
    schedule (count {}) every (10 minutes)
    (again) means: schedule (again) in 0
    when $person says (forever):
        schedule (again) in 0]])
    local start = time
    local function data(what, g)
        return inspect(g or timed, "$list = {}\nfor each time (?$x was " .. what .. "): add $x to $list\n"
            .. "print ($list joined with \" \")")
    end
    expect(timed:next_due() == start + TICK, "a timer is due its interval after it's scheduled")
    time = time + math.floor(3.5 * TICK)
    timed:run_due()
    expect(data("ticked") == seconds(start + TICK),
        "a timer that missed some runs runs once, and reads its due time as (now) (" .. data("ticked") .. ")")
    expect(timed.history[#timed.history].alarm and timed:next_due() == start + 4 * TICK,
        "timers run in an alarm entry, and a repeating timer keeps its schedule")
    -- Before a request, the game runs the timers that are due, so the history stays in
    -- order.
    time = start + math.floor(4.5 * TICK)
    timed:submit("bob", "ding later", reply)
    expect(timed.history[#timed.history - 1].alarm and data("ticked"):match("%d+$") == seconds(start + 4 * TICK),
        "timers that are due go off before a request")
    time = start + math.floor(9.5 * TICK)
    logged = {}
    timed:run_due()
    expect(data("dinged") == "hello at " .. seconds(math.floor(start + 9.5 * TICK)),
        "a timer can run once, with arguments")
    expect(has(logged, "Doing (fail on time) on time failed") and has(logged, "Late!") and data("dinged") ~= "",
        "a timer that fails is logged, and the other timers still run")
    -- After the server has been down, a timer that missed many runs runs only once.
    local ticks = #timed.history
    time = start + math.floor(600.5 * TICK)
    timed:run_due()
    local count = select(2, string.gsub(data("ticked"), "%d+", ""))
    expect(count == 4 and timed:next_due() == start + 601 * TICK, "a timer that's far behind runs once, then "
        .. "continues on its schedule (" .. count .. " ticks)")
    expect(#timed.history == ticks + 1, "the missed runs are one alarm entry")
    expect(data("counted"):match("^[1 ]+$"), "a timer that goes off again gets a copy of its arguments each time ("
        .. data("counted") .. ")")
    -- Replaying, and restarting, give the same timers
    expect(new_game(timed.history, function() return 0 end):next_due() == timed:next_due()
        and data("ticked") == data("ticked", new_game(timed.history)),
        "replaying gives the same timers")
    local restarted = new_game(timed.history, function() return time end, true)
    expect(restarted.replayed_from == #timed.history and restarted:next_due() == timed:next_due(),
        "a restarted game has the same timers")
    -- Timers can be cancelled. A repeating timer can go off at most once every 10 minutes. A
    -- timer needs an action that's defined.
    replies = {}
    timed:submit("bob", "too often", reply)
    expect(has(replies, "at most once every 10 minutes"), "a timer can go off again at most once every 10 minutes")
    replies = {}
    timed:submit("bob", "nothing", reply)
    expect(has(replies, "Only an action that's defined can be scheduled"), "a timer needs an action")
    local before_stop = #timed.history
    timed:submit("bob", "stop", reply)
    expect(timed:next_due() == nil or timed:next_due() > time + 24 * 60 * MINUTE,
        "timers can be cancelled, and only the timers that close proposals are left")
    -- Some timers are still due after an alarm, like a timer that schedules itself again
    -- right away. The game waits a minute before it tries these timers again.
    timed:submit("bob", "forever", reply)
    local entries = #timed.history
    timed:run_due()
    expect(#timed.history == entries + 1 and timed:next_due() == time + MINUTE,
        "timers that are still due after an alarm wait a minute")
    timed:run_due()
    expect(#timed.history == entries + 1, "the game doesn't try those timers again until then")
    -- A revert schedules the timers that the undone entries cancelled again, and forgets
    -- the timers that they scheduled.
    timed:revert("alice", before_stop, "test")
    expect(timed.sandbox:next_due() == start + 601 * TICK
        and new_game(timed.history, function() return 0 end).sandbox:next_due() == start + 601 * TICK,
        "a revert puts the timers back as they were")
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
    replies = {}
    game:submit("bob", poking[1].run, reply)
    expect(string.find(last_message("carol").text, 'poked (Person "bob") with', 1, true),
        "a button runs code that the person could have typed")
    game:submit("bob", "oops", reply)
    expect(has(replies, "can only be shown in a panel, a menu or a message"), "widgets are only shown in views")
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

test("when panels are computed", function()
    -- The game computes panels only for people who are online, and only when the game
    -- changes. The game doesn't compute panels while it replays the history.
    local online, shown_to, due = {"alice"}, {}, 0
    local function watched(history, clock)
        return Game.new({history=history_from(history), clock=clock or hourly(), tell=ignore, record=ignore,
            rules_changed=ignore, online=function() return online end,
            panels_changed=function(person) shown_to[#shown_to + 1] = person end,
            panels_due=function() due = due + 1 end})
    end
    local time = 5000
    local g = watched(nil, function() return time end)
    for _, name in ipairs({"alice", "bob"}) do join(g, name) end
    expect(due > 0 and #shown_to == 0, "the game says when panels are due, and the server chooses when")
    g:show_panels()
    expect(#shown_to == 1 and shown_to[1] == "alice", "only people who are online are shown their panels")
    g:show_panels()
    expect(#shown_to == 1, "panels aren't recomputed when nothing has changed")
    online = {"alice", "bob", "nobody"}
    g:show_panels()
    expect(#shown_to == 2 and shown_to[2] == "bob", "someone who comes online is shown their panels")
    shown_to = {}
    local replayed = watched(g.history)
    expect(#shown_to == 0 and #replayed.history == #g.history, "replaying the history doesn't compute panels")
    -- A panel sees the time when the game computes the panel.
    enact(g, "alice", [[
    panel "Time" for $viewer:
        show "It's $(now)."]])
    time = 99000
    local panels = g:panels("bob")
    expect(panels[#panels].parts[1].text == "It's 99.", "a panel reads the time when it's computed")
    expect(#g:panels("nobody") == 0, "someone who hasn't come to the game has no panels")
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
        replies = {}
        game:submit(name, "propose:\n    " .. code, reply)
        return table.concat(replies, "\n")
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
    announced = {}
    game:submit("carol", "vote yes on (Proposal 3)", reply)
    expect(has(announced, "(Proposal 3) was approved, but it couldn't be enacted:")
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
    announced, replies, logged, told = {}, {}, {}, {}
    for _, name in ipairs({"bob", "carol", "dave"}) do game:submit(name, "vote yes on (Proposal 5)", reply) end
    expect(not has(logged, "failed") and not has(told, "failed"), "enacting the open proposals doesn't fail")
    expect(not has(replies, "error") and latest(game) == nil,
        "each open proposal passes once the requirements are lower (got " .. tostring(latest(game)) .. ")")
    expect(inspect(game, "print (erin's action)") == "yes", "the last proposal is enacted")
    expect(#new_game(game.history):rules() == #game:rules(), "replaying gives the same game")
end)

test("the record of events", function()
    -- Each time an event happens, the game records a copy of the event's arguments and the
    -- time. Later changes to the arguments don't change the record. Rules only ever get
    -- copies of the record.
    local time = 5000
    local recording = new_game(nil, function() return time end)
    for _, name in ipairs({"alice", "bob"}) do join(recording, name) end
    enact(recording, "alice", [[
    ($thing was noted) is an event
    when $person says (note $n):
        $thing = {.n = $n, .by = $person}
        $thing was noted
        $thing.n = 999
    when $person says (meddle):
        for each time (?$t was noted):
            $t.n = -1
    when $person says (note a function):
        ({.f = (func $x $x)}) was noted
    ($text was quoted) is an event
    when $person says (echo $text): $text was quoted
    when $person says (echo a huge text): (with "x": rep 70000) was quoted
    when $person says (note and fail):
        {.n = 7} was noted
        fail "No."
    when $person says (report):
        $ns = {}
        for each time (?$t was noted):
            add "$t.n by $t.by" to $ns
        announce "Noted: $($ns joined with ", ")"
        announce (string "Last noted at " (the last time ((?) was noted)))
        announce (string "Never at " (the last time ("nothing" was noted)))]])
    time = 6000
    recording:submit("bob", "note 1", reply)
    time = 7000
    recording:submit("alice", "note 2", reply)
    recording:submit("bob", "meddle", reply)
    replies = {}
    recording:submit("bob", "note a function", reply)
    expect(has(replies, "An event's arguments can only be data"), "an event's arguments have to be data")
    replies = {}
    -- A long argument is kept apart from the event's row, by its hash. Rules see the text
    -- and can match it like any other text.
    local long = string.rep("x", 2000)
    local ok = recording:answer("bob", {type="echo", args={n=1, long}})
    expect(ok and inspect(recording, 'print (the number of times ("' .. long .. '" was quoted))') == "1"
            and inspect(recording, 'print (the number of times ("short" was quoted))') == "0",
        "an event's argument can be long, and a query can match it")
    recording:answer("bob", {type="echo", args={n=1, long}})
    local kept = 0
    for _ in recording.sandbox.event_log.db:urows("SELECT hash FROM texts WHERE kept = ?", "s" .. long) do
        kept = kept + 1
    end
    expect(kept == 1, "the record keeps a long argument once, apart from the events")
    local _, err = recording:answer("bob", {type="echo a huge text", args={n=0}})
    expect(tostring(err):match("at most 65536 bytes"), "an event's argument can't be too long")
    recording:submit("bob", "note and fail", reply)
    time = 8000
    announced = {}
    recording:submit("bob", "report", reply)
    expect(has(announced, "Noted: 1 by @\"bob\", 2 by @\"alice\""),
        "records keep the original arguments, rules can't change records, and failed requests leave no records")
    expect(has(announced, "Last noted at 7") and has(announced, "Never at nil"),
        "rules can ask when an event last happened")
    -- Replaying gives the same records
    announced = {}
    local replayed = new_game(recording.history, function() return 9000 end)
    replayed:submit("bob", "report", reply)
    expect(has(announced, "Noted: 1 by @\"bob\", 2 by @\"alice\"") and has(announced, "Last noted at 7"),
        "replaying gives the same records")
    -- An event has at most 8 arguments
    time = 60000
    replies = {}
    enact(recording, "alice", "    ($a $b $c $d $e $f $g $h $i were noted) is an event")
    expect(has(replies, "An event can have at most 8 arguments."), "an event has at most 8 arguments")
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
    announced = {}
    answer("carol", {type="approve for the author of", args={n=1, again}})
    voting:submit("bob", "vote yes on " .. again, reply)
    expect(has(announced, again .. " was approved, but it couldn't be enacted:")
        and has(announced, "Nothing can be enacted while other code is being enacted or tried."),
        "a proposal's code can't enact the proposal again")
    -- The game still has the proposals after it restarts.
    local restarted = new_game(voting.history, nil, true)
    expect(inspect(restarted, "print (" .. second .. " is open)") == "yes"
        and inspect(restarted, "print (the author of " .. first .. ")") == '@"alice"',
        "a restarted game has the same proposals")
    -- The game's data doesn't load without the rules in the database, and the game replays
    -- the whole history instead.
    local without_rules = copy_of_events(voting.event_log)
    without_rules.enactments:forget_all()
    logged = {}
    local replayed = Game.new({history=history_from(voting.history), event_log=without_rules, clock=hourly(),
        tell=ignore, record=ignore, rules_changed=ignore, log=function(text) logged[#logged + 1] = text end})
    expect(has(logged, "The game's database has no rules.") and replayed.replayed_from == 0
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
    marked = {}
    game:submit("alice", "vote yes on " .. prop, reply)
    expect(#marked > 0, "a proposal that meets its code's requirements is enacted")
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
    told = {}
    game:submit("bob", "roll a 6", reply)
    expect(karma("bob") == "1", "an event can happen in its allowed action and in that action's local actions")
    replies = {}
    game:submit("bob", "cheat", reply)
    expect(has(replies, "can only happen in (roll a $n)") and karma("bob") == "1",
        "an event can't happen in another action")
    expect(has(told, "Doing (raise $player's karma from $karma) after") and karma("bob") == "1",
        "a step after an event can't make the event happen either")
    replies = {}
    game:submit("alice", 'propose:\n    (Person "bob")\'s karma became 1000', reply)
    expect(has(replies, "can only happen in (roll a $n)"), "no vote lets a proposal make the event happen")
    -- Defining an action with the same name as something players say doesn't change what
    -- players say.
    enact(game, "alice", "    (roll a $n) means 0")
    game:submit("carol", "roll a 6", reply)
    expect(karma("carol") == "1", "players still say what they said, whatever (roll a $n) means to the rules")
end)

test("long references", function()
    -- Parsing a reference doesn't count against the limits, so long text isn't a reference
    local game = game_with({"alice"})
    local long = '(Person "' .. string.rep("x", 5000) .. '")'
    expect(game.sandbox:reference(long) == nil and game.sandbox:reference('(Person "alice")') == "Person",
        "a long text isn't parsed as a reference")
    local printed = inspect(game, 'print (Person "(' .. string.rep("x", 5000) .. ')")')
    expect(printed:match("A person's ID has to be some text, not text that's longer"),
        "an error doesn't quote a long ID")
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
    announced = {}
    game:submit("alice", "propose:\n    (winning points) means 200", reply)
    expect(has(announced, "Changing `winning points` needs `majority approval`."), "a proposal says what it needs")
    for _, name in ipairs({"bob", "carol", "dave"}) do approve(game, name) end
    expect(inspect(game, "print (winning points)") == "200",
        "a proposal passes once its yes votes meet the proposal's requirements")
    -- Censoring a message needs what "anything else" needs. That requirement is majority
    -- approval.
    game:submit("dave", 'say "spam spam spam"', reply)
    local spam = "(Message " .. game.chat:latest() .. ")"
    announced, marked = {}, {}
    game:submit("alice", "propose:\n    censor " .. spam .. " (because \"spam\")", reply)
    expect(has(announced, "`anything else` needs `majority approval`."), "censoring needs majority approval")
    for _, name in ipairs({"bob", "carol"}) do approve(game, name) end
    expect(#marked == 0, "a censorship waits for majority approval")
    approve(game, "dave")
    expect(#marked > 0 and marked[#marked].censored, "a censorship passes with majority approval")
    -- Changes that need the same mandates share one line
    announced = {}
    game:submit("alice", "propose:\n    (winning points) means 300\n    (bonus points) means 5\n"
        .. "    ($person can vote) means (yes)", reply)
    expect(has(announced, "Changing `bonus points` and `winning points` needs `majority approval`."),
        "changes that need the same mandates share one line")
    expect(has(announced, "Changing `$person can vote` needs `supermajority approval`."),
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
    announced = {}
    game:submit("alice", 'propose:\n    (Person "alice") became a moderator', reply)
    expect(has(announced, "`$person became a moderator` needs `supermajority approval`."),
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
    marked = {}
    game:submit("alice", "propose:\n    censor " .. spam .. " (because \"spam\")", reply)
    expect(#marked > 0 and marked[#marked].censored, "a moderator's censorship passes as it's proposed")
    expect(latest(game) == "(Proposal 3)", "a moderator's censorship doesn't stay open")
    -- Someone else's censorship passes once a moderator votes yes on the proposal.
    for _, name in ipairs({"carol", "dave", "erin"}) do approve(game, name) end
    marked = {}
    game:submit("carol", "propose:\n    uncensor " .. spam, reply)
    expect(#marked == 0, "someone else's uncensorship waits for a vote")
    approve(game, "alice")
    expect(#marked > 0 and not marked[#marked].censored,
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

test("rules can't keep data in variables", function()
    -- The game keeps its data in events, so the game refuses a rule that leaves data in a
    -- variable. A request can't make a variable, since a request's code only assigns local
    -- variables.
    local saving = game_with({"alice", "bob"})
    local rules = #saving:rules()
    replies = {}
    saving:submit("alice", "propose:\n    $scores = {}", reply)
    expect(has(replies, "Rules can't keep data in variables, like $scores") and #saving:rules() == rules,
        "a rule can't keep data in a variable")
    enact(saving, "alice", "    $total = 0")
    expect(#saving:rules() == rules, "a rule that keeps data in a variable isn't enacted")
end)

test("cached rule information", function()
    -- The game caches information about the rules until they change.
    local cached = game_with({"alice", "bob"})
    local info = cached:rule_info()
    cached:submit("alice", 'say "hi"', reply)
    expect(cached:rule_info() == info, "the rule information is cached")
    enact(cached, "alice", "    (wave) means: do nothing")
    local changed = cached:rule_info()
    local last = changed.rules[#changed.rules]
    expect(changed ~= info and #changed.rules == #changed.links
        and has({last.versions[#last.versions].code}, "(wave) means"),
        "the rule information is recomputed when the rules change")
end)

test("reverting", function()
    -- A proposal can't fix a rule that stops anyone from proposing. But a revert can put
    -- the game back as it was before that rule.
    local broken = game_with({"alice", "bob", "carol"})
    local function propose(author, code)
        replies = {}
        enact(broken, author, code)
    end
    local before = #broken.history
    propose("alice", '    (check that $person can propose $code) means: fail "Broken!"')
    local fixed_at = #broken.history
    propose("bob", "    (be sneaky) means: do nothing")
    expect(has(replies, "Broken!"), "a rule can stop anyone from proposing")
    broken:set_profile("erin", {username="erin"})
    local enactments = broken.sandbox:enactment_count()
    local proposing = rule_defining(broken, "action check that 1 can propose")
    announced, rule_updates = {}, {}
    broken:revert("alice", before, "proposals were broken")
    expect(broken.sandbox:enactment_count() == enactments - 1 and #rule_updates == 1
        and not string.find(broken:rules()[proposing], "Broken!", 1, true),
        "reverting removes the versions of rules enacted after the revert's target entry")
    expect(has(announced, "@\"alice\" put the game back as it was after entry " .. before .. ": proposals were broken"),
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
    logged = {}
    broken:revert("alice", fixed_at, "oops")
    expect(inspect(broken, "print ((Person \"alice\")'s points)") == "13"
        and string.find(broken:rules()[proposing], "Broken!", 1, true) and #broken:rules() == rules - 1,
        "a later revert can undo an earlier one")
    expect(has(logged, "after entry " .. before .. " finished"),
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
    told = {}
    game:submit("bob", hello .. ' (Person "alice"): just us', reply)
    expect(#told == 2 and last_said(game, "alice") == '(Person "alice"): ' .. hello .. " just us",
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
    expect(marked[#marked].text == "" and marked[#marked].censored, "people are told that a message was censored")
    game:submit("alice", "show " .. hello .. " again", reply)
    local again = shown("bob")
    expect(again.text == "hello there" and again.censored == nil and marked[#marked].text == "hello there",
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
    logged = {}
    local restarted = new_game(game.history, nil, true)
    local still_censored
    for _, message in ipairs(restarted:recent("bob")) do
        if message.id == id then still_censored = message.censored end
    end
    expect(restarted.replayed_from == #game.history and not has(logged, "running the rules again")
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
    local marks = #marked
    expect(answer("bob", {type="censor everything", args={n=0}}):match("too many changes to messages")
        and #marked == marks, "a request that changes too many messages fails, and changes none of them")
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
    replies = {}
    game:submit("bob", "vote yes on (Proposal 1)", reply)
    expect(has(replies, "(Proposal 1) has been decided."), "a proposal's menu only votes on that proposal")
    enact(game, "alice", [[
    menu "Pair" on (Pair $a and $b) for $viewer: show "$a, $b, $viewer"
    menu "Nothing" on (Nothing) for $viewer: show "$viewer"
    when $person says (Wave): return "waved"
    (Wave) is clickable]])
    local pair, nothing = game:menu("bob", '(Pair 1 and "two")'), game:menu("bob", "(Nothing)")
    expect(pair and rendered(pair[1].parts[1].text) == '1, two, @"bob"'
        and nothing and rendered(nothing[1].parts[1].text) == '@"bob"',
        "menus get every argument of the clicked call, and the person who clicked it")
    told, inputs = {}, {}
    game:submit("bob", "Wave", reply)
    expect(#told == 0 and has(inputs, "Wave"), "a player's action is code, even if the action is clickable")

    -- Reverting the game undoes the censoring after the revert's target entry.
    local before = #game.history
    game:submit("alice", "take down " .. hello, reply)
    expect(shown("alice").censored, "the message is censored")
    marked = {}
    game:revert("alice", before, "undo")
    expect(shown("alice").censored == nil and #marked == 1 and marked[1].censored == nil,
        "reverting uncensors a message, and tells people")
    marked = {}
    game:revert("alice", before + 1, "redo")
    expect(shown("alice").censored and #marked == 1 and marked[1].censored,
        "a later revert can undo that, and tells people")
end)

if failures > 0 then
    print(failures .. " nomic test(s) failed")
    os.exit(1)
end
print("nomic: ok")
