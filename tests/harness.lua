-- Helpers for the tests. Each test file checks things with `expect` and calls `finish` at
-- the end. A test file that plays games of Nomic runs its tests with `test`.
--
-- When a test ends, the harness replays every game that the test made with `new_game`. A
-- replayed game has to have the same data as the live game (the replay invariant). So
-- each test checks replays without saying so.
package.path = "lib/?.lua;lib/?/init.lua;" .. package.path
local Game = require("nomic")
-- (A test file can wrap Game.submit, so the harness keeps the game's own)
local game_submit = Game.submit
local PlayerSandbox = require("kernel.player_sandbox")
local Text = require("text")
local plain_data = require("plain_data")
local event_logs = require("storage.events")
local sqlite3 = require("lsqlite3")

local harness = {}

-- The starting rules of the games that `new_game` makes, as a list of code. A test file
-- can set this before its tests run. nil means the starting rules in rules/*.nom.
harness.rules = nil

-- What the games in a test did. Each test starts with these lists empty, and a test can
-- empty a list again, like `out.replies = {}`.
local out = {}
harness.out = out
-- The lists of what the games said. `harness.clear` empties these lists and keeps
-- `out.saved` and `out.rule_updates`.
local SAID = {"announced", "replies", "told", "logged", "inputs", "marked"}

function harness.clear()
    for _, list in ipairs(SAID) do out[list] = {} end
end

-- Shows each person as @ and the person's ID, like '@"alice"'. In these tests, each
-- person's ID is their username.
function harness.rendered(text) return (string.gsub(text, '%(Person "([^"]-)"%)', '@"%1"')) end
local rendered = harness.rendered

function harness.ignore() end
local ignore = harness.ignore

-- A clock that moves an hour ahead each time a game reads it. So people wait an hour
-- between entries, unless a test sets the time.
function harness.hourly()
    local time = 0
    return function()
        time = time + 3600000
        return time
    end
end

-- The options of a game that tells nobody anything and saves nothing, with some other
-- options
function harness.options(extra)
    local options = {rules=harness.rules, tell=ignore, record=ignore, rules_changed=ignore}
    for key, value in pairs(extra or {}) do options[key] = value end
    return options
end

-- A copy of a game's history, or an empty history. A game adds entries to its history, so
-- each game gets a copy of the history that it starts with.
function harness.history_from(entries)
    return {table.unpack(entries or {})}
end

-- Copies every table of a game's database, like the events, the proposals and the
-- messages.
-- The copy is like the database that a restarted server opens.
function harness.copy_of_events(log)
    local copy = event_logs.in_memory()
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

-- The game's data that replaying the history makes, as text: the rows of the tables that
-- the rules' data is kept in, and which rules are in force. Messages are events, so they're
-- part of it.
local DATA = {
    "SELECT e.sequence, e.entry, e.time, s.stub, e.scope, e.ordinal, e.a1, e.a2, e.a3, e.a4, e.a5, e.a6 "
        .. "FROM events e JOIN stubs s ON s.id = e.stub ORDER BY e.sequence",
    "SELECT * FROM texts ORDER BY hash",
}
function harness.fingerprint(g)
    local lines = {}
    for _, query in ipairs(DATA) do
        -- A row can have NULL columns in the middle, like the scope of a public event, so
        -- the loop counts the statement's columns
        local statement = g.event_log.db:prepare(query)
        for row in statement:rows() do
            for i = 1, statement:columns() do row[i] = tostring(row[i]) end
            lines[#lines + 1] = table.concat(row, "|", 1, statement:columns())
        end
        statement:finalize()
    end
    local in_force = {}
    for i = 1, g.sandbox:rule_count() do in_force[i] = g.sandbox:rule_in_force(i) and "1" or "0" end
    lines[#lines + 1] = table.concat(in_force)
    return table.concat(lines, "\n")
end

-- The games that new_game made, by their histories, and the games that the current test
-- made, in order
local games = setmetatable({}, {__mode="k"})
local made = {}

-- A new game, or a game made from another game's history. A game made from another game's
-- history gets a copy of the other game's database, like the database that a restarted
-- server opens, so the game has the other game's messages. The game also gets the other
-- game's starting rules. If `restart` is set, the game starts from the database's data,
-- like a restarted server. Otherwise, the game replays the whole history. `extra` has
-- other options, like `panels_changed`.
function harness.new_game(entries, clock, restart, extra)
    local other = entries and games[entries]
    local options = {
        history=harness.history_from(entries),
        event_log=other and harness.copy_of_events(other.event_log),
        rules=other and other.starting_rules or harness.rules,
        clock=clock or harness.hourly(),
        replay=not restart,
        -- A notice, like a revert's announcement
        tell=function(recipient, notice)
            local text = rendered(notice.text)
            out.announced[#out.announced + 1] = text
            out.told[#out.told + 1] = recipient .. ": " .. text
        end,
        log=function(text) out.logged[#out.logged + 1] = rendered(text) end,
        rules_changed=function(rules) out.rule_updates[#out.rule_updates + 1] = #rules end,
    }
    local game
    options.record = function(entry)
        out.saved[#out.saved + 1] = plain_data.serialize(entry)
        -- (The entry is the last entry of the history, and its events are in the record by
        -- now)
        harness.announce_messages(game, #game.history)
    end
    for key, value in pairs(extra or {}) do options[key] = value end
    game = Game.new(options)
    games[game.history] = game
    -- (A game made from another game's history is already a replay of that game)
    if not entries then made[#made + 1] = game end
    return game
end

-- A new game that these people have joined, with a clock or the hourly clock, and other
-- options
function harness.game_with(names, clock, extra)
    local g = harness.new_game(nil, clock, nil, extra)
    for _, name in ipairs(names) do harness.join(g, name) end
    return g
end

-- Someone joins a game, with their username as their ID.
function harness.join(g, name)
    g:set_profile(name, {username=name})
end

-- Input that the game shows back to a player goes in `out.inputs`, not in `out.replies`.
-- A reply that's a view keeps the text in its collapsed sections too, after its own text,
-- so tests can read what the sections show.
function harness.reply(text, kind, view)
    if kind == "input" then
        out.inputs[#out.inputs + 1] = text
        return
    end
    local lines = {text}
    local function add_details(parts)
        for _, part in ipairs(parts or {}) do
            if part.kind == "details" then
                lines[#lines + 1] = require("kernel.views").text_of(part.parts)
                add_details(part.parts)
            end
        end
    end
    add_details(view and view.parts)
    out.replies[#out.replies + 1] = kind .. ": " .. rendered(table.concat(lines, "\n"))
end

-- The stub of the rules' message event, which the tests' rules and the game's rules both
-- define (see tests/rules/01-basics.nom and rules/01-messages.nom)
local SENT = "1 sent 2 in"

-- The messages that a person sees, in chronological order, as the rules' (what $player
-- sees of $message) gives them. The format is {id, sequence, text, from, thread, censored,
-- reactions}. `censored` is the reason for a hidden message, whose text is "".
-- `reactions` is the list from the rules' (the reactions $viewer sees on $target).
function harness.recent(g, person)
    local sandbox = g.sandbox
    if not sandbox.events[SENT] then return {} end
    local env = sandbox.nomsu.environment.RUNTIME_ENV
    local sees = rawget(env, Text.as_lua_id("what 1 sees of"))
    local reactions = rawget(env, Text.as_lua_id("the reactions 1 sees on"))
    return sandbox:worked_out(g.last_time or 0, function()
        local list = {}
        local viewer = sandbox:person(person)
        local each = sandbox.event_log:each(SENT, "???", {n=0}, sandbox.id_of, sandbox.person_of,
            sandbox.event_count, false)
        while true do
            local sequence, ordinal, sender, content, thread = each()
            if not sequence then break end
            local handle = "(Message " .. ordinal .. ")"
            local ok, seen = true, content
            if sees then ok, seen = sandbox:run_view(function() return sees(viewer, handle) end) end
            if ok and seen ~= nil then
                seen = sandbox:plain(seen)
                local shown = {id=ordinal, sequence=sequence, from=sender and sandbox.people.ids[sender],
                    thread=thread}
                if type(seen) == "table" and seen.hidden ~= nil then
                    shown.text, shown.censored = "", tostring(seen.hidden)
                else
                    shown.text = tostring(seen)
                    if reactions then
                        local listed, found = sandbox:run_view(function() return reactions(viewer, handle) end)
                        shown.reactions = listed and sandbox:plain(found) or nil
                    end
                end
                list[#list + 1] = shown
            end
        end
        return list
    end)
end

-- Add the messages of the last entry to the lists of what the games said, like
-- '@"dave": hello' (see harness.clear). `out.told` has a line for each person who sees a
-- message, like 'alice: @"dave": hello'. `entry` is the entry's number.
function harness.announce_messages(g, entry)
    if not g.sandbox.events[SENT] then return end
    local of_entry = {}
    for sequence in g.event_log.db:urows("SELECT sequence FROM events WHERE entry = " .. math.tointeger(entry)) do
        of_entry[sequence] = true
    end
    local new = {}
    for _, id in ipairs(g:everyone_ids()) do
        for _, message in ipairs(harness.recent(g, id)) do
            if of_entry[message.sequence] then
                local text = (message.from and '@"' .. message.from .. '": ' or "") .. rendered(message.text)
                out.told[#out.told + 1] = id .. ": " .. text
                if new[message.sequence] == nil then new[#new + 1] = message.sequence end
                new[message.sequence] = text
            end
        end
    end
    table.sort(new)
    for _, sequence in ipairs(new) do out.announced[#out.announced + 1] = new[sequence] end
end

-- Someone sends some text, like code, after the lists of what the games said are emptied.
-- Text that isn't code is said in a thread (see harness.submit).
function harness.send(g, person, text, thread)
    harness.clear()
    harness.submit(g, person, text, harness.reply, thread)
end

-- Like Game:submit, except that text that isn't code is said in a thread, like the box at
-- the end of a post's page. So the tests can talk the way people used to. The tests' rules
-- have rooms, so the default thread is (Room 1).
function harness.submit(g, person, text, reply, thread)
    if PlayerSandbox.new(g.sandbox):is_code(text) then return game_submit(g, person, text, reply) end
    harness.say(g, person, string.match(text, "^%s*(.-)%s*$"), thread, reply)
end

-- Someone says some text in a thread (see (say $message in $thread) in the rules)
function harness.say(g, person, text, thread, reply)
    local ok, problem = g:answer(person, {type="say 1 in", args={n=2, text, thread or "(Room 1)"}}, reply)
    if not ok then (reply or harness.reply)(problem, "error") end
end

-- The game handles a request as if someone's code sent it. If the request fails, the
-- problem is a reply.
function harness.handle(g, person, request)
    local ok, problem = g:answer(person, request)
    if not ok then harness.reply(problem, "error") end
end

-- The number of the last message, like 12 for (Message 12), or 0
function harness.latest_message(g)
    if not g.sandbox.events[SENT] then return 0 end
    return g.event_log:next_ordinal(SENT) - 1
end

-- The text of the last message that a person sees
function harness.last_said(g, person)
    local recent = harness.recent(g, person)
    return recent[#recent] and recent[#recent].text
end

-- The items of a list whose `key` is `value`, in order. A nil list has no items.
function harness.filter(list, key, value)
    local found = {}
    for _, item in ipairs(list or {}) do
        if item[key] == value then found[#found + 1] = item end
    end
    return found
end

-- The first item of a list whose `key` is `value`, or nil
function harness.find(list, key, value)
    return harness.filter(list, key, value)[1]
end

-- Whether a line of a list contains some text
function harness.has(list, text)
    for _, line in ipairs(list) do
        if string.find(line, text, 1, true) then return true end
    end
    return false
end

harness.QUIET = {print=ignore, message=ignore, send=ignore, try=ignore}

-- Runs code in a game's sandbox and returns the text that the code prints. The code runs
-- in a transaction that's always rolled back, so the code doesn't change the game. Unlike
-- players' code, this code can see the game's state. The printed text is kept in a table
-- that's made in the transaction, so the rollback keeps the table.
function harness.inspect(g, code)
    local sandbox = g.sandbox
    local printed, ok, err = table.unpack(sandbox:worked_out(sandbox.now, function()
        local printed = {}
        local ok, err = sandbox:run(code, {print=function(text) printed[#printed + 1] = text end,
            message=ignore, send=ignore, try=ignore})
        return {printed, ok, err}
    end))
    if not ok then return "error: " .. tostring(err) end
    return rendered((string.gsub(table.concat(printed), "\n$", "")))
end

-- The number of the rule that defines a key now, like "action: winning points" (see
-- Kernel:plan)
function harness.rule_defining(g, key)
    return g.sandbox.owners[key]
end

local only = arg[1]
local failures, current = 0, nil
-- The reasons of the failures so far, by the failure's message. A reason that many tests
-- share is printed in full once.
local reported = {}

-- The frames of a traceback that are in the game's code or the tests, one per line. The
-- frames of Lua's own functions, the test runner and the code listings that Nomsu adds
-- between frames are noise.
local function own_frames(trace)
    local frames = {}
    for line in string.gmatch(trace, "[^\n]+") do
        local where = string.match(line, "^%s*([%w_/%.]+%.lua:%d+)[: ]")
        if where and not string.match(where, "^tests/harness%.lua") then
            frames[#frames + 1] = "    at " .. string.gsub(line, "^%s+", "")
        end
    end
    return table.concat(frames, "\n")
end

-- Prints a failed test's error. The error's text can hold the code around the error and
-- one or two tracebacks. The report has the message once, with the frames that are in
-- the game or its tests. A later test that fails with the same message only says so.
local function report_error(name, prefix, err)
    err = string.gsub(tostring(err), "\027%[[%d;]*m", "")
    local message, trace = string.match(err, "^(.-)\n*stack traceback:\n(.*)$")
    message = string.gsub(message or err, "[ \t]+\n", "\n")
    message = string.gsub(string.gsub(message, "\n\n\n+", "\n\n"), "%s+$", "")
    if reported[message] then
        print("FAIL " .. name .. ": " .. prefix .. "same error as " .. reported[message])
        return
    end
    reported[message] = name
    print("FAIL " .. name .. ": " .. prefix .. message)
    local frames = own_frames(trace or "")
    if frames ~= "" then print("  Called from:\n" .. frames) end
end

-- Prints what the games said, if anything. A long list shows only its first lines.
local MAX_SAID_LINES = 10
local function print_said(label, said)
    if #said == 0 then return end
    local shown = {table.unpack(said, 1, MAX_SAID_LINES)}
    if #said > MAX_SAID_LINES then shown[#shown + 1] = "(and " .. #said - MAX_SAID_LINES .. " more)" end
    print("  " .. label .. ": " .. table.concat(shown, "\n  "))
end

function harness.expect(cond, what)
    if not cond then
        failures = failures + 1
        -- (A test file without games checks things outside of `test`)
        if not current then return print("FAIL " .. what) end
        print("FAIL " .. current .. ": " .. what)
        print_said("announced", out.announced)
        print_said("replies", out.replies)
    end
end

-- Replays each new game that the current test made, and checks that the replay has the
-- same data as the game
local function check_replays()
    for i, g in ipairs(made) do
        local replayed = Game.new(harness.options({history=harness.history_from(g.history),
            event_log=harness.copy_of_events(g.event_log), rules=g.starting_rules, replay=true,
            clock=harness.hourly()}))
        local live, again = harness.fingerprint(g), harness.fingerprint(replayed)
        if live ~= again then
            local live_lines, again_lines = {}, {}
            for line in string.gmatch(live, "[^\n]*") do live_lines[#live_lines + 1] = line end
            for line in string.gmatch(again, "[^\n]*") do again_lines[#again_lines + 1] = line end
            local n = 1
            while live_lines[n] == again_lines[n] do n = n + 1 end
            harness.expect(false, "replaying game " .. i .. " gives the same data. The data differs at:\n  live:   "
                .. string.sub(live_lines[n] or "", 1, 200)
                .. "\n  replay: " .. string.sub(again_lines[n] or "", 1, 200))
        end
    end
end

-- Runs a test, unless the command line names other tests. To run only some tests, give
-- part of their names, like this:
--     lua tests/test_kernel.lua panels
function harness.test(name, fn)
    if only and not string.find(name, only, 1, true) then return end
    harness.clear()
    out.saved, out.rule_updates = {}, {}
    made = {}
    current = name
    local ok, err = xpcall(fn, debug.traceback)
    if not ok then
        failures = failures + 1
        report_error(name, "", err)
        return
    end
    ok, err = xpcall(check_replays, debug.traceback)
    if not ok then
        failures = failures + 1
        report_error(name, "replaying failed: ", err)
    end
end

-- Reports the results of a test file's tests, and exits with an error if any failed
function harness.finish(file)
    if failures > 0 then
        print(failures .. " " .. file .. " test(s) failed")
        os.exit(1)
    end
    print(file .. ": ok")
end

return harness
