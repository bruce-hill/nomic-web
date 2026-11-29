#!/usr/bin/env lua
-- A multiplayer game of Nomic. People connect over WebSockets and send Nomsu code. The
-- rules of the game are also Nomsu code, and the rules decide what people's code does.
--
-- Usage: lua server.lua [--host 127.0.0.1] [--port 8080] [--database state/game.db]
--                        [--listen-fd N] [--session-key FILE] [--guests] [--draft-url URL]
--                        [--admin ID]... [--rules DIR]
--
-- With --listen-fd, the server accepts connections on an already-listening socket that
-- it inherited as file descriptor N (see sandbox.sh). Otherwise, the server opens
-- its own socket.
--
-- People log in with the login helper (auth.lua). The login helper gives each person a
-- session cookie signed with the SESSION_KEY in the --session-key file, like secrets.env.
-- With --guests, people can also play as guests with any name. Guests are for trying the
-- game out.
--
-- With --draft-url, the page offers AI-assisted drafts of proposals from the drafting helper
-- at that URL (see draft.lua). The server only tells the page the URL. The server and the
-- game never talk to the helper.
--
-- Each --admin is the ID of a person, like "rc:1234". An admin can put the game back to
-- an earlier state by sending {revert=SEQ, reason=TEXT} (see Game:revert). Reverting is
-- for when a rule breaks the game.
--
-- With --rules, a new game starts with the starting rules in DIR instead of rules/. DIR
-- has a file for each starting rule, like rules/01-messages.nom. The database keeps the
-- rules, but the game runs the starting rules again when it replays the whole history. So
-- give the same --rules each time that the server starts.
--
-- The server saves everything that happens in the game in a database (see
-- storage/init.lua). The database keeps the game's data along with the history, so the
-- server starts by running the rules in the database, and it replays nothing (see
-- Game.new). After the server's code changes, the server replays the whole history once.
-- Delete the database with `make clean` to start a fresh game.
if not transaction then
    io.stderr:write("The server needs the fork of Lua in vendor/lua (see README.md). "
        .. "Build it with `make lua` and run the server with vendor/lua/lua.\n")
    os.exit(1)
end

local dir = string.match(arg[0], "^(.*/)") or "./"
package.path = dir .. "lib/?.lua;" .. dir .. "lib/?/init.lua;" .. package.path

local http_server = require("http.server")
local http_headers = require("http.headers")
local websocket = require("http.websocket")
local cqueues = require("cqueues")
local condition = require("cqueues.condition")
local cqueues_errno = require("cqueues.errno")
local cqueues_socket = require("cqueues.socket")
local json = require("json")
local connection = require("connection")
local read_secrets = require("secrets")
local Game = require("nomic")
local Kernel = require("kernel")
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
        local alone = flag == "--guests"
        i = i + (alone and 1 or 2)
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

-- The server computes panels again when the game changes, but at most once in this many
-- seconds. So the server computes panels once for a burst of changes (see
-- show_panels_when_due).
local PANEL_INTERVAL = 0.5
local panels_due = condition.new()
-- The game signals this condition when it changes, since the time of the game's
-- next timer might have changed too
local schedule_changed = condition.new()

-- Each connection's own coroutine writes the connection's queued messages, so game code
-- never waits on a slow client. The server drops a client that reads too slowly to keep
-- up, even if the client is fast enough not to time out. Otherwise, the client's queue
-- could grow forever. A person who connects gets at most about 7MB at once. The 7MB is up
-- to 100 recent messages of 64KB each, plus the rules.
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
    -- The client isn't reading fast enough, or a new connection replaced this connection.
    -- Shutting down the socket ends the connection's read loop.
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
        censored=message.censored, title=message.title, reactions=message.reactions}
end

-- Sends some text to one person. The text is a reply to some code or a message from the
-- game. A reply's kind is "input", "error" or "view", and only the person who ran the
-- code gets the reply. A reply that's a view has a `title` and `parts`. A message from
-- the game has the kind "chat" if someone said the message (see Game.new's tell). A
-- message from the game has an id and a seq. The id is the message's number, like 12 for
-- (Message 12). A notice from the kernel has no id.
-- A client that reconnects uses the ids to skip the messages that the client already has.
-- The seq is the position in the game's history of the entry that posted the message.
-- Older messages can be censored (see Game:recent). A message from the game that's a view
-- has `parts`. The parts are the widgets that the view shows (see kernel_post_view in
-- kernel/actions.lua). A message has the reference of its thread.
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

-- The threads, with a summary of each thread's messages (see Game:threads), and the
-- titles of references
local function threads_json(id, titles)
    return {type="threads", threads=game:threads(id, titles), titles=titles}
end

-- Sends the current text of the messages whose marks changed (see Game:marks). Each
-- message's update goes to the online people that the message was posted to.
local function marked(messages)
    for _, message in ipairs(messages) do
        local update = json.encode({type="marked", id=message.id, text=truncated(message.text),
            parts=message.parts, censored=message.censored, reactions=message.reactions or {}})
        for _, id in ipairs(message.to) do
            if by_id[id] then queue_text(by_id[id], update) end
        end
    end
end

-- A person's feeds as they're sent to the page. The openings are the first messages of
-- the posts in the feeds, by the posts' references (see Game:feed_openings).
local function feeds_json(feeds, openings)
    local opened = {}
    for thread, message in next, openings do
        opened[thread] = message_json(message.from and "chat" or "announce", message.text, message)
    end
    return {type="feeds", feeds=feeds, openings=opened}
end

-- Sends everyone the list of people who are online and the profiles of everyone who has
-- come to the game, by ID. Clients use the profiles to complete names after "@".
local function broadcast_users()
    broadcast({type="users", users=user_order, profiles=game:profiles()})
end

-- A person's list of direct messages, and the IDs of the people that the person blocked,
-- as they're sent to the page (see Game:dm_list and Game:dm_blocks)
local function dm_list_json(id)
    return {type="dm_list", list=game:dm_list(id), blocked=game:dm_blocks(id)}
end

-- Sends a direct message to the people in it who are online, and their lists of direct
-- messages. Each person gets the other person's ID as `with`.
local function deliver_dm(sender, recipient, message)
    for _, ids in ipairs({{sender, recipient}, {recipient, sender}}) do
        local conn = by_id[ids[1]]
        if conn then
            queue_json(conn, {type="dm", with=ids[2], message=message})
            queue_json(conn, dm_list_json(ids[1]))
        end
    end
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
    -- files. The header also stops Cloudflare from adding Cloudflare's analytics script to
    -- the page.
    headers:append("cache-control", "no-cache, no-transform")
    stream:write_headers(headers, false)
    stream:write_chunk(body, true)
end

local CONTENT_TYPES = {
    html="text/html; charset=utf-8",
    css="text/css; charset=utf-8",
    js="text/javascript; charset=utf-8",
    svg="image/svg+xml",
    txt="text/plain; charset=utf-8",
}

-- The page and the files that the page loads, from static/. A path can only have plain
-- names, so ".." can't reach outside of static/.
local function serve_static(stream, path)
    if path == "/" then path = "/index.html" end
    if path == "/.well-known/security.txt" then path = "/security.txt" end
    local ext = string.match(path, "^/[%w_-]+[%w_/-]*%.(%w+)$")
    local content_type = ext and CONTENT_TYPES[ext]
    local f = content_type and io.open(dir .. "static" .. path, "rb")
    local body = f and f:read("a")
    if f then f:close() end
    if not body then return respond(stream, "404", "text/plain", "Not found\n") end
    return respond(stream, "200", content_type, body)
end

-- lua-http reads the whole of a WebSocket message before returning the message, however
-- long the message is. So one client could make the server run out of memory. This
-- function wraps a WebSocket's socket. With the wrapper, reading a frame fails if the
-- frame would make the message longer than `max_message`, and the failure ends the
-- connection. lua-http keeps the frames of the message so far in databuffer. lua-http
-- fills each frame's payload and the frame's 4-byte mask with one fill(), so the limit
-- allows for the mask. Frames of 126 to 65535 bytes have a 16-bit length. For those
-- frames, lua-http's fill() covers only the mask. So those frames can take a message up
-- to 64KB past the limit before the wrapper stops the next frame. play also checks the
-- length of each message that play reads.
local function limit_messages(ws)
    local socket = ws.socket
    -- lua-http calls methods on ws.socket, like ws.socket:fill(...), and ws.socket is the
    -- wrapper. So each of the wrapper's methods calls the real socket's method on the real
    -- socket.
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
    -- Someone who connects again, like from another tab or after the person's laptop
    -- slept, replaces the person's old connection. The server tells the old connection
    -- why. The server closes the old connection after sending the messages that were
    -- queued for it. The person keeps the same place in user_order.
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
    -- A failure to set the profile must not skip the cleanup below. The same goes for a
    -- failed submission.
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
    -- The feeds come after the messages, since Game:recent forgets the messages that the
    -- person was shown, including the posts' opening messages (see Game:feed_openings)
    queue_json(conn, feeds_json(game:feeds(id)))
    local notifications, unread = game:notifications(id)
    queue_json(conn, {type="notifications", notifications=notifications, unread=unread})
    queue_json(conn, dm_list_json(id))

    -- The client sends eleven kinds of messages:
    -- - {code, thread} is code to run (see Game:submit). Only the sender sees the code
    --   and the code's errors. `thread` is the thread that the code came from, or nil for
    --   the home page.
    -- - {menu, request} asks for the menu of something that the person clicked, by the
    --   thing's reference (see Game:open_menu). The server answers with the same request
    --   number. The server answers again whenever the menu changes, until {closed_menu =
    --   request} says that the person closed the menu.
    -- - {history=true, thread, before} asks for a page of a thread's messages (see
    --   Game:thread_messages). The server answers with the thread, the messages, and
    --   whether the thread has older messages.
    -- - {dm_send, text} sends a direct message to the person whose ID is `dm_send` (see
    --   Game:dm_send). The server sends the message to both people with {type="dm"}. If
    --   the message isn't sent, the server sends the sender {type="dm_problem"}.
    -- - {dm_history, before} asks for a page of the direct messages with the person whose
    --   ID is `dm_history` (see Game:dm_history). The server answers with {type="dm_history"}.
    -- - {dm_read, seq} says that the person read the direct messages from the person whose ID
    --   is `dm_read`, up to message number `seq` (see Game:dm_read). The server answers with
    --   the person's new {type="dm_list"}.
    -- - {dm_report, seq, note} reports the direct message numbered `seq` from the person
    --   whose ID is `dm_report` (see Game:dm_report). The server answers with
    --   {type="dm_reported", with, problem}. `problem` is nil if the report was made.
    -- - {dm_block, blocked} blocks the person whose ID is `dm_block` if `blocked` is
    --   true, or unblocks them if it's false (see Game:dm_block). The server answers with
    --   the person's new {type="dm_list"}, or with {type="dm_problem"}. The other person
    --   isn't told.
    -- - {revert, reason} comes from an admin.
    -- - {ping=true} comes from the page every 25 seconds. The pings let the server drop a
    --   connection that has gone quiet, like a connection from a laptop that went to
    --   sleep. Then the person can connect again. WebSocket pings wouldn't work for this,
    --   because lua-http handles the pongs by itself.
    while true do
        local text, _, errno = ws:receive(config.idle_timeout)
        if not text then
            if errno == cqueues_errno.ETIMEDOUT then log(id, "went quiet")
            elseif errno == cqueues_errno.EMSGSIZE then log(id, "sent too long a message") end
            break
        end
        -- Once a new connection replaces this connection, the server ignores the messages
        -- that the server reads from this connection, even messages that the client sent
        -- before the replacement
        if conn.replaced then break end
        -- A message that limit_messages lets through can still be too long
        if #text > config.max_message then
            log(id, "sent too long a message")
            break
        end
        local message = json.decode(text)
        if type(message) == "table" and type(message.code) == "string" then
            local function reply(reply_text, kind, view) send(id, reply_text, kind, view) end
            local thread = type(message.thread) == "string" and message.thread or nil
            local submitted, problem = xpcall(game.submit, debug.traceback, game, id, message.code, reply, thread)
            if not submitted then log("internal error:", tostring(problem)) end
            -- Everything that the submission sent has been queued
            queue_json(conn, {type="done"})
        elseif type(message) == "table" and type(message.menu) == "string" then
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
        elseif type(message) == "table" and message.history == true then
            local thread = type(message.thread) == "string" and message.thread or nil
            local worked, messages, more = xpcall(game.thread_messages, debug.traceback, game, id, thread,
                math.tointeger(message.before))
            if not worked then log("internal error:", tostring(messages)) end
            local list = {}
            for i, shown in ipairs(worked and messages or {}) do
                list[i] = message_json(shown.from and "chat" or "announce", shown.text, shown)
            end
            queue_json(conn, {type="history", thread=thread, messages=list, more=worked and more or false})
        elseif type(message) == "table" and type(message.dm_send) == "string" then
            local worked, sent, problem = xpcall(game.dm_send, debug.traceback, game, id, message.dm_send, message.text)
            if not worked then
                log("internal error:", tostring(sent))
                sent, problem = nil, "That message couldn't be sent."
            end
            if sent then deliver_dm(id, message.dm_send, sent)
            else queue_json(conn, {type="dm_problem", with=message.dm_send, text=problem}) end
        elseif type(message) == "table" and type(message.dm_history) == "string" then
            local worked, messages, more = xpcall(game.dm_history, debug.traceback, game, id, message.dm_history,
                message.before)
            if not worked then log("internal error:", tostring(messages)) end
            queue_json(conn, {type="dm_history", with=message.dm_history, messages=worked and messages or {},
                more=worked and more or false})
        elseif type(message) == "table" and type(message.dm_read) == "string" then
            local worked, failure = xpcall(game.dm_read, debug.traceback, game, id, message.dm_read, message.seq)
            if not worked then log("internal error:", tostring(failure)) end
            queue_json(conn, dm_list_json(id))
        elseif type(message) == "table" and type(message.dm_report) == "string" then
            local worked, reported, problem = xpcall(game.dm_report, debug.traceback, game, id, message.dm_report,
                message.seq, message.note)
            if not worked then
                log("internal error:", tostring(reported))
                reported, problem = nil, "That report couldn't be sent."
            end
            queue_json(conn, {type="dm_reported", with=message.dm_report, problem=not reported and problem or nil})
        elseif type(message) == "table" and type(message.dm_block) == "string" then
            local worked, blocked, problem = xpcall(game.dm_block, debug.traceback, game, id, message.dm_block,
                message.blocked)
            if not worked then
                log("internal error:", tostring(blocked))
                blocked, problem = nil, "That person couldn't be blocked."
            end
            if blocked then queue_json(conn, dm_list_json(id))
            else queue_json(conn, {type="dm_problem", with=message.dm_block, text=problem}) end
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

    if not connection.same_origin(request:get("origin"), request:get(":authority")) then
        return respond(stream, "403", "text/plain", "Forbidden\n")
    end
    local ws = websocket.new_from_stream(stream, request)
    if not ws then return respond(stream, "400", "text/plain", "Expected a WebSocket upgrade\n") end
    assert(ws:accept())
    limit_messages(ws)

    local id, profile = connection.identify(request:get("cookie"), query,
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
    rules=config.rules and Kernel.starting_rules(config.rules),
    tell=tell,
    -- By now, the entry is the last entry of game.history
    record=function(entry) storage:append(#game.history, entry) end,
    event_log=storage.events,
    direct_messages=storage.direct_messages,
    -- The page drops the messages that a person doesn't see any more, like the messages
    -- of the entries that a revert undid
    removed=function(id, ids)
        if by_id[id] then queue_json(by_id[id], {type="removed", ids=ids}) end
    end,
    marked=marked,
    rules_changed=function()
        local rules, actions = rule_messages()
        broadcast(rules)
        broadcast(actions)
    end,
    threads_changed=function()
        local titles = game:titles()
        for _, id in ipairs(user_order) do
            queue_json(by_id[id], threads_json(id, titles))
        end
    end,
    panels_changed=function(id, panels)
        if by_id[id] then queue_json(by_id[id], {type="panels", panels=panels}) end
    end,
    feeds_changed=function(id, feeds, openings)
        if by_id[id] then queue_json(by_id[id], feeds_json(feeds, openings)) end
    end,
    notifications_changed=function(id, notifications, unread)
        if by_id[id] then queue_json(by_id[id], {type="notifications", notifications=notifications, unread=unread}) end
    end,
    menu_changed=function(id, request, sections, problem)
        if by_id[id] then queue_json(by_id[id], {type="menu", request=request, sections=sections, error=problem}) end
    end,
    -- The game shows panels only to the people who are connected, when the panels are due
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

-- Compute panels when the game has changed, at most once every PANEL_INTERVAL seconds. A
-- change that comes soon after the last computation waits for the rest of the interval.
-- The next computation then covers that change and every change in the meantime.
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

-- Let the game's timers go off when the timers are due (see Game:run_due). This loop
-- waits until the next timer is due or the game changes. A change to the game might
-- change the time of the next timer.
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
