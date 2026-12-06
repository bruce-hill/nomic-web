-- Checks that redaction removes text from every table and from the database's file, and
-- that the handles stay the same (see lib/redaction.lua)
package.path = "tests/?.lua;" .. package.path
local h = require("harness")
local Storage = require("storage")
local Game = require("nomic")
local redaction = require("redaction")
-- The games in these tests play the kernel's test rules (see tests/test_kernel.lua)
h.rules = require("kernel").starting_rules("tests/rules")

local expect, ignore = h.expect, h.ignore

local path = os.tmpname()
os.remove(path)
path = path .. ".db"
local function clean()
    for _, suffix in ipairs({"", "-wal", "-shm"}) do os.remove(path .. suffix) end
end

-- A saved game on a new database, with alice and bob
local function saved_game()
    clean()
    local storage = Storage.open(path)
    local game
    game = Game.new(h.options({event_log=storage.events,
        record=function(entry) storage:append(#game.history, entry) end}))
    for _, name in ipairs({"alice", "bob"}) do game:set_profile(name, {username=name}) end
    return storage, game
end

-- Whether any table of the database, or the database's files, has some text
-- (Each loop runs to its end, so that SQLite finishes each statement before VACUUM.)
local function in_tables(storage, text)
    local names, found = {}, nil
    for name in storage.db:urows("SELECT name FROM sqlite_master WHERE type = 'table'") do names[#names + 1] = name end
    for _, name in ipairs(names) do
        for row in storage.db:rows("SELECT * FROM " .. name) do
            for _, value in pairs(row) do
                if type(value) == "string" and string.find(value, text, 1, true) then found = name end
            end
        end
    end
    return found
end
local function in_files(text)
    for _, suffix in ipairs({"", "-wal"}) do
        local f = io.open(path .. suffix, "rb")
        if f then
            local bytes = f:read("a")
            f:close()
            if string.find(bytes, text, 1, true) then return path .. suffix end
        end
    end
end

-- The game that a restarted server makes from the database
local function replayed(storage)
    return Game.new(h.options({history=storage:history(), event_log=storage.events,}))
end

-- Redacting a message, a rule's code, a long text and a private event leaves the same
-- handles
do
    local storage, game = saved_game()
    h.submit(game, "bob", "this is ILLEGAL", ignore, "(Room 1)")
    h.submit(game, "alice", 'enact the code:\n    (secret phrase) means "ILLEGAL words"', ignore, "(Room 1)")
    h.submit(game, "bob", string.rep("long ", 100) .. "ILLEGAL" .. string.rep(" text", 100), ignore, "(Room 1)")
    h.submit(game, "alice", 'enact the code:\n    ($p noted $t) is a private event with checks: do nothing\n'
        .. '    when $p says (note $t): $p noted $t', ignore, "(Room 1)")
    game:answer("bob", {type="note", args={n=1, "a private ILLEGAL note"}})
    h.submit(game, "bob", "fine", ignore, "(Room 1)")
    local before = h.fingerprint(game)
    local messages = #h.recent(game, "alice")
    expect(in_tables(storage, "ILLEGAL"), "the text starts in the database")
    local replace, hash = redaction.target(storage, {text="ILLEGAL"})
    local report = redaction.scrub(storage, replace, hash)
    expect(#report.entries == 4 and report.events == 5, "stage 1 changes the entries and the events (got "
        .. #report.entries .. " entries and " .. report.events .. " arguments)")
    expect(not in_tables(storage, "ILLEGAL") and not in_files("ILLEGAL"),
        "stage 1 removes the text from every table and from the file")
    local differences, problems = redaction.rebuild(storage, function(log)
        Game.new(h.options({history=storage:history(), event_log=storage.events,
            replay=true, log=log}))
    end)
    expect(#differences == 0 and #problems == 0, "stage 2 replays the journal with the same shape (got "
        .. table.concat(differences, "; ") .. table.concat(problems, "; ") .. ")")
    local after = replayed(storage)
    local texts = {}
    for _, message in ipairs(h.recent(after, "alice")) do texts[#texts + 1] = message.text end
    expect(#texts == messages and texts[1] == "this is [removed]" and texts[#texts] == "fine",
        "the messages keep their places, with the placeholder")
    expect(h.inspect(after, "print (secret phrase)") == "[removed] words", "a rule keeps working with the placeholder")
    expect(h.fingerprint(after) ~= before and not in_tables(storage, "ILLEGAL") and not in_files("ILLEGAL"),
        "stage 2 brings no text back")
    storage:close()
end

-- Redaction finds text in an attestation's fields, in a table that an attestation keeps,
-- in text that only starts like an attestation, and in a table's keys
do
    local blob = require("attestation_blob")
    local storage, game = saved_game()
    local attestation = blob.make("key", {time=1, owner="alice", recipients={"bob"}, stub="noted",
        args={n=2, 'she said "SECRET"', {note='a "SECRET" b'}}}, function() end)
    h.submit(game, "bob", attestation, ignore, "(Room 1)")
    h.submit(game, "bob", blob.HEADER .. 'not really "SECRET"', ignore, "(Room 1)")
    h.submit(game, "alice", 'enact the code:\n    ($p noted $t) is a private event with checks: do nothing\n'
        .. '    when $p says (note $t): $p noted $t', ignore, "(Room 1)")
    game:answer("bob", {type="note", args={n=1, {['a "SECRET" key']=1}}})
    local replace, hash = redaction.target(storage, {text='"SECRET"'})
    redaction.scrub(storage, replace, hash)
    expect(not in_tables(storage, "SECRET") and not in_files("SECRET"),
        "stage 1 removes the text from attestations, fake attestations and keys")
    local kept
    for text in storage.db:urows("SELECT entry FROM journal") do
        local entry = require("plain_data").deserialize(text)
        local value = entry.request and entry.request.args and entry.request.args[1]
        if type(value) == "string" and string.find(value, "removed 1", 1, true) then kept = value end
    end
    expect(kept and select(2, blob.read("key", kept, function(id) return id end))
        == "Some of that attestation's text was removed.", "the attestation says that its text was removed")
    storage:close()
end

-- A whole value that the operator picks by its entry and field is blocked from then on
do
    local storage, game = saved_game()
    h.submit(game, "bob", "a doxxing post", ignore, "(Room 1)")
    local entry = #game.history
    storage:close()
    storage = Storage.open(path)
    local replace, hash = redaction.target(storage, {entry=entry, field="request.args.1"})
    redaction.scrub(storage, replace, hash)
    game = replayed(storage)
    local problems = {}
    h.submit(game, "bob", "a doxxing post", function(text, kind) if kind == "error" then problems[1] = text end end,
        "(Room 1)")
    expect(problems[1] == "That text was removed from the game, so it can't be sent again.",
        "the game refuses a value on the blocklist")
    expect(not in_files("a doxxing post"), "the refused value isn't saved")
    storage:close()
end

-- If a rule fails to load after stage 1, the text is already gone, and stage 2 reports
-- the problem
do
    local storage, game = saved_game()
    h.submit(game, "alice", 'enact the code:\n    (BREAKME phrase) means "ok"', ignore, "(Room 1)")
    local replace, hash = redaction.target(storage, {text="BREAKME"}, "((")
    redaction.scrub(storage, replace, hash)
    local _, problems = redaction.rebuild(storage, function(log)
        Game.new(h.options({history=storage:history(), event_log=storage.events,
            replay=true, log=log}))
    end)
    expect(#problems > 0, "stage 2 reports a rule that fails to load")
    expect(not in_tables(storage, "BREAKME") and not in_files("BREAKME"), "a failed stage 2 leaves no text")
    storage:close()
end

-- A person can send only so many bytes in a day
h.test("daily quota", function()
    local game = h.new_game(nil, nil, nil, {daily_bytes=200})
    h.join(game, "alice")
    local problems = {}
    local function reply(text, kind) if kind == "error" then problems[#problems + 1] = text end end
    h.submit(game, "alice", string.rep("a", 120), reply, "(Room 1)")
    h.submit(game, "alice", string.rep("b", 120), reply, "(Room 1)")
    expect(problems[1] == "You've sent as much as you can today. Try again tomorrow.",
        "the game refuses a request over the daily quota")
end)

clean()
h.finish("redaction")
