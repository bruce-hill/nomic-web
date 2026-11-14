-- Checks session cookies and reading secrets files
package.path = "lib/?.lua;" .. package.path
local session = require("session")
local read_secrets = require("secrets")

local failures = 0
local function expect(cond, what)
    if not cond then
        failures = failures + 1
        print("FAIL " .. what)
    end
end

local key, now = "test key", 1000
local cookie = session.sign(key, "rc:1", {username="alice", name="Alice A"}, now + 60)
local id, profile = session.verify(key, cookie, now)
expect(id == "rc:1" and profile.username == "alice" and profile.name == "Alice A", "a signed cookie verifies")
expect(session.verify("other key", cookie, now) == nil, "another key's cookie doesn't verify")
expect(session.verify(key, cookie, now + 60) == nil, "an expired cookie doesn't verify")
local data, sig = string.match(cookie, "^(.*)%.(.*)$")
local forged = string.gsub(data, "31", "32", 1) .. "." .. sig -- "rc:1" -> "rc:2"
expect(forged ~= cookie and session.verify(key, forged, now) == nil, "a changed cookie doesn't verify")
for _, garbled in ipairs({"", ".", "abc", "zz.zz", "abc.def", data, cookie .. "0"}) do
    expect(session.verify(key, garbled, now) == nil, "garbled cookie " .. string.format("%q", garbled))
end

expect(session.cookie("a=1; session=xyz; b=2", "session") == "xyz", "finds a cookie")
expect(session.cookie("mysession=1", "session") == nil, "only finds whole cookie names")
expect(session.cookie(nil, "session") == nil, "no Cookie header")

local path = os.tmpname()
local f = assert(io.open(path, "w"))
f:write([[
# a comment
A=plain
 export B = "quoted value"
C='single' # comment
D=abc123   # comment after
E=
F=x#y
]])
f:close()
local secrets = read_secrets(path)
os.remove(path)
expect(secrets.A == "plain", "plain value")
expect(secrets.B == "quoted value", "export and double quotes")
expect(secrets.C == "single", "single quotes with a comment")
expect(secrets.D == "abc123", "comment after a value")
expect(secrets.E == "", "empty value")
expect(secrets.F == "x#y", "# inside a value")

if failures > 0 then os.exit(1) end
print("session: ok")
