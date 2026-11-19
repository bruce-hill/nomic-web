-- Who can connect to the game, and which files it serves (see server.lua).
local http_util = require("http.util")
local session = require("session")
local rc_profile = require("rc_profile")

local access = {}

local CONTENT_TYPES = {
    html="text/html; charset=utf-8",
    css="text/css; charset=utf-8",
    js="text/javascript; charset=utf-8",
    svg="image/svg+xml",
    txt="text/plain; charset=utf-8",
}

-- The file for a request's path, relative to static/, like "/index.html", and its content
-- type, or nil if it isn't one of the page's files. Only plain names are allowed, so that
-- ".." can't reach outside of static/.
function access.static_file(path)
    if path == "/" then path = "/index.html" end
    if path == "/.well-known/security.txt" then path = "/security.txt" end
    local ext = string.match(path, "^/[%w_-]+[%w_/-]*%.(%w+)$")
    if not (ext and CONTENT_TYPES[ext]) then return nil end
    return path, CONTENT_TYPES[ext]
end

-- Whether a request comes from this site's own page, from its Origin header and the host
-- it was sent to, so that other sites' pages can't connect with the cookies of someone
-- who visits them
function access.same_origin(origin, host)
    return origin ~= nil and host ~= nil and string.match(origin, "^https?://(.*)$") == host
end

-- Who's connecting, from their session cookie (in the Cookie header), checked with
-- `session_key`, or if `guests` is true, from the name in the query of their WebSocket's
-- URL: their ID and profile (see Game:set_profile), or nil and the problem (which is ""
-- if they haven't tried to log in).
function access.identify(cookie_header, query, session_key, guests)
    if session_key then
        local value = session.cookie(cookie_header, "session")
        local id, profile = session.verify(session_key, value or "")
        if id then
            id = rc_profile.fixed_id(id)
            -- The username is made from their full name again, so that it's made the way it
            -- is now even if they logged in before that changed
            if type(profile.name) == "string" then
                profile.username = rc_profile.username({id=string.match(id, "^rc:(.*)$"), name=profile.name})
            end
            return id, profile
        end
    end
    local name
    for k, v in http_util.query_args(query or "") do
        if k == "name" then name = v end
    end
    if not (guests and name) then return nil, "" end
    if not (#name >= 1 and #name <= 20 and string.match(name, "^[%w_-]+$")) then
        return nil, "Usernames must be 1-20 letters, digits, '_' or '-'"
    end
    return "guest:" .. name, {username=name}
end

return access
