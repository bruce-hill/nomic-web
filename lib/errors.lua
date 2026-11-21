-- Errors from Nomsu code, as people see them (short) and as the server's log keeps them
-- (describe).
local errors = {}

local GENERIC_TITLES = {Error=true, Failure=true, ["Compile error"]=true, ["Parse error"]=true}

-- Nomsu's error messages show the code where the error happened. Just keep the message,
-- and whether the error was that the code couldn't be compiled.
function errors.short(err)
    if type(err) == "table" and err.limit then
        return "That went over the " .. tostring(err.limit) .. " limit."
    end
    err = string.gsub(tostring(err), "\027%[[%d;]*m", "")
    -- Nomsu raises parse errors from Lua, so they start with where, like "nomsu_compiler.lua:367: "
    err = string.gsub(err, "^[^\n]-%.lua:%d+: ", "")
    -- When Lua can't compile the code that Nomsu made, the message comes after that code,
    -- and starts with where the code came from, like "<anonymous file #3>[1:5]:2: "
    if string.match(err, "^Failed to compile generated code:") then
        local message = string.match(err, "\n\n[^\n]-:%d+: ([^\n]*)") or string.match(err, "\n\n([^\n]*)")
        return "Couldn't compile this code: " .. (message or "unknown error"), true
    end
    -- Otherwise the message is in a box under the code, indented two spaces and wrapped
    -- across lines, and it can be followed by a suggestion. When the Lua that Nomsu made
    -- won't load, the box shows that Lua, then what Lua says about it.
    local lua_says = string.match(err, "\n  Lua says: (.-)\n  Suggestion:")
    if lua_says then
        return "Couldn't compile this code: " .. string.match(string.gsub(lua_says, "%s+", " "), "^(.-) ?$"), true
    end
    local first_line = string.match(err, "[^\n]*")
    local words = {}
    for line in string.gmatch(err, "[^\n]+") do
        -- Lines of the code around the error, like "  7|    stop", are padded to line up
        local text = not string.match(line, "^%s*%d+|") and string.match(line, "^  (%S.-)%s*$")
        if text and string.match(text, "^Suggestion:") then break end
        if text then words[#words + 1] = text
        elseif #words > 0 then break end
    end
    local message = #words > 0 and table.concat(words, " ") or first_line
    -- (fail "Title: message") puts the title before where the error happened, like
    -- "Title at <anonymous file #3>:6,18", so keep titles that aren't Nomsu's usual ones
    local title = string.match(first_line, "^(.-) at .-:%d+,%d+$")
    if #words > 0 and title and not GENERIC_TITLES[title] then
        message = title .. ": " .. message
    end
    return message, string.find(first_line, "Parse error at", 1, true) ~= nil
        or string.find(first_line, "Compile error at", 1, true) ~= nil
end

-- The whole of an error, for the server's log, which (unlike what people see) keeps the
-- code where it happened
function errors.describe(err)
    if type(err) == "table" and err.limit then return "went over the " .. tostring(err.limit) .. " limit" end
    return tostring(err)
end

return errors
