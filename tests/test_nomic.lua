-- Plays a short game of Nomic, then checks that replaying it gives the same game
package.path = "lib/?.lua;" .. package.path
local Game = require("nomic")
local store = require("store")

local announced, replies, saved, rule_updates, told, logged = {}, {}, {}, {}, {}, {}
local function new_game(entries)
    return Game.new({
        entries=entries,
        tell=function(recipient, text)
            announced[#announced + 1] = text
            told[#told + 1] = recipient .. ": " .. text
        end,
        log=function(text) logged[#logged + 1] = text end,
        record=function(entry) saved[#saved + 1] = store.serialize(entry) end,
        rules_changed=function(rules) rule_updates[#rule_updates + 1] = #rules end,
    })
end
local function reply(text, kind) replies[#replies + 1] = kind .. ": " .. text end

local game = new_game()
local failures = 0
local function expect(cond, what)
    if not cond then
        failures = failures + 1
        print("FAIL " .. what)
        print("  announced: " .. table.concat(announced, "\n  "))
        print("  replies: " .. table.concat(replies, "\n  "))
    end
end
local function has(list, text)
    for _, line in ipairs(list) do
        if string.find(line, text, 1, true) then return true end
    end
    return false
end

for _, name in ipairs({"alice", "bob", "carol"}) do game:join(name, reply) end
expect(has(announced, "alice joined the game."), "players can join")
local joins = #saved
game:join("alice", reply)
expect(#saved == joins, "joining again does nothing")

-- What a player does in their own copy doesn't change the game
game:submit("alice", [[
$game.players.alice.points = 99
print "alice has \($game.players.alice.points)"]], reply)
expect(has(replies, "result: alice has 99"), "sandbox output goes to the player")
expect(not has(announced, "alice has 99"), "sandbox output isn't announced")
game:submit("alice", [[print "alice has \($game.players.alice.points)"]], reply)
expect(has(replies, "result: alice has 10"), "sandbox changes don't last")

-- Most of the four players have to vote for a proposal: its author and two others
local function enact(author, code)
    game:submit(author, "propose:\n" .. code, reply)
    local votes = 0
    for _, name in ipairs({"alice", "bob", "carol", "dave"}) do
        if name ~= author and votes < 2 then
            game:submit(name, "vote yes", reply)
            votes = votes + 1
        end
    end
end

-- The game sends messages to one player, or to everyone with (announce $message)
told, logged = {}, {}
game:join("dave", reply)
expect(has(told, "alice: dave joined the game.") and has(told, "dave: dave joined the game."),
    "announcements go to every player")
told = {}
game:submit("bob", 'send {.type = "dance", .args = {}}', reply)
expect(has(told, 'bob: Nothing handles "dance" requests.') and #told == 1, "messages can go to one player")
enact("bob", [[
    when (whisper $message to $other) from $player:
        send to $other "\$player whispers: \$message"
        print "\$player whispered to \$other"]])
told, logged, replies = {}, {}, {}
game:submit("carol", 'whisper "psst" to "alice"', reply)
expect(#told == 1 and has(told, "alice: carol whispers: psst"), "a message only goes to its recipient")
expect(has(logged, "carol whispered to alice") and not has(announced, "carol whispered"),
    "what the game's sandbox prints goes to the log")
replies = {}
game:submit("carol", 'send to "carol" "note to self"\nsend to "alice" "hidden"', reply)
expect(has(replies, "result: note to self") and not has(replies, "hidden"),
    "in a player's sandbox, only messages to that player are shown")
replies = {}
game:submit("carol", 'send to 5 "hi"', reply)
expect(has(replies, "error: Messages can only be sent to a player's name"), "recipients must be names")

-- Limits and errors
replies = {}
game:submit("alice", "repeat:\n    do nothing", reply)
expect(has(replies, "limit"), "infinite loops are stopped")
replies = {}
game:submit("alice", [[print (1 + {})]], reply)
expect(has(replies, "error: "), "errors are reported")
replies = {}
game:submit("alice", [[print "still \($game.players.bob.name)"]], reply)
expect(has(replies, "result: still bob"), "the game still works after errors")

-- A proposal is enacted once most players vote for it
announced, rule_updates = {}, {}
local rule_count = #game:rules()
game:submit("bob", [[
propose:
    public:
        (greeting) means "hi"]], reply)
expect(has(announced, "bob proposed:"), "proposals are announced")
replies = {}
game:submit("carol", [[print (greeting)]], reply)
expect(not has(replies, "result: hi"), "proposals aren't enacted before the vote")
replies = {}
game:submit("bob", "vote yes", reply)
expect(has(replies, "You have already voted"), "a proposal's author has already voted for it")
replies = {}
game:submit("alice", 'propose:\n    do nothing', reply)
expect(has(replies, "There is already a pending proposal!"), "there's one proposal at a time")
announced = {}
game:submit("alice", "vote yes", reply)
expect(has(announced, "2 votes in favor, 0 votes against") and not has(announced, "accepted"),
    "half of the players isn't enough")
game:submit("carol", "vote yes", reply)
expect(has(announced, "Congratulations bob! Your proposal has been accepted!"), "a majority passes a proposal")
replies = {}
game:submit("carol", [[print (greeting)]], reply)
expect(has(replies, "result: hi"), "a passed proposal is enacted")
expect(#game:rules() == rule_count + 1 and rule_updates[1] == rule_count + 1, "enacted proposals join the rules")
expect(string.find(game:rules()[rule_count + 1], 'means "hi"', 1, true), "the rules show what was enacted")
replies = {}
game:submit("dave", "vote yes", reply)
expect(has(replies, "There is no current proposal"), "voting needs a proposal")

-- Half of the players voting against a proposal rejects it
announced = {}
game:submit("alice", [[
propose:
    public:
        (greeting) means "bye"]], reply)
game:submit("bob", "vote no", reply)
game:submit("carol", "vote no", reply)
expect(has(announced, "Sorry alice, your proposal has been rejected!"), "proposals can be voted down")
replies = {}
game:submit("carol", [[print (greeting)]], reply)
expect(has(replies, "result: hi") and #game:rules() == rule_count + 1, "rejected proposals aren't enacted")

-- A proposal with an error doesn't change anything
announced = {}
game:submit("bob", 'propose:\n    print (1 + {})', reply)
expect(has(announced, "rejected"), "proposals with errors are rejected")
expect(#game:rules() == rule_count + 1, "proposals with errors don't join the rules")
expect(not game:submit("bob", 'propose:\n    print (1 + {})', reply), "errors when running aren't compile errors")

-- Code that can't be compiled says why, and the player is told so they can fix it
announced, replies = {}, {}
expect(game:submit("bob", 'propose:\n    stop', reply), "proposals that don't compile are reported")
expect(has(announced, "Couldn't compile this code: break outside loop"), "proposals that don't compile say why")
expect(game:submit("bob", 'stop', reply), "code that doesn't compile is reported")
expect(has(replies, "error: Couldn't compile this code: break outside loop"), "code that doesn't compile says why")
expect(game:submit("bob", 'print (foo }', reply), "code that doesn't parse is reported")
expect(#game:rules() == rule_count + 1, "proposals that don't compile don't join the rules")

-- Requests that nothing handles are reported
announced = {}
game:submit("bob", 'send {.type = "dance", .args = {}}', reply)
expect(has(announced, 'Nothing handles "dance" requests.'), "unknown requests are reported")

-- One (when ...) defines both the action and its handler
announced = {}
enact("bob", [[
    when (wave at $other) from $player:
        announce "\$player waves at \$other."]])
game:submit("carol", 'wave at "alice"', reply)
expect(has(announced, "carol waves at alice."), "(when ...) defines a request with arguments")

-- Handlers receive their arguments unpacked, in position even if some are nil
announced = {}
enact("bob", [[
    when (rate $thing with $stars and $note) from $player:
        announce "\$player rated \$thing: \$stars, \$note."]])
game:submit("carol", 'rate "soup" with (nil) and "salty"', reply)
expect(has(announced, "carol rated soup: nil, salty."), "nil arguments keep their position")

-- Players can see which actions exist, and which are the game's rather than Nomsu's
local function action(pattern)
    for _, a in ipairs(game:actions()) do
        if a.pattern == pattern then return a end
    end
end
expect(action("rate $thing with $stars and $note").game, "the rules' actions are listed")
expect(action("rate $thing with $stars and $note").rule == #game:rules(), "actions say which rule defines them")
expect(action("join").rule == 1, "the starting rules' actions say which rule defines them")
expect(action("when $pattern from $player $body").game, "the kernel's actions are listed")
expect(action("$list joined with $glue") and not action("$list joined with $glue").game,
    "Nomsu's actions are listed")
expect(action("$ isn't empty"), "actions are listed the way they're typed")
enact("bob", [[
    set the handler for "shrug" to ({$player, $how} -> (announce "\$player shrugs \$how."))]])
game:submit("carol", 'send {.type = "shrug", .args = {"sadly"}}', reply)
expect(has(announced, "carol shrugs sadly."), "handlers can be registered directly")

announced = {}
game:submit("carol", "join", reply)
expect(not has(announced, "joined"), "players can't join twice")

-- Loaded from what was saved, the game has the same rules and state
local entries = {}
for i, text in ipairs(saved) do entries[i] = store.deserialize(text) end
local count = #game:rules()
local state = [[print "\(greeting) \($game.players.bob.points)"]]
replies = {}
game:submit("alice", state, reply)
local live_state = replies[#replies]
local loaded = new_game(entries)
replies = {}
loaded:submit("alice", state, reply)
expect(live_state == "result: hi 15" and replies[#replies] == live_state,
    "replaying history restores the game (live " .. tostring(live_state) .. ", replayed "
    .. tostring(replies[#replies]) .. ")")
expect(#loaded.recent > 0, "recent announcements are restored")
expect(#loaded:rules() == count, "replaying history restores the list of rules")
expect(string.find(loaded:rules()[1], "Rule 5", 1, true)
    and string.find(loaded:rules()[count], "Rule " .. count .. ": enacted", 1, true),
    "the rules are the starting rules, then the enacted ones")

-- Printing is only seen by the player, and saying is seen by everyone
local talking = new_game()
talking:join("alice", reply)
announced, replies = {}, {}
talking:submit("alice", 'print "just for me"', reply)
expect(has(replies, "result: just for me"), "print shows the text to the player")
expect(not has(announced, "just for me"), "print isn't announced")
replies = {}
talking:submit("alice", 'say "hi all"', reply)
expect(has(announced, "@alice: hi all"), "say is announced with the player's name")
expect(not has(replies, "hi all"), "say doesn't print locally")

-- What saying means can be changed by a proposal
talking:submit("alice", [[
propose:
    when (say $message) from $player:
        announce "\$player shouts \$message!"]], reply)
announced = {}
talking:submit("alice", 'say "hey"', reply)
expect(has(announced, "alice shouts hey!"), "proposals can redefine say")

-- A proposal is tried in a copy of the game, which can print
local trying = new_game()
trying:join("alice", reply)
announced = {}
trying:submit("alice", 'propose:\n    print "hello from a rule"', reply)
expect(not has(announced, "rejected"), "proposals that print aren't rejected")
trying:submit("alice", 'propose:\n    announce "hello from a rule"', reply)
expect(has(announced, "hello from a rule"), "what an enacted proposal announces is announced")

-- The copy has the proposals that were enacted before
trying:submit("alice", 'propose:\n    public:\n        (zork) means 1', reply)
announced = {}
trying:submit("alice", 'propose:\n    $x = (zork)', reply)
expect(not has(announced, "rejected"), "proposals can use what earlier proposals defined")

-- The copy can't start another trial
announced = {}
trying:submit("alice", 'propose:\n    try enacting "do nothing"', reply)
expect(has(announced, "can't try enacting"), "a copy of the game can't try enacting")

-- Requests sent while replaying history aren't handled again
trying:submit("alice", [[
propose:
    when (ping) from $player:
        say "pong"]], reply)
trying:submit("alice", "ping", reply)
announced = {}
trying:submit("alice", "do nothing", reply)
expect(not has(announced, "pong"), "replaying history doesn't send requests")

-- Requests that aren't tables are handled and saved like any others, so replaying the
-- game gives the same state
local odd = new_game()
odd:join("alice", reply)
odd:submit("alice", [[
propose:
    $game.events = 0
    public:
        (handle $event) means:
            $game.events += 1]], reply)
saved = {}
for _, request in ipairs({"5", "(yes)", '"text"'}) do
    local ok, err = pcall(odd.submit, odd, "alice", "send " .. request, reply)
    expect(ok, "sending " .. request .. " doesn't fail (got " .. tostring(err) .. ")")
end
expect(#saved == 3, "requests that aren't tables are saved")
replies = {}
odd:submit("alice", "print $game.events", reply)
local live_events = replies[#replies]
entries = {}
for _, entry in ipairs(odd.history) do entries[#entries + 1] = store.deserialize(store.serialize(entry)) end
replies = {}
new_game(entries):submit("alice", "print $game.events", reply)
expect(live_events == "result: 3" and replies[#replies] == live_events,
    "replaying requests that aren't tables gives the same state (live "
    .. tostring(live_events) .. ", replayed " .. tostring(replies[#replies]) .. ")")

-- Announcements are numbered by their place in the history, the same after replaying
local seqs = {}
local numbered = Game.new({
    tell=function(recipient, _, seq) if recipient == "alice" then seqs[#seqs + 1] = seq end end,
    record=function() end,
    rules_changed=function() end,
})
numbered:join("alice", reply)
numbered:submit("alice", "do nothing", reply)
numbered:join("bob", reply)
numbered:submit("bob", 'say "hi"', reply)
expect(table.concat(seqs, " ") == "1 2 3", "announcements are numbered by history entry (got "
    .. table.concat(seqs, " ") .. ")")
local renumbered = new_game(numbered.history)
local recent = {}
for i, said in ipairs(renumbered.recent) do
    if said.to == "alice" then recent[#recent + 1] = said.seq .. "=" .. said.text end
end
expect(table.concat(recent, " ") == "1=alice joined the game. 2=bob joined the game. 3=@bob: hi",
    "recent announcements keep their numbers (got " .. table.concat(recent, " ") .. ")")

if failures > 0 then
    print(failures .. " nomic test(s) failed")
    os.exit(1)
end
print("nomic: ok")
