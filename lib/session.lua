-- Signed session cookies, which the login helper (auth.lua) gives people who log in,
-- and which the server checks to know who's connecting, without either keeping a list
-- of sessions. A session is its JSON in hex, ".", and the JSON's HMAC-SHA256 in hex.
local hmac = require("openssl.hmac")
local json = require("json")

local session = {}

-- Some bytes as hex, like 0xab as "ab"
function session.hex(s)
    return (string.gsub(s, ".", function(c) return string.format("%02x", string.byte(c)) end))
end

local function unhex(s)
    return (string.gsub(s, "..", function(h) return string.char(tonumber(h, 16)) end))
end

local function signature(key, text)
    return session.hex(hmac.new(key, "sha256"):final(text))
end

-- Whether two strings are equal, taking as long to tell no matter where they differ
local function same(a, b)
    if #a ~= #b then return false end
    local diff = 0
    for i = 1, #a do diff = diff | (string.byte(a, i) ~ string.byte(b, i)) end
    return diff == 0
end

-- A cookie value for someone with some ID and profile (see Game:set_profile), which is
-- good until some time
function session.sign(key, id, profile, expires)
    local text = json.encode({id=id, profile=profile, expires=expires})
    return session.hex(text) .. "." .. signature(key, text)
end

-- The ID and profile in a cookie value, or nil if it's forged, garbled or expired
function session.verify(key, value, now)
    local data, sig = string.match(value, "^(%x+)%.(%x+)$")
    if not data or #data % 2 ~= 0 then return nil end
    local text = unhex(data)
    if not same(signature(key, text), sig) then return nil end
    local s = json.decode(text)
    if type(s) ~= "table" or type(s.id) ~= "string" or type(s.profile) ~= "table"
        or type(s.expires) ~= "number" or s.expires <= (now or os.time()) then
        return nil
    end
    return s.id, s.profile
end

-- A cookie's value from a request's Cookie header, or nil
function session.cookie(header, name)
    for k, v in string.gmatch(header or "", "([^=;%s]+)=([^;]*)") do
        if k == name then return v end
    end
end

return session
