-- The version of the code that makes the game's data from the history. The version
-- depends on the kernel, on the versions of Nomsu and Lua, and on the Lua files in the kernel,
-- sandbox and storage folders and in the folder above them.
-- When the version changes, the game replays the whole history with the new code (see
-- Game.new). Change FORMAT by hand when the game's data changes in a way that the code's
-- text doesn't show. The result is {hash}, which is the version as hexadecimal text.
local Kernel = require("kernel")
local sha256 = require("hex").sha256

local FORMAT = 5
local HERE = string.match(debug.getinfo(1, "S").source, "^@(.*/)") or "./"

local parts = {"format " .. FORMAT, Kernel.KERNEL, table.concat(require("nomsu_version"), "."), _VERSION}
local files = assert(io.popen("cat " .. HERE .. "*.lua " .. HERE .. "../*.lua " .. HERE .. "../sandbox/*.lua "
    .. HERE .. "../storage/*.lua"))
parts[#parts + 1] = files:read("a")
files:close()

return {hash=sha256(table.concat(parts, "\0"))}
