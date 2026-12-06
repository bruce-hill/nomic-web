#!/usr/bin/env lua
-- The drafting helper. A player describes a proposal in the editor, and the helper asks a
-- language model to write the proposal's code. The helper runs apart from the game server,
-- because the helper needs the network and the language model's API key. The game server
-- has neither one. The game knows nothing about the helper, and no rule can reach it. The
-- page checks each draft with "check proposal:" before the player proposes it.
--
-- Usage: lua bin/draft.lua [--host 127.0.0.1] [--port 8082] [--database state/game.db]
--                      [--secrets secrets.env] [--guests] [--page-origin ORIGIN]...
--                      [--per-hour N] [--per-day N] [--total-per-day N]
--                      [--max-tokens N] [--timeout SECONDS]
--
-- The secrets file has LLM_API_KEY, LLM_URL and LLM_MODEL. LLM_URL is the base URL of an
-- API that's compatible with OpenAI's chat completions, like https://example.com/v1. The
-- file also has SESSION_KEY, unless guests are the only players. The helper reads the
-- rules from the game's database and never writes to it. bin/draft.sh runs the helper in a
-- sandbox that can only read the database.
--
-- The helper serves one path, /draft. The page sends a POST request with the JSON
-- {description, code, problems} (see drafting.request). The helper streams the language
-- model's answer back (see draft). A guest's name goes in the query, like
-- /draft?name=alice. With --page-origin, the helper also answers requests from a page at
-- that origin, like http://127.0.0.1:8080. The page is at another origin when the helper
-- and the game server listen on different ports, like with `make run`. Each --page-origin
-- adds an origin, since one server can have several, like http://localhost:8080.
local root = (string.match(arg[0], "^(.*/)") or "./") .. "../"
package.path = root .. "lib/?.lua;" .. root .. "lib/?/init.lua;" .. package.path

local http_server = require("http.server")
local http_headers = require("http.headers")
local http_request = require("http.request")
local cqueues = require("cqueues")
local sqlite3 = require("lsqlite3")
local json = require("json")
local connection = require("connection")
local drafting = require("drafting")
local read_secrets = require("secrets")

local config = {
    host="127.0.0.1",
    port=8082,
    database=root.."state/game.db",
    secrets_file=root.."secrets.env",
    per_hour=10,           -- drafts that one person can ask for in an hour
    per_day=40,            -- drafts that one person can ask for in a day
    total_per_day=400,     -- drafts that everyone together can ask for in a day
    -- The most tokens that the language model can write for a draft. A reasoning model's
    -- reasoning counts toward the limit, so the limit is well above a draft's length.
    max_tokens=32768,
    timeout=300,           -- seconds to wait for the language model
    page_origins={},       -- the other origins of the game's page, as a set
}

do
    local numbers = {["--port"]="port", ["--per-hour"]="per_hour", ["--per-day"]="per_day",
        ["--total-per-day"]="total_per_day", ["--max-tokens"]="max_tokens", ["--timeout"]="timeout"}
    local i = 1
    while i <= #arg do
        local flag, value = arg[i], arg[i + 1]
        -- Each flag takes a value, except --guests
        i = i + (flag == "--guests" and 1 or 2)
        if flag == "--guests" then config.guests = true
        elseif flag == "--host" then config.host = value
        elseif flag == "--database" then config.database = value
        elseif flag == "--secrets" then config.secrets_file = value
        elseif flag == "--page-origin" and value then config.page_origins[value] = true
        elseif numbers[flag] then
            config[numbers[flag]] = assert(math.tointeger(tonumber(value)), flag .. " needs a whole number")
        else
            io.stderr:write("usage: lua bin/draft.lua [--host HOST] [--port PORT] [--database FILE] [--secrets FILE]"
                .. " [--guests] [--page-origin ORIGIN]... [--per-hour N] [--per-day N] [--total-per-day N]"
                .. " [--max-tokens N] [--timeout SECONDS]\n")
            os.exit(1)
        end
    end
end

local secrets = read_secrets(config.secrets_file)
local needed = {"LLM_API_KEY", "LLM_URL", "LLM_MODEL"}
if not config.guests then needed[#needed + 1] = "SESSION_KEY" end
for _, name in ipairs(needed) do
    if not secrets[name] or secrets[name] == "" then
        io.stderr:write(config.secrets_file, " has no ", name, "\n")
        os.exit(1)
    end
end
local completions_url = string.gsub(secrets.LLM_URL, "/$", "") .. "/chat/completions"

local function read(name)
    local f = assert(io.open(root .. name, "r"))
    local text = f:read("a")
    f:close()
    return text
end
-- The documentation that the language model gets with each request
local docs = assert(drafting.writing_rules(read("README.md")), "README.md has no \"## Writing rules\"")
    .. "\n\n" .. read("KERNEL.md")

local limiter = drafting.limiter(config)

local function log(...)
    io.stderr:write(os.date("[%H:%M:%S] draft: "), table.concat({...}, " "), "\n")
end

-- The rules in force in the game's database, in order. Each rule is a definition event
-- (see Kernel.rules), and a rule is in force while it's the latest definition of its kind
-- and name. The format is {number, code, proposal}. `proposal` is nil for a starting
-- rule. The events keep text with "s" before it, and long text by its hash (see
-- storage/events.lua). Variants of one action have the same code, and the list has the
-- code once. In bin/draft.sh's sandbox, the helper can read the database only while the game
-- server runs. SQLite needs the -wal and -shm files that the server keeps beside the
-- database, and the helper can't make them. The helper reads only the public events and
-- their texts. It must never read a private event, like a direct message (see the
-- read-contexts invariant).
local RULES_IN_FORCE = [[
SELECT e.ordinal, e.a1, COALESCE(t.kept, e.a4) FROM events e
JOIN stubs s ON s.id = e.stub
LEFT JOIN texts t ON e.a4 = 'h' || t.hash
WHERE s.stub = '1 defined the 2 3 as' AND e.a4 IS NOT NULL AND e.scope IS NULL
AND e.sequence = (SELECT MAX(o.sequence) FROM events o WHERE o.stub = e.stub AND o.a2 IS e.a2 AND o.a3 IS e.a3
    AND o.scope IS NULL)
ORDER BY e.sequence]]
local function read_rules()
    local db = sqlite3.open(config.database, sqlite3.OPEN_READONLY)
    if not db then error("The game's database couldn't be opened.", 0) end
    local list = {}
    local ok, problem = pcall(function()
        for number, definer, code in db:urows(RULES_IN_FORCE) do
            code = string.sub(code, 2)
            if not (list[#list] and list[#list].code == code) then
                list[#list + 1] = {number=number, code=code, proposal=definer and string.sub(definer, 2) or nil}
            end
        end
    end)
    local message = not ok and db:errmsg()
    db:close()
    if not ok then
        log("reading the rules failed:", tostring(message or problem))
        error("The game's rules couldn't be read. Make sure that the game server is running.", 0)
    end
    if #list == 0 then error("The game has no rules yet.", 0) end
    return list
end

-- Ask the language model for a draft of a request (see drafting.request). The model streams
-- its answer, and ask_model calls `pass` with each piece (see drafting.read_events).
-- `pass` returns false if the player has stopped waiting. Returns the draft's code, or nil
-- and the problem.
local function ask_model(request, pass)
    local body = json.encode({model=secrets.LLM_MODEL, max_tokens=config.max_tokens, stream=true,
        messages=drafting.messages(docs, read_rules(), request)})
    local http = http_request.new_from_uri(completions_url)
    http.headers:upsert(":method", "POST")
    http.headers:upsert("content-type", "application/json")
    http.headers:upsert("authorization", "Bearer " .. secrets.LLM_API_KEY)
    http:set_body(body)
    local deadline = cqueues.monotime() + config.timeout
    local headers, stream = http:go(config.timeout)
    if not headers then
        log("the language model didn't answer:", tostring(stream))
        return nil, "The language model didn't answer. Try again later."
    end
    if headers:get(":status") ~= "200" then
        local text = stream:get_body_as_string(math.max(deadline - cqueues.monotime(), 0))
        log("the language model answered", headers:get(":status"), string.sub(text or "", 1, 500))
        return nil, "The language model had a problem. Try again later."
    end
    local answer, unread, finish = "", "", nil
    while true do
        local chunk, err = stream:get_next_chunk(math.max(deadline - cqueues.monotime(), 0))
        if not chunk then
            if err then
                log("the language model's answer stopped:", tostring(err))
                stream:shutdown()
                return nil, "The language model took too long. Try again later."
            end
            break
        end
        local pieces
        pieces, unread = drafting.read_events(unread .. chunk)
        for _, piece in ipairs(pieces) do
            local last
            if piece.content then
                local before = #answer
                answer = answer .. piece.content
                -- The answer ends with its first code block (see drafting.block_end)
                last = drafting.block_end(answer)
                if last then
                    answer = string.sub(answer, 1, last)
                    piece.content = string.sub(piece.content, 1, last - before)
                end
            end
            if piece.finish then
                finish = piece.finish
            elseif not piece.done and not pass(piece) then
                stream:shutdown()
                return nil, "The player stopped waiting."
            end
            if last then
                stream:shutdown()
                return drafting.code(answer)
            end
        end
    end
    if finish == "length" then
        return nil, "The language model's answer was cut off at the limit on its length. Try a smaller request."
    end
    return drafting.code(answer)
end

-- Start a response. The body of every response is JSON values, one on each line.
local function start_response(stream, status, origin)
    local headers = http_headers.new()
    headers:append(":status", status)
    headers:append("cache-control", "no-store")
    headers:append("content-type", "application/x-ndjson")
    if origin then
        headers:append("access-control-allow-origin", origin)
        headers:append("vary", "origin")
    end
    stream:write_headers(headers, false)
end

-- Send one JSON value as a line of a response. Returns whether the value was sent.
local function send_line(stream, value, last)
    return stream:write_chunk(json.encode(value) .. "\n", last, config.timeout) ~= nil
end

local function respond(stream, status, value, origin)
    start_response(stream, status, origin)
    send_line(stream, value, true)
end

-- Answer a request for a draft. The response's lines are the pieces of the language
-- model's answer as they arrive, in the format {content} or {reasoning}. The last line is
-- {code} or {error}. A request that's refused gets only an {error} line.
local function draft(stream, request, query)
    local origin = request:get("origin")
    local cross = origin and config.page_origins[origin] and origin or nil
    if not (cross or connection.same_origin(origin, request:get(":authority"))) then
        log("refused a request from the origin", tostring(origin))
        return respond(stream, "403", {error="Drafts can only be asked for from the game's page."})
    end
    local length = tonumber(request:get("content-length") or "")
    -- JSON escapes, like "\n" for a line break, make the body longer than its texts
    local limit = 2 * (drafting.MAX_DESCRIPTION + drafting.MAX_CODE + drafting.MAX_PROBLEMS) + 1024
    if not length or length > limit then
        return respond(stream, "413", {error="The request is too long."}, cross)
    end
    local body = stream:get_body_chars(length, config.timeout)
    local parsed, problem = drafting.request(json.decode(body or ""))
    if not parsed then return respond(stream, "400", {error=problem}, cross) end
    local id = connection.identify(request:get("cookie"), query, secrets.SESSION_KEY, config.guests)
    if not id then return respond(stream, "401", {error="Join the game before you ask for a draft."}, cross) end

    local started
    started, problem = limiter:start(id, os.time())
    if not started then return respond(stream, "429", {error=problem}, cross) end
    log(id, "asked for a draft")
    start_response(stream, "200", cross)
    local ok, code
    ok, code, problem = pcall(ask_model, parsed, function(piece) return send_line(stream, piece) end)
    limiter:finish(id)
    if not ok then
        log("drafting failed:", tostring(code))
        code, problem = nil, tostring(code)
    end
    send_line(stream, code and {code=code} or {error=problem}, true)
end

local function on_stream(_, stream)
    local request = stream:get_headers()
    if not request then return end
    local path, query = string.match(request:get(":path"), "^([^?]*)%??(.*)$")
    if path ~= "/draft" then
        respond(stream, "404", {error="Not found."})
    elseif request:get(":method") ~= "POST" then
        respond(stream, "405", {error="Drafts are asked for with POST."})
    else
        draft(stream, request, query)
    end
end

local server = assert(http_server.listen({
    host=config.host, port=config.port, reuseaddr=true, tls=false, version=1.1,
    onstream=on_stream,
    onerror=function(_, _, op, err) log("http error:", tostring(op), tostring(err)) end,
}))
assert(server:listen())
log("listening on http://" .. config.host .. ":" .. config.port .. "/draft with " .. secrets.LLM_MODEL)
assert(server:loop())
