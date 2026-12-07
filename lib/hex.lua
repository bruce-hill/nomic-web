-- Bytes as hexadecimal text, like 0xab as "ab"
local digest = require("openssl.digest")

local hex = {}

function hex.encode(bytes)
    return (string.gsub(bytes, ".", function(c) return string.format("%02x", string.byte(c)) end))
end

-- The bytes of some hexadecimal text. The text has an even number of hex digits.
function hex.decode(text)
    return (string.gsub(text, "..", function(h) return string.char(tonumber(h, 16)) end))
end

-- The SHA-256 hash of some text, in hex
function hex.sha256(text) return hex.encode(digest.new("sha256"):final(text)) end

return hex
