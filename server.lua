#!/usr/bin/env lua
-- A multiplayer game of Nomic: people connect over WebSockets and send Nomsu
-- code, and the rules of the game (which are also Nomsu code) decide what it does.
--
-- Usage: lua server.lua [--host 127.0.0.1] [--port 8080] [--database state/game.db]
--                        [--check-checkpoints]
--                        [--listen-fd N] [--session-key FILE] [--guests] [--admin ID]...
--
-- With --listen-fd, the server accepts connections on an already-listening socket
-- that it inherited as file descriptor N, instead of opening its own (see sandbox.sh).
--
-- People log in with the login helper (auth.lua), which gives them a session cookie
-- signed with the SESSION_KEY in the --session-key file (like secrets.env). With
-- --guests, people can also play as guests, with any name, which is for trying it out.
--
-- Each --admin is the ID of a person (like "rc:1234") who can put the game back as it was
-- earlier (see Game:revert), for when a rule breaks it, by sending {revert=SEQ, reason=TEXT}.
--
-- Everything that happens in the game is saved in a database (see storage.lua). The
-- server starts from the newest checkpoint of the game in it (see checkpoint.lua), and
-- replays what happened after that. It makes a checkpoint after a rule is enacted, every
-- so often, and when it's stopped (with SIGINT or SIGTERM). With --check-checkpoints,
-- each checkpoint is restored as it's made and compared with the game, which is slow.
-- Delete the database (with make clean) to start a fresh game.
if not transaction then
    io.stderr:write("The server needs the fork of Lua in vendor/lua (see README.md). "
        .. "Build it with `make lua` and run the server with vendor/lua/lua.\n")
    os.exit(1)
end

local dir = string.match(arg[0], "^(.*/)") or "./"
package.path = dir .. "lib/?.lua;" .. package.path

local http_server = require("http.server")
local http_headers = require("http.headers")
local websocket = require("http.websocket")
local cqueues = require("cqueues")
local condition = require("cqueues.condition")
local cqueues_errno = require("cqueues.errno")
local cqueues_socket = require("cqueues.socket")
local json = require("json")
local access = require("access")
local read_secrets = require("secrets")
local Game = require("nomic")
local Storage = require("storage")

local config = {
    host="127.0.0.1",
    port=8080,
    database=dir.."state/game.db",
    max_message=64 * 1024,  -- largest code submission accepted, in bytes
    max_output=64 * 1024,   -- longest single message sent to a client
    send_timeout=10,        -- drop clients that stop reading for this many seconds
    idle_timeout=90,        -- drop clients that send nothing for this many seconds (see play)
    max_queued=16 * 1024 * 1024, -- drop clients that have this many bytes waiting to be sent to them
    admins={},              -- IDs of the people who can revert the game
}

do
    local i = 1
    while i <= #arg do
        local flag, value = arg[i], arg[i + 1]
        -- Each flag takes a value, but --guests and --check-checkpoints
        local alone = flag == "--guests" or flag == "--check-checkpoints"
        i = i + (alone and 1 or 2)
        if flag == "--guests" then config.guests = true
        elseif flag == "--check-checkpoints" then config.check_checkpoints = true
        elseif flag == "--host" then config.host = value
        elseif flag == "--port" then config.port = assert(tonumber(value), "--port needs a number")
        elseif flag == "--database" then config.database = value
        elseif flag == "--listen-fd" then config.listen_fd = assert(tonumber(value), "--listen-fd needs a number")
        elseif flag == "--session-key" then
            config.session_key = read_secrets(value).SESSION_KEY
            if not config.session_key or config.session_key == "" then
                io.stderr:write(value, " has no SESSION_KEY\n")
                os.exit(1)
            end
        elseif flag == "--admin" and value then config.admins[value] = true
        else
            io.stderr:write("usage: lua server.lua [--host HOST] [--port PORT] [--database FILE] [--listen-fd N]"
                .. " [--check-checkpoints]"
                .. " [--session-key FILE] [--guests] [--admin ID]...\n")
            os.exit(1)
        end
    end
end

local function log(...)
    io.stderr:write(os.date("[%H:%M:%S] "), table.concat({...}, " "), "\n")
end

local by_id = {}         -- person's ID -> connection
local user_order = {}    -- people's IDs in the order they connected

-- Panels are worked out again when the game changes, but at most this often, in seconds,
-- so that a burst of changes is worked out once (see show_panels_when_due)
local PANEL_INTERVAL = 0.5
local panels_due = condition.new()
-- Signalled when the game changes, since when its next timer is due might have too
local schedule_changed = condition.new()

-- Messages are queued and written by each connection's own coroutine, so that
-- game code never waits on a slow client. A client that reads too slowly to keep up, even
-- if it's fast enough not to time out, is dropped, rather than its queue growing forever.
-- (Someone who connects is sent at most about 7MB at once: up to 100 recent messages of
-- 64KB each, and the rules.)
local function queue_text(conn, text)
    if conn.behind then return end
    conn.out[#conn.out + 1] = text
    conn.queued = conn.queued + #text
    if conn.queued > config.max_queued then
        log(conn.id, "fell too far behind")
        conn.behind, conn.out, conn.queued = true, {}, 0
    end
    conn.wake:signal()
end

local function queue_json(conn, value) queue_text(conn, json.encode(value)) end

local function write_messages(conn)
    while true do
        local text = table.remove(conn.out, 1)
        if conn.behind then
            break
        elseif text then
            conn.queued = conn.queued - #text
            if not conn.ws:send(text, "text", config.send_timeout) then break end
        elseif conn.closed then
            return
        elseif conn.replaced then
            break
        else
            conn.wake:wait()
        end
    end
    -- The client isn't reading, or not fast enough. Shutting down the socket ends its read loop.
    if conn.ws.readyState < 3 then conn.ws.socket:shutdown("rw") end
end

local function broadcast(value)
    local text = json.encode(value)
    for _, id in ipairs(user_order) do
        queue_text(by_id[id], text)
    end
end

-- Text that's sent to a client, cut short if it's longer than max_output
local function truncated(text)
    if #text <= config.max_output then return text end
    return string.sub(text, 1, config.max_output) .. "\n... (truncated)"
end

-- A message as it's sent to the page (see send)
local function message_json(kind, text, message)
    return {type="message", kind=kind, text=truncated(text), from=message.from, private=message.private,
        parts=message.parts, thread=message.thread, id=message.id, seq=message.seq, time=message.time,
        reactions=message.reactions, hidden=message.hidden}
end

-- Sends some text to one person: a reply to some code, of some kind ("input" or "error",
-- from the person who ran it), or a message from the game, which is "chat" if
-- someone said it (see Game.new's tell). Messages from the game have an id (their number
-- in the chat), so a client that reconnects can skip the ones it already has, and a seq
-- (the position in the game's history of the entry that posted them), and older ones can
-- have reactions, or be hidden (see Game:recent). A message from the game that's a view
-- has the widgets that it shows, as parts (see POST_VIEW in sandbox.lua), and the thread it's
-- in, if it isn't in the general chat.
local function send(id, text, kind, message)
    local conn = by_id[id]
    if not conn then return false end
    queue_json(conn, message_json(kind, text, message or {}))
    return true
end

local function tell(id, message)
    return send(id, message.text, message.from and "chat" or "announce", message)
end

local game = nil

-- What people are shown now of messages whose marks changed (see Game:marks), which is
-- sent to the people who are online that each one was posted to
local function marked(messages)
    for _, message in ipairs(messages) do
        local update = json.encode({type="marked", id=message.id, text=truncated(message.text),
            parts=message.parts, reactions=message.reactions, hidden=message.hidden})
        for _, id in ipairs(message.to) do
            if by_id[id] then queue_text(by_id[id], update) end
        end
    end
end

-- Who's online, and the profiles of everyone who has come to the game (which clients
-- complete names after "@" from), by ID
local function broadcast_users()
    broadcast({type="users", users=user_order, profiles=game:profiles()})
end

-- The rules, and the actions that people can use, as two messages
local function rule_messages()
    local info = game:rule_info()
    return {type="rules", rules=info.rules, authors=info.authors, starting=info.starting, links=info.links,
        replaced=info.replaced, editable=info.editable, merged=info.merged, panels=info.panels},
        {type="actions", actions=info.actions, rule_actions=info.rule_actions, clickables=info.clickables}
end

local function respond(stream, status, content_type, body)
    local headers = http_headers.new()
    headers:append(":status", status)
    headers:append("content-type", content_type)
    -- So that Cloudflare and browsers don't keep old versions of the page's files, and
    -- Cloudflare doesn't add its analytics script to the page
    headers:append("cache-control", "no-cache, no-transform")
    stream:write_headers(headers, false)
    stream:write_chunk(body, true)
end

-- The page and the files it loads, which are in static/
local function serve_static(stream, path)
    local file, content_type = access.static_file(path)
    local f = file and io.open(dir .. "static" .. file, "rb")
    local body = f and f:read("a")
    if f then f:close() end
    if not body then return respond(stream, "404", "text/plain", "Not found\n") end
    return respond(stream, "200", content_type, body)
end

-- lua-http reads the whole of a WebSocket message, however long it is, before returning
-- it, so one client could make the server run out of memory. This wraps a WebSocket's socket
-- so that reading a frame that would make the message longer than `max_message` fails
-- instead, which ends the connection. lua-http keeps the frames of the message so far in
-- databuffer, and fills each frame's payload and its 4-byte mask with one fill(), so the
-- limit allows for the mask. But for frames of 126 to 65535 bytes, which have a 16-bit
-- length, it only fills the mask, so those can take a message up to 64KB past the limit
-- before the next frame is stopped, and play checks the length of what it reads too.
local function limit_messages(ws)
    local socket = ws.socket
    -- lua-http calls the socket's methods on what it thinks is the socket, like
    -- ws.socket:fill(...), so each one calls the real socket's method on the real socket
    local limited = setmetatable({}, {__index=function(_, key)
        local value = socket[key]
        if type(value) ~= "function" then return value end
        return function(_, ...) return value(socket, ...) end
    end})
    function limited.fill(_, size, timeout)
        local message = 0
        for _, part in ipairs(ws.databuffer or {}) do message = message + #part end
        if message + size > config.max_message + 4 then
            return nil, "message too long", cqueues_errno.EMSGSIZE
        end
        return socket:fill(size, timeout)
    end
    ws.socket = limited
end

local function play(server, ws, id, profile)
    local conn = {ws=ws, id=id, out={}, queued=0, wake=condition.new()}
    -- Someone who connects again, like from another tab, or after their laptop slept,
    -- replaces their old connection, which is told why, and closed once it has been sent
    -- what was queued for it. It keeps their place in user_order.
    local old = by_id[id]
    if old then
        log(id, "connected again, which replaces their old connection")
        old.replaced = true
        queue_json(old, {type="replaced"})
    else
        user_order[#user_order + 1] = id
    end
    by_id[id] = conn
    server.cq:wrap(write_messages, conn)
    log(id, "connected")
    -- Like submitting, this must not skip the cleanup below if it fails
    local ok, err = xpcall(game.set_profile, debug.traceback, game, id, profile)
    if not ok then log("internal error:", tostring(err)) end
    queue_json(conn, {type="welcome", id=id, name=profile.username, last_message=game.chat:latest(),
        admin=config.admins[id]})
    -- The threads and titles first, so what mentions them shows their titles
    queue_json(conn, {type="threads", threads=game:threads(id), titles=game:titles()})
    local rules, actions = rule_messages()
    queue_json(conn, rules)
    queue_json(conn, actions)
    queue_json(conn, {type="panels", panels=game:panels(id)})
    -- Before the messages, so that clients know the names of the people in them
    broadcast_users()
    for _, message in ipairs(game:recent(id)) do tell(id, message) end
    -- After the messages, which the page folds away if they were undone
    queue_json(conn, {type="undone", spans=game.chat:undone()})

    -- Each message is {code, thread}, which only the person who sent it sees, with its
    -- errors, from a thread (see Game:submit) or the general chat, {history = thread},
    -- which asks for the messages in a thread, which come as {type="history", thread,
    -- messages}, {menu, request}, which asks for the menu of something that the person
    -- clicked (see Game:open_menu), by its reference, and is answered with the
    -- same request number, and again whenever it changes, until {closed_menu = request}
    -- says it was closed, from an admin, {revert, reason}, or {ping=true}, which the
    -- page sends every 25 seconds, so that a connection that has gone quiet (like from a
    -- laptop that went to sleep without closing it) is dropped, and the person can connect
    -- again. (WebSocket pings wouldn't do: lua-http answers the pongs to them by itself.)
    while true do
        local text, _, errno = ws:receive(config.idle_timeout)
        if not text then
            if errno == cqueues_errno.ETIMEDOUT then log(id, "went quiet")
            elseif errno == cqueues_errno.EMSGSIZE then log(id, "sent too long a message") end
            break
        end
        -- What was sent before it was replaced, but is read after, isn't done
        if conn.replaced then break end
        -- What limit_messages can let through
        if #text > config.max_message then
            log(id, "sent too long a message")
            break
        end
        local message = json.decode(text)
        if type(message) == "table" and type(message.code) == "string" then
            local function reply(reply_text, kind) send(id, reply_text, kind) end
            local thread = type(message.thread) == "string" and message.thread or nil
            local submitted, problem = xpcall(game.submit, debug.traceback, game, id, message.code, reply, thread)
            if not submitted then log("internal error:", tostring(problem)) end
            -- Everything that the submission sent has been queued
            queue_json(conn, {type="done"})
        elseif type(message) == "table" and type(message.history) == "string" then
            local list = {}
            for i, m in ipairs(game:recent(id, message.history)) do
                list[i] = message_json(m.from and "chat" or "announce", m.text, m)
            end
            queue_json(conn, {type="history", thread=message.history, messages=list})
        elseif type(message) == "table" and type(message.menu) == "string" then
            local request = math.tointeger(message.request)
            local worked, sections, problem = xpcall(game.open_menu, debug.traceback, game, id, message.menu, request)
            if not worked then
                log("internal error:", tostring(sections))
                sections, problem = nil, "That menu couldn't be worked out."
            end
            queue_json(conn, {type="menu", request=request, sections=sections, error=problem})
        elseif type(message) == "table" and message.closed_menu ~= nil then
            game:close_menu(id, math.tointeger(message.closed_menu))
        elseif type(message) == "table" and message.revert ~= nil and config.admins[id] then
            local reason = type(message.reason) == "string" and message.reason or nil
            local reverted, problem = pcall(game.revert, game, id, math.tointeger(message.revert), reason)
            if reverted then
                log(id, "reverted the game to entry", tostring(math.tointeger(message.revert)))
            else
                send(id, tostring(problem), "error")
            end
        end
    end

    if by_id[id] == conn then
        by_id[id] = nil
        game:close_menu(id)
        for i, n in ipairs(user_order) do
            if n == id then
                table.remove(user_order, i)
                break
            end
        end
    end
    conn.closed = true
    conn.wake:signal()
    ws:close()
    log(id, "disconnected")
    broadcast_users()
end

local function on_stream(server, stream)
    local request = stream:get_headers()
    if not request then return end
    if request:get(":method") ~= "GET" then
        return respond(stream, "405", "text/plain", "Method not allowed\n")
    end
    local path, query = string.match(request:get(":path"), "^([^?]*)%??(.*)$")

    if path ~= "/ws" then return serve_static(stream, path) end

    if not access.same_origin(request:get("origin"), request:get(":authority")) then
        return respond(stream, "403", "text/plain", "Forbidden\n")
    end
    local ws = websocket.new_from_stream(stream, request)
    if not ws then return respond(stream, "400", "text/plain", "Expected a WebSocket upgrade\n") end
    assert(ws:accept())
    limit_messages(ws)

    local id, profile = access.identify(request:get("cookie"), query,
        config.session_key, config.guests)
    local problem = not id and profile
    -- Anyone can say they're any guest, so a guest can't replace someone's connection (see play)
    if id and by_id[id] and string.match(id, "^guest:") then
        problem = "'" .. profile.username .. "' is already connected"
    end
    if problem then
        -- What the page can offer instead: logging in, or playing as a guest
        ws:send(json.encode({type="rejected", text=problem, login=config.session_key ~= nil,
            guests=config.guests == true}), "text", config.send_timeout)
        ws:close(1008, "invalid username")
        return
    end
    play(server, ws, id, profile)
end

local storage = Storage.open(config.database)
local checkpoint_module = require("checkpoint")
game = Game.new({
    history=storage:history(),
    checkpoint=storage:latest_checkpoint(checkpoint_module.VERSION),
    save_checkpoint=function(entry, kept, rules, state)
        storage:save_checkpoint(entry, checkpoint_module.VERSION, kept, rules, state)
    end,
    check_checkpoints=config.check_checkpoints,
    tell=tell,
    -- (the entry is the last one of game.history by now)
    record=function(entry) storage:append(#game.history, entry) end,
    event_log=storage.events,
    chat=storage.chat,
    load_checkpoint=function(entry) return storage:latest_checkpoint(checkpoint_module.VERSION, entry) end,
    undone=function(spans) broadcast({type="undone", spans=spans}) end,
    marked=marked,
    rules_changed=function()
        local rules, actions = rule_messages()
        broadcast(rules)
        broadcast(actions)
    end,
    threads_changed=function()
        local titles = game:titles()
        for _, id in ipairs(user_order) do
            queue_json(by_id[id], {type="threads", threads=game:threads(id), titles=titles})
        end
    end,
    panels_changed=function(id, panels)
        if by_id[id] then queue_json(by_id[id], {type="panels", panels=panels}) end
    end,
    menu_changed=function(id, request, sections, problem)
        if by_id[id] then queue_json(by_id[id], {type="menu", request=request, sections=sections, error=problem}) end
    end,
    -- Only the people who are connected are shown their panels, when they're due
    online=function() return user_order end,
    panels_due=function() panels_due:signal() end,
    schedule_changed=function() schedule_changed:signal() end,
    log=function(text) log(text) end,
})
if #game.history > 0 then log("the game has", #game.history, "entries, in", config.database) end

local server_options = {
    tls=false,
    version=1.1,
    onstream=on_stream,
    onerror=function(_, _, op, err) log("http error:", tostring(op), tostring(err)) end,
}
local server
if config.listen_fd then
    server_options.socket = assert(cqueues_socket.fdopen(config.listen_fd))
    server = http_server.new(server_options)
else
    server_options.host, server_options.port, server_options.reuseaddr = config.host, config.port, true
    server = http_server.listen(server_options)
end
assert(server:listen())

-- Work out panels when the game has changed, at most every PANEL_INTERVAL seconds: a
-- change that comes soon after the last time waits for the rest of the interval, and
-- the changes in the meantime are worked out with it
local function show_panels_when_due()
    local last = 0
    while true do
        panels_due:wait()
        local wait = last + PANEL_INTERVAL - cqueues.monotime()
        if wait > 0 then cqueues.sleep(wait) end
        last = cqueues.monotime()
        local ok, err = xpcall(game.show_panels, debug.traceback, game)
        if not ok then log("working out panels failed:", tostring(err)) end
    end
end
server.cq:wrap(show_panels_when_due)

-- Let the game's timers go off when they're due (see Game:run_due). It waits until the
-- next one is due, or the game changes, which might change when that is.
local function run_timers_when_due()
    while true do
        local due = game:next_due()
        if due then
            local now = game.clock()
            if due > now then schedule_changed:wait((due - now) / 1000) end
        else
            schedule_changed:wait()
        end
        local ok, err = xpcall(game.run_due, debug.traceback, game)
        if not ok then log("running timers failed:", tostring(err)) end
    end
end
server.cq:wrap(run_timers_when_due)

-- When the server is stopped, it makes a checkpoint first, so the next start replays
-- nothing
local signal = require("cqueues.signal")
signal.block(signal.SIGINT, signal.SIGTERM)
server.cq:wrap(function()
    local stopping = signal.listen(signal.SIGINT, signal.SIGTERM)
    stopping:wait()
    local ok, err = pcall(game.checkpoint, game, false)
    log(ok and "stopping, after making a checkpoint" or "stopping, but making a checkpoint failed: " .. tostring(err))
    storage:close()
    os.exit(0)
end)

if config.listen_fd then
    log("listening on inherited socket", config.listen_fd)
else
    log("listening on http://" .. config.host .. ":" .. config.port .. "/")
end
assert(server:loop())
