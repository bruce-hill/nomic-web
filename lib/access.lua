-- The people who can connect to the game, and the files that the server serves (see
-- server.lua).
local http_util = require("http.util")
local session = require("session")

local access = {}

local CONTENT_TYPES = {
    html="text/html; charset=utf-8",
    css="text/css; charset=utf-8",
    js="text/javascript; charset=utf-8",
    svg="image/svg+xml",
    txt="text/plain; charset=utf-8",
}

-- The file for a request's path and the file's content type. The file's path is relative
-- to static/, like "/index.html". The result is nil if the path isn't one of the page's
-- files. A path can only have plain names, so ".." can't reach outside of static/.
function access.static_file(path)
    if path == "/" then path = "/index.html" end
    if path == "/.well-known/security.txt" then path = "/security.txt" end
    local ext = string.match(path, "^/[%w_-]+[%w_/-]*%.(%w+)$")
    if not (ext and CONTENT_TYPES[ext]) then return nil end
    return path, CONTENT_TYPES[ext]
end

-- Whether a request comes from this site's own page. This function compares the
-- request's Origin header with the host that the request was sent to. The check stops
-- other sites' pages from connecting with the cookies of the people who visit those pages.
function access.same_origin(origin, host)
    return origin ~= nil and host ~= nil and string.match(origin, "^https?://(.*)$") == host
end

-- The person who's connecting. This function reads the session cookie in the Cookie
-- header and checks the cookie with `session_key`. If there's no valid cookie and
-- `guests` is true, the person can be a guest with the name in the query of the
-- WebSocket's URL. The result is the person's ID and profile (see Game:set_profile), or
-- nil and the problem. The problem is "" if the person hasn't tried to log in.
function access.identify(cookie_header, query, session_key, guests)
    if session_key then
        local value = session.cookie(cookie_header, "session")
        local id, profile = session.verify(session_key, value or "")
        if id then return id, profile end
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
