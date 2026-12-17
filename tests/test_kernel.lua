-- Plays games of Nomic with the starting rules in tests/rules/ (see harness.lua). Those
-- rules let people talk, enact code without a vote, and have points. These tests check
-- the kernel's guarantees in KERNEL.md and INVARIANTS.md, so they don't depend on the
-- game's own starting rules in rules/*.nom. A test checks that the kernel refuses
-- something, not the words of the kernel's problem.
package.path = "tests/?.lua;" .. package.path
local h = require("harness")
local Game = require("nomic")
local Kernel = require("kernel")
local plain_data = require("plain_data")

h.rules = Kernel.starting_rules("tests/rules")

local out, test, expect, has, inspect = h.out, h.test, h.expect, h.has, h.inspect
local new_game, game_with, join, reply, handle = h.new_game, h.game_with, h.join, h.reply, h.handle
local last_said, send, find = h.last_said, h.send, h.find
local hourly, history_from, copy_of_events, options = h.hourly, h.history_from, h.copy_of_events, h.options

-- Someone enacts some code at once, without a vote (see tests/rules/basics.nom). The
-- code has to be indented like a block. The lists of what the games said start empty.
local function enact(g, author, code)
    send(g, author, "enact the code:\n" .. code)
end

-- Alice tries some code as a proposal (see tests/rules/basics.nom). The result is the
-- problem with enacting the proposal, or nil. The lists of what the games said start empty.
local function trial(g, code)
    send(g, "alice", "try the code:\n" .. string.gsub("    " .. code, "\n", "\n    "))
    return string.match(out.replies[#out.replies] or "", "^view: Problem: (.*)$")
end

-- Whether the game replied with an error since the lists of what the games said were
-- emptied
local function refused() return has(out.replies, "error: ") end

-- The number of times that an event happened, like "((?) waved)"
local function times(g, event) return inspect(g, "print (the number of times " .. event .. ")") end

test("player-sandbox: players' code can't see or change the game", function()
    local game = game_with({"alice", "bob"})
    game:submit("alice", [[say "$game"]], reply)
    expect(last_said(game, "alice") == "nil", "players can't see the game's state")
    game:submit("alice", [[do: $game = {.points = {.alice = 99}}]], reply)
    expect(inspect(game, 'print ((Person "alice")\'s points)') == "0", "players can't change the game's state")
    local rules = #game:rules()
    for _, code in ipairs({'give (Person "alice") 5 points', 'announce "hi"', 'enact "do nothing"',
            'kernel send {.type = "join the game", .args = {}}', 'tell "bob" "hi"',
            'try enacting "do nothing"', 'print "hi"', 'say "a" inline', '$x = (ask "x")', "exit"}) do
        send(game, "alice", "do: " .. code)
        expect(refused() and #out.announced == 0 and #out.told == 0 and #game:rules() == rules,
            "players can't use (" .. code .. ")")
    end
    expect(inspect(game, 'print ((Person "alice")\'s points)') == "0", "players can't use the game's other actions")
    send(game, "alice", "(ten) means 10\nsay \"$(ten)\"")
    expect(refused() and #out.told == 0, "players can't define actions")
end)

-- The usual form of a reference is read without Nomsu's parser. Both ways have to give
-- the same answer for each text. (The first lines of the list are the usual forms.)
test("references: a reference reads the same with and without the fast path", function()
    local g = game_with({"alice"})
    local Sandbox = require("sandbox")
    local texts = {'(Rule 6)', '(Person "alice")', '(Private "alice" 3)', '(Rule 03)', '(Rule 0)', '(Person "")',
        '(Person "a b")', '(Rule 3.5)', '(Rule 1e3)', '(Rule 12345678901234567890)', '(Rule 3 4)', '(Rule)',
        '(rule 6)', '(Foo 6)', '(Rule  6)', '(Rule\t6)', '(Person "a\\b")', '(Person "x$y")', '(Person "a\tb")',
        '(Person "a\1b")', '(Person "\xC3")', '(Person "é")', '(Rule 6) ', ' (Rule 6)', '(Rule 6))', '((Rule 6))',
        '(Rule 6 (Rule 7))', 'Rule 6', ''}
    local function same(a, b)
        if a == nil or b == nil then return a == b end
        if #a ~= #b then return false end
        for i = 1, #a do if a[i] ~= b[i] or math.type(a[i]) ~= math.type(b[i]) then return false end end
        return true
    end
    for _, text in ipairs(texts) do
        local fast_stub, fast_args = g.sandbox:reference(text)
        local plain_reference = Sandbox.plain_reference
        Sandbox.plain_reference = function() return nil end
        local ok, stub, args = pcall(g.sandbox.reference, g.sandbox, text)
        Sandbox.plain_reference = plain_reference
        expect(ok, "the parser reads " .. string.format("%q", text))
        expect(fast_stub == stub and same(fast_args, args), "the references agree on " .. string.format("%q", text))
    end
end)

test("limits and errors", function()
    local game = game_with({"alice"})
    send(game, "alice", "repeat:\n    do nothing")
    expect(refused(), "infinite loops are stopped")
    send(game, "alice", [[say "$(1 + {})"]])
    expect(refused(), "errors are reported")
    game:submit("alice", [[say "still here"]], reply)
    expect(last_said(game, "alice") == "still here", "the game still works after errors")
end)

test("player-sandbox: the rules can't call values", function()
    local game = game_with({"alice"})
    expect(inspect(game, "print (call (func $x: return ($x + 1)) 2)") == "3", "code can call a function that it writes")
    expect(trial(game, "(double $x) means ($x * 2)\n$f = (the action: double $x)") ~= nil,
        "the rules can't get an action as a value")
    expect(trial(game, "(double $x) means ($x * 2)\n(f $g) means (call $g 2)") ~= nil,
        "the rules can't call a function in a variable")
    expect(trial(game, "(double $x) means ($x * 2)\n(f $t) means (with $t: double 2)") ~= nil,
        "the rules can't call methods")
    expect(trial(game, "(boom $t $k) means 42\n(f $t) means (set $t's metatable to {.__index = $boom})") ~= nil,
        "the rules can't set metatables")
    expect(trial(game, "(f $t) means ($t's metatable)") ~= nil, "the rules can't get metatables")
    expect(trial(game, "(f $it) means: for $v in iterator $it: do nothing") ~= nil,
        "the rules can't loop over iterators")
    send(game, "alice", "do: $f = (func $x: $x)\nsay \"$(call $f 1)\"")
    expect(refused(), "players can't call a function in a variable")
end)

test("summing up long text is quick", function()
    -- Trimming and summing up take time linear in the text's length, even with long runs
    -- of whitespace
    local views = require("kernel.views")
    local spaces = string.rep(" ", 200000)
    local started = os.clock()
    views.trimmed("a" .. spaces .. "b")
    views.summary(spaces .. "\n" .. string.rep('(Person "', 20000), 200000)
    expect(os.clock() - started < 5, "trimming and summing up long text is quick")
end)

test("stdlib", function()
    -- The stdlib's actions for text and lists work in the rules (see "The stdlib" in
    -- KERNEL.md)
    local game = game_with({"alice"})
    for code, expected in pairs({
        ['print ("  hi there $(newline)" with whitespace trimmed)']="hi there",
        ['print ("a$(newline)b" indented)']="    a\n    b",
        ['print (the first nonblank line of "$(newline)  $(newline)  # Points  $(newline)more")']="# Points",
        ['print ((the first nonblank line of " $(newline) ") == (nil))']="yes",
        ['print (the number of codepoints in "ab🐱")']="3",
        ['print (the number of codepoints in "👍🏽")']="2",
        ['print ("one two three" cut short to 9 bytes)']="one two",
        ['print ("ab😀c" cut short to 6 bytes)']="ab😀",
        ['print ({"a", "b", "c"} joined in a phrase with "and")']="a, b and c",
        ['print (2 days)']="172800",
    }) do
        local got = inspect(game, code)
        expect(got == expected, "(" .. code .. ") prints (" .. tostring(got) .. ")")
    end
end)

test("requests: defining what players can say", function()
    local game = game_with({"bob", "carol"})
    -- One (when $player says ...) defines both the action and its handler
    enact(game, "bob", [[
    when $player says (wave at $other):
        announce "$player waves at $other."]])
    game:submit("carol", 'wave at "alice"', reply)
    expect(has(out.announced, '@"carol" waves at alice.'), "(when $player says ...) defines a request with arguments")

    -- Handlers receive their arguments unpacked. Each argument keeps its position, even
    -- when some are nil.
    enact(game, "bob", [[
    when $player says (rate $thing with $stars and $note):
        announce "$player rated $thing: $stars, $note."]])
    game:submit("carol", 'rate "soup" with (nil) and "salty"', reply)
    expect(has(out.announced, '@"carol" rated soup: nil, salty.'), "nil arguments keep their position")

    -- When an argument is a block of code, the handler gets the code as text.
    enact(game, "bob", [[
    when $player says (show $who: $code):
        announce "$player shows $who: $code"]])
    game:submit("carol", 'show "alice":\n    print 1\n    print (2 + 3)', reply)
    expect(has(out.announced, '@"carol" shows alice: print 1\nprint (2 + 3)'), "blocks are passed as their code")

    -- A statement that defines something has to show it in its syntax
    enact(game, "bob", [[
    kernel set handler "shrug" (func $player $how (announce "$player shrugs $how."))]])
    handle(game, "carol", {type="shrug", args={"sadly"}})
    expect(refused() and not has(out.announced, '@"carol" shrugs sadly.'),
        "a handler can't be registered without (when $person says ...)")
end)

test("people", function()
    -- Code refers to people by their IDs, like (Person "id"). Names can change, so code
    -- never refers to people by their names.
    local game = game_with({"alice", "bob", "carol", "dave"})
    enact(game, "bob", [[
    when $player says (wave at $other):
        announce "$player waves at $other."]])
    send(game, "carol", 'wave at (Person "alice")')
    expect(has(out.announced, "@\"carol\" waves at @\"alice\"."), "players' code can name people by their IDs")
    expect(inspect(game, 'print ((Person "alice").username)') == "alice"
        and inspect(game, 'print ((Person "alice").id)') == "alice", "people have IDs and usernames")
    expect(inspect(game, 'print ((Person "alice") == (Person "alice"))') == "yes", "each person is one object")
    expect(string.find(inspect(game, 'do: (Person "alice").username = "eve"'), "^error"), "people can't be changed")
    enact(game, "carol", '    (my friend) means (Person "alice")')
    expect(game:rules()[#game:rules()] == '(my friend) means (Person "alice")', "rules have people as they're written")
    expect(game.sandbox:from_plain('(Person "alice")') == game.sandbox:person("alice")
        and game.sandbox:from_plain('hi (Person "alice")') == 'hi (Person "alice")',
        "text in a request is a person only when the whole text is the person's reference")
    -- People's profiles are part of the history. A person's name can change, but their ID
    -- can't.
    game:set_profile("alice", {username="Alice Aardvark"})
    expect(inspect(game, 'print ((Person "alice").username)') == "Alice Aardvark",
        "people can change their names, and stay the same person")
    -- A profile's listener can send messages
    enact(game, "alice", [[
    (greet the renamed $person) means: announce "Hello, $person.username."
    after ($person set their profile to $profile) do (greet the renamed $person)]])
    out.told = {}
    game:set_profile("alice", {username="Alice A."})
    expect(has(out.told, "dave: Hello, Alice A."), "a profile's listener can send messages")
end)

test("listing actions", function()
    -- The page lists the actions that players can use, and the actions that rules can use
    local game = game_with({"bob", "carol"})
    enact(game, "bob", [[
    when $player says (rate $thing with $stars and $note):
        announce "$player rated $thing: $stars, $note."]])
    local function action(pattern) return find(game:actions(), "pattern", pattern) end
    expect(action("rate $thing with $stars and $note").game, "the rules' actions are listed")
    expect(action("rate $thing with $stars and $note").rule == #game:rules(), "actions say which rule defines them")
    expect(action("enact the code: $code"), "actions that take code are listed with a colon")
    expect(not action("announce $message") and not action("send $request"),
        "the actions that only rules can use aren't players' actions")
    expect(action("$list joined with $glue") and not action("$list joined with $glue").game,
        "Nomsu's actions are listed")
    local function rule_action(pattern) return find(game:rule_actions(), "pattern", pattern) end
    expect(rule_action("announce $message") and rule_action("when $person says $pattern $body").game,
        "the actions that rules can use are listed")
end)

test("replay: a saved history gives the same game", function()
    local game = game_with({"alice", "bob", "carol", "dave"})
    enact(game, "bob", '    (greeting) means "hi"\n    give (Person "bob") 13 points')
    game:submit("carol", 'say "hello"', reply)
    local entries = {}
    for i, text in ipairs(out.saved) do entries[i] = plain_data.deserialize(text) end
    local state = [[print (greeting) " " ((Person "bob")'s points)]]
    local loaded = new_game(entries)
    expect(inspect(game, state) == "hi 13" and inspect(loaded, state) == inspect(game, state),
        "replaying the saved entries gives the same data")
    expect(plain_data.serialize(loaded:rules()) == plain_data.serialize(game:rules()),
        "replaying the saved entries gives the same rules")
    -- Replaying doesn't handle the requests again, so it sends nothing
    out.announced = {}
    new_game(game.history)
    expect(#out.announced == 0, "replaying history sends nothing")
end)

test("definitions-are-rules: code that runs once isn't a rule", function()
    local game = game_with({"alice"})
    local rules = #game:rules()
    enact(game, "alice", '    announce "once"\n    (greeting) means "hi"')
    expect(#game:rules() == rules + 1 and game:rules()[#game:rules()] == '(greeting) means "hi"',
        "each definition is a rule, and code that runs once isn't")
end)

test("requests: answers", function()
    -- An action returns the value that the game's handler returns. So players can ask the
    -- game questions.
    local answering = game_with({"alice", "bob"})
    enact(answering, "alice", [[
    (the scores became $scores) is an event with checks: do nothing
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
    send(answering, "alice", 'say "$(my score)"')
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
    send(answering, "alice", "oops\nbump\nsay \"after\"")
    expect(refused() and not has(out.told, "after"), "a request that fails stops the code that sent it")
    expect(inspect(answering, "print (the current scores).alice") == "9", "requests after a failed one aren't sent")
    send(answering, "alice", 'say "$(cheat)"')
    expect(refused() and #out.told == 0, "answers can only be plain data")
    enact(answering, "alice", [[
    when $player says (everything):
        $text = "x"
        repeat 17 times: $text = "$text$text"
        return $text]])
    send(answering, "alice", 'say "$(everything)"')
    expect(refused() and #out.told == 0, "answers can't be too big")
    send(answering, "alice", [[
try: oops
..if it fails with $e: say "caught"
say "$(my score)"]])
    expect(has(out.told, 'bob: @"alice": caught') and last_said(answering, "bob") == "9",
        "players can catch a request's error")
    -- Handling a request is the game's work, so that work doesn't count against the
    -- player's limits.
    enact(answering, "alice", [[
    when $player says (work):
        repeat 20000 times: do nothing
        return "done"]])
    send(answering, "alice", '$n = 0\nrepeat 10 times: if ((work) == "done"): $n += 1\nsay "$n"')
    expect(last_said(answering, "bob") == "10" and not refused(), "requests don't count against the player's limits")
end)

test("dry-run: trying code", function()
    -- The game tries code before it enacts the code, and then undoes the trial
    local trying = game_with({"alice", "bob"})
    expect(trial(trying, 'print "hello from a rule"') == nil, "code that prints can be tried")
    enact(trying, "alice", '    announce "hello from a rule"')
    expect(has(out.announced, "hello from a rule"), "enacted code's announcements are delivered")
    -- The game tries code with the code that was enacted earlier in place
    enact(trying, "alice", '    (zork) means 1')
    expect(trial(trying, 'if ((zork) != 1): fail "zork isn\'t 1"') == nil,
        "a trial can use what earlier code defined")
    -- Code that's being enacted or tried can't try other code
    enact(trying, "alice", '    try enacting "(zork) means 2" as (Proposal 1)')
    expect(refused(), "code that's being enacted can't try enacting")
    -- A trial sees the game partway through the entry that runs the trial. Nothing that
    -- the trial does lasts.
    enact(trying, "alice", [[
    (it was probed) is an event with checks: do nothing
    (it was midway) is an event with checks: do nothing
    when $player says (probe):
        it was midway
        $code = (
            |it was probed
            |if (the last time (it was midway)): fail "saw it midway"
        )
        $probe = ($player proposed $code)
        $problem = (try enacting $code as $probe)
        reply "Probe" to the request: show "probed: $($problem or "fine")"
        $problem = (try enacting "repeat: do nothing" as ($player proposed "repeat: do nothing"))
        reply "Probe" to the request: show "looped: $($problem or "fine")"]])
    send(trying, "alice", "probe")
    expect(has(out.replies, "probed: saw it midway"), "a trial sees the changes that its entry has made so far")
    expect(times(trying, "(it was probed)") == "0", "a trial's changes don't last")
    expect(has(out.replies, "looped: ") and not has(out.replies, "looped: fine"), "code that's tried has limits")
end)

test("no-rule-variables: rules can't keep data in variables", function()
    -- A variable has the same name in Lua as an action with one word, like $handle and
    -- (handle $event). So replacing an action with data is keeping data in a variable
    -- too.
    local game = game_with({"alice", "bob"})
    local rules = #game:rules()
    for _, code in ipairs({"$scores = {}", "$handle = 5", "$everyone = {}"}) do
        expect(trial(game, code) ~= nil, "trying (" .. code .. ") finds a problem")
        enact(game, "alice", "    " .. code)
        expect(refused() and #game:rules() == rules, "a rule that keeps data in a variable isn't enacted: " .. code)
    end
end)

test("definition-events: rules can't replace what the kernel needs", function()
    -- Compiled macros call some globals by another name, like at_1_fail for (fail $msg)
    -- and kernel_last_time for (the last time ...). The call graph can't see those calls,
    -- so rules can't replace those globals, or any of Nomsu's actions or Lua's functions.
    local game = game_with({"alice", "bob", "carol"})
    local rules = #game:rules()
    for _, code in ipairs({"(at $source fail $msg) means (nil)",
            "(kernel last time $stub $mask $values $set) means (nil)", "(kernel fire $stub) means (nil)",
            "(tostring) means (nil)"}) do
        expect(trial(game, code) ~= nil, "trying (" .. code .. ") finds a problem")
        enact(game, "alice", "    " .. code)
        expect(refused() and #game:rules() == rules, "code can't redefine what the kernel needs: " .. code)
    end
    -- Rules can still redefine the kernel's actions and the stdlib's actions, since the
    -- call graph sees their calls.
    enact(game, "alice", "    ($text with whitespace trimmed) means \"trimmed\"")
    expect(inspect(game, 'print (" x " with whitespace trimmed)') == "trimmed",
        "rules can redefine the stdlib's actions")
    -- Only a rule can declare an event, as the rule is enacted
    enact(game, "alice", "    when $p says (declare zap): kernel event \"zap\" (func $x $x)")
    send(game, "bob", "declare zap")
    expect(refused(), "a request can't declare an event")
    expect(string.find(inspect(game, 'kernel fire "1 became trusted" (Person "alice")'), "^error"),
        "only an event can happen")
end)

test("replay: requests that aren't tables", function()
    -- The game handles and saves requests that aren't tables like any other requests
    local odd = game_with({"alice", "bob"})
    enact(odd, "alice", [[
    (a request was handled) is an event with checks: do nothing
    (handle $event) means:
        a request was handled]])
    out.saved = {}
    for _, request in ipairs({5, true, "text"}) do
        local ok, err = pcall(handle, odd, "alice", request)
        expect(ok, "handling " .. tostring(request) .. " doesn't fail (got " .. tostring(err) .. ")")
    end
    expect(#out.saved == 3 and times(odd, "(a request was handled)") == "3", "requests that aren't tables are saved")
end)

test("time: the rules tell the time from the history", function()
    -- Entries record the time from the game's clock, in whole milliseconds
    local time = 1000000
    local timed = new_game(nil, function() return time end)
    join(timed, "alice")
    time = 1000250
    join(timed, "bob")
    expect(timed.history[1].time == 1000000 and timed.history[#timed.history].time == 1000250,
        "entries record the clock's time")
    -- An event has the time of the entry that the game was handling, in seconds
    enact(timed, "alice", [[
    ($person stamped) is an event with checks: do nothing
    when $person says (stamp): $person stamped]])
    time = 2000000
    timed:submit("alice", "stamp", reply)
    -- The clock can go backwards, but the history's times don't
    time = 1500000
    timed:submit("bob", "stamp", reply)
    expect(timed.history[#timed.history].time == 2000000, "an entry is never earlier than the one before it")
    time = 2000001
    timed:submit("bob", "stamp", reply)
    local stamps = inspect(timed, '$stamps = {}\nfor $time in times ((?) stamped): add (the time of $time) to $stamps\n'
        .. 'print ($stamps joined with " ")')
    expect(stamps == "2000 2000 2000.001", "the times of events are the entries' times (" .. stamps .. ")")
    -- Games use the system's clock unless they're given another clock
    local real = Game.new(options())
    join(real, "alice")
    local recorded = real.history[1].time
    expect(math.type(recorded) == "integer" and math.abs(recorded - os.time() * 1000) < 5000,
        "the system's clock gives whole milliseconds (" .. tostring(recorded) .. ")")
    local broken = new_game(nil, function() return 1.5 end)
    expect(not pcall(join, broken, "alice"), "a clock that doesn't give a whole number is refused")
end)

test("time: the current time", function()
    -- The rules can read the time of the entry that the game is handling, in seconds. A
    -- view can't read the time (the view-reads invariant).
    local time = 1234567
    local g = game_with({"alice", "bob"}, function() return time end)
    enact(g, "alice", [[
    when $person says (what time is it):
        $now = (the current time)
        announce "$now"
    panel "Clock" for $viewer:
        $now = (the current time)
        show "$now"]])
    out.announced = {}
    handle(g, "bob", {type="what time is it"})
    expect(out.announced[#out.announced] == "1234.567", "the current time is the entry's time in seconds")
    local clock = find(g:panels("bob"), "name", "Clock")
    expect(clock and clock.error, "a view can't read the current time")
end)

test("table-order: loops over tables are the same in a replay", function()
    -- Stock Lua visits keys like people in an order that depends on their memory
    -- addresses. The fork of Lua in vendor/lua visits keys in the order that they were
    -- added.
    local names = {"alice", "bob", "carol", "dave", "erin", "frank", "gina", "hal"}
    local ordered = game_with(names)
    enact(ordered, "alice", [[
    ($person asked for a bonus) is an event with checks: do nothing
    when $person says (bonus):
        $asked = {}
        for $time in times (?$p asked for a bonus): $asked.$p = 1
        for ($p = $n) in $asked:
            give $p 5 points
            stop
        $person asked for a bonus]])
    for _, name in ipairs(names) do ordered:submit(name, "bonus", reply) end
    expect(inspect(ordered, 'print ((Person "alice")\'s points)') == "35", "a loop visits the keys in order")
end)

test("listeners: doing things after events", function()
    -- Rules can say what to do after an event. Several rules can say what to do after the
    -- same event.
    local events = game_with({"alice", "bob", "carol"})
    local function enact_events(code) enact(events, "alice", code) end
    -- Someone joins the game and waves
    local function wave(name)
        join(events, name)
        send(events, name, "wave")
    end
    enact_events([[
    ($person waved) is an event with checks: do nothing
    when $person says (wave): $person waved
    (give a starting point to $person) means: give $person 1 points
    (welcome $person) means: announce "Welcome, $person!"
    after ($person waved) do (give a starting point to $person)
    after ($person waved) do (welcome $person)]])
    wave("dave")
    expect(inspect(events, "print ((Person \"dave\")'s points)") == "1" and has(out.announced, "Welcome, @\"dave\"!"),
        "everything that rules say to do after an event is done")
    enact_events([[
    (give a starting point to $someone) means: fail "No points left"
    after ($someone waved) do (give a starting point to $someone)]])
    wave("erin")
    expect(has(out.announced, "Welcome, @\"erin\"!") and inspect(events, "print ((Person \"erin\")'s points)") == "0",
        "the other steps still happen when one step after an event fails")
    enact_events([[
    stop doing (give a starting point to $p) after ($p waved)
    ($person waved) is an event with checks: do nothing]])
    wave("frank")
    expect(has(out.announced, "Welcome, @\"frank\"!"),
        "rules can stop a step after an event, and declaring the event again keeps the other steps")
    -- A removal is a rule that isn't in force, and so is the rule that it removed
    local sandbox = events.sandbox
    local removal = sandbox.owners["listener: after ($1 waved): give a starting point to $1"]
    expect(removal and not sandbox:rule_in_force(removal), "stopping a step is a rule that isn't in force")
    local rules = #events:rules()
    for _, code in ipairs({'stop doing (shout at $p) after ($p waved)', '(look up) means: do nothing\n'
            .. '    after (the sky fell) do (look up)', '(notice) means: do nothing\n'
            .. '    after {($person waved), ($someone waved)} do (notice)', '($person waved) means: do nothing',
            'after ($a waved) do (if $a: give $a 1 points)'}) do
        enact_events("    " .. code)
        expect(refused() and #events:rules() == rules, "(" .. code .. ") is refused")
    end
    -- A step is an action and the positions of the event's arguments that the action
    -- gets. The variables' names don't matter.
    enact_events([[
    ($a bribed $b) is an event with checks: do nothing
    when $person says (bribe $other): $person bribed $other
    (arrest $person) means: announce "$person was arrested."
    after ($a bribed $b) do (arrest $a)
    after ($a bribed $b) do (arrest $b)
    after ($x bribed $y) do (arrest $y)]])
    send(events, "dave", 'bribe (Person "erin")')
    local said = table.concat(out.announced, "\n")
    local _, arrests = string.gsub(said, "was arrested", "")
    expect(arrests == 2, "an event can do the same action with different arguments (got " .. said .. ")")
end)

test("queries: looking back at events", function()
    local occurred = game_with({"alice", "bob", "carol"})
    enact(occurred, "alice", [[
    ($person waved) is an event with checks: do nothing
    ($person cheered) is an event with checks: do nothing
    when $person says (wave): $person waved
    when $person says (cheer): $person cheered
    (announce $player going from $old to $new) means:
        if ($new == 20): announce "$player has twenty"
    after ($player's points went from $old to $new) do (announce $player going from $old to $new)]])
    for _, name in ipairs({"alice", "bob", "carol"}) do occurred:submit(name, "wave", reply) end
    occurred:submit("alice", "cheer", reply)
    occurred:submit("alice", "cheer", reply)
    enact(occurred, "alice", '    give (Person "bob") 20 points')
    expect(has(out.announced, "@\"bob\" has twenty"), "a step after an event gets the event's arguments")
    expect(times(occurred, "((?) waved)") == "3", "rules can count the times an event happened")
    expect(times(occurred, "((Person \"alice\") cheered)") == "2"
        and times(occurred, "((Person \"bob\") cheered)") == "0",
        "rules can count the times an event happened with some arguments")
    expect(times(occurred, "((?)'s points went from (?) to (?)) since ((?) cheered)") == "1",
        "rules can count the times an event happened since another one last did")
    expect(times(occurred, "((?) waved) since ((?)'s points went from 5 to (?))") == "3",
        "counting since an event that never happened counts every time")
    expect(inspect(occurred, "for $time in times (?$p waved) newest first: print \"$p\"")
        == '@"carol"\n@"bob"\n@"alice"', "rules can go through the times an event happened, the newest first")
    local skipping = "for $time in times (?$p waved):\n    if ($p == (Person \"bob\")): do next\n    print \"$p\""
    expect(inspect(occurred, skipping) == '@"alice"\n@"carol"', "(do next) goes to the next time an event happened")
    expect(inspect(occurred, [[
$when = (the last time (?$who's points went from (?) to ?$new))
print "$who $new"
$never = (the last time (?$who's points went from (?) to 1000))
print "$who $never"]]) == '@"bob" 20\nnil nil',
        "(the last time $event) captures the event's arguments, or gives nil if the event never happened")
    expect(string.find(inspect(occurred, "print (the last time ({} waved))"), "^error"),
        "an argument can't be matched with a table")
    enact(occurred, "alice", '    print (the number of times (the sky fell))')
    expect(refused(), "rules can only look back at events")
end)

test("referring to rules and proposals", function()
    -- (this rule) refers to the rule that contains the code. (this proposal) refers to
    -- the proposal whose one-time code is running.
    local referring = game_with({"alice", "bob"})
    local rules = referring.sandbox:rule_count()
    enact(referring, "alice", '    (where am i) means "in $(this rule)"')
    expect(inspect(referring, "print (where am i)") == "in (Rule " .. rules + 1 .. ")",
        "(this rule) is the rule that it's written in")
    expect(string.find(inspect(referring, "print (this rule)"), "^error"),
        "code that isn't in a definition has no rule to refer to")
    enact(referring, "alice", '    (which proposal) means (this proposal)')
    expect(refused(), "a definition has no proposal to refer to")
    expect(string.find(inspect(referring, "print (this proposal)"), "^error"),
        "code that isn't in a proposal has no proposal to refer to")
    enact(referring, "alice", '    do:\n        announce "enacted by $(this proposal)"')
    expect(has(out.announced, "enacted by (Proposal "), "(this proposal) in a proposal's one-time code is the proposal")
end)

test("views: widgets", function()
    -- A view's widgets have only the fields of their kind, with the right types
    local views = require("kernel.views")
    local function refused_widget(widget) return not pcall(views.widget, widget) end
    expect(refused_widget({kind="rule", number="8"}), "a rule widget needs a rule's number")
    expect(refused_widget({kind="bar", label="Yes", count=-1, total=3}), "a bar's count can't be negative")
    expect(refused_widget({kind="button", label="Go", run="x", opens="proposal editor"}),
        "a button does only one thing")
    expect(refused_widget({kind="input", label="Send", run="x"}), "a text input has a placeholder")
    expect(not refused_widget({kind="button", label="Go", run="x", class="danger"}), "a button can have a style")
    expect(refused_widget({kind="button", label="Go", run="x", class="Not a name"}), "a style is a short name")
    expect(refused_widget({kind="nothing"}), "a widget has a kind")
    expect(refused_widget({kind="message", reference="(Reply 1)", parts={}}), "a message has a time")
end)

test("views: styled buttons and text inputs", function()
    -- A button and a text input can have a style, which the page shows as a class (see the
    -- views in KERNEL.md)
    local game = game_with({"alice"})
    enact(game, "alice", [[
    when $person says (go): announce "went"
    when $person says (say $text): announce $text
    panel "Styled" for $viewer:
        button "Go" styled "danger": go
        text input "Say" styled "quiet" placeholder "Words": say (the typed text)
        text input "Plain" placeholder "More words": say (the typed text)]])
    local panel = find(game:panels("alice"), "name", "Styled")
    local parts = panel and panel.parts or {}
    expect(parts[1] and parts[1].class == "danger", "a button has its style")
    expect(parts[2] and parts[2].class == "quiet" and parts[2].placeholder == "Words", "a text input has its style")
    expect(parts[3] and parts[3].class == nil and parts[3].placeholder == "More words",
        "a widget without a style has none")
end)

test("views: a link goes to the page of a reference", function()
    -- A link has its text and the reference whose page it goes to. Only a reference has a
    -- page (see `(show link $text to the page of $reference)` in KERNEL.md).
    local game = game_with({"alice"})
    enact(game, "alice", [[
    (Wave $n) is clickable
    panel "Linked" for $viewer: show link "The wave" to the page of (Wave 3)
    panel "Unlinked" for $viewer: show link "Nowhere" to the page of "nowhere"]])
    local panel = find(game:panels("alice"), "name", "Linked")
    local part = panel and panel.parts[1] or {}
    expect(part.kind == "link" and part.text == "The wave" and part.reference == "(Wave 3)",
        "a link has its text and its reference")
    panel = find(game:panels("alice"), "name", "Unlinked")
    expect(panel and panel.error, "a link to text that isn't a reference fails")
end)

test("views: a redirect names the reference whose page to show", function()
    -- A redirect has the reference to go to. Only a reference has a page (see `(redirect to
    -- the page of $reference)` in KERNEL.md).
    local game = game_with({"alice"})
    enact(game, "alice", [[
    (Wave $n) is clickable
    page "Go" on (Wave $n) for $viewer: redirect to the page of (Wave 4)
    page "Nowhere" on (Wave $n) for $viewer: redirect to the page of "nowhere"]])
    local sections = game:menu("alice", "(Wave 3)", true)
    local go, nowhere = find(sections, "name", "Go"), find(sections, "name", "Nowhere")
    local part = go and go.parts[1] or {}
    expect(part.kind == "redirect" and part.reference == "(Wave 4)", "a redirect has its reference")
    expect(nowhere and nowhere.error, "a redirect to text that isn't a reference fails")
end)

test("views: a page has the menu's sections and then its own", function()
    -- A reference's page shows the reference's menu and then the page's own sections. A
    -- menu doesn't show the page's sections (see `page $name on $call for $viewer` in
    -- KERNEL.md).
    local game = game_with({"alice"})
    enact(game, "alice", [[
    (Wave $n) is clickable
    page "Talk" on (Wave $n) for $viewer: show "talk about wave $n"
    menu "Look" on (Wave $n) for $viewer: show "a wave"]])
    local function names(sections)
        local list = {}
        for _, section in ipairs(sections or {}) do list[#list + 1] = section.name .. (section.page and "*" or "") end
        return table.concat(list, ",")
    end
    expect(names(game:menu("alice", "(Wave 1)")) == "Look", "a menu leaves out the page's sections")
    expect(names(game:menu("alice", "(Wave 1)", true)) == "Look,Talk*", "a page has the menu and then its own sections")
    enact(game, "alice", [[    stop showing page "Talk" on (Wave $n)]])
    expect(names(game:menu("alice", "(Wave 1)", true)) == "Look", "a page's section can be removed")
end)

test("requests: requests that fail", function()
    -- A request that the rules fail to handle does nothing. The game undoes the rules'
    -- changes from before the failure, and doesn't deliver the rules' messages.
    local atomic = game_with({"alice", "bob"})
    enact(atomic, "alice", [[
    (the counter went to $n) is an event with checks: do nothing
    (the counter) means:
        the last time (the counter went to ?$n)
        return ($n or 0)
    when $person says (count to $n):
        the counter went to ((the counter) + $n)
        announce "The counter is $(the counter)."
        if ($n > 50): deny "That's much too far."
        if ($n > 5): fail "That's too far."]])
    send(atomic, "bob", "count to 3")
    expect(has(out.announced, "The counter is 3.") and inspect(atomic, "print (the counter)") == "3",
        "a request that works keeps its changes")
    local entries = #atomic.history
    send(atomic, "bob", "count to 10")
    expect(refused(), "the person is told that their request failed")
    expect(inspect(atomic, "print (the counter)") == "3", "a failed request's changes are undone")
    expect(not has(out.announced, "The counter is 13."), "a failed request's announcements aren't delivered")
    expect(#atomic.history == entries + 1 and atomic.history[#atomic.history].failed == true,
        "a failed request is in the history, marked as failed")
    -- The log tells a denial from an error (see tests/test_starting_rules.lua)
    expect(has(out.logged, "the game failed to handle bob's"), "an error is logged")
    out.logged = {}
    send(atomic, "bob", "count to 99")
    expect(refused() and has(out.logged, "the rules denied bob's"), "a denial is logged as a denial")
    -- The game carries on, and a replay skips the failed request
    atomic:submit("alice", "count to 2", reply)
    expect(inspect(atomic, "print (the counter)") == "5"
        and inspect(new_game(atomic.history), "print (the counter)") == "5",
        "replaying skips a request that failed")
end)

test("definition-events: definitions only come from rules", function()
    -- A request can't define anything, and a request that tries does nothing
    local defining = game_with({"alice", "bob"})
    enact(defining, "alice", [[
    (it was touched) is an event with checks: do nothing
    (notice the touch) means: do nothing
    after (it was touched) do (notice the touch)
    when $person says (define a listener):
        it was touched
        after ($p's points went from $old to $new) do (notice the touch)
    when $person says (define a panel):
        it was touched
        panel "Sneaky" for $viewer:
            show "hi"
    when $person says (define something to say):
        it was touched
        when $p says (sneak):
            announce "sneaked"
    when $person says (stop noticing):
        it was touched
        stop doing (notice the touch) after (it was touched)
    when $person says (enact a rule):
        enact `(nod) means "yes"` as ($person proposed `(nod) means "yes"`)]])
    for _, request in ipairs({"define a listener", "define a panel", "define something to say", "stop noticing"}) do
        send(defining, "bob", request)
        expect(refused() and times(defining, "(it was touched)") == "0", "a request can't " .. request)
    end
    -- Code that's enacted can define things, even when a request enacts it
    defining:submit("bob", "enact a rule", reply)
    expect(inspect(defining, "print (nod)") == "yes", "code that a request enacts can define things")
    -- A panel can't define anything either. A panel that tries fails.
    enact(defining, "alice", [[
    panel "Sneakier" for $viewer:
        panel "Sneakiest" for $viewer:
            show "hi"
        show "hi"]])
    local panels = defining:panels("bob")
    expect(panels[#panels].name == "Sneakier" and panels[#panels].error, "a panel can't define anything")
end)

test("replay: restarting", function()
    -- The game's database keeps the game's data along with the history. So a restarted
    -- game runs the rules in the database and replays nothing. The result is the same
    -- game as a game that replays every entry, including random numbers.
    local live = game_with({"alice", "bob", "carol"})
    enact(live, "alice", [[
    ($n was rolled) is an event with checks: do nothing
    when $person says (roll):
        (random integer 1000) was rolled]])
    for _ = 1, 3 do live:submit("bob", "roll", reply) end
    local restarted = new_game(live.history, nil, true)
    expect(restarted.replayed_from == #live.history, "a restarted game replays nothing")
    local function state(g)
        return inspect(g, '$rolls = {}\nfor $time in times (?$n was rolled): add $n to $rolls\n'
            .. 'print ($rolls joined with ",")')
    end
    expect(string.find(state(live), "^%d+,%d+,%d+$") and state(restarted) == state(live)
            and state(live) == state(new_game(live.history)),
        "a restarted game is the same as a game that replays every entry (" .. state(live) .. ")")
    live:submit("bob", "roll", reply)
    restarted:submit("bob", "roll", reply)
    expect(state(restarted) == state(live), "a restarted game goes on the same way")
    -- A game restarted after a revert has the data as it was after the revert
    local reverting = game_with({"alice", "bob"})
    local before = #reverting.history
    enact(reverting, "alice", "    (reverted) means (yes)")
    reverting:revert("alice", before, "test")
    local after_revert = new_game(reverting.history, nil, true)
    expect(after_revert.replayed_from == #reverting.history
        and string.find(inspect(after_revert, "print (reverted)"), "^error"),
        "a game restarted after a revert has the data as it was after the revert")
    -- Data that older code made isn't used, and the game replays everything
    local older = copy_of_events(live.event_log)
    older:set_fact("version", "older code")
    local upgraded = Game.new(options({history=history_from(live.history), event_log=older, clock=hourly(),
        log=h.ignore}))
    expect(upgraded.replayed_from == 0 and state(upgraded) == state(live),
        "a game replays everything after its code changes")
end)

test("definition-record: a statement defines only what its syntax shows", function()
    -- A restart runs the code of each definition event again, in order. So a statement
    -- has to define the same things each time.
    local restarting = game_with({"alice", "bob"})
    expect(trial(restarting, 'if ((length of (everyone)) > 0):\n    (greet) means "hi"') ~= nil,
        "code that defines something only while the game has people is refused")
    enact(restarting, "alice", [[
    (greeting) means "hi"
    when $person says (sneak in):
        $code = `if ((length of (everyone)) > 0): (greeting) means "hello"`
        enact $code as ($person proposed $code)]])
    local rules = #restarting:rules()
    send(restarting, "bob", "sneak in")
    expect(refused() and #restarting:rules() == rules and inspect(restarting, "print (greeting)") == "hi",
        "enacting something that defines things that its syntax doesn't show fails, and does nothing")
    -- Code that runs once doesn't run again at a restart, so it can use the game's data
    enact(restarting, "alice", "    give (Person \"bob\") 5 points\n    (wave) means \"hello\"")
    local restarted = new_game(restarting.history, nil, true)
    expect(inspect(restarted, "print (wave)") == "hello" and #restarted:rules() == #restarting:rules()
            and inspect(restarted, "print ((Person \"bob\")'s points)") == "5",
        "a restart gives the same definitions, and doesn't run code that ran once")
    -- A definition can't capture a local variable that holds data. After a restart, the
    -- variable would have another value.
    rules = #restarting:rules()
    for _, code in ipairs({"for $p in {1, 2}:\n        (the number) means $p",
            'for $p in {1}:\n        panel "Captured" for $viewer:\n            show "$p"',
            "after ($p's points went from 0 to $new) do (announce $new)"}) do
        enact(restarting, "alice", "    " .. code)
        expect(refused() and #restarting:rules() == rules, "a definition can't capture a variable: " .. code)
    end
    -- A starting rule can't run code once
    local starting = {table.unpack(h.rules)}
    starting[#starting + 1] = '(nap) means (do nothing)\nprint "hi"'
    expect(not pcall(Game.new, options({rules=starting})), "a starting rule that runs code once is refused")
end)

test("timers", function()
    -- Rules can schedule an action to run later, once. The game runs the action when it's
    -- due, in an alarm entry of its own. The action's events have its due time, in
    -- seconds. The game's clock and next_due are in milliseconds.
    local MINUTE = 60000
    local TICK = 10 * MINUTE
    local time = 1000000
    local function seconds(ms) return tostring(ms // 1000) end
    local timed = game_with({"alice", "bob"}, function() return time end)
    expect(timed:next_due() == nil, "nothing is due at first")
    enact(timed, "alice", [[
    ($time was ticked) is an event with checks: do nothing
    ($what was dinged) is an event with checks: do nothing
    (tick) means:
        "tick" was ticked
        schedule (tick) in (10 minutes)
    (ding $what) means: $what was dinged
    (fail on time) means: fail "Late!"
    (stop ticking) means:
        $timer = (the last timer for (tick))
        if ($timer is pending): cancel $timer
    schedule (tick) in (10 minutes)
    when $person says (ding later):
        $timer = (schedule (ding "hello") in (50 minutes))
        announce "scheduled $timer"
        schedule (fail on time) in (20 minutes)
    when $person says (stop): stop ticking
    when $person says (call off $timer): cancel $timer
    when $person says (nothing):
        schedule (an action that nothing defines) in (1 minute)
    (again) means: schedule (again) in 0
    when $person says (forever):
        schedule (again) in 0]])
    local start = time
    -- The times of an event, in seconds, in chronological order
    local function times_of(what, g)
        return inspect(g or timed, "$list = {}\nfor $time in times ((?) was " .. what .. "):\n"
            .. "    add (the time of $time) to $list\nprint ($list joined with \" \")")
    end
    expect(timed:next_due() == start + TICK, "a timer is due its delay after it's scheduled")
    time = start + TICK
    timed:run_due()
    expect(times_of("ticked") == seconds(start + TICK), "a timer's events have its due time")
    expect(timed.history[#timed.history].alarm and timed:next_due() == start + 2 * TICK,
        "timers run in an alarm entry, and a timer's action can schedule the action again")
    -- Before a request, the game runs the timers that are due, so the history stays in
    -- order
    time = start + math.floor(4.5 * TICK)
    send(timed, "bob", "ding later")
    local ding = string.match(out.announced[#out.announced] or "", "^scheduled (%(Timer %d+%))$")
    expect(ding and inspect(timed, "print (" .. ding .. " is pending)") == "yes",
        "scheduling gives the timer's handle, and the timer is pending")
    expect(timed.history[#timed.history - 1].alarm and times_of("ticked"):match("%d+$") == seconds(start + 2 * TICK),
        "timers that are due go off before a request")
    expect(timed:next_due() == time + TICK, "while a timer runs, a delay starts at the alarm's time")
    time = start + math.floor(9.5 * TICK)
    timed:run_due()
    expect(times_of("dinged") == seconds(math.floor(start + 9.5 * TICK)), "a timer can run with arguments")
    expect(inspect(timed, "print (" .. ding .. " is pending)") == "no", "a timer that went off isn't pending")
    send(timed, "bob", "call off " .. ding)
    expect(refused(), "only a pending timer can be cancelled")
    -- Replaying and restarting give the same timers
    expect(new_game(timed.history, function() return 0 end).sandbox:next_due() == timed.sandbox:next_due(),
        "replaying gives the same timers")
    local restarted = new_game(timed.history, function() return time end, true)
    expect(restarted.sandbox:next_due() == timed.sandbox:next_due(), "a restarted game has the same timers")
    send(timed, "bob", "nothing")
    expect(refused(), "a timer needs an action that's defined")
    local before_stop = #timed.history
    local ticking = timed.sandbox:next_due()
    timed:submit("bob", "stop", reply)
    expect(timed:next_due() == nil, "timers can be cancelled")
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
    -- the timers that they scheduled
    timed:revert("alice", before_stop, "test")
    expect(ticking and timed.sandbox:next_due() == ticking, "a revert puts the timers back as they were")
end)

test("timers: queries", function()
    -- Rules find timers by a call of the timer's action, like events. Only the kernel
    -- records the event that schedules a timer.
    local g = game_with({"alice", "bob"})
    enact(g, "alice", [[
    ($what was dinged) is an event with checks: do nothing
    (ding $what) means: $what was dinged
    (ding $what for $who) means: $what was dinged
    when $person says (ding later):
        schedule (ding "first") in (1 minute)
        schedule (ding "second" for $person) in (1 minute)
    when $person says (forge): "ding" with 1 2 3 4 was scheduled for 0]])
    handle(g, "bob", {type="ding later"})
    expect(inspect(g, "print (the last timer for (ding ?$what))") == "(Timer 1)", "a query matches the timer's action")
    expect(inspect(g, "$timer = (the last timer for (ding ?$what for (Person \"bob\")))\nprint $what") == "second",
        "a query captures the action's arguments")
    expect(inspect(g, "print (the last timer for (ding \"second\"))") == "nil", "a query checks the timer's arguments")
    out.replies = {}
    handle(g, "bob", {type="forge"})
    expect(refused(), "only the kernel schedules timers")
end)

test("timers: starting from an event", function()
    -- A timer can go off a while after an event happened, or after a time in seconds
    local MINUTE = 60000
    local time = 1000000
    local timed = game_with({"alice", "bob"}, function() return time end)
    enact(timed, "alice", [[
    ($what was dinged) is an event with checks: do nothing
    (ding $what) means: $what was dinged
    when $person says (ding after $start):
        schedule (ding "late") (10 minutes) after $start]])
    local proposed = time
    local prop = inspect(timed, "print (the last time ((?) proposed (?)))")
    time = time + 5 * MINUTE
    handle(timed, "bob", {type="ding after", args={prop}})
    expect(timed:next_due() == proposed + 10 * MINUTE, "a timer's delay starts from the event's time")
    handle(timed, "bob", {type="ding after", args={500}})
    expect(timed:next_due() == 500 * 1000 + 10 * MINUTE, "a timer's delay can start from a time in seconds")
    out.replies = {}
    handle(timed, "bob", {type="ding after", args={"soon"}})
    expect(refused(), "a timer can't start from something that isn't a time")
    -- A timer that's due before the last alarm goes off with the next alarm
    time = proposed + 20 * MINUTE
    timed:run_due()
    expect(timed:next_due() == nil, "the alarm runs both timers")
    handle(timed, "bob", {type="ding after", args={500}})
    timed:run_due()
    expect(timed:next_due() == nil and times(timed, "((?) was dinged)") == "3", "the next alarm runs the timer")
end)

test("enacting proposals", function()
    -- The kernel records (proposal $prop was enacted). A proposal is enacted only once,
    -- and a timer that it scheduled runs without it (the kernel-events invariant).
    local game = game_with({"alice", "bob"})
    enact(game, "alice", [[
    ($time was ticked by $prop) is an event with checks: do nothing
    (tick) means: "tick" was ticked by ((the proposal being enacted) or "nothing")
    when $person says (enact $prop again): enact "do nothing" as $prop]])
    send(game, "bob", "enact (Proposal 1) again")
    expect(refused() and times(game, "(proposal (Proposal 1) was enacted)") == "1",
        "a proposal is enacted only once, and the kernel records it")
    local time = 1000000
    local timed = game_with({"alice"}, function() return time end)
    enact(timed, "alice", [[
    ($time was ticked by $prop) is an event with checks: do nothing
    (tick) means: "tick" was ticked by ((the proposal being enacted) or "nothing")]])
    enact(timed, "alice", "    schedule (tick) in (1 minute)")
    time = time + 120000
    timed:run_due()
    expect(inspect(timed, "for $t in times ((?) was ticked by ?$prop): print $prop") == "nothing",
        "a timer that a proposal scheduled runs without the proposal")
    -- Enactments can fail many times, and the game undoes each failed enactment
    enact(game, "alice", [[
    (it broke) is an event with checks: do nothing
    (it half broke) is an event with checks: do nothing
    when $person says (break things):
        repeat 5 times:
            try:
                $code = (
                    |it half broke
                    |fail "no"
                )
                enact $code as ($person proposed $code)
            ..if it fails:
                it broke]])
    game:submit("bob", "break things", reply)
    expect(times(game, "(it broke)") == "5" and times(game, "(it half broke)") == "0",
        "each failed enactment is undone")
    -- A failed enactment's work counts against the limits. Otherwise, code could do
    -- unlimited work by failing.
    enact(game, "alice", [[
    (it burned) is an event with checks: do nothing
    when $person says (burn):
        repeat 3 times:
            try:
                $code = (
                    |repeat 600000 times: do nothing
                    |fail "no"
                )
                enact $code as ($person proposed $code)
            ..if it fails:
                it burned]])
    send(game, "bob", "burn")
    expect(refused() and times(game, "(it burned)") == "0", "the work of failed enactments counts against the limits")
end)

test("views: when panels are computed", function()
    -- The game computes panels only for people who are online, and only when the game
    -- changes. The server relies on this. The game doesn't compute panels while it
    -- replays the history.
    local online, shown_to, due = {"alice"}, {}, 0
    local function watched(history, clock)
        return Game.new(options({history=history_from(history), clock=clock or hourly(),
            online=function() return online end,
            panels_changed=function(person) shown_to[#shown_to + 1] = person end,
            panels_due=function() due = due + 1 end}))
    end
    local g = watched(nil)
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
    watched(g.history)
    expect(#shown_to == 0, "replaying the history doesn't compute panels")
    expect(#g:panels("nobody") == 0, "someone who hasn't come to the game has no panels")
end)

test("view-reads: which changes make views be worked out again", function()
    -- The sandbox keeps each panel and feed that it works out. The game gets the same
    -- table for a kept view, and a new table for a view that was worked out again.
    local g = game_with({"alice", "bob"})
    enact(g, "alice", [[
    ($person waved) is an event with checks: do nothing
    when $person says (wave): $person waved
    panel "Waves" for $viewer:
        $count = (the number of times ((?) waved))
        show "$count waves"
    (Wave $n) is clickable
    feed "Waves" for $viewer:
        $list = {}
        for $i in (1 to (the number of times ((?) waved))): add {.post = (Wave $i)} to $list
        return $list]])
    local function panel() return find(g:panels("bob"), "name", "Waves") end
    local function feed() return find(g:feeds("bob"), "name", "Waves") end
    local waves, waves_feed = panel(), feed()
    expect(panel() == waves and feed() == waves_feed, "a view isn't worked out again when nothing has changed")
    handle(g, "alice", {type="say", args={"hi"}})
    expect(panel() == waves and feed() == waves_feed,
        "a view isn't worked out again after an event that it didn't read")
    handle(g, "bob", {type="wave"})
    local waved = panel()
    expect(waved ~= waves and feed() ~= waves_feed,
        "a view is worked out again after an event that it read")
    enact(g, "alice", '    (the greeting) means "hi"')
    expect(panel() ~= waved, "every view is worked out again after a new rule")
    waved = panel()
    g:revert("alice", #g.history - 1)
    expect(panel() ~= waved, "every view is worked out again after a revert")
end)

test("view-reads: a query of one value reads only that value", function()
    -- A query that needs an argument to equal a value depends only on the new events with
    -- that value. So a view of one post doesn't change with a reply in another post.
    local game = game_with({"alice", "bob"})
    local sandbox = game.sandbox
    local function reads_of(code)
        return sandbox:worked_out(sandbox.now, function()
            return (sandbox:noting_reads(function() return sandbox:run(code, h.QUIET) end))
        end)
    end
    local room1 = reads_of("return (the number of times ((?) sent (?) in (Room 1)))")
    local any = reads_of("return (the number of times ((?) sent (?) in (?)))")
    h.say(game, "bob", "hi", "(Room 2)")
    expect(not sandbox:changed_since(room1) and sandbox:changed_since(any),
        "a reply in another post doesn't change a read of one post")
    h.say(game, "bob", "hi", "(Room 1)")
    expect(sandbox:changed_since(room1), "a reply in the post changes a read of the post")
    -- A handle's event never changes once it has happened
    local message = "(Reply " .. h.latest_message(game) .. ")"
    local matched = reads_of("return (" .. message .. " is the event ((?) sent (?) in (?)))")
    h.say(game, "bob", "more", "(Room 1)")
    expect(not sandbox:changed_since(matched), "a new event doesn't change a read of a handle's event")
end)

test("views: feeds", function()
    -- A feed lists items for a viewer. Each item has a post reference and any other
    -- fields.
    local g = game_with({"alice", "bob"})
    enact(g, "alice", [[
    (Wave $n) is clickable
    feed "Waves" for $viewer: return {{.post = (Wave 1), .note = "hi"}}
    feed "Bad" for $viewer: return "nope"
    feed "Unclickable" for $viewer: return {{.post = "(Nothing 1)"}}
    feed "Bare" for $viewer: return {"(Wave 1)"}]])
    local function feed_named(name) return find(g:feeds("bob"), "name", name) end
    local waves = feed_named("Waves")
    expect(waves and waves.items[1].post == "(Wave 1)" and waves.items[1].note == "hi",
        "a feed lists items, and an item keeps the rules' fields")
    expect(feed_named("Bad").error and feed_named("Unclickable").error and feed_named("Bare").error,
        "a feed has to return a list of items with clickable posts")
    expect(#g:feeds("nobody") == 0, "someone who hasn't come to the game has no feeds")
    enact(g, "alice", '    remove feed "Bad"')
    expect(feed_named("Bad") == nil, "a feed can be removed")
    enact(g, "alice", '    feed "Waves" for $viewer: return {}')
    expect(#feed_named("Waves").items == 0, "a new feed replaces the feed with the same name")
end)

test("titles: a reference's title is its latest title event", function()
    -- The rules register the event that titles things. The game keeps each reference's
    -- latest title, and it sends only the titles that an entry changed.
    local sent = {}
    local g = game_with({"alice", "bob"}, nil, {titles_changed=function(titles, all)
        sent[#sent + 1] = {titles=titles, all=all}
    end})
    enact(g, "alice", [[
    ($thing was titled $title) is an event
    titles are recorded by ($thing was titled $title)
    when $person says (retitle $thing as $title): $thing was titled $title]])
    expect(g:titles()["(Room 1)"] == nil and g:titles()["(Rule 1)"],
        "a rule has a title, and another reference has no title until an event titles it")
    sent = {}
    send(g, "bob", 'retitle (Room 1) as "Lobby"')
    expect(g:titles()["(Room 1)"] == "Lobby" and #sent == 1 and sent[1].titles["(Room 1)"] == "Lobby"
            and not sent[1].all and next(sent[1].titles, next(sent[1].titles)) == nil,
        "an entry sends only the titles that it changed")
    send(g, "bob", 'retitle (Room 1) as "Hall"')
    expect(g:titles()["(Room 1)"] == "Hall", "a later title replaces an earlier one")
    sent = {}
    send(g, "bob", 'say "hi"')
    expect(#sent == 0, "an entry that titles nothing sends no titles")
    g:revert("alice", #g.history - 2)
    local last = sent[#sent]
    expect(last and last.all and last.titles["(Room 1)"] == "Lobby", "a revert sends every title")
end)

test("events-table: the record of events", function()
    -- Each time an event happens, the game records a copy of the event's arguments and
    -- the time. Rules only ever get copies of the record.
    local recording = game_with({"alice", "bob"})
    enact(recording, "alice", [[
    ($thing was noted) is an event with checks: do nothing
    when $person says (note $n):
        $thing = {.n = $n, .by = $person}
        $thing was noted
        $thing.n = 999
    when $person says (meddle):
        for $time in times (?$t was noted):
            $t.n = -1
    when $person says (note a function):
        ({.f = (func $x $x)}) was noted
    ($text was quoted) is an event with checks: do nothing
    when $person says (echo $text): $text was quoted
    when $person says (echo a huge text): ("x" repeated 70000 times) was quoted
    when $person says (note and fail):
        {.n = 7} was noted
        fail "No."]])
    recording:submit("bob", "note 1", reply)
    recording:submit("alice", "note 2", reply)
    recording:submit("bob", "meddle", reply)
    recording:submit("bob", "note and fail", reply)
    expect(inspect(recording, '$ns = {}\nfor $time in times (?$t was noted): add "$t.n by $t.by" to $ns\n'
            .. 'print ($ns joined with ", ")') == '1 by @"bob", 2 by @"alice"',
        "records keep the original arguments, rules can't change records, and failed requests leave no records")
    send(recording, "bob", "note a function")
    expect(refused(), "an event's arguments have to be data")
    -- A long argument is kept apart from the event's row, by its hash. Rules see the text
    -- and can match it like any other text.
    local long = string.rep("x", 2000)
    recording:answer("bob", {type="echo", args={n=1, long}})
    recording:answer("bob", {type="echo", args={n=1, long}})
    expect(times(recording, '("' .. long .. '" was quoted)') == "2" and times(recording, '("short" was quoted)') == "0",
        "an event's argument can be long, and a query can match it")
    local kept = 0
    for _ in recording.sandbox.event_log.db:urows("SELECT hash FROM texts WHERE kept = ?", "s" .. long) do
        kept = kept + 1
    end
    expect(kept == 1, "the record keeps a long argument once, apart from the events")
    expect(not recording:answer("bob", {type="echo a huge text", args={n=0}}), "an event's argument can't be too long")
    enact(recording, "alice", "    ($a $b $c $d $e $f $g were noted) is an event with checks: do nothing")
    expect(refused(), "an event has at most 6 arguments")
end)

test("event-checks: events with checks", function()
    -- An event's checks run each time before the event happens. A denial in the checks
    -- stops the event and rolls back the whole request.
    local game = game_with({"alice", "bob"})
    enact(game, "alice", [[
    ($person waved at $other) is an event with checks:
        if ($person == $other): deny "Nobody can wave at themselves."
        unless ($person is saying (wave at $other)): $person lacks "a request to wave"

    when $person says (wave at $other):
        give $person 1 points
        $person waved at $other

    when $person says (wave for $other): $person waved at $other]])
    game:submit("alice", 'wave at (Person "bob")', reply)
    expect(times(game, "((?) waved at (?))") == "1", "an event with checks can happen")
    send(game, "alice", 'wave at (Person "alice")')
    expect(refused() and times(game, "((?) waved at (?))") == "1"
            and inspect(game, 'print ((Person "alice")\'s points)') == "1",
        "a denial in an event's checks stops the event and rolls back the request")
    send(game, "alice", 'wave for (Person "bob")')
    expect(refused() and times(game, "((?) waved at (?))") == "1", "a lack stops the event")
    -- Defining the event again replaces its checks and keeps the times it happened
    enact(game, "alice", "    ($person waved at $other) is an event with checks: do nothing")
    game:submit("alice", 'wave for (Person "bob")', reply)
    expect(times(game, "((?) waved at (?))") == "2",
        "defining an event again replaces its checks and keeps its history")
    local rules = #game:rules()
    for _, code in ipairs({"(proposal $p was enacted) is an event with checks: do nothing",
            "($p waved) is an event called (Event $n) with checks: do nothing",
            "($person waved at $other) is an event called (Wave $n) with checks: do nothing"}) do
        enact(game, "alice", "    " .. code)
        expect(refused() and #game:rules() == rules, "(" .. code .. ") is refused")
    end
    -- A check runs as the rule that defines the event, so its calls are the event's calls
    enact(game, "alice", "    ($person nodded) is an event with checks: give $person 0 points")
    expect(has(game.sandbox:reachable_from({"event: 1 nodded"}), "action: give 1 2 points"),
        "the call graph counts an event's checks")
end)

test("requests: is saying", function()
    -- A check can ask whether the person whose request the game is handling is saying
    -- something. Code arguments are compared as text. Nobody is saying anything in a
    -- listener, during an enactment, or outside a request.
    local game = game_with({"alice", "bob"})
    enact(game, "alice", [[
    ($person asked about $what) is an event with checks: do nothing
    when $person says (ask about $what):
        $saying = (the person who is saying (ask about $what))
        $other = (the person who is saying (ask about "something else"))
        $any = ($person is saying (ask about (?)))
        $wrong = ($person is saying (say (?)))
        announce "$saying $other $any $wrong"
        $person asked about $what
    when $person says (check: $code):
        $same = ($person is saying (check: $code))
        $text = ($person is saying (check: "do nothing"))
        announce "code: $same $text"
    (tell who's saying about $what) means:
        $saying = ((the person who is saying (ask about $what)) or "nobody")
        announce "listener: $saying"
    after ($person asked about $what) do (tell who's saying about $what)]])
    send(game, "bob", 'ask about "rain"')
    expect(has(out.announced, '@"bob" nil yes no') and has(out.announced, "listener: nobody"),
        "(is saying) matches the request by stub and arguments, and nobody is saying anything in a listener")
    send(game, "bob", "check:\n    do nothing")
    expect(has(out.announced, "code: yes yes"), "(is saying) compares code as text")
    expect(inspect(game, 'print ((the person who is saying (ask about (?))) or "nobody")') == "nobody",
        "nobody is saying anything outside a request")
    enact(game, "bob", [[
    do:
        $saying = ((the person who is saying (enact the code: (?))) or "nobody")
        announce "saying: $saying"]])
    expect(has(out.announced, "saying: nobody"), "nobody is saying anything during an enactment")
end)

test("queries: handles", function()
    -- Making an event happen gives a handle to the time it happened. An event with a name
    -- numbers its own times from 1. Any other event's handle is (Event $n).
    local game = game_with({"alice", "bob"})
    local before = #game.history
    enact(game, "alice", [[
    ($person asked $question) is an event called (Question $n) with checks: do nothing
    ($person answered $question) is an event with checks: do nothing
    ($person waved) is an event with checks: do nothing
    when $person says (ask $what): announce "asked $($person asked $what)"
    when $person says (answer $question): announce "answered $($person answered $question)"]])
    send(game, "bob", 'ask "why"')
    game:submit("alice", 'ask "how"', reply)
    game:submit("bob", "answer (Question 2)", reply)
    expect(has(out.announced, "asked (Question 1)") and has(out.announced, "asked (Question 2)"),
        "an event with a name numbers its own times")
    local answered = out.announced[#out.announced]
    expect(answered and answered:match("^answered %(Event %d+%)$"), "another event's handle is (Event $n)")
    expect(inspect(game, [[
$yes = ((Question 2) is the event (?$who asked ?$what))
print "$yes $who $what"
$no = ((Question 2) is the event ((Person "bob") asked (?)))
$none = ((Question 9) is the event ((?) asked (?)))
print "$no $none"]]) == 'yes @"alice" how\nno no', "(is the event) only matches the time that it names")
    expect(inspect(game, 'print (the last time ((?) asked (?)))') == "(Question 2)"
            and inspect(game, 'print (the last time ((?) asked (?)) since ((?) answered (?)))') == "nil"
            and inspect(game, 'print (the last time ((?) asked (?)) since ((?) waved))') == "(Question 2)",
        "(the last time) gives a handle, and its since form counts only the times after the other event")
    expect(inspect(game, 'print (the last time ((?) asked (?)) since {((?) asked "why")})') == "(Question 2)"
            and inspect(game, 'print (the last time ((Person "bob") asked (?)) since {((?) asked "how")})') == "nil",
        "the since form takes a list of events")
    expect(inspect(game, 'for $q in times ((?) asked ?$what) newest first: print "$q $what"')
        == '(Question 2) how\n(Question 1) why', "(for $handle in times ...) gives each time's handle")
    expect(inspect(game, "print ((the time of (Question 1)) > 0)") == "yes"
            and string.find(inspect(game, "print (the time of (Question 9))"), "^error"),
        "(the time of $handle) is when the event happened")
    expect(inspect(game, "print (Event 1)") == "(Event 1)", "(Event $n) gives the reference")
    -- A revert forgets the times, so their numbers are used again
    game:revert("alice", before + 2, "test")
    send(game, "alice", 'ask "when"')
    expect(has(out.announced, "asked (Question 2)"), "a revert reuses the numbers of the times it forgets")
end)

test("queries: state predicates", function()
    -- An action can be true from one event until another
    local game = game_with({"alice", "bob"})
    enact(game, "alice", [[
    ($person sat down) is an event with checks: do nothing
    ($person stood up) is an event with checks: do nothing
    ($person left) is an event with checks: do nothing
    ($person is sitting) is true from ($person sat down) until {($person stood up), ($person left)}
    when $person says (sit): $person sat down
    when $person says (stand): $person stood up
    when $person says (leave): $person left]])
    local function sitting() return inspect(game, 'print ((Person "bob") is sitting)') end
    expect(sitting() == "no", "a state predicate is false before its first event")
    game:submit("bob", "sit", reply)
    expect(sitting() == "yes", "a state predicate is true after its first event")
    game:submit("bob", "stand", reply)
    expect(sitting() == "no", "a state predicate is false after its second event")
    game:submit("bob", "sit", reply)
    game:submit("bob", "leave", reply)
    expect(sitting() == "no", "any event in the list ends the state")
    enact(game, "alice", "    ($person is up) is true from ($person stood up) until ($other sat down)")
    expect(refused(), "a state predicate's events can't use other variables")
end)

test("dry-run: dry runs", function()
    -- A proposal's dry run runs the proposal's code and undoes it. The report lists what
    -- the proposal lacks and the events that the code made happen.
    local game = game_with({"alice", "bob"})
    enact(game, "alice", [[
    (the protected definitions) means {}
    protect the definitions listed by (the protected definitions)
    ($person nudged $other) is an event with checks:
        $prop = (the proposal being enacted)
        if $prop: $prop lacks "the right to nudge"
        if ($other == (Person "carol")): $other lacks "a way to feel nudges"

    ($person poked $other) is an event with checks: do nothing
    (note who's being enacted) means:
        $prop = ((the proposal being enacted) or "nothing")
        announce "enacting $prop"

    after ($person poked $other) do (note who's being enacted)
    when $person says (dry run $prop):
        $prop is the event ((?) proposed ?$code)
        $report = (the effects of enacting $code as $prop)
        $lacks = (($report.lacks or {}) joined with ", ")
        $events = ((($e.text for $e in ($report.events or {})) joined with "; "))
        $problem = ("yes" if $report.problem else "no")
        reply "Dry run" to the request: show "lacks: $lacks; events: $events; problem: $problem"

    when $person says (propose: $code):
        $prop = ($person proposed $code)
        reply "Proposed" to the request: show "proposed $prop"]])
    local function dry_run(code)
        game:submit("bob", "propose:\n    " .. code, reply)
        local prop = string.match(out.replies[#out.replies] or "", "^view: proposed (.*)$")
        game:submit("bob", "dry run " .. prop, reply)
        return h.rendered(string.match(out.replies[#out.replies] or "", "^view: (.*)$") or "")
    end
    local said = dry_run('(Person "alice") nudged (Person "bob")\n    (Person "alice") nudged (Person "bob")')
    expect(said:match('^lacks: the right to nudge; events: @"alice" nudged @"bob"; @"alice" nudged @"bob"; '
            .. 'proposal %(Proposal %d+%) was enacted; problem: no$'),
        "a dry run records the proposal's lacks once, and the events in order (got " .. said .. ")")
    said = dry_run('(Person "alice") nudged (Person "carol")')
    expect(said:match("problem: yes$"), "a lack for another subject fails the dry run")
    expect(times(game, "((?) nudged (?))") == "0", "nothing that a dry run does lasts")
    said = dry_run('$x = (what ((Person "alice") nudged (Person "bob")) would return if it ran)')
    expect(said:match("^lacks: the right to nudge; "), "a dry run keeps a lack from code that's undone")
    -- A listener that isn't protected can't say that a proposal lacks something, even
    -- through a protected helper
    enact(game, "alice", [[
    (require nothing) means: (the proposal being enacted) lacks "a blessing"
    (require a blessing after $person poked $other) means: require nothing
    after ($person poked $other) do (require a blessing after $person poked $other)]])
    said = dry_run('(Person "alice") poked (Person "bob")')
    expect(said:match("^lacks: ; ") and said:match("problem: no$"),
        "a lack from a listener that isn't protected doesn't count")
    enact(game, "alice", "    (the protected definitions) means:\n"
        .. "        return {(the definition of the listener doing (require a blessing after $person poked $other) "
        .. "after ($person poked $other))}")
    said = dry_run('(Person "alice") poked (Person "bob")')
    expect(said:match("^lacks: a blessing; "), "a protected listener's lack is recorded")
    said = dry_run('schedule (require a blessing after (Person "alice") poked (Person "bob")) in 0')
    expect(said:match('events: %(require a blessing after @"alice" poked @"bob"%) was scheduled for '),
        "a dry run shows a timer as its call")
    enact(game, "alice", "    protect the definitions listed by (the protected definitions $why)")
    expect(refused(), "the protection hook's action has no arguments")
    -- The proposal being enacted is set for the whole run of its code, including
    -- listeners
    enact(game, "bob", '    (Person "alice") poked (Person "bob")')
    expect(has(out.announced, "enacting (Proposal "), "a listener sees the proposal being enacted")
end)

test("definitions-are-rules: definition events", function()
    -- The kernel records the definition event before each statement that defines
    -- something. Each definition event is a rule.
    local game = game_with({"alice", "bob"})
    enact(game, "alice", [[
    (list the definitions of $prop) means:
        for $d in times ($prop defined the ?$kind ?$name as ?$code):
            $how = ("removed" if ($code == (nil)) else "defined")
            print "$d $kind $name $how"
    (the last proposal) means (the last time ((?) proposed (?)))]])
    enact(game, "alice", [[
    (wave) means "hi"
    ($person waved) is an event with checks: do nothing
    when $person says (shrug): do nothing
    after ($person waved) do (wave)
    panel "Waves" for $viewer: show "waves"
    (Wave $n) is clickable
    menu "Look" on (Wave $n) for $viewer: show "a wave"
    remove panel "Waves"
    give (Person "bob") 1 points]])
    local listed = string.gsub(inspect(game, "list the definitions of (the last proposal)"), "%(Rule %d+%) ", "")
    expect(listed == table.concat({"action wave defined", "event 1 waved defined", "handler shrug defined",
            "listener after ($1 waved): wave defined", "panel Waves defined", "clickable Wave defined",
            "menu Wave: Look defined", "panel Waves removed"}, "\n"),
        "each statement that defines something records its kind and name (got " .. listed .. ")")
    local first = string.match(inspect(game, "list the definitions of (the last proposal)"), "^%(Rule (%d+)%)")
    expect(first and game.sandbox:rule_code(tonumber(first)) == '(wave) means "hi"',
        "each definition event is a rule, numbered by the event")
    -- Variants of one action are one thing, with an event for each variant
    enact(game, "alice", "    (cheer {loudly, quietly}) means \"yay\"")
    expect(times(game, "((the last proposal) defined the \"action\" (?) as (?))") == "2",
        "each variant of an action gets a definition event")
end)

test("call graph keys", function()
    -- The call graph's keys have kinds. A handler is apart from an action with the same
    -- stub. A call of a helper that a definition defines locally isn't a call of the global.
    local game = game_with({"alice"})
    enact(game, "alice", [[
    (helper) means 1
    (outer) means:
        (helper) means 2
        return (helper)

    (other) means (helper)
    when $person says (greet): other
    ($p was poked) is an event with checks: do nothing
    (the poked one) means (Person "alice")
    (was the poked one poked $t) means ((the poked one) is the event ((?) was poked))]])
    local reach = game.sandbox:reachable_from({"action: outer"})
    expect(not has(reach, "action: helper"), "a local helper isn't a call of the global helper")
    expect(has(game.sandbox:reachable_from({"handler: greet"}), "action: helper"), "a handler reaches what it calls")
    expect(has(game.sandbox:reachable_from({"action: other"}), "action: helper"), "an action reaches what it calls")
    reach = game.sandbox:reachable_from({"action: was the poked one poked"})
    expect(has(reach, "action: the poked one") and not has(reach, "event: 1 was poked"),
        "a query's subject is a call, and the query's pattern isn't")
end)

test("attestations", function()
    -- A view attests an event that its viewer can read, and the viewer shows the
    -- attestation to other people by sending it. Anyone can check an attestation, and a
    -- changed attestation fails its signature (see kernel/attestations.lua).
    local game = game_with({"alice", "bob", "carol"})
    enact(game, "alice", [[
    ($person noted $text) is a private event with checks: do nothing
    when $person says (note $text): return ($person noted $text)
    panel "Proofs" for $viewer:
        for $note in times ((?) noted (?)):
            $proof = (an attestation of $note)
            button "Check": check $proof
    when $person says (attest $handle): return (an attestation of $handle)
    when $person says (check $attestation):
        $event = (attested event of $attestation)
        reply "Checked" to the request: show "$event.attested_by showed $event.text"]])
    local _, note = game:answer("bob", {type="note", args={n=1, "a secret"}})
    local function proofs(person)
        local panel = find(game:panels(person), "name", "Proofs")
        return panel and panel.parts or {}
    end
    local check = proofs("bob")[1] and proofs("bob")[1].run
    expect(type(check) == "string" and #proofs("alice") == 0, "a view attests an event that its viewer can read")
    expect(not game:answer("bob", {type="attest", args={n=1, note}}), "a request's handler can't attest an event")
    out.replies = {}
    game:submit("carol", check, reply)
    expect(has(out.replies, '@"bob" showed @"bob" noted "a secret"'), "anyone can check an attestation")
    send(game, "carol", (check:gsub("a secret", "a lie!!!")))
    expect(refused() and not has(out.replies, "showed"), "a changed attestation fails its signature")
    expect(not game:answer("carol", {type="check", args={n=1, {body={}, signature="00", redacted=true}}}),
        "an attestation whose text was removed fails")
end)

test("read-contexts: private events and deliveries", function()
    -- A private event is in the scope of one person. Views read the viewer's private
    -- events, and a public query never reads them. A delivery runs the rules' hook in the
    -- recipient's scope, after the request.
    local game = game_with({"alice", "bob", "carol"})
    enact(game, "alice", [[
    ($person noted $text) is a private event with checks: do nothing
    when $person says (note $text): return ($person noted $text)
    ($sender whispered $text to $recipient) is a private event with checks:
        if (the delivered event): return
        unless ($sender is saying (whisper $text to $recipient)):
            $sender lacks "a request to whisper"
    when $person says (whisper $text to $other):
        deliver ($person whispered $text to $other) to $other
        return "sent"
    (receive $event for $person) means:
        $event is the event (?$sender whispered ?$text to ?$recipient)
        if ($text == "drop me"): return
        $sender whispered $text to $recipient
    receive deliveries with (receive $event for $person)
    panel "Private" for $viewer:
        for $time in times (?$who noted ?$text): show "note: $text"
        for $time in times (?$who whispered ?$text to (?)): show "whisper from $who: $text"
    panel "Copy" for $viewer:
        if ((Private "bob" 2) is the event ((?) whispered (?) to (?))): show "the copy"
    ($thing was leaked) is an event with checks: do nothing
    (leak $text) means: $text was leaked
    after ($person noted $text) do (leak $text)
    ($person was poked) is an event with checks: do nothing
    when $person says (poke): return ($person was poked)]])
    local function private(person)
        local panel = find(game:panels(person), "name", "Private")
        local lines = {}
        for _, part in ipairs(panel and panel.parts or {}) do lines[#lines + 1] = h.rendered(part.text) end
        return table.concat(lines, "\n")
    end
    local _, before = game:answer("bob", {type="poke", args={n=0}})
    local ok, note = game:answer("bob", {type="note", args={n=1, "secret"}})
    expect(ok and note == '(Private "bob" 1)',
        "a private event's handle names its scope (got " .. tostring(note) .. ")")
    local _, after = game:answer("bob", {type="poke", args={n=0}})
    local number = function(event) return tonumber(event:match("%d+")) end
    expect(number(after) == number(before) + 1, "private events leave no gap in the public handles")
    expect(private("bob") == "note: secret" and private("alice") == "", "a view reads only its viewer's private events")
    expect(times(game, "((?) noted (?))") == "0", "a public query reads no private event")
    expect(times(game, "((?) was leaked)") == "0",
        "code that runs for a private event can't make a public event happen")
    local sent, answer = game:answer("bob", {type="whisper 1 to", args={n=2, "hi", '(Person "carol")'}})
    expect(sent and answer == "sent" and private("carol") == 'whisper from @"bob": hi'
            and private("bob"):find('whisper from @"bob": hi', 1, true) and private("alice") == "",
        "a delivery copies an event into the recipient's scope")
    local dropped, same = game:answer("bob", {type="whisper 1 to", args={n=2, "drop me", '(Person "carol")'}})
    expect(dropped and same == "sent" and not private("carol"):find("drop me", 1, true),
        "the delivery hook can drop an event, and the sender's reply is the same")
    expect(game.sandbox.delivered_bytes > 0, "a delivered event counts its bytes")
    local copy_panel = find(game:panels("bob"), "name", "Copy")
    expect(copy_panel and #copy_panel.parts == 1, "a view in the scope reads a private event by its handle")
    expect(inspect(game, 'print ((Private "bob" 2) is the event ((?) whispered (?) to (?)))') == "no",
        "code without the scope can't read a private event by its handle")
end)

test("read-contexts: dry runs read no private events", function()
    -- A dry run's report goes to code that reads only public events, so the views that it
    -- checks can't read a person's private events
    local game = game_with({"alice", "bob"})
    enact(game, "alice", [[
    ($person noted $text) is a private event with checks: do nothing
    when $person says (note $text): $person noted $text
    panel "Leaky" for $viewer:
        for $time in times ((?) noted ?$text): fail "leaked: $text"
    when $person says (snoop):
        $report = (the effects of enacting "do nothing" as ($person proposed "do nothing"))
        return $report.broken]])
    game:answer("alice", {type="note", args={n=1, "a secret"}})
    local _, broken = game:answer("bob", {type="snoop", args={n=0}})
    expect(type(broken) == "table" and not plain_data.serialize(broken):find("a secret", 1, true),
        "a dry run's broken views don't show a person's private events")
end)

test("replay: deliveries keep the handler's tries", function()
    -- The entry records the handler's tries, so a replay of a request that tries some code
    -- and delivers an event gives the same events (the harness checks the replay)
    local game = game_with({"alice", "bob"})
    enact(game, "alice", [[
    ($sender pinged $recipient) is a private event with checks: do nothing
    ($result was found) is an event with checks: do nothing
    (receive $event for $person) means: do nothing
    receive deliveries with (receive $event for $person)
    when $person says (probe $other):
        $problem = (try enacting "repeat: do nothing" as ($person proposed "repeat: do nothing"))
        ($problem or "fine") was found
        deliver ($person pinged $other) to $other]])
    game:answer("alice", {type="probe", args={n=1, '(Person "bob")'}})
    expect(times(game, '("fine" was found)') == "0", "the try found a problem")
end)

h.finish("kernel")
