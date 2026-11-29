-- The text that the game's sandbox prints, collected for the log (see Game:handle_entry).
-- Once the buffer has MAX_OUTPUT bytes, it drops the writes that come after. So the last
-- write can take the buffer past MAX_OUTPUT.
local MAX_OUTPUT = 64 * 1024

local Buffer = {}
Buffer.__index = Buffer

function Buffer.new()
    return setmetatable({parts={}, size=0}, Buffer)
end

function Buffer:write(text)
    if self.size < MAX_OUTPUT then
        self.parts[#self.parts + 1] = text
        self.size = self.size + #text
    end
end

-- The text that was written, without its final newline, and then the buffer forgets it.
-- Nomsu's (say $text) ends each line with a newline, and the text shouldn't end with a
-- blank line.
function Buffer:flush()
    local text = table.concat(self.parts)
    self.parts, self.size = {}, 0
    return (string.gsub(text, "\n$", ""))
end

return Buffer
