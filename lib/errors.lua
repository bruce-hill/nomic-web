-- Errors from Nomsu code. errors.short gives an error as people see it, and
-- errors.describe gives an error as the server's log keeps it.
local errors = {}

local GENERIC_TITLES = {Error=true, Failure=true, Denied=true, ["Compile error"]=true, ["Parse error"]=true}

-- Nomsu's error messages show the code around the error. This function keeps only the
-- message.
function errors.short(err)
    if type(err) == "table" and err.limit then
        return "That went over the " .. tostring(err.limit) .. " limit."
    end
    err = string.gsub(tostring(err), "\027%[[%d;]*m", "")
    -- Nomsu raises parse errors from Lua, so a parse error starts with a Lua file and line,
    -- like "nomsu_compiler.lua:367: "
    err = string.gsub(err, "^[^\n]-%.lua:%d+: ", "")
    -- When Lua can't compile the code that Nomsu generated, the message comes after the
    -- generated code. The message starts with the code's source, like
    -- "<anonymous file #3>[1:5]:2: ".
    if string.match(err, "^Failed to compile generated code:") then
        local message = string.match(err, "\n\n[^\n]-:%d+: ([^\n]*)") or string.match(err, "\n\n([^\n]*)")
        return "Couldn't compile this code: " .. (message or "unknown error")
    end
    -- Otherwise, the message is in a box under the code. The message is indented two
    -- spaces and wrapped across lines, and a suggestion can follow the message. When the
    -- Lua that Nomsu generated won't load, the box shows the generated Lua and then Lua's
    -- error message.
    local lua_says = string.match(err, "\n  Lua says: (.-)\n  Suggestion:")
    if lua_says then
        return "Couldn't compile this code: " .. string.match(string.gsub(lua_says, "%s+", " "), "^(.-) ?$")
    end
    local first_line = string.match(err, "[^\n]*")
    local words = {}
    for line in string.gmatch(err, "[^\n]+") do
        -- Nomsu pads the lines of code around the error to line them up, like "  7|    stop"
        local text = not string.match(line, "^%s*%d+|") and string.match(line, "^  (%S.-)%s*$")
        if text and string.match(text, "^Suggestion:") then break end
        if text then words[#words + 1] = text
        elseif #words > 0 then break end
    end
    local message = #words > 0 and table.concat(words, " ") or first_line
    -- A Lua error in Nomsu's compiler starts with the compiler's file and line, like
    -- "/usr/local/share/nomsu/8.0.0/nomsu_compiler.lua:168: ". People can't use the
    -- file's location, and a denial that quotes the message would break the long path
    -- apart.
    message = string.gsub(message, "^%S-%.lua:%d+: ", "")
    -- (fail "Title: message") puts the title before the error's location, like
    -- "Title at <anonymous file #3>:6,18". This function keeps the titles that aren't
    -- Nomsu's usual titles.
    local title = string.match(first_line, "^(.-) at .-:%d+,%d+$")
    if #words > 0 and title and not GENERIC_TITLES[title] then
        message = title .. ": " .. message
    end
    return message
end

-- The whole text of an error, for the server's log. Unlike errors.short, this function
-- keeps the code around the error.
function errors.describe(err)
    if type(err) == "table" and err.limit then return "went over the " .. tostring(err.limit) .. " limit" end
    return tostring(err)
end

-- Whether an error comes from (deny $reason). The rules deny things that people try to do,
-- so these errors are part of playing the game. A denial has the title "Denied".
function errors.is_denial(err)
    if type(err) ~= "string" then return false end
    local first_line = string.match(string.gsub(err, "\027%[[%d;]*m", ""), "[^\n]*")
    return string.match(first_line, "^Denied at .-:%d+,%d+$") ~= nil
end

-- An error as the server's log keeps it. The log keeps only the reason of a denial,
-- because a denial isn't a problem with the server or the rules.
function errors.for_log(err)
    return errors.is_denial(err) and errors.short(err) or errors.describe(err)
end

return errors
