#!/usr/bin/env lua
-- The login helper: people log in with their Recurse Center account (with OAuth 2), and
-- get a signed session cookie (see lib/session.lua), which the game server checks. It
-- runs outside of the server's sandbox, because it needs the network and the app's
-- client secret, which the server can do without.
--
-- Usage: lua auth.lua --public-url https://example.com [--host 127.0.0.1] [--port 8081]
--                     [--secrets secrets.env]
--
-- The secrets file has RC_CLIENT_ID, RC_CLIENT_SECRET and SESSION_KEY. This serves
-- /login, which sends people to the Recurse Center to log in, and /auth/callback, where
-- it sends them back (which the app's redirect URI has to be), and everything else is
-- the game server's (see the Makefile's tunnel).
local dir = string.match(arg[0], "^(.*/)") or "./"
package.path = dir .. "lib/?.lua;" .. package.path

local http_server = require("http.server")
local http_headers = require("http.headers")
local http_request = require("http.request")
local http_util = require("http.util")
local rand = require("openssl.rand")
local json = require("json")
local session = require("session")
local read_secrets = require("secrets")

local RC = "https://www.recurse.com"

local config = {
    host="127.0.0.1",
    port=8081,
    secrets_file=dir.."secrets.env",
    timeout=10,               -- seconds to wait for the Recurse Center
    session_days=30,          -- how long people stay logged in
}

do
    local i = 1
    while i <= #arg do
        local flag, value = arg[i], arg[i + 1]
        if flag == "--host" then config.host = value
        elseif flag == "--port" then config.port = assert(tonumber(value), "--port needs a number")
        elseif flag == "--public-url" then config.public_url = string.gsub(value, "/$", "")
        elseif flag == "--secrets" then config.secrets_file = value
        else
            io.stderr:write("usage: lua auth.lua --public-url URL [--host HOST] [--port PORT] [--secrets FILE]\n")
            os.exit(1)
        end
        i = i + 2
    end
    if not config.public_url then
        io.stderr:write("auth.lua needs --public-url, like https://example.com\n")
        os.exit(1)
    end
end

local secrets = read_secrets(config.secrets_file)
for _, name in ipairs({"RC_CLIENT_ID", "RC_CLIENT_SECRET", "SESSION_KEY"}) do
    if not secrets[name] or secrets[name] == "" then
        io.stderr:write(config.secrets_file, " has no ", name, "\n")
        os.exit(1)
    end
end

local redirect_uri = config.public_url .. "/auth/callback"
local secure = string.match(config.public_url, "^https:") and "; Secure" or ""

local function log(...)
    io.stderr:write(os.date("[%H:%M:%S] auth: "), table.concat({...}, " "), "\n")
end

local function hex(s)
    return (string.gsub(s, ".", function(c) return string.format("%02x", string.byte(c)) end))
end

local function set_cookie(name, value, max_age, path)
    return string.format("%s=%s; Max-Age=%d; Path=%s; HttpOnly; SameSite=Lax%s", name, value, max_age, path, secure)
end

local function respond(stream, status, headers_list, body)
    local headers = http_headers.new()
    headers:append(":status", status)
    headers:append("cache-control", "no-store")
    for _, h in ipairs(headers_list) do headers:append(h[1], h[2]) end
    if body then
        headers:append("content-type", "text/plain; charset=utf-8")
        stream:write_headers(headers, false)
        stream:write_chunk(body, true)
    else
        stream:write_headers(headers, true)
    end
end

local function fail(stream, text)
    log(text)
    respond(stream, "400", {}, "Logging in didn't work: " .. text .. "\nTry again from the game's page.\n")
end

-- The JSON from a request to the Recurse Center, or nil and the problem
local function fetch_json(uri, form, token)
    local request = http_request.new_from_uri(uri)
    request.headers:upsert("accept", "application/json")
    if token then request.headers:upsert("authorization", "Bearer " .. token) end
    if form then
        request.headers:upsert(":method", "POST")
        request.headers:upsert("content-type", "application/x-www-form-urlencoded")
        request:set_body(http_util.dict_to_query(form))
    end
    local headers, stream = request:go(config.timeout)
    if not headers then return nil, tostring(stream) end
    local text = stream:get_body_as_string(config.timeout)
    if headers:get(":status") ~= "200" then
        return nil, uri .. " answered " .. headers:get(":status")
    end
    local value = json.decode(text or "")
    if type(value) ~= "table" then return nil, uri .. " didn't answer with JSON" end
    return value
end

-- The game's username for someone, which is their full name, like "AliceAardvark",
-- without what can't be in an @name, like spaces
local function username(profile)
    local full = type(profile.name) == "string" and profile.name
        or table.concat({tostring(profile.first_name or ""), tostring(profile.last_name or "")}, " ")
    local name = string.gsub(full, "[^%w_-]", "")
    if name == "" then name = "rc" .. tostring(profile.id) end
    return string.sub(name, 1, 40)
end

-- The batches someone was in, like "Fall 2, 2024; Summer 1, 2025", or nil if they
-- weren't in any
local function batches(profile)
    local names = {}
    for _, stint in ipairs(type(profile.stints) == "table" and profile.stints or {}) do
        local batch = type(stint) == "table" and stint.batch
        if type(batch) == "table" and type(batch.name) == "string" then names[#names + 1] = batch.name end
    end
    if #names > 0 then return table.concat(names, "; ") end
end

local function login(stream)
    local state = hex(rand.bytes(16))
    local query = http_util.dict_to_query({
        client_id=secrets.RC_CLIENT_ID, redirect_uri=redirect_uri, response_type="code", state=state,
    })
    respond(stream, "302", {
        {"location", RC .. "/oauth/authorize?" .. query},
        {"set-cookie", set_cookie("oauth_state", state, 600, "/auth")},
    })
end

local function callback(stream, request, query)
    local args = {}
    for k, v in http_util.query_args(query) do args[k] = v end
    if args.error then return fail(stream, "the Recurse Center said " .. args.error) end
    -- The state has to be the one that /login gave this browser, so that no one else can
    -- log someone in as them
    local state = session.cookie(request:get("cookie"), "oauth_state")
    if not (args.code and args.state and state and args.state == state) then
        return fail(stream, "the login expired or didn't come from here")
    end

    local token, err = fetch_json(RC .. "/oauth/token", {
        grant_type="authorization_code", code=args.code, redirect_uri=redirect_uri,
        client_id=secrets.RC_CLIENT_ID, client_secret=secrets.RC_CLIENT_SECRET,
    })
    if not token or type(token.access_token) ~= "string" then
        return fail(stream, err or "the Recurse Center didn't give an access token")
    end
    local me
    me, err = fetch_json(RC .. "/api/v1/profiles/me", nil, token.access_token)
    if not me or me.id == nil then return fail(stream, err or "the Recurse Center didn't say who you are") end

    local profile = {username=username(me)}
    if type(me.name) == "string" then profile.name = me.name end
    if type(me.image_path) == "string" and string.match(me.image_path, "^https://") then
        profile.image = me.image_path
    end
    if type(me.pronouns) == "string" and me.pronouns ~= "" then profile.pronouns = me.pronouns end
    if type(me.github) == "string" and me.github ~= "" then profile.github = me.github end
    if type(me.current_location) == "table" and type(me.current_location.name) == "string" then
        profile.location = me.current_location.name
    end
    profile.batches = batches(me)
    local id = "rc:" .. tostring(me.id)
    local max_age = config.session_days * 24 * 60 * 60
    log(id, profile.username, "logged in")
    respond(stream, "302", {
        {"location", "/"},
        {"set-cookie", set_cookie("session", session.sign(secrets.SESSION_KEY, id, profile, os.time() + max_age), max_age, "/")},
        {"set-cookie", set_cookie("oauth_state", "", 0, "/auth")},
    })
end

local function on_stream(_, stream)
    local request = stream:get_headers()
    if not request then return end
    local path, query = string.match(request:get(":path"), "^([^?]*)%??(.*)$")
    if request:get(":method") ~= "GET" then
        respond(stream, "405", {}, "Method not allowed\n")
    elseif path == "/login" then
        login(stream)
    elseif path == "/auth/callback" then
        callback(stream, request, query)
    else
        respond(stream, "404", {}, "Not found\n")
    end
end

local server = assert(http_server.listen({
    host=config.host, port=config.port, reuseaddr=true, tls=false, version=1.1,
    onstream=on_stream,
    onerror=function(_, _, op, err) log("http error:", tostring(op), tostring(err)) end,
}))
assert(server:listen())
log("listening on http://" .. config.host .. ":" .. config.port .. "/ for " .. config.public_url)
assert(server:loop())
