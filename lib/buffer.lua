
-- The text that the game's sandbox prints, collected for the log (see Game:handle_entry).
-- Once the buffer has MAX_OUTPUT bytes, it drops any text that's printed after that. The
-- server also cuts each message that it sends to its own max_output (see send in
-- server.lua).
local MAX_OUTPUT = 64 * 1024

local Buffer = {}
Buffer.__index = Buffer

function Buffer.new()
    return setmetatable({parts={}, size=0}, Buffer)
end

-- The buffer drops only the writes that come after it's full. So the last write can take
-- the buffer past MAX_OUTPUT. The server cuts the text down to size when it sends the
-- text.
function Buffer:write(text)
    if self.size < MAX_OUTPUT then
        self.parts[#self.parts + 1] = text
        self.size = self.size + #text
    end
end

-- The text that was written, without its final newline. The buffer then forgets
-- the text. Nomsu's (say $text) ends each line that it prints with a newline. Dropping the
-- final newline keeps the text from ending with a blank line.
function Buffer:flush()
    local text = table.concat(self.parts)
    self.parts, self.size = {}, 0
    return (string.gsub(text, "\n$", ""))
end

return Buffer
