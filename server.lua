#!/usr/bin/env lua
-- A multiplayer game of Nomic. People connect over WebSockets and send Nomsu code. The
-- rules of the game are also Nomsu code, and the rules decide what people's code does.
--
-- Usage: lua server.lua [--host 127.0.0.1] [--port 8080] [--database state/game.db]
--                        [--listen-fd N] [--session-key FILE] [--guests] [--draft-url URL]
--                        [--admin ID]... [--rules DIR]
--
-- With --listen-fd, the server accepts connections on an inherited listening socket (see
-- sandbox.sh). People log in with the login helper (auth.lua), and the server checks
-- their session cookies with the SESSION_KEY in the --session-key file. With --guests,
-- people can also play as guests with any name. With --draft-url, the page offers
-- AI-assisted drafts of proposals from the drafting helper at that URL (see draft.lua).
-- The server and the game never talk to the helper.
--
-- Each --admin is the ID of a person, like "rc:1234". An admin can put the game back to
-- an earlier state by sending {revert=SEQ, reason=TEXT} (see Game:revert). Reverting is
-- for when a rule breaks the game.
--
-- With --rules, a new game starts with the starting rules in DIR instead of rules/. A
-- replay of the whole history runs the starting rules again, so give the same --rules
-- each time that the server starts.
--
-- The server saves the game in a database (see storage.lua). After the server's code
-- changes, the server replays the whole history once. `make clean` deletes the database.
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
local Sandbox = require("sandbox")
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
        -- Each flag takes a value, except --guests
        i = i + (flag == "--guests" and 1 or 2)
        if flag == "--guests" then config.guests = true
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
        elseif flag == "--draft-url" and value then config.draft_url = value
        elseif flag == "--admin" and value then config.admins[value] = true
        elseif flag == "--rules" and value then config.rules = value
        else
            io.stderr:write("usage: lua server.lua [--host HOST] [--port PORT] [--database FILE] [--listen-fd N]"
                .. " [--session-key FILE] [--guests] [--draft-url URL] [--admin ID]... [--rules DIR]\n")
            os.exit(1)
        end
    end
end

local function log(...)
    io.stderr:write(os.date("[%H:%M:%S] "), table.concat({...}, " "), "\n")
end

local by_id = {}         -- person's ID -> connection
local user_order = {}    -- people's IDs in the order they connected

-- The server computes panels again at most once in this many seconds, so a burst of
-- changes costs one computation (see show_panels_when_due)
local PANEL_INTERVAL = 0.5
local panels_due = condition.new()
local schedule_changed = condition.new()

-- Each connection's own coroutine writes the connection's queued messages, so game code
-- never waits on a slow client. The server drops a client whose queue grows past
-- max_queued. A person who connects gets at most about 7MB at once: up to 100 recent
-- messages of 64KB each, plus the rules.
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
    -- The client fell behind, or a new connection replaced this one. Shutting down the
    -- socket ends the connection's read loop.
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
        censored=message.censored, title=message.title}
end

-- Sends some text to one person. The text is a reply to some code or a message from the
-- game. A reply's kind is "input", "error" or "view" (see Game:submit). A message from the
-- game has the kind "chat" if someone said it, or "announce" otherwise (see Game.new's
-- tell). A client that reconnects uses the messages' ids to skip the messages that it
-- already has. A notice from the kernel has no id.
local function queue_to(id, value)
    if by_id[id] then queue_json(by_id[id], value) end
end

local function send(id, text, kind, message)
    queue_to(id, message_json(kind, text, message or {}))
end

local function tell(id, message)
    send(id, message.text, message.from and "chat" or "announce", message)
end

local game = nil

-- The threads and the general chat's summary (see Game:threads), and the titles of
-- references
local function threads_json(id, titles)
    local threads, general = game:threads(id, titles)
    return {type="threads", threads=threads, general=general, titles=titles}
end

-- Sends the current text of the messages that people now see differently to the people
-- in each message's `to` (see Game.new's marked)
local function marked(messages)
    for _, message in ipairs(messages) do
        local update = json.encode({type="marked", id=message.id, text=truncated(message.text),
            parts=message.parts, censored=message.censored})
        for _, id in ipairs(message.to) do
            if by_id[id] then queue_text(by_id[id], update) end
        end
    end
end

-- Sends everyone the list of people who are online and the profiles of everyone who has
-- come to the game, by ID. Clients use the profiles to complete names after "@".
local function broadcast_users()
    broadcast({type="users", users=user_order, profiles=game:profiles()})
end

-- The rules, and the actions that people can use, as two messages
local function rule_messages()
    local info = game:rule_info()
    return {type="rules", rules=info.rules, enactments=info.enactments, links=info.links, events=info.events,
        commands=info.commands, panels=info.panels},
        {type="actions", actions=info.actions, rule_actions=info.rule_actions, clickables=info.clickables}
end

local function respond(stream, status, content_type, body)
    local headers = http_headers.new()
    headers:append(":status", status)
    headers:append("content-type", content_type)
    -- This header stops Cloudflare and browsers from keeping old versions of the page's
    -- files, and it stops Cloudflare from adding its analytics script to the page.
    headers:append("cache-control", "no-cache, no-transform")
    stream:write_headers(headers, false)
    stream:write_chunk(body, true)
end

-- The page and the files that the page loads, from static/
local function serve_static(stream, path)
    local file, content_type = access.static_file(path)
    local f = file and io.open(dir .. "static" .. file, "rb")
    local body = f and f:read("a")
    if f then f:close() end
    if not body then return respond(stream, "404", "text/plain", "Not found\n") end
    return respond(stream, "200", content_type, body)
end

-- lua-http reads the whole of a WebSocket message before returning it, however long it
-- is, so one client could make the server run out of memory. This function wraps a
-- WebSocket's socket so that reading a frame fails, ending the connection, if the frame
-- would make the message longer than `max_message`. lua-http keeps the message's frames
-- in databuffer, and it fills each frame's payload and 4-byte mask with one fill(). For
-- frames with a 16-bit length, fill() covers only the mask, so those frames can take a
-- message up to 64KB past the limit. play also checks each message's length.
local function limit_messages(ws)
    local socket = ws.socket
    -- Each of the wrapper's methods calls the real socket's method on the real socket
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
    -- Someone who connects again, like from another tab, replaces the person's old
    -- connection. The server tells the old connection why, and closes it after sending
    -- its queued messages. The person keeps the same place in user_order.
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
    -- A failure to set the profile or to submit must not skip the cleanup below
    local ok, err = xpcall(game.set_profile, debug.traceback, game, id, profile)
    if not ok then log("internal error:", tostring(err)) end
    queue_json(conn, {type="welcome", id=id, name=profile.username, last_message=game.sandbox:latest_message(),
        admin=config.admins[id], draft_url=config.draft_url})
    -- Send the threads and titles first, so the text that mentions a titled reference
    -- shows the reference's title
    local titles = game:titles()
    queue_json(conn, threads_json(id, titles))
    local rules, actions = rule_messages()
    queue_json(conn, rules)
    queue_json(conn, actions)
    queue_json(conn, {type="panels", panels=game:panels(id)})
    -- Send the people before the messages, so clients know the names of the people in the
    -- messages
    broadcast_users()
    for _, message in ipairs(game:recent(id)) do tell(id, message) end

    -- The client sends these kinds of messages:
    -- - {code, thread} is code to run from a thread, or from the general chat if `thread`
    --   is nil (see Game:submit).
    -- - {menu, request} asks for the menu of a clicked reference (see Game:open_menu). The
    --   server answers with the same request number whenever the menu changes, until
    --   {closed_menu=request} says that the person closed the menu.
    -- - {history=true, thread, before} asks for a page of a thread's messages (see
    --   Game:thread_messages).
    -- - {revert, reason} comes from an admin.
    -- - {ping=true} comes from the page every 25 seconds, so the server can drop a
    --   connection that has gone quiet. lua-http handles WebSocket pongs by itself, so
    --   WebSocket pings wouldn't show that the page is still there.
    while true do
        local text, _, errno = ws:receive(config.idle_timeout)
        if not text then
            if errno == cqueues_errno.ETIMEDOUT then log(id, "went quiet")
            elseif errno == cqueues_errno.EMSGSIZE then log(id, "sent too long a message") end
            break
        end
        -- A replaced connection's messages are ignored, even ones sent before the
        -- replacement
        if conn.replaced then break end
        -- A message that limit_messages lets through can still be too long
        if #text > config.max_message then
            log(id, "sent too long a message")
            break
        end
        local message = json.decode(text)
        if type(message) ~= "table" then message = {} end
        local thread = type(message.thread) == "string" and message.thread or nil
        if type(message.code) == "string" then
            local function reply(reply_text, kind, view) send(id, reply_text, kind, view) end
            local submitted, problem = xpcall(game.submit, debug.traceback, game, id, message.code, reply, thread)
            if not submitted then log("internal error:", tostring(problem)) end
            -- Everything that the submission sent has been queued
            queue_json(conn, {type="done"})
        elseif type(message.menu) == "string" then
            local request = math.tointeger(message.request)
            local worked, sections, problem = xpcall(game.open_menu, debug.traceback, game, id, message.menu, request)
            if not worked then
                log("internal error:", tostring(sections))
                sections, problem = nil, "That menu couldn't be worked out."
            end
            -- `discuss` says whether the clicked thing has a thread (see Game:has_thread)
            local checked, discuss = pcall(game.has_thread, game, message.menu)
            queue_json(conn, {type="menu", request=request, sections=sections, error=problem,
                discuss=checked and discuss})
        elseif message.history == true then
            local worked, messages, more = xpcall(game.thread_messages, debug.traceback, game, id, thread,
                math.tointeger(message.before))
            if not worked then log("internal error:", tostring(messages)) end
            local list = {}
            for i, shown in ipairs(worked and messages or {}) do
                list[i] = message_json(shown.from and "chat" or "announce", shown.text, shown)
            end
            queue_json(conn, {type="history", thread=thread, messages=list, more=worked and more or false})
        elseif message.closed_menu ~= nil then
            game:close_menu(id, math.tointeger(message.closed_menu))
        elseif message.revert ~= nil and config.admins[id] then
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
    -- Anyone can claim to be any guest, so a guest can't replace a connection (see play)
    if id and by_id[id] and string.match(id, "^guest:") then
        problem = "'" .. profile.username .. "' is already connected"
    end
    if problem then
        -- Tell the page which options to offer instead: logging in or playing as a guest
        ws:send(json.encode({type="rejected", text=problem, login=config.session_key ~= nil,
            guests=config.guests == true}), "text", config.send_timeout)
        ws:close(1008, "invalid username")
        return
    end
    play(server, ws, id, profile)
end

local storage = Storage.open(config.database)
game = Game.new({
    history=storage:history(),
    rules=config.rules and Sandbox.starting_rules(config.rules),
    tell=tell,
    -- By now, the entry is the last entry of game.history
    record=function(entry) storage:append(#game.history, entry) end,
    event_log=storage.events,
    removed=function(id, ids) queue_to(id, {type="removed", ids=ids}) end,
    marked=marked,
    rules_changed=function()
        local rules, actions = rule_messages()
        broadcast(rules)
        broadcast(actions)
    end,
    -- Everyone sees the same threads (see Game:threads)
    threads_changed=function() broadcast(threads_json(nil, game:titles())) end,
    panels_changed=function(id, panels) queue_to(id, {type="panels", panels=panels}) end,
    menu_changed=function(id, request, sections, problem)
        queue_to(id, {type="menu", request=request, sections=sections, error=problem})
    end,
    online=function() return user_order end,
    panels_due=function() panels_due:signal() end,
    schedule_changed=function() schedule_changed:signal() end,
    log=log,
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

-- Compute panels when the game has changed, at most once every PANEL_INTERVAL seconds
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

-- Let the game's timers go off when they're due (see Game:run_due). A change to the game
-- might change the time of the next timer.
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

-- When the server stops, it closes the database first
local signal = require("cqueues.signal")
signal.block(signal.SIGINT, signal.SIGTERM)
server.cq:wrap(function()
    local stopping = signal.listen(signal.SIGINT, signal.SIGTERM)
    stopping:wait()
    log("stopping")
    storage:close()
    os.exit(0)
end)

if config.listen_fd then
    log("listening on inherited socket", config.listen_fd)
else
    log("listening on http://" .. config.host .. ":" .. config.port .. "/")
end
assert(server:loop())
