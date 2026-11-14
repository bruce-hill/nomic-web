-- Checks who can connect to the game, which files it serves, and the profiles of people who
-- log in with the Recurse Center
package.path = "lib/?.lua;" .. package.path
local access = require("access")
local rc_profile = require("rc_profile")
local session = require("session")

local failures = 0
local function expect(cond, what)
    if not cond then
        failures = failures + 1
        print("FAIL " .. what)
    end
end

-- Only the page's own files are served, and nothing outside of static/
local file, content_type = access.static_file("/")
expect(file == "/index.html" and content_type == "text/html; charset=utf-8", "/ is the page")
expect(access.static_file("/js/main.js") == "/js/main.js", "the page's scripts are served")
expect(access.static_file("/.well-known/security.txt") == "/security.txt",
    "security.txt is served where it's looked for")
for _, path in ipairs({"/../secrets.env", "/js/../../secrets.env", "/..%2fsecrets.env", "//etc/passwd.txt",
        "/secrets.env", "/state/history.lua", "/js/main.JS", "/.hidden.js", "/js/.hidden.js", "/index.html?x=1",
        "/js/main.js/", "", "index.html"}) do
    expect(access.static_file(path) == nil, path .. " isn't served")
end

-- WebSockets can only be opened from the game's own page
expect(access.same_origin("https://nomic.party", "nomic.party"), "the page's own origin is allowed")
expect(access.same_origin("http://127.0.0.1:8080", "127.0.0.1:8080"), "the origin can be plain http")
expect(not access.same_origin("https://evil.example", "nomic.party"), "other sites can't connect")
expect(not access.same_origin("https://nomic.party.evil.example", "nomic.party"), "other sites can't connect")
expect(not access.same_origin("null", "nomic.party"), "pages with no origin can't connect")
expect(not access.same_origin(nil, "nomic.party") and not access.same_origin("https://nomic.party", nil),
    "a request without an origin or host can't connect")

-- People are who their session cookie says, or with guests allowed, who they say
local key, now = "test key", os.time()
local cookie = "session=" .. session.sign(key, "rc:1", {username="Alice"}, now + 60)
local id, profile = access.identify("theme=dark; " .. cookie, "", key, false)
expect(id == "rc:1" and profile.username == "Alice", "a session cookie says who someone is")
expect(access.identify(cookie, "name=mallory", key, true) == "rc:1", "a session cookie comes before a guest's name")
local _, problem = access.identify("session=" .. session.sign("other key", "rc:1", {}, now + 60), "", key, false)
expect(problem == "", "a forged cookie isn't anyone")
_, problem = access.identify("session=" .. session.sign(key, "rc:1", {}, now - 1), "", key, false)
expect(problem == "", "an expired cookie isn't anyone")
expect(access.identify(cookie, "", nil, false) == nil, "cookies aren't checked without a session key")
expect(access.identify(nil, "name=alice", key, false) == nil, "people can't be guests unless guests are allowed")
id, profile = access.identify(nil, "name=alice", nil, true)
expect(id == "guest:alice" and profile.username == "alice", "guests are who they say")
for _, name in ipairs({"", "has space", "a.b", "x" .. string.rep("y", 20), "%F0%93%8A%86"}) do
    local _, why = access.identify(nil, "name=" .. name, nil, true)
    expect(why and why ~= "", "'" .. name .. "' isn't a guest's name")
end
expect(access.identify("session=" .. session.sign(key, "rc:6721.0", {}, now + 60), "", key, false) == "rc:6721",
    "cookies with IDs from before they were fixed are the same people")

-- Recurse Center profiles
id, profile = rc_profile.from({id=1234.0, name="Alice Aardvark", image_path="https://example.com/a.png",
    pronouns="she/her", github="alice", current_location={name="NYC"},
    stints={{batch={name="Fall 2, 2024"}}, {batch={name="Summer 1, 2025"}}, {}}})
expect(id == "rc:1234", "an ID is the Recurse Center's number (got " .. tostring(id) .. ")")
expect(profile.username == "AliceAardvark" and profile.name == "Alice Aardvark" and profile.pronouns == "she/her"
    and profile.github == "alice" and profile.location == "NYC" and profile.image == "https://example.com/a.png",
    "a profile has what the Recurse Center says")
expect(profile.batches == "Fall 2, 2024; Summer 1, 2025", "a profile lists the batches someone was in")
_, profile = rc_profile.from({id=1, first_name="Bo", last_name="O'Neil", image_path="http://example.com/a.png",
    pronouns="", stints="none"})
expect(profile.username == "BoONeil" and profile.image == nil and profile.pronouns == nil and profile.batches == nil,
    "without a name, the username is from the first and last names, and unsafe or empty fields are left out")
expect(rc_profile.username({id=7, name="李 小龍"}) == "rc7", "a username can fall back to the ID")
expect(#rc_profile.username({id=1, name=string.rep("a", 100)}) == 40, "usernames are at most 40 characters")
for _, me in ipairs({{}, {id=1.5}, {id="x"}, "me"}) do
    expect(rc_profile.from(me) == nil, "a profile without a whole-number ID isn't anyone")
end

-- Games from before IDs were fixed have IDs like "rc:1234.0"
local entry = rc_profile.fixed_ids({person="rc:6721.0", said={["rc:6721.0"]={{text="hi 𓊆rc:6721.0𓊇 and 𓊆rc:1.0𓊇"}}},
    request={type="say", args={n=1, "rc:6721.05 stays"}}})
expect(entry.person == "rc:6721" and entry.said["rc:6721"][1].text == "hi 𓊆rc:6721𓊇 and 𓊆rc:1𓊇"
    and entry.request.args[1] == "rc:6721.05 stays" and entry.request.args.n == 1,
    "old IDs in the history are fixed, in keys and text too")

if failures > 0 then
    print(failures .. " access test(s) failed")
    os.exit(1)
end
print("access: ok")
