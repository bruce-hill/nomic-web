
-- What some code prints, collected to send as one reply (see Game:submit), or to log.
-- Once it has MAX_OUTPUT bytes, what's printed after that is dropped. The server also
-- cuts each message it sends to its own max_output (see send in server.lua).
local MAX_OUTPUT = 64 * 1024

local Buffer = {}
Buffer.__index = Buffer

function Buffer.new()
    return setmetatable({parts={}, size=0}, Buffer)
end

-- Only what's written after it's full is dropped, so the last write can take it past
-- MAX_OUTPUT, which the server cuts down to size when it sends it
function Buffer:write(text)
    if self.size < MAX_OUTPUT then
        self.parts[#self.parts + 1] = text
        self.size = self.size + #text
    end
end

-- What was written, which it then forgets, without the newline that ends each line
-- that Nomsu's (say $text) prints, so that the last line doesn't end with a blank one
function Buffer:flush()
    local text = table.concat(self.parts)
    self.parts, self.size = {}, 0
    return (string.gsub(text, "\n$", ""))
end

return Buffer
