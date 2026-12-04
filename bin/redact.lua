#!/usr/bin/env lua
-- Remove text from a game's whole record (see lib/redaction.lua). Stop the server first.
--
-- Usage: vendor/lua/lua bin/redact.lua [--database state/game.db]
--            (--entry N --field FIELD | --hash HEX | --text TEXT)
--            [--placeholder TEXT] [--export FILE] [--log FILE] [--stage 1|2]
--
-- --entry and --field pick the whole text value at a field of a journal entry, like
-- `--entry 12 --field request.args.1`. --hash picks every whole text value with a SHA-256
-- hash. --text picks an exact string inside any text value. --export writes the removed
-- values to a file before they leave the database, for evidence that the law requires.
-- --log is the operator's log (default: state/redactions.log), which keeps the time, the
-- entries and the hash, but never the text.
--
-- Without --stage, the command runs stage 1 and then stage 2. Stage 1 replaces the text
-- everywhere and takes it out of the file. Stage 2 replays the redacted journal and lists
-- the events whose shape changed. If stage 2 reports a problem, like a rule that no
-- longer loads, the text is already gone. Fix the problem with another redaction, like
-- one that replaces the whole statement with a comment, and run --stage 2 again.
if not transaction then
    io.stderr:write("The command needs the fork of Lua in vendor/lua. Run it with vendor/lua/lua.\n")
    os.exit(1)
end

local root = (string.match(arg[0], "^(.*/)") or "./") .. "../"
package.path = root .. "lib/?.lua;" .. root .. "lib/?/init.lua;" .. package.path

local Storage = require("storage")
local Game = require("nomic")
local redaction = require("redaction")

local options = {database=root .. "state/game.db", log=root .. "state/redactions.log"}
local i = 1
while i <= #arg do
    local flag, value = string.match(arg[i], "^%-%-(.*)$"), arg[i + 1]
    if not flag or value == nil then
        io.stderr:write("usage: vendor/lua/lua bin/redact.lua [--database FILE] (--entry N --field FIELD | "
            .. "--hash HEX | --text TEXT) [--placeholder TEXT] [--export FILE] [--log FILE] [--stage 1|2]\n")
        os.exit(1)
    end
    options[flag] = value
    i = i + 2
end

local storage = Storage.open(options.database)
local ok, err = pcall(function()
    if options.stage ~= "2" then
        local how = {entry=math.tointeger(tonumber(options.entry)), field=options.field, hash=options.hash,
            text=options.text}
        local replace, hash = redaction.target(storage, how, options.placeholder)
        local report = redaction.scrub(storage, replace, hash, options.export)
        redaction.note(options.log, report, os.time())
        print("Stage 1 changed " .. #report.entries .. " entries, " .. report.events .. " arguments of events and "
            .. report.rows .. " other rows.")
    end
    if options.stage ~= "1" then
        local differences, problems = redaction.rebuild(storage, function(log)
            Game.new({history=storage:history(), event_log=storage.events, direct_messages=storage.direct_messages,
                record=function() end, tell=function() end, rules_changed=function() end, replay=true, log=log})
        end)
        for _, problem in ipairs(problems) do print("Problem: " .. problem) end
        for _, difference in ipairs(differences) do print("Changed: " .. difference) end
        print("Stage 2 replayed the journal with " .. #problems .. " problems and " .. #differences
            .. " changed events.")
    end
end)
storage:close()
if not ok then
    io.stderr:write(tostring(err), "\n")
    os.exit(1)
end
