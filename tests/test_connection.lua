-- Checks who can connect to the game and the profiles of people who
-- log in with the Recurse Center
package.path = "tests/?.lua;" .. package.path
local h = require("harness")
local connection = require("connection")
local recurse_profile = require("recurse_profile")
local session = require("session")

local expect = h.expect

-- WebSockets can only be opened from the game's own page
expect(connection.same_origin("https://nomic.party", "nomic.party"), "the page's own origin is allowed")
expect(connection.same_origin("http://127.0.0.1:8080", "127.0.0.1:8080"), "the origin can be plain http")
expect(not connection.same_origin("https://evil.example", "nomic.party"), "other sites can't connect")
expect(not connection.same_origin("https://nomic.party.evil.example", "nomic.party"), "other sites can't connect")
expect(not connection.same_origin("null", "nomic.party"), "pages with no origin can't connect")
expect(not connection.same_origin(nil, "nomic.party") and not connection.same_origin("https://nomic.party", nil),
    "a request without an origin or host can't connect")

-- A person is whoever their session cookie says. When guests are allowed, a person without
-- a valid cookie can say who they are.
local key, now = "test key", os.time()
local cookie = "session=" .. session.sign(key, "rc:1", {username="Alice"}, now + 60)
local id, profile = connection.identify("theme=dark; " .. cookie, "", key, false)
expect(id == "rc:1" and profile.username == "Alice", "a session cookie says who someone is")
expect(connection.identify(cookie, "name=mallory", key, true) == "rc:1", "a session cookie comes before a guest's name")
local _, problem = connection.identify("session=" .. session.sign("other key", "rc:1", {}, now + 60), "", key, false)
expect(problem == "", "a forged cookie isn't anyone")
_, problem = connection.identify("session=" .. session.sign(key, "rc:1", {}, now - 1), "", key, false)
expect(problem == "", "an expired cookie isn't anyone")
expect(connection.identify(cookie, "", nil, false) == nil, "cookies aren't checked without a session key")
expect(connection.identify(nil, "name=alice", key, false) == nil, "people can't be guests unless guests are allowed")
id, profile = connection.identify(nil, "name=alice", nil, true)
expect(id == "guest:alice" and profile.username == "alice", "guests are who they say")
for _, name in ipairs({"", "has space", "a.b", "x" .. string.rep("y", 20), "%F0%93%8A%86"}) do
    local _, why = connection.identify(nil, "name=" .. name, nil, true)
    expect(why and why ~= "", "'" .. name .. "' isn't a guest's name")
end

-- Recurse Center profiles
id, profile = recurse_profile.from({id=1234.0, name="Alice Aardvark", image_path="https://example.com/a.png",
    pronouns="she/her", github="alice", current_location={name="NYC"},
    stints={{batch={name="Fall 2, 2024"}}, {batch={name="Summer 1, 2025"}}, {}}})
expect(id == "rc:1234", "an ID is the Recurse Center's number (got " .. tostring(id) .. ")")
expect(profile.username == "Alice Aardvark" and profile.name == "Alice Aardvark" and profile.pronouns == "she/her"
    and profile.github == "alice" and profile.location == "NYC" and profile.image == "https://example.com/a.png",
    "a profile has what the Recurse Center says")
expect(profile.batches == "Fall 2, 2024; Summer 1, 2025", "a profile lists the batches someone was in")
_, profile = recurse_profile.from({id=1, first_name="Bo", last_name="O'Neil", image_path="http://example.com/a.png",
    pronouns="", stints="none"})
expect(profile.username == "Bo ONeil" and profile.image == nil and profile.pronouns == nil and profile.batches == nil,
    "without a name, the username is from the first and last names, and unsafe or empty fields are left out")
expect(recurse_profile.username({id=7, name="李 小龍"}) == "rc7", "a username can fall back to the ID")
expect(#recurse_profile.username({id=1, name=string.rep("a", 100)}) == 40, "usernames are at most 40 characters")
for _, me in ipairs({{}, {id=1.5}, {id="x"}, "me"}) do
    expect(recurse_profile.from(me) == nil, "a profile without a whole-number ID isn't anyone")
end

h.finish("connection")
