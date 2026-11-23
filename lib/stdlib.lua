-- General-purpose actions for text and lists, by stub. Nothing here is about the game, so
-- the rules can use these actions without defining them. The rules' limits count these
-- functions' instructions like the rules' own instructions. Each pattern here matches in
-- time linear in the text's length.
local Text = require("text")

local stdlib = {}

-- Text without whitespace at the start or the end
stdlib["1 with whitespace trimmed"] = function(text)
    return string.match(Text(text), "^%s*(.*%S)") or ""
end

-- The first line of some text that isn't blank, without whitespace at the start or the
-- end, or nil if every line is blank
stdlib["the first nonblank line of"] = function(text)
    for line in string.gmatch(Text(text), "[^\n]+") do
        local trimmed = string.match(line, "^%s*(.*%S)")
        if trimmed then return trimmed end
    end
    return nil
end

-- Text cut short to at most some number of bytes. The text is cut after the last word that
-- fits, if a word fits. Otherwise the text is cut between two UTF-8 characters. Text that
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

return stdlib
