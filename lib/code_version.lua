-- The version of the code that makes the game's data from the history. The version
-- depends on the kernel, on the versions of Nomsu and Lua, and on the files with the code
-- that handles entries and keeps the game's data: sandbox.lua, kernel_macros.lua,
-- stdlib.lua, rule_analysis.lua, views.lua, timers.lua, events.lua, enactment_log.lua,
-- timer_log.lua, profile_log.lua, game_info.lua and store.lua. When the version changes,
-- the game replays the whole history with the new code (see Game.new). Change FORMAT by
-- hand when the game's data changes in a way that the code's text doesn't show. The game
-- refuses a database whose data has another format (see Game.new). The result is {hash,
-- format}. `hash` is the version as hexadecimal text.
local Sandbox = require("sandbox")
local digest = require("openssl.digest")

local FORMAT = 2
local HERE = string.match(debug.getinfo(1, "S").source, "^@(.*/)") or "./"

local function read(name)
    local f = assert(io.open(HERE .. name, "rb"))
    local text = f:read("a")
    f:close()
    return text
end

local parts = {"format " .. FORMAT, Sandbox.KERNEL, table.concat(require("nomsu_version"), "."), _VERSION}
for _, name in ipairs({"sandbox.lua", "kernel_macros.lua", "stdlib.lua", "rule_analysis.lua", "views.lua", "timers.lua",
        "events.lua", "enactment_log.lua", "timer_log.lua", "profile_log.lua",
        "game_info.lua", "store.lua"}) do
    parts[#parts + 1] = read(name)
end

local hash = digest.new("sha256"):final(table.concat(parts, "\0"))
return {hash=(string.gsub(hash, ".", function(c) return string.format("%02x", string.byte(c)) end)),
    format=tostring(FORMAT)}
