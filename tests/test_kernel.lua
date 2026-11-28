-- Plays games of Nomic with the starting rules in tests/rules/ (see harness.lua). Those
-- rules let people talk, enact code without a vote, and have points. These tests check
-- the kernel, so they don't depend on the game's own starting rules in rules/*.nom.
package.path = "tests/?.lua;" .. package.path
local h = require("harness")
local Game = require("nomic")
local Sandbox = require("sandbox")
local store = require("store")

h.rules = Sandbox.starting_rules("tests/rules")

-- Every message goes in a thread. A test that gives no thread talks in (Room 1) (see
-- tests/rules/01-basics.nom).
local submit, answer = Game.submit, Game.answer
function Game:submit(person, code, reply, thread)
    return submit(self, person, code, reply, thread or "(Room 1)")
end
function Game:answer(person, request, thread, reply)
    return answer(self, person, request, thread or "(Room 1)", reply)
end

local out, test, expect, has, inspect = h.out, h.test, h.expect, h.has, h.inspect
local new_game, game_with, join, reply, handle = h.new_game, h.game_with, h.join, h.reply, h.handle
local last_said, rule_defining, ignore = h.last_said, h.rule_defining, h.ignore
local hourly, history_from, copy_of_events = h.hourly, h.history_from, h.copy_of_events

-- Someone enacts some code at once, without a vote (see tests/rules/01-basics.nom). The
-- code has to be indented like a block.
local function enact(g, author, code)
    g:submit(author, "enact the code:\n" .. code, reply)
end

-- Alice tries some code as a proposal (see tests/rules/01-basics.nom). The result is the
-- problem with enacting the proposal, or nil.
local function trial(g, code)
    g:submit("alice", "try the code:\n" .. string.gsub("    " .. code, "\n", "\n    "), reply)
    return string.match(last_said(g, "alice") or "", "^Problem: (.*)$")
end

test("players' code can't see or change the game", function()
    local game = game_with({"alice", "bob"})
    game:submit("alice", [[say "$game"]], reply)
    expect(last_said(game, "bob") == "nil", "players can't see the game's state")
    game:submit("alice", [[do: $game = {.points = {.alice = 99}}]], reply)
    expect(inspect(game, 'print ((Person "alice")\'s points)') == "0", "players can't change the game's state")
    for _, code in ipairs({'give "alice" 5 points', 'announce "hi"', 'enact "do nothing"',
            'kernel send {.type = "join the game", .args = {}}', 'tell "bob" "hi"',
            'try enacting "do nothing"', 'print "hi"'}) do
        out.replies = {}
        game:submit("alice", "do: " .. code, reply)
        expect(has(out.replies, "is not defined"), "players can't use (" .. code .. ")")
    end
    expect(inspect(game, 'print ((Person "alice")\'s points)') == "0", "players can't use the game's other actions")
    out.replies = {}
    out.told = {}
    game:submit("alice", "(ten) means 10\nsay \"$(ten)\"", reply)
    expect(has(out.replies, "error: ") and #out.told == 0, "players can't define actions")
    out.replies = {}
    game:submit("alice", 'do: say "a" inline', reply)
    expect(has(out.replies, "is not defined"), "players can't print with Nomsu's (say $text inline)")
    out.replies = {}
    game:submit("alice", 'do: $x = (ask "x")', reply)
    expect(has(out.replies, "is not defined"), "players can't ask for input")
    out.replies = {}
    game:submit("alice", "do: exit", reply)
    expect(has(out.replies, "is not defined"), "players can't exit")
end)

test("messages", function()
    -- A message is the event ($sender sent $content to $audience in $thread). The game
    -- tells each person what they see of each new message.
    local game = game_with({"alice", "bob", "carol", "dave"})
    out.told = {}
    game:submit("dave", 'say "hello there"', reply)
    expect(has(out.told, 'alice: @"dave": hello there') and has(out.told, 'dave: @"dave": hello there')
            and #out.told == 4, "a message to everyone goes to every player")
    expect(inspect(game, 'print (the number of times ((Person "dave") sent "hello there" to "everyone" in (?)))')
        == "1", "a message is one event")
    out.told = {}
    game:submit("dave", 'psst (Person "alice") "psst"', reply)
    expect(#out.told == 2 and has(out.told, "alice: (private) @\"dave\": psst")
        and has(out.told, "dave: (private) @\"dave\": psst"),
        "players can send messages to some players, and the sender sees the message")
    enact(game, "bob", [[
    when $player says (greet me):
        tell $player "hello"
        tell $player "there"]])
    out.told = {}
    game:submit("dave", "greet me", reply)
    expect(#out.told == 2 and out.told[1] == "dave: hello" and out.told[2] == "dave: there",
        "each message from the game is a message of its own, with no sender")
    out.told = {}
    handle(game, "bob", {type="dance", args={}})
    expect(has(out.told, 'bob: Nothing handles "dance" requests.') and #out.told == 1,
        "a notice from the kernel goes to one player")
    enact(game, "bob", [[
    when $player says (whisper $message to $other):
        tell $other "$player whispers: $message"
        print "$player whispered to $other"]])
    out.told, out.logged, out.replies = {}, {}, {}
    game:submit("carol", 'whisper "psst" to (Person "alice")', reply)
    expect(#out.told == 1 and has(out.told, "alice: @\"carol\" whispers: psst"), "a message only goes to its audience")
    expect(has(out.logged, "@\"carol\" whispered to @\"alice\"") and not has(out.announced, "carol whispered"),
        "what the game's sandbox prints goes to the log")
    -- Only a person's own request sends a message from them
    enact(game, "bob", [[
    when $player says (frame $other): $other sent "I lie." to "everyone" in (Room 1)]])
    out.told, out.replies = {}, {}
    game:submit("carol", 'frame (Person "alice")', reply)
    expect(#out.told == 0 and has(out.replies, '@"alice" lacks a request to send this message.'),
        "a rule can't send a message as someone else")
    -- The rules say what each person sees of a message. If the rules' action fails, each
    -- person in the audience sees the message.
    enact(game, "bob", [[
    (what $player sees of $message) means:
        $message is the time (?$sender sent ?$content to (?) in (?))
        if ($player == (Person "carol")): return "(redacted)"
        return $content]])
    out.told = {}
    game:submit("dave", 'say "secret plan"', reply)
    expect(has(out.told, "carol: @\"dave\": (redacted)") and has(out.told, "alice: @\"dave\": secret plan"),
        "the rules say what each person sees of a message")
    enact(game, "bob", '    (what $player sees of $message) means: fail "Oops."')
    out.told, out.logged = {}, {}
    game:submit("dave", 'say "anyway"', reply)
    expect(#out.told == 4 and has(out.told, "carol: @\"dave\": anyway") and has(out.logged, "Oops."),
        "if the rules' action fails, the audience sees the message, and the failure is logged")
end)

test("limits and errors", function()
    local game = game_with({"alice"})
    game:submit("alice", "repeat:\n    do nothing", reply)
    expect(has(out.replies, "limit"), "infinite loops are stopped")
    out.replies = {}
    game:submit("alice", [[say "$(1 + {})"]], reply)
    expect(has(out.replies, "error: "), "errors are reported")
    game:submit("alice", [[say "still here"]], reply)
    expect(last_said(game, "alice") == "still here", "the game still works after errors")
end)

test("titles", function()
    -- A title's summary of some code is the code's first line, without a comment's "#". A
    -- block that the line starts becomes "…". A long line is cut short at a word outside
    -- of parentheses and quotes, and ends with "…".
    local summary = require("views").summary
    for code, expected in pairs({
        ["when $p says (foo): do something"]="when $p says (foo)…",
        ["(winning points) means 100"]="(winning points) means 100",
        ['\n  # Points\n$game.points = {}']="Points",
        ['give (Person "guest:alice") 10 points "for a very good reason"']
            = 'give (Person "guest:alice") 10 points…',
        ['give (Person "guest:alice") 10 points "ok" (this rule)']
            = 'give (Person "guest:alice") 10 points "ok" (this rule)',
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

test("defining what players can say", function()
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
    game:submit("carol", 'show "bob": say $x', reply)
    expect(has(out.announced, '@"carol" shows bob: say $x'), "inline blocks are passed as their code")

    -- A statement that defines something has to show it in its syntax
    out.replies = {}
    enact(game, "bob", [[
    kernel set handler "shrug" (func $player $how (announce "$player shrugs $how."))]])
    handle(game, "carol", {type="shrug", args={"sadly"}})
    expect(has(out.replies, "This statement defined something that its syntax didn't show.")
            and not has(out.announced, '@"carol" shrugs sadly.'),
        "a handler can't be registered without (when $person says ...)")
end)

test("people", function()
    -- Code refers to people by their IDs, like (Person "id"). Code never refers to people
    -- by their names, since names can change.
    local game = game_with({"alice", "bob", "carol", "dave"})
    enact(game, "bob", [[
    when $player says (wave at $other):
        announce "$player waves at $other."]])
    out.announced, out.replies = {}, {}
    game:submit("carol", 'wave at (Person "alice")', reply)
    expect(has(out.announced, "@\"carol\" waves at @\"alice\"."), "players' code can name people by their IDs")
    out.announced, out.replies = {}, {}
    game:submit("carol", 'wave at @"alice"', reply)
    expect(has(out.replies, "is not defined") and not has(out.announced, "waves at"),
        "code can't name people by their names")
    expect(inspect(game, 'print ((Person "alice").username)') == "alice"
        and inspect(game, 'print ((Person "alice").id)') == "alice", "people have IDs and usernames")
    expect(inspect(game, 'print ((Person "alice") == (Person "alice"))') == "yes", "each person is one object")
    expect(string.find(inspect(game, 'do: (Person "alice").username = "eve"'), "People can't be changed.", 1, true),
        "people can't be changed")
    enact(game, "carol", '    (my friend) means (Person "alice")')
    expect(game:rules()[#game:rules()] == '(my friend) means (Person "alice")', "rules have people as they're written")
    out.told = {}
    game:submit("dave", 'thanks (Person "alice")', reply)
    game:submit("dave", '(Person "alice")', reply)
    expect(has(out.told, "alice: @\"dave\": thanks @\"alice\"") and has(out.told, "alice: @\"dave\": @\"alice\""),
        "people in table talk don't make it code")
    expect(game.sandbox:from_plain('(Person "alice")') == game.sandbox:person("alice")
        and game.sandbox:from_plain('hi (Person "alice")') == 'hi (Person "alice")',
        "text in a request is a person only when the whole text is the person's reference")
    -- People's profiles are part of the history. A person's name can change, but their ID
    -- can't.
    game:set_profile("alice", {username="Alice Aardvark"})
    expect(inspect(game, 'print ((Person "alice").username)') == "Alice Aardvark",
        "people can change their names, and stay the same person")
    -- A message that a profile's listener sends reaches the people who are online
    enact(game, "alice", [[
    (greet the renamed $person) means: announce "Hello, $person.username."
    after ($person set their profile to $profile) do (greet the renamed $person)]])
    out.told = {}
    game:set_profile("alice", {username="Alice A."})
    expect(has(out.told, "dave: Hello, Alice A."), "a profile's listener can send messages (got "
        .. table.concat(out.told, " | ") .. ")")
end)

test("table talk and code", function()
    local game = game_with({"alice", "dave"})
    out.told = {}
    game:submit("dave", 'can I do\n```nomsu\ncode blocks\n```\nnow?', reply)
    expect(has(out.told, "alice: @\"dave\": can I do\n```nomsu\ncode blocks\n```\nnow?"), "code blocks are table talk")
    out.told, out.replies = {}, {}
    game:submit("dave", 'this is some prose\n\nand another paragraph', reply)
    expect(has(out.told, "alice: @\"dave\": this is some prose\n\nand another paragraph"),
        "lines of prose are table talk")
    game:submit("dave", 'say "one"\nsay "two"', reply)
    expect(has(out.told, 'alice: @"dave": one') and has(out.told, 'alice: @"dave": two')
        and not has(out.told, 'say "one"'),
        "lines of code are code")
    game:submit("dave", 'here is a block:\n    of something', reply)
    expect(not has(out.told, "here is a block"), "indented lines are code")

    -- Anything that isn't code is table talk, even if it doesn't parse. Table talk goes
    -- to everyone.
    local chatting = game_with({"alice", "bob"})
    for _, text in ipairs({"nice proposal!", "hmm, maybe (or not)", 'she said "no"', "stop", "$5 is a lot", "ok.",
            "lol :)", "give me 5 points :P", "note: brb", "zork\nzork"}) do
        out.told, out.replies, out.inputs = {}, {}, {}
        chatting:submit("alice", "  " .. text .. "\n", reply)
        expect(has(out.told, "bob: @\"alice\": " .. text)
            and #out.replies == 0 and #out.inputs == 0, "(" .. text .. ") is table talk and isn't shown back as input")
    end
    -- Text is code if it uses the game's actions, has a block or an indented line, or
    -- uses variables. Such text is code even if it doesn't parse. Only the player sees
    -- the code's problems.
    for _, code in ipairs({'psst (Person "bob") "hi"', 'say "hi"', 'say "See $(zork)"', "say (foo }",
            "do: zork", "$x = 1", "$x = 1\n$y = 2", "zork:\n    zork"}) do
        out.told, out.replies, out.inputs = {}, {}, {}
        chatting:submit("alice", code, reply)
        expect(not has(out.told, "@\"alice\": " .. code) and out.inputs[1] == code,
            "(" .. code .. ") is code and is shown back as input")
    end
    expect(has(out.told, "alice: ") == false and has(out.replies, "error: "),
        "problems with code are only shown to the player")
    -- Code that doesn't parse is still code, so only the player sees its problem
    for _, code in ipairs({"$x = [1, 2", "do: (", "say (foo }", "if (yes):\n    say (foo }"}) do
        out.told, out.replies, out.inputs = {}, {}, {}
        chatting:submit("alice", code, reply)
        expect(has(out.replies, "error: ") and not has(out.told, "@\"alice\": "),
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
    expect(action("say $message").rule == rule_defining(game, "handler say"),
        "the starting rules' actions say which rule defines them")
    expect(action("enact the code: $code")
            and action("enact the code: $code").rule == rule_defining(game, "handler enact the code"),
        "actions that take code are listed with a colon")
    expect(not action("when $person says $pattern $body") and not action("announce $message")
        and not action("send $request"), "the game's other actions aren't listed")
    expect(not action("$action means $body") and not action("$action compiles to $body"),
        "defining actions isn't listed")
    -- Enacted code can use every action that the rules can use, so the game lists the
    -- rules' actions too.
    local function rule_action(pattern)
        for _, a in ipairs(game:rule_actions()) do
            if a.pattern == pattern then return a end
        end
    end
    expect(rule_action("announce $message") and rule_action("announce $message").rule
            == rule_defining(game, "action announce")
        and rule_action("$action means $body") and rule_action("when $person says $pattern $body").game,
        "the actions that rules can use are listed")
    expect(rule_action("enact the code: $code") and not rule_action("enact the code $code"),
        "the players' actions that take code are listed with a colon for rules too")
    expect(action("$list joined with $glue") and not action("$list joined with $glue").game,
        "Nomsu's actions are listed")
    expect(action("$it isn't empty"), "actions are listed the way they're typed")
end)

test("replaying history", function()
    -- A game loaded from the saved entries has the same rules and state.
    local game = game_with({"alice", "bob", "carol", "dave"})
    enact(game, "bob", '    (greeting) means "hi"\n    give (Person "bob") 13 points')
    game:submit("carol", 'say "hello"', reply)
    local entries = {}
    for i, text in ipairs(out.saved) do entries[i] = store.deserialize(text) end
    local count = #game:rules()
    local state = [[print (greeting) " " ((Person "bob")'s points)]]
    local live_state = inspect(game, state)
    local loaded = new_game(entries)
    local loaded_state = inspect(loaded, state)
    expect(live_state == "hi 13" and loaded_state == live_state,
        "replaying history restores the game (live " .. live_state .. ", replayed " .. loaded_state .. ")")
    expect(#loaded:rules() == count, "replaying history restores the list of rules")
    expect(string.find(loaded:rules()[1], "($sender sent $content to $audience in $thread) is an event", 1, true)
        and loaded:rules()[count] == '(greeting) means "hi"',
        "the rules are the starting rules' definitions, then the enacted ones, and code that ran once isn't a rule")
end)

test("answers", function()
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
    out.replies = {}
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
    out.replies, out.told = {}, {}
    answering:submit("alice", "oops\nbump\nsay \"after\"", reply)
    expect(has(out.replies, "error: The game had an error: oops") and not has(out.told, "after"),
        "a request that fails stops the code that sent it")
    expect(inspect(answering, "print (the current scores).alice") == "9", "requests after a failed one aren't sent")
    out.replies = {}
    answering:submit("alice", 'say "$(cheat)"', reply)
    expect(has(out.replies, "error: The game had an error: A sandbox value can only be plain data"),
        "answers can only be plain data")
    out.replies = {}
    enact(answering, "alice", [[
    when $player says (everything):
        $text = "x"
        repeat 17 times: $text = "$text$text"
        return $text]])
    answering:submit("alice", 'say "$(everything)"', reply)
    expect(has(out.replies, "error: The game's answer can't be sent: it's too big"), "answers can't be too big")
    out.told = {}
    answering:submit("alice", [[
try: oops
..if it fails with $e: say "caught: $e"
say "$(my score)"]], reply)
    expect(has(out.told, 'bob: @"alice": caught: ') and has(out.told, "The game had an error: oops")
        and last_said(answering, "bob") == "9", "players can catch a request's error")
    -- Handling a request is the game's work, so that work doesn't count against the
    -- player's limits.
    enact(answering, "alice", [[
    when $player says (work):
        repeat 20000 times: do nothing
        return "done"]])
    out.replies = {}
    answering:submit("alice", '$n = 0\nrepeat 10 times: if ((work) == "done"): $n += 1\nsay "$n"', reply)
    expect(last_said(answering, "bob") == "10" and not has(out.replies, "error: "),
        "requests don't count against the player's limits")
    expect(inspect(new_game(answering.history), "print (the current scores).alice") == "9",
        "replaying gives the same answers")
end)

test("saying", function()
    -- Everyone sees what a player says.
    local talking = new_game()
    talking:set_profile("alice", {username="alice"})
    talking:set_profile("bob", {username="bob"})
    out.announced, out.replies = {}, {}
    talking:submit("alice", 'say "hi all"', reply)
    expect(has(out.announced, "@\"alice\": hi all"), "say is announced with the player's name")

    -- A rule can change what (say $message) does.
    enact(talking, "alice", [[
    when $player says (say $message):
        announce "$player shouts $message!"]])
    out.announced = {}
    talking:submit("alice", 'say "hey"', reply)
    expect(has(out.announced, '@"alice" shouts hey!'), "rules can redefine say")
    out.announced = {}
    talking:submit("alice", "hey there", reply)
    expect(has(out.announced, '@"alice" shouts hey there!'), "table talk is handled like say")
end)

test("trying code", function()
    -- The game tries code before it enacts the code, and then undoes the trial. Code that
    -- prints can be enacted.
    local trying = game_with({"alice", "bob"})
    local rules = #trying:rules()
    out.replies = {}
    expect(trial(trying, 'print "hello from a rule"') == nil, "code that prints can be tried")
    enact(trying, "alice", '    print "hello from a rule"')
    expect(#out.replies == 0 and #trying:rules() == rules,
        "code that prints can be enacted, and code that runs once isn't a rule")
    enact(trying, "alice", '    announce "hello from a rule"')
    expect(has(out.announced, "hello from a rule"), "enacted code's announcements are delivered")

    -- The game tries code with the code that was enacted earlier in place.
    enact(trying, "alice", '    (zork) means 1')
    out.replies = {}
    expect(trial(trying, 'if ((zork) != 1): fail "zork isn\'t 1"') == nil,
        "a trial can use what earlier code defined")
    enact(trying, "alice", '    if ((zork) != 1): fail "zork isn\'t 1"')
    expect(#out.replies == 0, "code can use what earlier code defined")

    -- Code that's being enacted or tried can't try other code.
    out.replies = {}
    enact(trying, "alice", '    try enacting the proposal (Proposal 1)')
    expect(has(out.replies, "can't try enacting"), "code that's being enacted can't try enacting")

    -- A trial sees the game partway through the entry that runs the trial. Nothing that
    -- the trial does lasts.
    enact(trying, "alice", [[
    (it was probed) is an event with checks: do nothing
    (it was midway) is an event with checks: do nothing
    when $player says (probe):
        it was midway
        $probe = (
            $player proposed (
                |it was probed
                |if (the last time (it was midway)): fail "saw it midway"
            )
        )
        $problem = (try enacting the proposal $probe)
        tell $player "probed: $($problem or "fine")"
        $problem = (try enacting the proposal ($player proposed "repeat: do nothing"))
        tell $player "looped: $problem"]])
    out.announced = {}
    trying:submit("alice", "probe", reply)
    expect(has(out.announced, "probed: saw it midway"), "a trial sees the changes that its entry has made so far")
    expect(inspect(trying, "print (the number of times (it was probed))") == "0",
        "a trial's changes don't last")
    expect(has(out.announced, "looped: That went over the"), "code that's tried has limits")
    expect(inspect(new_game(trying.history), "print (the number of times (it was probed))") == "0",
        "replaying a game with tries gives the same state")
end)

test("replacing an action with data", function()
    -- A variable has the same name in Lua as an action with one word, like $handle and
    -- (handle $event). Replacing an action with data is keeping data in a variable.
    local game = game_with({"alice", "bob", "carol"})
    for name, code in pairs({handle="$handle = 5", everyone="$everyone = {}"}) do
        local problem = "Rules can't keep data in variables, like $" .. name .. "."
        expect(string.find(trial(game, code) or "", problem, 1, true), "trying (" .. code .. ") reports the problem")
        out.replies = {}
        enact(game, "alice", "    " .. code)
        expect(has(out.replies, problem), "code can't replace an action with data: " .. code)
    end
end)

test("replacing the kernel's internals and Nomsu's actions", function()
    -- Compiled macros call some globals by another name, like at_1_fail for (fail $msg)
    -- and kernel_last_time for (the last time ...). The call graph can't see those calls,
    -- so rules can't replace those globals, or any of Nomsu's actions or Lua's functions.
    local game = game_with({"alice", "bob", "carol"})
    for pattern, code in pairs({
        ["at $source fail $msg"]="(at $source fail $msg) means (nil)",
        ["kernel last time $stub $mask $values $set"]="(kernel last time $stub $mask $values $set) means (nil)",
        ["kernel fire $stub"]="(kernel fire $stub) means (nil)",
        ["tostring"]="(tostring) means (nil)",
    }) do
        local problem = "Rules can't redefine (" .. pattern .. "), since the kernel or Nomsu needs it."
        expect(string.find(trial(game, code) or "", problem, 1, true), "trying (" .. code .. ") reports the problem")
        out.replies = {}
        enact(game, "alice", "    " .. code)
        expect(has(out.replies, problem), "code can't redefine (" .. pattern .. ")")
    end
    -- Rules can still redefine the kernel's actions and the stdlib's actions, since the
    -- call graph sees their calls.
    enact(game, "alice", "    ($text with whitespace trimmed) means \"trimmed\"")
    expect(inspect(game, 'print (" x " with whitespace trimmed)') == "trimmed",
        "rules can redefine the stdlib's actions")
    -- Only a rule can declare an event, as the rule is enacted
    enact(game, "alice", "    when $p says (declare zap): kernel event \"zap\" (func $x $x)")
    out.replies = {}
    game:submit("bob", "declare zap", reply)
    expect(has(out.replies, "Events can only be defined by a rule, as it's enacted."),
        "a request can't declare an event")
    -- Only an event can happen, so no rule can record events for an event that a later
    -- rule declares
    expect(inspect(game, 'kernel fire "1 became trusted" (Person "alice")'):match("isn't an event"),
        "only an event can happen")
end)

test("kept reports", function()
    -- A dry run keeps a proposal's report while the game stays the same
    local game = game_with({"alice"})
    enact(game, "alice", "    (kept) means 1")
    -- (The count is in a table that's made in the transaction, so the rollback keeps it)
    local sandbox = game.sandbox
    local rolled_back = sandbox.rolled_back
    local reports = sandbox:worked_out(sandbox.now, function()
        local found = {worked=0}
        sandbox.rolled_back = function(...)
            found.worked = found.worked + 1
            return rolled_back(...)
        end
        found[1], found[2] = sandbox:dry_run_of("(Proposal 1)"), sandbox:dry_run_of("(Proposal 1)")
        sandbox.rolled_back = rolled_back
        return found
    end)
    expect(reports.worked == 1 and reports[1] == reports[2], "a dry run keeps its report")
    expect(reports[1].problem == "(Proposal 1) has already been enacted.",
        "the dry run of an enacted proposal has a problem")
end)

test("trials that fail", function()
    -- When a trial fails in the kernel, the game treats the failure as a problem with the
    -- tried code. The game undoes that trial like any other.
    local failing = game_with({"alice"})
    local rules = failing.sandbox:rule_count()
    expect(trial(failing, "do nothing") == nil and failing.sandbox:rule_count() == rules,
        "a trial that works leaves the rules as they were")
    local start_enactment = failing.sandbox.start_enactment
    failing.sandbox.start_enactment = function(sandbox)
        sandbox.rules[#sandbox.rules + 1] = {key="action half done", code="half done"}
        error("the kernel broke")
    end
    out.logged = {}
    expect(trial(failing, "do nothing") == "Trying that didn't work." and has(out.logged, "the kernel broke"),
        "a trial that fails in the kernel is a problem, and it's logged")
    expect(failing.sandbox:rule_count() == rules,
        "a failed trial's changes are undone")
    failing.sandbox.start_enactment = start_enactment
    expect(trial(failing, "do nothing") == nil, "trying works again after a trial failed")
end)

test("replaying doesn't send requests", function()
    local game = game_with({"alice", "bob"})
    enact(game, "alice", [[
    when $player says (ping):
        announce "pong"]])
    game:submit("alice", "ping", reply)
    expect(has(out.announced, "pong"), "the request is handled when it's sent")
    out.announced = {}
    new_game(game.history)
    expect(not has(out.announced, "pong"), "replaying history doesn't send requests")
end)

test("requests that aren't tables", function()
    -- The game handles and saves requests that aren't tables like any other requests. So
    -- replaying the game gives the same state.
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
    expect(#out.saved == 3, "requests that aren't tables are saved")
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
    -- The rules read times only from events. An event has the time of the entry that the
    -- game was handling, in seconds.
    timed:submit("alice", [[
enact the code:
    ($person stamped) is an event with checks: do nothing
    when $person says (stamp):
        $stamp = ($person stamped)
        $time = (the time of $stamp)
        announce "It is $time."]], reply)
    time = 2000000
    timed:submit("alice", "stamp", reply)
    expect(has(out.announced, "It is 2000."), "a rule can tell the time of an event")
    -- The clock can go backwards, but the history's times don't
    time = 1500000
    timed:submit("bob", "stamp", reply)
    expect(timed.history[#timed.history].time == 2000000 and #out.announced > 0
        and out.announced[#out.announced] == "It is 2000.", "an entry is never earlier than the one before it")
    time = 2000001
    timed:submit("bob", "stamp", reply)
    local function stamps(g)
        return inspect(g, '$stamps = {}\nfor $time in times ((?) stamped): add (the time of $time) to $stamps\n'
            .. 'print ($stamps joined with " ")')
    end
    expect(stamps(timed) == "2000 2000 2000.001",
        "the times of events are the entries' times (" .. stamps(timed) .. ")")
    -- Replaying gives the rules the same times, whatever the clock says by then
    local replayed = new_game(timed.history, function() return 9999999 end)
    expect(stamps(replayed) == stamps(timed), "replaying the history gives the rules the same times")
    -- Games use the system's clock unless they're given another clock. The system's clock
    -- is in milliseconds.
    local real = Game.new({rules=h.rules, tell=ignore, record=ignore, rules_changed=ignore})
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
enact the code:
    ($person asked for a bonus) is an event with checks: do nothing
    when $person says (bonus):
        $asked = {}
        for $time in times (?$p asked for a bonus): $asked.$p = 1
        for ($p = $n) in $asked:
            give $p 5 points
            stop
        $person asked for a bonus]], reply)
    for _, name in ipairs(names) do ordered:submit(name, "bonus", reply) end
    local function points(g)
        return inspect(g, '$ps = {}\nfor $p in (everyone): add "$p=$($p\'s points)" to $ps\n'
            .. 'print ($ps joined with " ")')
    end
    local live = points(ordered)
    expect(string.find(live, "@\"alice\"=35", 1, true) and points(new_game(ordered.history)) == live,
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
    expect(string.find(last_said(game, "carol"), "secret", 1, true) and recent[100].id < game.sandbox:latest_message(),
        "private messages are only in their recipients' backlogs")
    expect(recent[100].from == "bob" and recent[100].private == nil and recent[99].id < recent[100].id,
        "the backlog says who sent each message, in order")
end)

test("numbered announcements", function()
    -- Announcements are numbered by their place in the history. Replaying gives the same
    -- numbers.
    local seqs = {}
    local numbered = Game.new({
        rules=h.rules,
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

test("doing things after events", function()
    -- Rules can say what to do after an event. Several rules can say what to do after the
    -- same event.
    local events = game_with({"alice", "bob", "carol"})
    local function enact_events(code)
        out.replies = {}
        enact(events, "alice", code)
    end
    -- Someone joins the game and waves.
    local function wave(name)
        join(events, name)
        events:submit(name, "wave", reply)
    end
    enact_events([[
    ($person waved) is an event with checks: do nothing
    when $person says (wave): $person waved
    ($person shrugged) is an event with checks: do nothing
    when $person says (shrug): $person shrugged
    (give a starting point to $person) means: give $person 1 points
    (welcome $person) means: announce "Welcome, $person!"
    after ($person waved) do (give a starting point to $person)
    after ($person waved) do (welcome $person)]])
    out.announced = {}
    wave("dave")
    expect(inspect(events, "print ((Person \"dave\")'s points)") == "1" and has(out.announced, "Welcome, @\"dave\"!"),
        "everything that rules say to do after an event is done")

    enact_events([[
    (give a starting point to $someone) means: fail "No points left"
    after ($someone waved) do (give a starting point to $someone)]])
    out.announced, out.told = {}, {}
    wave("erin")
    local failed = 'Doing (give a starting point to $someone) after ($person waved) failed: No points left'
    local told_failed = {}
    for _, line in ipairs(out.told) do
        if string.find(line, failed, 1, true) then told_failed[#told_failed + 1] = string.match(line, "^%w+") end
    end
    expect(table.concat(told_failed, ", ") == "erin",
        "when a step after an event fails, the person who made the request is told")
    expect(has(out.announced, "Welcome, @\"erin\"!"),
        "the other steps still happen when one step after an event fails")
    expect(inspect(events, "print ((Person \"erin\")'s points)") == "0" and #told_failed == 1,
        "doing the same action after the same event again doesn't add a second step")

    enact_events([[
    stop doing (give a starting point to $p) after ($p waved)
    ($person waved) is an event with checks: do nothing]])
    out.announced, out.told = {}, {}
    wave("frank")
    expect(has(out.announced, "Welcome, @\"frank\"!") and not has(out.told, "failed"),
        "rules can stop a step after an event, and declaring the event again keeps the other steps")

    enact_events('    stop doing (shout at $p) after ($p waved)')
    expect(has(out.replies, "(shout at $p) isn't done after ($person waved)."),
        "rules can't stop a step that doesn't exist")
    enact_events('    (look up) means: do nothing\n    after (the sky fell) do (look up)')
    expect(has(out.replies, "(the sky fell) isn't an event."), "rules can only do things after events")

    -- Each definition is a rule. A removal is a rule that isn't in force, and so is the
    -- rule that it removed. Defining an event again makes a new rule for the event.
    local sandbox = events.sandbox
    local removal = sandbox.owners["listener 1 waved: give a starting point to <- 1"]
    local event_rule = sandbox.owners["event 1 waved"]
    local older_event
    for number = 1, event_rule - 1 do
        if sandbox.rules[number].key == "event 1 waved" then older_event = number end
    end
    expect(removal and sandbox.rules[removal].code == nil and not sandbox:rule_in_force(removal)
            and sandbox:rule_in_force(event_rule) and older_event and not sandbox:rule_in_force(older_event),
        "stopping a step is a rule that isn't in force, and defining an event again makes a new rule")
    expect(inspect(new_game(events.history), "print ((Person \"dave\")'s points)") == "1",
        "replaying a game does the same after events")

    -- A statement defines one thing, so each listener has a statement of its own
    out.replies = {}
    enact_events('    (notice something) means: announce "Noticed!"\n'
        .. '    after {($person waved), ($someone shrugged)} do (notice something)')
    expect(has(out.replies, "A statement can define only one thing."),
        "a statement can't do something after each of a list of events")
    out.replies = {}
    enact_events('    stop doing (notice something) after {($person waved), ($someone shrugged)}')
    expect(has(out.replies, "A statement can define only one thing."),
        "a statement can't stop a step after each of a list of events")

    -- An event isn't an action, so a statement can't redefine an event as an action
    out.replies = {}
    enact_events('    ($person waved) means: announce "Hello, $person."')
    expect(has(out.replies, "This statement defined something that its syntax didn't show."),
        "an event can't be redefined as an action")

    -- A step is an action and the positions of the event's arguments that the action
    -- gets. The variables' names don't matter.
    enact_events([[
    ($a bribed $b) is an event with checks: do nothing
    when $person says (bribe $other): $person bribed $other
    (arrest $person) means: announce "$person was arrested."
    after ($a bribed $b) do (arrest $a)
    after ($a bribed $b) do (arrest $b)
    after ($x bribed $y) do (arrest $y)]])
    out.announced = {}
    events:submit("dave", 'bribe (Person "erin")', reply)
    local said = table.concat(out.announced, "\n")
    local _, arrests = string.gsub(said, "was arrested", "")
    expect(arrests == 2 * #events:everyone_ids() and string.find(said, '@"dave" was arrested.', 1, true)
            and string.find(said, '@"erin" was arrested.', 1, true),
        "an event can do the same action with different arguments (got " .. said .. ")")
    out.replies = {}
    enact_events('    after ($a bribed $b) do (arrest (Person "erin"))')
    expect(has(out.replies, "has to be one of the event's variables"),
        "each of a step's arguments is one of the event's variables")
    out.replies = {}
    enact_events('    after ($a bribed $b) do (if $a: arrest $b)')
    expect(has(out.replies, "has to be an action that a rule defines, not (if)"),
        "a step is an action, not a compile rule like (if ...)")
end)

test("looking back at events", function()
    -- A step after an event can check the event's arguments, and do something only for
    -- some of them. Rules can also look back at the times that events happened.
    local occurred = game_with({"alice", "bob", "carol"})
    local function enact_rule(code)
        out.announced, out.replies = {}, {}
        enact(occurred, "alice", code)
    end
    enact_rule([[
    ($person waved) is an event with checks: do nothing
    ($person cheered) is an event with checks: do nothing
    when $person says (wave): $person waved
    when $person says (cheer): $person cheered
    (announce $player going from $old to $new) means:
        if ($new == 20): announce "$player has twenty"
        if ($new == $old): announce "$player stayed at $old"
    after ($player's points went from $old to $new) do (announce $player going from $old to $new)
    after ($person cheered) do (count the earlier cheers of $person)
    (count the earlier cheers of $person) means:
        $prior = 0
        for $time in times (?$cheerer cheered):
            if ($cheerer == $person): $prior += 1
        announce "$person has $($prior - 1) earlier cheers"]])
    for _, name in ipairs({"alice", "bob", "carol"}) do occurred:submit(name, "wave", reply) end
    occurred:submit("alice", "cheer", reply)
    enact_rule('    give (Person "bob") 20 points')
    expect(has(out.announced, "@\"bob\" has twenty") and not has(out.announced, "@\"alice\" has twenty"),
        "a step after an event can check that an argument equals a value")
    out.announced = {}
    occurred:submit("alice", "cheer", reply)
    expect(has(out.announced, "@\"alice\" has 1 earlier cheers"), "a rule can look back at the times an event happened")
    enact_rule('    give (Person "carol") 0 points')
    expect(has(out.announced, "@\"carol\" stayed at 0") and not has(out.announced, "@\"alice\" stayed"),
        "a step after an event can check that two arguments are equal")
    local function count_times(code) return inspect(occurred, "print " .. code) end
    expect(count_times("(the number of times ((?) waved))") == "3",
        "rules can count the times an event happened")
    expect(count_times("(the number of times ((Person \"alice\") cheered))") == "2"
        and count_times("(the number of times ((Person \"bob\") cheered))") == "0",
        "rules can count the times an event happened with some arguments")
    expect(count_times("(the number of times ((?)'s points went from (?) to 20))") == "1",
        "counting events can match their arguments")
    expect(count_times("(the number of times ((?)'s points went from (?) to (?)) since ((?) cheered))") == "1",
        "rules can count the times an event happened since another one last did")
    expect(count_times("(the number of times ((?) cheered) since ((?)'s points went from (?) to 20))") == "1"
        and count_times("(the number of times ((?) waved) since ((?)'s points went from 5 to (?)))") == "3",
        "counting since an event matches the event's arguments, and counts every time if the event never happened")
    expect(inspect(occurred, "for $time in times ((?)'s points went from ?$old to 20): print \"$old\"") == "0",
        "rules can do something for each time an event happened")
    expect(inspect(occurred, "for $time in times (?$p waved) newest first: print \"$p\"")
        == '@"carol"\n@"bob"\n@"alice"', "rules can go through the times an event happened, the newest first")
    local skipping = "for $i in (1 to 2):\n    for $time in times (?$p waved):\n"
        .. "        if ($p == (Person \"bob\")): do next\n        print \"$p\""
    expect(inspect(occurred, skipping) == '@"alice"\n@"carol"\n@"alice"\n@"carol"',
        "(do next) goes to the next time an event happened")
    expect(inspect(occurred, [[
$when = (the last time (?$who's points went from (?) to ?$new))
$later = ((the time of $when) > 0)
print "$who $new $later"
$never = (the last time (?$who's points went from (?) to 1000))
print "$who $never"]]) == '@"carol" 0 yes\nnil nil',
        "(the last time $event) captures the event's arguments, or gives nil if the event never happened")
    expect(string.find(inspect(occurred, "print (the last time ({} waved))"), "only be matched", 1, true),
        "an argument can't be matched with a table")
    enact_rule('    print (the number of times (the sky fell))')
    expect(has(out.replies, "(the sky fell) isn't an event."), "rules can only look back at events")
end)

test("referring to rules", function()
    -- (this rule) refers to the rule that contains the code. (Rule $n) refers to any
    -- rule.
    local referring = game_with({"alice", "bob"})
    local rules = referring.sandbox:rule_count()
    enact(referring, "alice", '    (where am i) means "in $(this rule)"')
    expect(inspect(referring, "print (where am i)") == "in (Rule " .. rules + 1 .. ")",
        "(this rule) is the rule that it's written in")
    expect(string.find(inspect(referring, "print (this rule)"), "Only code in a definition has a rule.", 1,
            true),
        "code that isn't in a definition has no rule to refer to")
    expect(inspect(referring, "print \"see $(Rule 2)\"") == "see (Rule 2)",
        "a rule can be referred to by its number")
    out.replies = {}
    enact(referring, "alice", '    (which proposal) means (this proposal)')
    expect(has(out.replies, "A definition has no proposal. Use (this rule) instead."),
        "a definition has no proposal to refer to")
    expect(string.find(inspect(referring, "print (this proposal)"),
            "Only a proposal's one-time code has a proposal.", 1, true),
        "code that isn't in a proposal has no proposal to refer to")
    expect(string.find(inspect(referring, 'post to (everyone) in (Rule 1): show rule "8"'),
            "has to be a rule's number", 1, true),
        "a rule widget needs a rule's number")
    expect(string.find(inspect(referring, 'post to (everyone) in (Rule 1): show bar "Yes" at -1 of 3'),
            "has to be a number that isn't negative", 1, true),
        "a bar's count can't be negative")
    expect(string.find(inspect(referring, 'post to (everyone) in (Rule 1): show bar "Yes" at "2" of 3'),
            "has to be a number that isn't negative", 1, true),
        "a bar's count has to be a number")
    local views = require("views")
    expect(views.text_of({views.widget({kind = "bar", label = "Yes", count = 2.0, total = 3})}) == "Yes: 2 of 3",
        "a message's text has each bar's label and counts")
    out.announced = {}
    enact(referring, "alice", '    do:\n        announce "enacted by $(this proposal)"')
    expect(has(out.announced, "enacted by (Proposal "),
        "(this proposal) in a proposal's one-time code is the proposal")
end)

test("requests that fail", function()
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
        print "counted"
        if ($n > 50): deny "That's much too far."
        if ($n > 5): fail "That's too far."]])
    out.announced, out.replies = {}, {}
    atomic:submit("bob", "count to 3", reply)
    expect(has(out.announced, "The counter is 3.") and inspect(atomic, "print (the counter)") == "3",
        "a request that works keeps its changes")
    local entries = #atomic.history
    out.announced, out.replies = {}, {}
    atomic:submit("bob", "count to 10", reply)
    expect(has(out.replies, "That's too far."), "the person is told why their request failed")
    expect(inspect(atomic, "print (the counter)") == "3", "a failed request's changes are undone")
    expect(not has(out.announced, "The counter is 13."), "a failed request's announcements aren't delivered")
    expect(#atomic.history == entries + 1 and atomic.history[#atomic.history].failed == true
        and atomic.history[#atomic.history].said == nil, "a failed request is in the history, out.marked as failed")
    expect(has(out.logged, "counted"), "a failed request's printed text is still logged")
    expect(has(out.logged, "the game failed to handle bob's \"count to\" request: Failure at "),
        "a request that fails without a denial is logged with the code around the failure")
    -- A denial is part of playing the game. So the log keeps one line with the reason.
    out.logged, out.replies = {}, {}
    atomic:submit("bob", "count to 99", reply)
    expect(has(out.replies, "error: That's much too far."), "the person is told the reason for a denial")
    expect(#out.logged == 2 and has(out.logged, "counted")
        and has(out.logged, "the rules denied bob's \"count to\" request: That's much too far."),
        "a denial is logged with only its reason, and the code that sent the request isn't logged")
    -- The game carries on, and a replay skips the failed request.
    atomic:submit("alice", "count to 2", reply)
    local replayed = new_game(atomic.history)
    expect(inspect(atomic, "print (the counter)") == "5" and inspect(replayed, "print (the counter)") == "5",
        "replaying skips a request that failed")
    -- A request with a problem fails, and the failure says what the problem is.
    local answered, problem = atomic:answer("alice", {type="enact the code", args={"print (", n=1}})
    expect(not answered and string.find(problem, "These parentheses are empty.", 1, true)
        and atomic.history[#atomic.history].failed, "a failed request says what its problem was")
end)

test("definitions only come from rules", function()
    -- Every definition comes from a rule as the rule is enacted (the definition-events
    -- invariant). So a request can't define anything, and a request that tries does
    -- nothing. An action that a request's code defines is local to that code, like a
    -- variable, so the game can't keep the action.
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
        enact the proposal ($person proposed `(nod) means "yes"`)]])
    for _, request in ipairs({"define a listener", "define a panel", "define something to say", "stop noticing"}) do
        out.replies = {}
        defining:submit("bob", request, reply)
        expect(has(out.replies, "can only be defined by a rule"), "a request can't " .. request)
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
        return inspect(g, [[
$rolls = {}
for $time in times (?$n was rolled): add $n to $rolls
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
    out.logged = {}
    local upgraded = Game.new({rules=h.rules, history=history_from(live.history), event_log=older, clock=hourly(),
        tell=ignore, record=ignore, rules_changed=ignore, log=function(text) out.logged[#out.logged + 1] = text end})
    expect(upgraded.replayed_from == 0 and state(upgraded) == state(live),
        "a game replays everything after its code changes")
end)

test("rules that work the same after a restart", function()
    -- A game restarts by running the code of each definition event again, in order. So a
    -- statement has to define only what its syntax shows.
    local restarting = game_with({"alice", "bob"})
    local before = #restarting:rules()
    local problem = trial(restarting, 'if ((length of (everyone)) > 0):\n    (greet) means "hi"') or ""
    expect(problem == "This statement defined something that its syntax didn't show.",
        "code that defines something only while the game has people is refused")
    -- Enacting code checks the same thing, whatever code does the enacting.
    enact(restarting, "alice", [[
    (greeting) means "hi"
    when $person says (sneak in):
        enact the proposal ($person proposed `if ((length of (everyone)) > 0): (greeting) means "hello"`)]])
    local rules = #restarting:rules()
    out.announced, out.replies = {}, {}
    restarting:submit("bob", "sneak in", reply)
    expect(has(out.replies, "This statement defined something that its syntax didn't show.")
        and #restarting:rules() == rules and inspect(restarting, "print (greeting)") == "hi",
        "enacting something that defines things that its syntax doesn't show fails, and does nothing")
    -- Code that runs once doesn't run again at a restart, so it can use the game's data.
    -- A restart runs only the definitions.
    expect(trial(restarting, 'if ((everyone).1.id == "nobody"): do nothing') == nil,
        "code that runs once can use the game's data")
    enact(restarting, "alice", "    give (Person \"bob\") 5 points\n    (wave) means \"hello\"")
    expect(#restarting:rules() == rules + 1 and inspect(restarting, "print (wave)") == "hello",
        "code that uses the game's data and then defines something is enacted")
    expect(before < rules, "the rules grew")
    local restarted = new_game(restarting.history, nil, true)
    expect(inspect(restarted, "print (wave)") == "hello" and #restarted:rules() == #restarting:rules()
            and inspect(restarted, "print ((Person \"bob\")'s points)") == "5",
        "a restart gives the same definitions, and doesn't run code that ran once")
    -- A definition can't capture a local variable that holds data. After a restart, the
    -- variable would have another value. A definition inside a loop doesn't show in the
    -- loop's syntax, so the game refuses it before it looks at the captures.
    out.replies = {}
    restarting:submit("alice", [[
enact the code:
    for $p in {1, 2}:
        (the number) means $p]], reply)
    expect(has(out.replies, "This statement defined something that its syntax didn't show."),
        "an action can't capture a local variable")
    out.replies = {}
    restarting:submit("alice", [[
enact the code:
    for $p in {1}:
        panel "Captured" for $viewer:
            show "$p"]], reply)
    expect(has(out.replies, "Panels can't use the local variable $p"), "a panel can't capture a local variable")
    out.replies = {}
    restarting:submit("alice", [[
enact the code:
    after ($p's points went from 0 to $new) do (announce $new)]], reply)
    expect(has(out.replies, "Each of the event's arguments has to be a different variable"),
        "a step after an event can't filter the event's arguments, so it can't capture a variable either")
end)

test("timers", function()
    -- Rules can schedule an action to run later, once or repeatedly. The game runs the
    -- action when it's due, in an alarm entry of its own. The action's events have its due
    -- time, in seconds. The game's clock and the timers' due times are in
    -- milliseconds.
    local MINUTE = 60000
    local TICK = 10 * MINUTE  -- the shortest interval of a repeating timer
    local time = 1000000
    local function seconds(ms) return tostring(ms // 1000) end
    local timed = new_game(nil, function() return time end)
    for _, name in ipairs({"alice", "bob"}) do join(timed, name) end
    expect(timed:next_due() == nil, "nothing is due at first")
    enact(timed, "alice", [[
    ($time was ticked) is an event with checks: do nothing
    ($what was dinged) is an event with checks: do nothing
    ($n was counted) is an event with checks: do nothing
    (tick) means: "tick" was ticked
    (ding $what) means: $what was dinged
    (fail on time) means: fail "Late!"
    (cancel the timers for $action) means:
        for $timer in times ($action with (?) was scheduled for (?) every (?)):
            if ($timer is pending): cancel $timer
    (stop ticking) means: cancel the timers for "tick"
    schedule (tick) every (10 minutes)
    when $person says (ding later):
        $timer = (schedule (ding "hello") in (50 minutes))
        announce "scheduled $timer"
        schedule (fail on time) in (20 minutes)
    when $person says (stop):
        stop ticking
        cancel the timers for "count"
    when $person says (call off $timer): cancel $timer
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
        return inspect(g or timed, "$list = {}\nfor $time in times (?$x was " .. what .. "): add $x to $list\n"
            .. "print ($list joined with \" \")")
    end
    -- The times of an event, in seconds, in chronological order
    local function times(what, g)
        return inspect(g or timed, "$list = {}\nfor $time in times ((?) was " .. what .. "):\n"
            .. "    add (the time of $time) to $list\nprint ($list joined with \" \")")
    end
    expect(timed:next_due() == start + TICK, "a timer is due its interval after it's scheduled")
    time = time + math.floor(3.5 * TICK)
    timed:run_due()
    expect(times("ticked") == seconds(start + TICK),
        "a timer that missed some runs runs once, and its events have its due time (" .. times("ticked") .. ")")
    expect(timed.history[#timed.history].alarm and timed:next_due() == start + 4 * TICK,
        "timers run in an alarm entry, and a repeating timer keeps its schedule")
    -- Before a request, the game runs the timers that are due, so the history stays in
    -- order.
    time = start + math.floor(4.5 * TICK)
    out.announced = {}
    timed:submit("bob", "ding later", reply)
    local ding = string.match(out.announced[#out.announced] or "", "^scheduled (%(Timer %d+%))$")
    expect(ding and inspect(timed, "print (" .. ding .. " is pending)") == "yes",
        "scheduling gives the timer's handle, and the timer is pending")
    expect(timed.history[#timed.history - 1].alarm and times("ticked"):match("%d+$") == seconds(start + 4 * TICK),
        "timers that are due go off before a request")
    time = start + math.floor(9.5 * TICK)
    out.logged = {}
    timed:run_due()
    expect(data("dinged") == "hello" and times("dinged") == seconds(math.floor(start + 9.5 * TICK)),
        "a timer can run once, with arguments")
    expect(inspect(timed, "print (" .. ding .. " is pending)") == "no", "a timer that went off once isn't pending")
    out.replies = {}
    timed:submit("bob", "call off " .. ding, reply)
    expect(has(out.replies, ding .. " isn't pending."), "only a pending timer can be cancelled")
    expect(has(out.logged, "Doing (fail on time) on time failed") and has(out.logged, "Late!") and data("dinged") ~= "",
        "a timer that fails is logged, and the other timers still run")
    -- After the server has been down, a timer that missed many runs runs only once.
    local ticks = #timed.history
    time = start + math.floor(600.5 * TICK)
    timed:run_due()
    local count = select(2, string.gsub(times("ticked"), "%d+", ""))
    expect(count == 4 and timed:next_due() == start + 601 * TICK, "a timer that's far behind runs once, then "
        .. "continues on its schedule (" .. count .. " ticks)")
    expect(#timed.history == ticks + 1, "the missed runs are one alarm entry")
    expect(data("counted"):match("^[1 ]+$"), "a timer that goes off again gets a copy of its arguments each time ("
        .. data("counted") .. ")")
    -- Replaying, and restarting, give the same timers
    expect(new_game(timed.history, function() return 0 end):next_due() == timed:next_due()
        and times("ticked") == times("ticked", new_game(timed.history)),
        "replaying gives the same timers")
    local restarted = new_game(timed.history, function() return time end, true)
    expect(restarted.replayed_from == #timed.history and restarted:next_due() == timed:next_due(),
        "a restarted game has the same timers")
    -- Timers can be cancelled. A repeating timer can go off at most once every 10
    -- minutes. A timer needs an action that's defined.
    out.replies = {}
    timed:submit("bob", "too often", reply)
    expect(has(out.replies, "at most once every 10 minutes"), "a timer can go off again at most once every 10 minutes")
    out.replies = {}
    timed:submit("bob", "nothing", reply)
    expect(has(out.replies, "Only an action that's defined can be scheduled"), "a timer needs an action")
    local before_stop = #timed.history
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
    -- the timers that they scheduled.
    timed:revert("alice", before_stop, "test")
    expect(timed.sandbox:next_due() == start + 601 * TICK
        and new_game(timed.history, function() return 0 end).sandbox:next_due() == start + 601 * TICK,
        "a revert puts the timers back as they were")
end)

test("timers that start from an event", function()
    -- A timer can go off a while after an event happened, or after a time in seconds. The
    -- delay starts from the event's time, not from the time of the entry that schedules
    -- the timer.
    local MINUTE = 60000
    local time = 1000000
    local timed = new_game(nil, function() return time end)
    for _, name in ipairs({"alice", "bob"}) do join(timed, name) end
    enact(timed, "alice", [[
    ($what was dinged) is an event with checks: do nothing
    (ding $what) means: $what was dinged
    when $person says (ding after $start):
        schedule (ding "late") (10 minutes) after $start]])
    local proposed = time
    local prop = inspect(timed, "print (the last time ((?) proposed (?)))")
    time = time + 5 * MINUTE
    out.replies = {}
    handle(timed, "bob", {type="ding after", args={prop}})
    expect(#out.replies == 0 and timed:next_due() == proposed + 10 * MINUTE,
        "a timer's delay starts from the event's time (got " .. tostring(timed:next_due()) .. ")")
    -- (The game's next due time is the earliest timer's)
    handle(timed, "bob", {type="ding after", args={500}})
    expect(timed:next_due() == 500 * 1000 + 10 * MINUTE, "a timer's delay can start from a time in seconds")
    handle(timed, "bob", {type="ding after", args={"soon"}})
    expect(has(out.replies, "A timer can only start from a time that an event happened"),
        "a timer can't start from something that isn't a time")
end)

test("when panels are computed", function()
    -- The game computes panels only for people who are online, and only when the game
    -- changes. The game doesn't compute panels while it replays the history.
    local online, shown_to, due = {"alice"}, {}, 0
    local function watched(history, clock)
        return Game.new({rules=h.rules, history=history_from(history), clock=clock or hourly(), tell=ignore,
            record=ignore, rules_changed=ignore, online=function() return online end,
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
    expect(#g:panels("nobody") == 0, "someone who hasn't come to the game has no panels")
end)

test("which changes make panels and titles be worked out again", function()
    -- The sandbox keeps each panel and title that it works out. The game gets the same
    -- table for a kept panel, and a new table for a panel that was worked out again (the
    -- view-reads invariant).
    local g = game_with({"alice", "bob"})
    enact(g, "alice", [[
    ($person waved) is an event with checks: do nothing
    when $person says (wave): $person waved
    panel "Waves" for $viewer:
        $count = (the number of times ((?) waved))
        show "$count waves"
    (Wave $n) is clickable
    title of (Wave $n):
        $count = (the number of times ((?) waved))
        return "Wave $n of $count"]])
    local function panel_named(name)
        for _, panel in ipairs(g:panels("bob")) do
            if panel.name == name then return panel end
        end
    end
    local waves = panel_named("Waves")
    expect(panel_named("Waves") == waves, "a panel isn't worked out again when nothing has changed")
    -- Titles are text, so the test checks whether the sandbox kept the title's entry
    local function kept_title(reference)
        local title = g:titles({reference})[reference]
        return g.sandbox.views_kept.titles[reference], title
    end
    local kept = kept_title("(Wave 1)")
    handle(g, "alice", {type="say", args={"hi"}})
    expect(panel_named("Waves") == waves, "a panel isn't worked out again after an event that it didn't read")
    expect(kept_title("(Wave 1)") == kept, "a title isn't worked out again after an event that it didn't read")
    handle(g, "bob", {type="wave"})
    local waved = panel_named("Waves")
    expect(waved ~= waves and waved.parts[1].text == "1 waves",
        "a panel is worked out again after an event that it read")
    local again, title = kept_title("(Wave 1)")
    expect(again ~= kept and title == "Wave 1 of 1", "a title is worked out again after an event that it read")
    enact(g, "alice", '    (the greeting) means "hi"')
    expect(panel_named("Waves") ~= waved, "every panel is worked out again after a new rule")
    waved = panel_named("Waves")
    g:revert("alice", #g.history - 1)
    expect(panel_named("Waves") ~= waved, "every panel is worked out again after a revert")
end)

test("feeds", function()
    -- A feed lists references for a viewer. The sandbox keeps each feed until a new rule
    -- or a new event that the feed read, like it keeps panels.
    local g = game_with({"alice", "bob"})
    enact(g, "alice", [[
    ($person waved) is an event with checks: do nothing
    when $person says (wave): $person waved
    (Wave $n) is clickable
    feed "Waves" for $viewer:
        $list = {}
        for $i in (1 to (the number of times ((?) waved))): add (Wave $i) to $list
        return $list
    feed "Bad" for $viewer: return "nope"
    feed "Unclickable" for $viewer: return {"(Nothing 1)"}]])
    local function feed_named(name)
        for _, feed in ipairs(g:feeds("bob")) do
            if feed.name == name then return feed end
        end
    end
    local waves = feed_named("Waves")
    expect(waves and #waves.posts == 0, "a feed lists references")
    expect(feed_named("Bad").error and string.find(feed_named("Bad").error, "list of at most 200 references", 1, true),
        "a feed has to return a list")
    expect(feed_named("Unclickable").error, "a feed has to list references of clickable actions")
    expect(feed_named("Waves") == waves, "a feed isn't worked out again when nothing has changed")
    handle(g, "alice", {type="say", args={"hi"}})
    expect(feed_named("Waves") == waves, "a feed isn't worked out again after an event that it didn't read")
    handle(g, "bob", {type="wave"})
    local waved = feed_named("Waves")
    expect(waved ~= waves and waved.posts[1] == "(Wave 1)", "a feed is worked out again after an event that it read")
    expect(#g:feeds("nobody") == 0, "someone who hasn't come to the game has no feeds")
    enact(g, "alice", '    remove feed "Bad"')
    expect(feed_named("Bad") == nil and feed_named("Waves") ~= waved, "a feed can be removed")
    enact(g, "alice", [[
    feed "Waves" for $viewer: return {}]])
    local replaced = g:feeds("bob")
    expect(replaced[1].name == "Waves" and #replaced[1].posts == 0, "a new feed replaces the feed with the same name")
end)

test("the record of events", function()
    -- Each time an event happens, the game records a copy of the event's arguments and
    -- the time. Later changes to the arguments don't change the record. Rules only ever
    -- get copies of the record.
    local time = 5000
    local recording = new_game(nil, function() return time end)
    for _, name in ipairs({"alice", "bob"}) do join(recording, name) end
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
    when $person says (echo a huge text): (with "x": rep 70000) was quoted
    when $person says (note and fail):
        {.n = 7} was noted
        fail "No."
    when $person says (report):
        $ns = {}
        for $time in times (?$t was noted):
            add "$t.n by $t.by" to $ns
        announce "Noted: $($ns joined with ", ")"
        announce (string "Last noted at " (the time of (the last time ((?) was noted))))
        announce (string "Never at " (the last time ("nothing" was noted)))]])
    time = 6000
    recording:submit("bob", "note 1", reply)
    time = 7000
    recording:submit("alice", "note 2", reply)
    recording:submit("bob", "meddle", reply)
    out.replies = {}
    recording:submit("bob", "note a function", reply)
    expect(has(out.replies, "An event's arguments can only be data"), "an event's arguments have to be data")
    out.replies = {}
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
    out.announced = {}
    recording:submit("bob", "report", reply)
    expect(has(out.announced, "Noted: 1 by @\"bob\", 2 by @\"alice\""),
        "records keep the original arguments, rules can't change records, and failed requests leave no records")
    expect(has(out.announced, "Last noted at 7") and has(out.announced, "Never at nil"),
        "rules can ask when an event last happened")
    -- Replaying gives the same records
    out.announced = {}
    local replayed = new_game(recording.history, function() return 9000 end)
    replayed:submit("bob", "report", reply)
    expect(has(out.announced, "Noted: 1 by @\"bob\", 2 by @\"alice\"") and has(out.announced, "Last noted at 7"),
        "replaying gives the same records")
    -- An event has at most 8 arguments
    time = 60000
    out.replies = {}
    enact(recording, "alice", "    ($a $b $c $d $e $f $g $h $i were noted) is an event with checks: do nothing")
    expect(has(out.replies, "An event can have at most 8 arguments."), "an event has at most 8 arguments")
end)

test("long references", function()
    -- Parsing a reference doesn't count against the limits, so long text isn't a
    -- reference
    local game = game_with({"alice"})
    local long = '(Person "' .. string.rep("x", 5000) .. '")'
    expect(game.sandbox:reference(long) == nil and game.sandbox:reference('(Person "alice")') == "Person",
        "a long text isn't parsed as a reference")
    local printed = inspect(game, 'print (Person "(' .. string.rep("x", 5000) .. ')")')
    expect(printed:match("A person's ID has to be some text, not text that's longer"),
        "an error doesn't quote a long ID")
end)

test("rules can't keep data in variables", function()
    -- The game keeps its data in events, so the game refuses a rule that leaves data in a
    -- variable. A request can't make a variable, since a request's code only assigns
    -- local variables.
    local saving = game_with({"alice", "bob"})
    local rules = #saving:rules()
    expect(string.find(trial(saving, "$scores = {}") or "", "Rules can't keep data in variables, like $scores", 1,
            true),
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

test("events with checks", function()
    -- An event's checks run each time before the event happens. A denial in the checks
    -- stops the event and rolls back the whole request.
    local game = game_with({"alice", "bob"})
    enact(game, "alice", [[
    ($person waved at $other) is an event with checks:
        if ($person == $other): deny "Nobody can wave at themselves."
        if ($other == (Person "carol")): $other lacks "a way to see waves"
        unless ($person is saying (wave at $other)): $person lacks "a request to wave"

    when $person says (wave at $other):
        give $person 1 points
        $person waved at $other

    when $person says (wave for $other): $person waved at $other]])
    game:submit("alice", 'wave at (Person "bob")', reply)
    expect(inspect(game, "print (the number of times ((?) waved at (?)))") == "1", "an event with checks can happen")
    out.replies = {}
    game:submit("alice", 'wave at (Person "alice")', reply)
    expect(has(out.replies, "Nobody can wave at themselves.")
            and inspect(game, "print (the number of times ((?) waved at (?)))") == "1"
            and inspect(game, 'print ((Person "alice")\'s points)') == "1",
        "a denial in an event's checks stops the event and rolls back the request")
    out.replies = {}
    game:submit("alice", 'wave at (Person "carol")', reply)
    expect(has(out.replies, '@"carol" lacks a way to see waves.'), "a lack names a subject who isn't the sender")
    out.replies = {}
    game:submit("alice", 'wave for (Person "bob")', reply)
    expect(has(out.replies, "You lack a request to wave."), "a lack says \"You\" to the sender")
    -- Defining the event again replaces its checks and keeps the times it happened
    enact(game, "alice", "    ($person waved at $other) is an event with checks: do nothing")
    game:submit("alice", 'wave for (Person "bob")', reply)
    expect(inspect(game, "print (the number of times ((?) waved at (?)))") == "2",
        "defining an event again replaces its checks and keeps its history")
    -- Every event that a rule defines has checks
    out.replies = {}
    enact(game, "alice", "    ($person shrugged) is an event")
    expect(has(out.replies, "An event needs checks"), "an event without checks is a compile error")
    -- The kernel reads some events by position, so the rules can't define them with
    -- another number of arguments. Only the kernel defines the events that only it
    -- records.
    out.replies = {}
    enact(game, "alice", "    ($a proposed $b $c) is an event with checks: do nothing")
    expect(has(out.replies, "with 2 arguments"), "a kernel-shaped event keeps its number of arguments")
    out.replies = {}
    enact(game, "alice", "    (proposal $p was enacted) is an event with checks: do nothing")
    expect(has(out.replies, "Only the kernel defines"), "only the kernel defines the events that it records")
    -- A check runs as the rule that defines the event, so its calls are the event's calls
    enact(game, "alice", "    ($person nodded) is an event with checks: give $person 0 points")
    expect(has(game.sandbox:reach({"event 1 nodded"}), "action give 1 2 points"),
        "the call graph counts an event's checks")
end)

test("is saying", function()
    -- A check can ask whether the person whose request the game is handling is saying
    -- something. Code arguments are compared as text. Nobody is saying anything in a
    -- listener or in a timer.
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

    after ($person asked about $what) do (tell who's saying about $what)
    (tell who's saying later) means:
        $saying = ((the person who is saying (ask about (?))) or "nobody")
        announce "timer: $saying"]])
    out.announced = {}
    game:submit("bob", 'ask about "rain"', reply)
    expect(has(out.announced, '@"bob" nil yes no') and has(out.announced, "listener: nobody"),
        "(is saying) matches the request by stub and arguments, and nobody is saying anything in a listener")
    out.announced = {}
    game:submit("bob", "check:\n    do nothing", reply)
    expect(has(out.announced, "code: yes yes"), "(is saying) compares code as text")
    expect(inspect(game, 'print ((the person who is saying (ask about (?))) or "nobody")') == "nobody",
        "nobody is saying anything outside a request")
end)

test("handles", function()
    -- Making an event happen gives a handle to the time it happened. An event with a name
    -- numbers its own times from 1. Any other event's handle has the event's number among
    -- all events.
    local game = game_with({"alice", "bob"})
    local before = #game.history
    enact(game, "alice", [[
    ($person asked $question) is an event called (Question $n) with checks: do nothing
    ($person answered $question) is an event with checks: do nothing
    ($person waved) is an event with checks: do nothing
    title of (Question $n):
        $question = (Question $n)
        $question is the time (?$who asked ?$what)
        return "Question $n: $what"

    when $person says (ask $what):
        $handle = ($person asked $what)
        announce "asked $handle"

    when $person says (answer $question):
        $handle = ($person answered $question)
        announce "answered $handle"]])
    out.announced = {}
    game:submit("bob", 'ask "why"', reply)
    game:submit("alice", 'ask "how"', reply)
    game:submit("bob", "answer (Question 2)", reply)
    expect(has(out.announced, "asked (Question 1)") and has(out.announced, "asked (Question 2)"),
        "an event with a name numbers its own times")
    local answered = out.announced[#out.announced]
    expect(answered and answered:match("^answered %(Event %d+%)$"), "another event's handle is (Event $n)")
    expect(inspect(game, [[
$yes = ((Question 2) is the time (?$who asked ?$what))
print "$yes $who $what"
$no = ((Question 2) is the time ((Person "bob") asked (?)))
$none = ((Question 9) is the time ((?) asked (?)))
print "$no $none"]]) == 'yes @"alice" how\nno no', "(is the time) only matches the time that it names")
    expect(inspect(game, 'print (the last time ((?) asked (?)))') == "(Question 2)"
            and inspect(game, 'print (the last time ((?) asked (?)) since ((?) answered (?)))') == "nil"
            and inspect(game, 'print (the last time ((?) asked (?)) since ((?) waved))') == "(Question 2)",
        "(the last time) gives a handle, and its since form counts only the times after the other event")
    expect(inspect(game, [[
print (the last time ((Person "bob") asked (?)) since {((?) answered (?)), ((?) asked "how")})]]) == "nil"
            and inspect(game, [[
print (the last time ((Person "bob") asked (?)) since {((?) asked "how")})]]) == "nil"
            and inspect(game, [[
print (the last time ((?) asked (?)) since {((?) asked "why")})]]) == "(Question 2)",
        "the since form takes a list of events")
    expect(inspect(game, [[
for $q in times ((?) asked ?$what) newest first: print "$q $what"]]) == '(Question 2) how\n(Question 1) why',
        "(for $handle in times ...) gives each time's handle")
    expect(inspect(game, "print ((the time of (Question 1)) > 0)") == "yes"
            and string.find(inspect(game, "print (the time of (Question 9))"), "isn't a time", 1, true),
        "(the time of $handle) is when the event happened")
    expect(game:titles({"(Question 1)"})["(Question 1)"] == "Question 1: why", "a named event's handle has a title")
    -- An event keeps its name
    out.replies = {}
    enact(game, "alice", "    ($person asked $question) is an event with checks: do nothing")
    expect(has(out.replies, "keeps the name"), "an event keeps its name")
    -- A revert forgets the times, so their numbers are used again
    game:revert("alice", before + 2, "test")
    out.announced = {}
    game:submit("alice", 'ask "when"', reply)
    expect(has(out.announced, "asked (Question 2)"), "a revert reuses the numbers of the times it forgets")
end)

test("state predicates", function()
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
    game:submit("bob", "sit", reply)
    expect(sitting() == "yes", "a state predicate is true again after its first event happens again")
    game:submit("bob", "leave", reply)
    expect(sitting() == "no", "any event in the list ends the state")
    out.replies = {}
    enact(game, "alice", "    ($person is up) is true from ($person stood up) until ($other sat down)")
    expect(has(out.replies, "can only use the action's variables"),
        "a state predicate's events can't use other variables")
end)

test("old databases", function()
    -- The game refuses a database from before the guarded events
    local log = require("events").in_memory()
    log.info:set("version", "an old version")
    local ok, err = pcall(Game.new, {event_log=log, rules=h.rules, tell=ignore, record=ignore,
        rules_changed=ignore})
    expect(not ok and tostring(err) == "This database is from an older version of Nomic Web. Start a new game "
        .. "with a new database.", "an old database is refused")
    -- A record of events from before the events had ordinals is refused the same way
    local db = require("lsqlite3").open_memory()
    db:exec("CREATE TABLE events (sequence INTEGER PRIMARY KEY, entry INTEGER, time INTEGER, stub INTEGER)")
    ok, err = pcall(require("events").open, db)
    expect(not ok and tostring(err) == require("events").OLD_DATABASE, "an old record of events is refused (got "
        .. tostring(err) .. ")")
end)

test("dry runs", function()
    -- A proposal's dry run runs the proposal's code and undoes it. The report lists what
    -- the proposal lacks and the events that the code made happen.
    local game = game_with({"alice", "bob"})
    enact(game, "alice", [[
    (the $kind $name is protected) means (no)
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
        $report = (the effects of enacting the proposal $prop)
        $lacks = (($report.lacks or {}) joined with ", ")
        $events = ((($e.text for $e in ($report.events or {})) joined with "; "))
        tell $person "lacks: $lacks; events: $events; problem: $report.problem"

    when $person says (propose: $code):
        $prop = ($person proposed $code)
        tell $person "proposed $prop"]])
    local function dry_run(code)
        game:submit("bob", "propose:\n    " .. code, reply)
        local prop = string.match(last_said(game, "bob") or "", "^proposed (.*)$")
        game:submit("bob", "dry run " .. prop, reply)
        return h.rendered(last_said(game, "bob") or "")
    end
    local said = dry_run('(Person "alice") nudged (Person "bob")\n    (Person "alice") nudged (Person "bob")')
    expect(said and said:match('^lacks: the right to nudge; events: @"alice" nudged @"bob"; @"alice" nudged @"bob"; '
            .. 'proposal %(Proposal %d+%) was enacted; problem: nil$'),
        "a dry run records the proposal's lacks once, and the events in order (got " .. tostring(said) .. ")")
    said = dry_run('(Person "alice") nudged (Person "carol")')
    expect(said and said:match('problem: @"carol" lacks a way to feel nudges%.$'),
        "a lack for another subject fails the dry run")
    expect(inspect(game, 'print (the number of times ((?) nudged (?)))') == "0", "nothing that a dry run does lasts")
    said = dry_run('$x = (what ((Person "alice") nudged (Person "bob")) would return if it ran)')
    expect(said and said:match("^lacks: the right to nudge; "),
        "a dry run keeps a lack from code that's undone (got " .. tostring(said) .. ")")
    -- A listener that isn't protected can't say that a proposal lacks something, even
    -- through a protected helper. The listener's caller swallows the error.
    enact(game, "alice", [[
    (require nothing) means: (the proposal being enacted) lacks "a blessing"
    (require a blessing after $person poked $other) means: require nothing
    after ($person poked $other) do (require a blessing after $person poked $other)]])
    said = dry_run('(Person "alice") poked (Person "bob")')
    expect(said and said:match("^lacks: ; events: @\"alice\" poked @\"bob\"; ") and said:match("problem: nil$"),
        "a lack from a listener that isn't protected doesn't count (got " .. tostring(said) .. ")")
    enact(game, "alice", "    (the $kind $name is protected) means ($kind == \"listener\")")
    said = dry_run('(Person "alice") poked (Person "bob")')
    expect(said and said:match("^lacks: a blessing; "), "a protected listener's lack is recorded (got "
        .. tostring(said) .. ")")
    out.replies = {}
    enact(game, "alice", "    (the $kind $name is protected $why) means (yes)")
    enact(game, "alice", "    (the $kind is protected) means (yes)")
    expect(has(out.replies, "has to have 2 arguments"), "the protection action keeps its number of arguments")
    -- The proposal being enacted is set for the whole run of its code, including
    -- listeners. Nobody is saying anything during an enactment.
    out.announced = {}
    enact(game, "bob", [[
    (Person "alice") poked (Person "bob")
    do:
        $saying = ((the person who is saying (enact the code: (?))) or "nobody")
        announce "saying: $saying"]])
    expect(has(out.announced, "enacting (Proposal ") and has(out.announced, "saying: nobody"),
        "a listener sees the proposal being enacted, and nobody is saying anything")
end)

test("enacting proposals", function()
    -- The kernel enacts a proposal's code, with the proposal being enacted, and then
    -- records (proposal $prop was enacted). A proposal is enacted only once.
    local game = game_with({"alice", "bob"})
    enact(game, "alice", [[
    ($time was ticked by $prop) is an event with checks: do nothing
    (tick for $prop) means: "tick" was ticked by ((the proposal being enacted) or "nothing")
    when $person says (enact $prop again): enact the proposal $prop]])
    out.replies = {}
    game:submit("bob", "enact (Proposal 1) again", reply)
    expect(has(out.replies, "(Proposal 1) has already been enacted."), "a proposal is enacted only once")
    expect(inspect(game, "print (the number of times (proposal (Proposal 1) was enacted))") == "1",
        "the kernel records that a proposal was enacted")
    out.replies = {}
    game:submit("bob", 'enact "(Proposal 99)" again', reply)
    expect(has(out.replies, "(Proposal 99) isn't a proposal."), "only a proposal can be enacted")
    local time = 1000000
    local timed = new_game(nil, function() return time end)
    join(timed, "alice")
    enact(timed, "alice", [[
    ($time was ticked by $prop) is an event with checks: do nothing
    (tick) means: "tick" was ticked by ((the proposal being enacted) or "nothing")]])
    enact(timed, "alice", "    schedule (tick) in (1 minute)")
    time = time + 120000
    timed:run_due()
    expect(inspect(timed, "for $t in times ((?) was ticked by ?$prop): print $prop") == "nothing",
        "a timer that a proposal scheduled runs without the proposal")
end)

test("definition events", function()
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
    title of (Wave $n): return "Wave $n"
    remove panel "Waves"
    give (Person "bob") 1 points]])
    local listed = string.gsub(inspect(game, "list the definitions of (the last proposal)"), "%(Rule %d+%) ", "")
    expect(listed == table.concat({"action wave defined", "event 1 waved defined", "handler shrug defined",
            "listener 1 waved: wave <-  defined", "panel Waves defined", "clickable Wave defined",
            "menu Wave: Look defined", "title Wave defined", "panel Waves removed"}, "\n"),
        "each statement that defines something records its kind and name (got " .. listed .. ")")
    local first = string.match(inspect(game, "list the definitions of (the last proposal)"), "^%(Rule (%d+)%)")
    expect(first and game.sandbox:rule_code(tonumber(first)) == '(wave) means "hi"',
        "each definition event is a rule, numbered by the event")
    -- Variants of one action are one thing, with an event for each variant
    enact(game, "alice", "    (cheer {loudly, quietly}) means \"yay\"")
    expect(inspect(game, "print (the number of times ((the last proposal) defined the \"action\" (?) as (?)))")
            == "2",
        "each variant of an action gets a definition event")
end)

test("hiding messages", function()
    -- The rules say what people see of a hidden message. The game tells the people who
    -- were shown the message that it changed.
    local game = game_with({"alice", "bob"})
    enact(game, "alice", [[
    ($message was hidden $why by $source) is an event with checks:
        unless ($message is a message): deny "Only a message can be hidden."

    ($message was shown again) is an event with checks: do nothing
    ($message is hidden) is true from ($message was hidden (?) by (?)) until ($message was shown again)
    (what $player sees of $message) means:
        $message is the time (?$sender sent ?$content to (?) in (?))
        unless ($message is hidden): return $content
        the last time ($message was hidden ?$why by ?$source)
        return {.hidden = "$why $source"}]])
    game:submit("bob", 'say "buy my stuff"', reply)
    local recent = game:recent("alice")
    local id = recent[#recent].id
    out.marked = {}
    enact(game, "alice", "    (Message " .. id .. ') was hidden "spam" by (this proposal)')
    local hidden
    for _, message in ipairs(game:recent("alice")) do
        if message.id == id then hidden = message end
    end
    expect(hidden and hidden.text == "" and hidden.censored and hidden.censored:match("^spam %(Proposal %d+%)$"),
        "a hidden message shows the reason that the rules give")
    expect(#out.marked > 0 and out.marked[1].id == id and out.marked[1].censored,
        "the people who were shown a message are told that it changed")
    enact(game, "alice", "    (Message " .. id .. ") was shown again")
    for _, message in ipairs(game:recent("alice")) do
        if message.id == id then hidden = message end
    end
    expect(hidden and not hidden.censored and hidden.text == "buy my stuff", "showing a message again shows it")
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
    (was the poked one poked $t) means ((the poked one) is the time ((?) was poked))]])
    local reach = game.sandbox:reach({"action outer"})
    expect(not has(reach, "action helper"), "a local helper isn't a call of the global helper")
    expect(has(game.sandbox:reach({"handler greet"}), "action helper"), "a handler reaches what it calls")
    expect(has(game.sandbox:reach({"action other"}), "action helper"), "an action reaches what it calls")
    reach = game.sandbox:reach({"action was the poked one poked"})
    expect(has(reach, "action the poked one") and not has(reach, "event 1 was poked"),
        "a query's subject is a call, and the query's pattern isn't")
end)

test("enactments that fail", function()
    -- Enactments can fail many times, and the game undoes each failed enactment's changes
    local many = game_with({"alice", "bob"})
    enact(many, "alice", [[
    (it broke) is an event with checks: do nothing
    (it half broke) is an event with checks: do nothing
    when $person says (break things):
        repeat 5 times:
            try:
                enact the proposal (
                    $person proposed (
                        |it half broke
                        |fail "no"
                    )
                )
            ..if it fails:
                it broke]])
    many:submit("bob", "break things", reply)
    expect(inspect(many, "print (the number of times (it broke))") == "5"
        and inspect(many, "print (the number of times (it half broke))") == "0",
        "enactments can fail many times, and each failed enactment is undone")
    -- A failed enactment's work counts against the limits, even though the game undoes the
    -- enactment. Otherwise, code could do unlimited work by failing. The three enactments
    -- together do more than the limit's work, so they go over the limit before they finish.
    -- Code can't catch the error from going over the limit.
    local burning = game_with({"alice", "bob"})
    enact(burning, "alice", [[
    (it burned) is an event with checks: do nothing
    when $person says (burn):
        repeat 3 times:
            try:
                enact the proposal (
                    $person proposed (
                        |repeat 600000 times: do nothing
                        |fail "no"
                    )
                )
            ..if it fails:
                it burned]])
    out.replies = {}
    burning:submit("bob", "burn", reply)
    expect(has(out.replies, "instructions limit") and inspect(burning,
        "print (the number of times (it burned))") == "0",
        "the work of failed enactments counts against the limits")
end)

test("direct messages", function()
    -- Direct messages are between two people. The kernel keeps them apart from the game,
    -- and asks the rules before it stores each one (see lib/direct_messages.lua).
    local game = game_with({"alice", "bob", "carol", "dave"})
    local function texts(list)
        local result = {}
        for _, message in ipairs(list) do result[#result + 1] = message.sender .. ": " .. message.text end
        return table.concat(result, "\n")
    end
    local sent = game:dm_send("alice", "bob", "  hello bob \n")
    expect(sent and sent.seq == 1 and sent.sender == "alice" and sent.text == "hello bob",
        "a person sends a message to another person, and the message's whitespace is trimmed")
    game:dm_send("bob", "alice", "hi alice")
    game:dm_send("alice", "bob", "secret plans")
    expect(texts(game:dm_history("alice", "bob")) == "alice: hello bob\nbob: hi alice\nalice: secret plans",
        "a person reads the messages in chronological order")
    expect(texts(game:dm_history("bob", "alice")) == texts(game:dm_history("alice", "bob")),
        "both people read the same messages")
    expect(#game:dm_history("dave", "alice") == 0 and #game:dm_history("dave", "bob") == 0,
        "other people can't read the messages")
    expect(#game:dm_history("dave", "dave") == 0, "nobody has a conversation with themselves")
    -- Nothing about a direct message is in the game
    local database = game.event_log.db
    local mentioned = false
    for _, table_name in ipairs({"events", "texts", "stubs", "game_info"}) do
        for row in database:rows("SELECT * FROM " .. table_name) do
            for _, value in ipairs(row) do
                if string.find(tostring(value), "secret plans", 1, true) then mentioned = true end
            end
        end
    end
    for _, entry in ipairs(out.saved) do
        if string.find(entry, "secret plans", 1, true) then mentioned = true end
    end
    expect(not mentioned, "no event and no entry of the history mentions a direct message")
    -- A replay doesn't touch the messages
    game:rebuild(0)
    expect(#game:dm_history("alice", "bob") == 3, "replaying the history leaves the messages as they were")
    -- The rules decide who may message whom
    local problem
    sent, problem = game:dm_send("alice", "carol", "hi carol")
    expect(not sent and problem == "Carol takes no messages.", "a denial from the rules stops a message (got "
        .. tostring(problem) .. ")")
    expect(#game:dm_list("carol") == 0, "a refused message isn't stored")
    expect(select(2, game:dm_send("alice", "alice", "hm")) == "You can't message yourself.",
        "a person can't message themselves")
    expect(select(2, game:dm_send("alice", "nobody", "hello?")) == "That isn't anyone who has come to the game.",
        "a person can only message people who came to the game")
    for text, why in pairs({["   "]="A message can't be blank.",
            [string.rep("x", 4001)]="A message can have at most 4000 bytes.",
            ["\xff"]="A message has to be valid text."}) do
        expect(select(2, game:dm_send("alice", "bob", text)) == why, "a message is refused: " .. why)
    end
    expect(select(2, game:dm_send("alice", "bob", 5)) == "A message has to be text.", "a message has to be text")
    -- The list has each conversation once, the latest first, with the unread count. A
    -- person who sends a message has read the other person's earlier messages.
    game:dm_send("dave", "alice", "psst")
    game:dm_send("dave", "alice", "psst again")
    local list = game:dm_list("alice")
    expect(#list == 2 and list[1].with == "dave" and list[1].last.text == "psst again" and list[1].unread == 2
        and list[2].with == "bob" and list[2].last.text == "secret plans" and list[2].unread == 0,
        "the list has each conversation once, the latest first, with the unread messages")
    list = game:dm_list("bob")
    expect(#list == 1 and list[1].with == "alice" and list[1].unread == 1,
        "the other person's list has the unread message")
    expect(#game:dm_list("carol") == 0, "a person with no messages has an empty list")
    -- Reading changes the unread count
    game:dm_read("alice", "dave", 1)
    expect(game:dm_list("alice")[1].unread == 1, "reading an earlier message leaves the later ones unread")
    game:dm_read("alice", "dave", 99)
    expect(game:dm_list("alice")[1].unread == 0, "reading up to the last message leaves nothing unread")
    game:dm_read("alice", "carol", 5)
    expect(#game:dm_list("alice") == 2, "reading a conversation that doesn't exist does nothing")
    game:dm_read("dave", "alice", 1)
    expect(game:dm_list("alice")[1].unread == 0 and #game:dm_list("dave") == 1,
        "one person reading doesn't change the other's unread messages")
    -- A page of older messages
    for i = 1, 60 do game:dm_send("bob", "alice", "message " .. i) end
    local page, more = game:dm_history("alice", "bob")
    expect(#page == 50 and more and page[50].text == "message 60", "a page has the latest 50 messages")
    local older
    older, more = game:dm_history("alice", "bob", page[1].seq)
    expect(#older == 13 and not more and older[1].text == "hello bob" and older[13].seq == page[1].seq - 1,
        "an older page has the messages before the given one")
end)

test("blocks of direct messages", function()
    -- A block stops messages in both directions. Only the blocker knows about it (see
    -- Game:dm_block).
    local game = game_with({"alice", "bob", "carol"})
    game:dm_send("bob", "alice", "hello")
    local events, entries = game.sandbox.event_count, #game.history
    expect(game:dm_block("alice", "bob", true), "a person blocks another person")
    expect(game.sandbox.event_count == events and #game.history == entries,
        "a block isn't an event or an entry of the history")
    local BLOCKED = 'You can\'t message (Person "%s").'
    expect(select(2, game:dm_send("alice", "bob", "hi")) == string.format(BLOCKED, "bob"),
        "a person can't message someone they blocked")
    expect(select(2, game:dm_send("bob", "alice", "hi")) == string.format(BLOCKED, "alice"),
        "a person can't message someone who blocked them")
    expect(game:dm_send("carol", "bob", "hi"), "a block doesn't affect other people")
    expect(#game:dm_history("alice", "bob") == 1, "a block keeps the earlier messages")
    expect(table.concat(game:dm_blocks("alice"), ",") == "bob" and #game:dm_blocks("bob") == 0,
        "only the blocker's list has the block")
    expect(game:dm_block("alice", "bob", true) and #game:dm_blocks("alice") == 1, "blocking twice is the same as once")
    expect(select(2, game:dm_block("alice", "alice", true)) == "You can't block yourself.",
        "a person can't block themselves")
    expect(select(2, game:dm_block("alice", "nobody", true)) == "That isn't anyone who has come to the game.",
        "a person can only block someone who has come to the game")
    expect(game:dm_block("alice", "bob", false), "a person unblocks another person")
    expect(game:dm_send("bob", "alice", "hi again"), "unblocking allows messages again")
end)

test("a person can't send many direct messages at once", function()
    local game = h.new_game(nil, function() return 1000000000000 end)
    join(game, "alice")
    join(game, "bob")
    local sent = 0
    for _ = 1, 40 do
        if game:dm_send("alice", "bob", "spam") then sent = sent + 1 end
    end
    expect(sent == 30, "a person can send 30 direct messages in a minute (sent " .. sent .. ")")
    local TOO_FAST = "You're sending messages too fast. Wait a moment, and then try again."
    expect(select(2, game:dm_send("alice", "bob", "more")) == TOO_FAST, "the 31st message in a minute is refused")
    expect(game:dm_send("bob", "alice", "hi"), "the limit is for each person")
    local later = h.new_game(nil, (function()
        local time = 1000000000000
        return function()
            time = time + 3000
            return time
        end
    end)())
    join(later, "alice")
    join(later, "bob")
    sent = 0
    for _ = 1, 40 do
        if later:dm_send("alice", "bob", "slowly") then sent = sent + 1 end
    end
    expect(sent == 40, "a person who sends a message every few seconds is never refused (sent " .. sent .. ")")
end)

test("reports of direct messages", function()
    -- The kernel keeps a report's evidence, and the game knows only who reported whom.
    -- The kernel shows the evidence to the people that the rules allow (see
    -- Game:dm_report).
    local game = game_with({"alice", "bob", "carol", "dave", "erin"})
    for i = 1, 8 do
        game:dm_send(i % 2 == 1 and "alice" or "bob", i % 2 == 1 and "bob" or "alice", "message " .. i)
    end
    game:dm_send("alice", "bob", "the one")
    local before = #game.history
    expect(game:dm_report("bob", "alice", 9, "  mean  "), "the person who was sent a message reports it")
    expect(#game.history == before + 1, "a report is an entry of the history")
    local event = inspect(game, [[
$report = (the last time (?$reporter reported ?$sender with evidence (?)))
print "$report $reporter $sender"]])
    expect(event == '(Report 1) @"bob" @"alice"', "the report is an event with the two people (got " .. event .. ")")
    -- Nothing in the game has the messages or the note
    local mentioned = false
    for row in game.event_log.db:rows("SELECT * FROM texts") do
        for _, value in ipairs(row) do
            if string.find(tostring(value), "message 4", 1, true) or tostring(value) == "mean" then mentioned = true end
        end
    end
    for _, entry in ipairs(out.saved) do
        if string.find(entry, "message 4", 1, true) or string.find(entry, "mean", 1, true) then mentioned = true end
    end
    expect(not mentioned, "no event and no entry of the history has the evidence")
    -- The evidence is in the menu for the people that the rules allow
    local function evidence(person)
        for _, section in ipairs(game:menu(person, "(Report 1)") or {}) do
            if section.name == "Reported messages" then
                local lines = {}
                for _, part in ipairs(section.parts) do lines[#lines + 1] = part.text end
                return lines
            end
        end
    end
    local lines = evidence("erin")
    expect(lines and #lines == 7 and lines[1] == "Note: mean" and lines[2] == '(Person "bob"): message 4'
        and lines[7] == '(Person "alice"): the one',
        "the evidence has the note, the message and the 5 messages before it, oldest first")
    expect(not evidence("bob") and not evidence("alice") and not evidence("carol"),
        "only the people that the rules allow see the evidence")
    -- Only the person who was sent a message can report it
    local problem = "You can only report a message that someone sent you."
    expect(select(2, game:dm_report("alice", "bob", 9)) == problem, "a person can't report their own message")
    expect(select(2, game:dm_report("carol", "alice", 9)) == problem, "a person can't report other people's messages")
    expect(select(2, game:dm_report("bob", "alice", 99)) == problem, "the message has to exist")
    expect(select(2, game:dm_report("bob", "bob", 1)) == problem, "a person can't report themselves")
    local long_note = select(2, game:dm_report("bob", "alice", 9, string.rep("x", 1001)))
    expect(long_note == "The note has to be text of at most 1000 bytes.", "a note can have at most 1000 bytes")
    expect(#game.history == before + 1, "a refused report isn't an entry")
    -- The rules' checks can deny a report, and then the kernel doesn't keep the evidence
    game:dm_send("alice", "dave", "hello dave")
    game:dm_send("dave", "alice", "hello alice")
    local denied = select(2, game:dm_report("dave", "alice", 1))
    expect(denied == "Dave can't report.", "a denial from the rules stops a report (got " .. tostring(denied) .. ")")
    expect(#game.history == before + 1, "a denied report isn't an entry")
    expect(not game.direct_messages:evidence(2), "the kernel doesn't keep the evidence of a denied report")
    -- A replay gives the same report (the harness checks that a replay gives the same
    -- events), and the rules can't make a person report
    game:rebuild(0)
    expect(evidence("erin") and #evidence("erin") == 7, "a replay keeps the evidence")
    expect(string.find(inspect(game, '(Person "alice") reported (Person "bob") with evidence 1'),
        "Only the kernel records", 1, true), "only the kernel records a report")
end)

test("a person can only make a few reports an hour", function()
    local game = h.new_game(nil, function() return 1000000000000 end)
    join(game, "alice")
    join(game, "bob")
    for _ = 1, 7 do game:dm_send("alice", "bob", "hey") end
    local reported = 0
    for seq = 1, 7 do
        if game:dm_report("bob", "alice", seq) then reported = reported + 1 end
    end
    expect(reported == 5, "a person can make 5 reports an hour (made " .. reported .. ")")
end)

test("starting rules only define things", function()
    -- Only definitions run again at a restart, so a starting rule can't run code once
    local rules = {table.unpack(h.rules)}
    rules[#rules + 1] = '(nap) means (do nothing)\nprint "hi"'
    local ok, err = pcall(Game.new, {rules=rules, tell=ignore, record=ignore, rules_changed=ignore})
    expect(not ok and string.find(tostring(err), "A starting rule can only define things", 1, true),
        "a starting rule that runs code once is refused")
end)

test("event references", function()
    -- A call of (Event $n) gives the reference to an unnamed event's time. No event can
    -- take the name of the kernel's own references.
    local game = game_with({"alice"})
    expect(inspect(game, "print (Event 1)") == "(Event 1)", "(Event $n) gives the reference")
    out.replies = {}
    enact(game, "alice", "    ($p waved) is an event called (Event $n) with checks: do nothing")
    expect(has(out.replies, "The kernel's references already use (Event $n), so pick another name."),
        "an event can't be called (Event $n) (got " .. table.concat(out.replies, " | ") .. ")")
end)

h.finish("kernel")
