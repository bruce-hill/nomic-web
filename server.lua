#!/usr/bin/env lua
-- A multiplayer game of Nomic: players connect over WebSockets and send Nomsu
-- code, and the rules of the game (which are also Nomsu code) decide what it does.
--
-- Usage: lua server.lua [--host 127.0.0.1] [--port 8080] [--history state/history.lua]
--
-- Everything that happens in the game is appended to the history file and replayed
-- on startup. Delete it to start a fresh game.
local dir = string.match(arg[0], "^(.*/)") or "./"
package.path = dir .. "lib/?.lua;" .. package.path

local http_server = require("http.server")
local http_headers = require("http.headers")
local http_util = require("http.util")
local websocket = require("http.websocket")
local condition = require("cqueues.condition")
local json = require("json")
local Game = require("nomic")
local History = require("history")

local config = {
    host="127.0.0.1",
    port=8080,
    history_file=dir.."state/history.lua",
    max_message=64 * 1024,  -- largest code submission accepted, in bytes
    max_output=64 * 1024,   -- longest single message sent to a client
    send_timeout=10,        -- drop clients that stop reading for this many seconds
}

do
    local i = 1
    while i <= #arg do
        local flag, value = arg[i], arg[i + 1]
        if flag == "--host" then config.host = value
        elseif flag == "--port" then config.port = assert(tonumber(value), "--port needs a number")
        elseif flag == "--history" then config.history_file = value
        else
            io.stderr:write("usage: lua server.lua [--host HOST] [--port PORT] [--history FILE]\n")
            os.exit(1)
        end
        i = i + 2
    end
end

local function log(...)
    io.stderr:write(os.date("[%H:%M:%S] "), table.concat({...}, " "), "\n")
end

local by_name = {}       -- username -> connection
local user_order = {}    -- usernames in join order

-- Messages are queued and written by each connection's own coroutine, so that
-- game code never waits on a slow client.
local function queue_json(conn, value)
    conn.out[#conn.out + 1] = json.encode(value)
    conn.wake:signal()
end

local function write_messages(conn)
    while true do
        local text = table.remove(conn.out, 1)
        if text then
            if not conn.ws:send(text, "text", config.send_timeout) then break end
        elseif conn.closed then
            return
        else
            conn.wake:wait()
        end
    end
    -- The client isn't reading. Shutting down the socket ends its read loop.
    if conn.ws.readyState < 3 then conn.ws.socket:shutdown("rw") end
end

local function broadcast(value)
    for _, name in ipairs(user_order) do
        queue_json(by_name[name], value)
    end
end

-- Sends some text to one player: a reply to some code, of some kind ("input", "result"
-- or "error", from the player who ran it), or a message from the game, which is "chat" if a player said it (see
-- Game.new's tell). Messages from the game have a seq (their position in the game's
-- history), so a client that reconnects can skip the ones it already has.
local function send(name, text, kind, message)
    local conn = by_name[name]
    if not conn then return false end
    if #text > config.max_output then
        text = string.sub(text, 1, config.max_output) .. "\n... (truncated)"
    end
    message = message or {}
    queue_json(conn, {type="message", kind=kind, text=text, from=message.from, private=message.private,
        seq=message.seq, time=message.time})
    return true
end

local function tell(name, message)
    return send(name, message.text, message.from and "chat" or "announce", message)
end

local function valid_name(name)
    return name and #name >= 1 and #name <= 20 and string.match(name, "^[%w_-]+$")
end

local game = nil

-- Who's online, and everyone who has joined the game (which clients complete @names from)
local function broadcast_users()
    broadcast({type="users", users=user_order, players=game:players()})
end

local function respond(stream, status, content_type, body)
    local headers = http_headers.new()
    headers:append(":status", status)
    headers:append("content-type", content_type)
    stream:write_headers(headers, false)
    stream:write_chunk(body, true)
end

local function play(server, ws, name)
    local conn = {ws=ws, name=name, out={}, wake=condition.new()}
    by_name[name] = conn
    user_order[#user_order + 1] = name
    server.cq:wrap(write_messages, conn)
    log(name, "connected")
    queue_json(conn, {type="welcome", name=name, seq=#game.history})
    queue_json(conn, {type="rules", rules=game:rules(), links=game:rule_links(), replaced=game:replaced()})
    queue_json(conn, {type="actions", actions=game:actions(), rule_actions=game:rule_actions()})
    queue_json(conn, {type="panels", panels=game:panels(name)})
    for _, said in ipairs(game.recent) do
        if said.to == nil or said.to == name then tell(name, said) end
    end
    -- Like submitting, joining must not skip the cleanup below if it fails
    local ok, err = xpcall(game.join, debug.traceback, game, name, function(text, kind) send(name, text, kind) end)
    if not ok then log("internal error:", tostring(err)) end
    broadcast_users()

    -- Each message is {code}. Other players who are online see the code, with what it
    -- printed and its errors, so they can learn from it, except for what's secret (see
    -- Game:submit). Replies before the code is shown back (like a problem with table
    -- talk) are just for the player who sent it.
    for text in ws:each() do
        if #text > config.max_message then break end
        local message = json.decode(text)
        if type(message) == "table" and type(message.code) == "string" then
            local others = {}
            local function reply(reply_text, kind, shared)
                if kind == "input" and shared then
                    for _, n in ipairs(user_order) do
                        if n ~= name then others[#others + 1] = n end
                    end
                end
                send(name, reply_text, kind, {from=name})
                if shared then
                    for _, n in ipairs(others) do send(n, shared, kind, {from=name}) end
                end
            end
            local ok, err = xpcall(game.submit, debug.traceback, game, name, message.code, reply)
            if not ok then
                log("internal error:", tostring(err))
            elseif err then
                queue_json(conn, {type="uncompiled", text=message.code})
            end
            -- Everything that the submission sent has been queued
            queue_json(conn, {type="done"})
            for _, n in ipairs(others) do
                if by_name[n] then queue_json(by_name[n], {type="done"}) end
            end
        end
    end

    by_name[name] = nil
    for i, n in ipairs(user_order) do
        if n == name then
            table.remove(user_order, i)
            break
        end
    end
    conn.closed = true
    conn.wake:signal()
    ws:close()
    log(name, "disconnected")
    broadcast_users()
end

local function on_stream(server, stream)
    local request = stream:get_headers()
    if not request then return end
    if request:get(":method") ~= "GET" then
        return respond(stream, "405", "text/plain", "Method not allowed\n")
    end
    local path, query = string.match(request:get(":path"), "^([^?]*)%??(.*)$")

    if path == "/" or path == "/index.html" then
        local f = io.open(dir .. "static/index.html", "rb")
        if not f then return respond(stream, "500", "text/plain", "Missing static/index.html\n") end
        local body = f:read("*a")
        f:close()
        return respond(stream, "200", "text/html; charset=utf-8", body)
    elseif path ~= "/ws" then
        return respond(stream, "404", "text/plain", "Not found\n")
    end

    local ws = websocket.new_from_stream(stream, request)
    if not ws then return respond(stream, "400", "text/plain", "Expected a WebSocket upgrade\n") end
    assert(ws:accept())

    local name
    for k, v in http_util.query_args(query) do
        if k == "name" then name = v end
    end
    local problem
    if not valid_name(name) then
        problem = "Usernames must be 1-20 letters, digits, '_' or '-'"
    elseif by_name[name] then
        problem = "The name '" .. name .. "' is already taken"
    end
    if problem then
        ws:send(json.encode({type="rejected", text=problem}), "text", config.send_timeout)
        ws:close(1008, "invalid username")
        return
    end
    play(server, ws, name)
end

local history, entries, dropped = History.open(config.history_file)
if dropped then
    log("dropped an unfinished entry at the end of", config.history_file .. ":", string.format("%q", dropped))
end
game = Game.new({
    entries=entries,
    tell=function(recipient, message)
        if recipient == nil then
            for _, name in ipairs(user_order) do tell(name, message) end
        else
            tell(recipient, message)
        end
    end,
    record=function(entry)
        local ok, err = history:append(entry, game.history)
        if not ok then log("saving the game failed (it'll be saved in full next time):", tostring(err)) end
    end,
    rules_changed=function(rules)
        broadcast({type="rules", rules=rules, links=game:rule_links(), replaced=game:replaced()})
        broadcast({type="actions", actions=game:actions(), rule_actions=game:rule_actions()})
    end,
    panels_changed=function(name, panels)
        if by_name[name] then queue_json(by_name[name], {type="panels", panels=panels}) end
    end,
    log=function(text) log(text) end,
})
if #entries > 0 then log("replayed", #entries, "events from", config.history_file) end

local server = http_server.listen({
    host=config.host,
    port=config.port,
    tls=false,
    version=1.1,
    reuseaddr=true,
    onstream=on_stream,
    onerror=function(_, _, op, err) log("http error:", tostring(op), tostring(err)) end,
})
assert(server:listen())
log("listening on http://" .. config.host .. ":" .. config.port .. "/")
assert(server:loop())
