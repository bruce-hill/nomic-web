-- General-purpose actions for text, lists and lengths of time, by stub. Nothing here is
-- about the game, so the rules can use these actions without defining them. The rules'
-- limits count these functions' instructions like the rules' own instructions. Each
-- function here takes time linear in the length of its text, since the limits don't count
-- the time inside Lua's string functions.
local Text = require("text")
local views = require("views")

local stdlib = {}

-- Text without whitespace at the start or the end
stdlib["1 with whitespace trimmed"] = function(text) return views.trimmed(Text(text)) end

-- The first line of some text that isn't blank, without whitespace at the start or the
-- end, or nil if every line is blank
stdlib["the first nonblank line of"] = function(text)
    for line in string.gmatch(Text(text), "[^\n]+") do
        local trimmed = views.trimmed(line)
        if trimmed ~= "" then return trimmed end
    end
    return nil
end

-- The number of Unicode codepoints in some text, like 1 for "🐱" and 2 for "👍🏽". Each
-- byte that isn't part of valid UTF-8 counts as one codepoint.
stdlib["the number of codepoints in"] = function(text)
    text = Text(text)
    local count, at = 0, 1
    while at <= #text do
        local length, bad = utf8.len(text, at)
        if length then return count + length end
        count, at = count + utf8.len(text, at, bad - 1) + 1, bad + 1
    end
    return count
end

-- Text cut short to at most some number of bytes. The text is cut after the last word that
-- fits, if a word fits. Otherwise the text is cut between two UTF-8 codepoints. Text that
-- fits isn't changed.
stdlib["1 cut short to 2 bytes"] = function(text, most)
    text = Text(text)
    if type(most) ~= "number" then error("The most bytes has to be a number, like 48.", 0) end
    if #text <= most then return text end
    if most < 1 then return "" end
    local words = string.match(string.sub(text, 1, most + 1), "^(.*%S)%s")
    if words then return words end
    return string.sub(text, 1, utf8.offset(text, 0, most + 1) - 1)
end

-- Items joined into a phrase with a conjunction, like "a, b and c" or "a or b"
stdlib["1 joined in a phrase with"] = function(items, conjunction)
    local texts = {}
    for i, item in ipairs(items) do texts[i] = Text(item) end
    if #texts < 2 then return texts[1] or "" end
    local last = table.remove(texts)
    return table.concat(texts, ", ") .. " " .. Text(conjunction) .. " " .. last
end

-- A short summary of some Nomsu code, like "when $p says (foo)…" (see views.summary). The
-- summary shows at most some number of codepoints.
stdlib["the summary of the code 1 in 2 codepoints"] = function(code, most)
    if type(most) ~= "number" then error("The most codepoints has to be a number, like 48.", 0) end
    return views.summary(Text(code), most)
end

-- Lengths of time, in seconds, like (the time of $handle). For example, (how long
-- proposals stay open) can mean (7 days).
local UNITS = {{"day", 86400}, {"hour", 3600}, {"minute", 60}, {"second", 1}}
for _, unit in ipairs(UNITS) do
    local word, seconds = unit[1], unit[2]
    local function length(n) return n * seconds end
    stdlib["1 " .. word], stdlib["1 " .. word .. "s"] = length, length
end

-- A length of time as text, like "2 hours, 3 minutes". The time is rounded up to whole
-- seconds.
stdlib["how long 1 is"] = function(seconds)
    if type(seconds) ~= "number" then error("A length of time has to be a number of seconds, like 60.", 0) end
    local left = math.ceil(seconds)
    local parts = {}
    for _, unit in ipairs(UNITS) do
        local word, size = unit[1], unit[2]
        local n = left // size
        if n > 0 then
            parts[#parts + 1] = n .. " " .. word .. (n == 1 and "" or "s")
            left = left - n * size
        end
    end
    if #parts == 0 then return "0 seconds" end
    return table.concat(parts, ", ")
end

return stdlib
