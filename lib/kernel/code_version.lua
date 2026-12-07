-- The version of the code that makes the game's data from the history. The version
-- depends on the kernel, on the versions of Nomsu and Lua, and on the files in FILES. The
-- paths in FILES are relative to this file.
-- When the version changes, the game replays the whole history with the new code (see
-- Game.new). Change FORMAT by hand when the game's data changes in a way that the code's
-- text doesn't show. The result is {hash}, which is the version as hexadecimal text.
local Kernel = require("kernel")
local sha256 = require("hex").sha256

local FORMAT = 5
local FILES = {"../sandbox/init.lua", "init.lua", "actions.lua", "../tables.lua", "reading.lua", "enactment.lua",
    "analysis.lua", "views.lua", "timers.lua", "../storage/events.lua", "../plain_data.lua", "../hex.lua"}
local HERE = string.match(debug.getinfo(1, "S").source, "^@(.*/)") or "./"

local parts = {"format " .. FORMAT, Kernel.KERNEL, table.concat(require("nomsu_version"), "."), _VERSION}
for _, name in ipairs(FILES) do
    local f = assert(io.open(HERE .. name, "rb"))
    parts[#parts + 1] = f:read("a")
    f:close()
end

return {hash=sha256(table.concat(parts, "\0"))}
