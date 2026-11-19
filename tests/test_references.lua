-- Checks how references are written as text
package.path = "lib/?.lua;" .. package.path
local references = require("references")

local failures = 0
local function expect(cond, what)
    if not cond then
        failures = failures + 1
        print("FAIL " .. what)
    end
end

expect(references.person("guest:alice") == "𓊆person:guest:alice𓊇", "a person is their ID")
expect(references.person_id("𓊆person:guest:alice𓊇") == "guest:alice", "a person's ID can be read back")
expect(references.person_id("hi 𓊆person:guest:alice𓊇") == nil, "only text that's a person alone is one")
expect(references.time(1763560000.75) == "𓊆time:1763560000𓊇", "a time is in whole seconds")
for _, bad in ipairs({"soon", 1/0, 0/0}) do
    expect(not pcall(references.time, bad), "a time has to be a number of seconds, not " .. tostring(bad))
end
expect(references.upgraded("𓊆guest:alice𓊇 and 𓊆rc:1𓊇") == "𓊆person:guest:alice𓊇 and 𓊆person:rc:1𓊇",
    "people as they used to be written are upgraded")
expect(references.upgraded("𓊆person:rc:1𓊇 at 𓊆time:5𓊇") == "𓊆person:rc:1𓊇 at 𓊆time:5𓊇",
    "references are left as they are")

if failures > 0 then
    print(failures .. " reference test(s) failed")
    os.exit(1)
end
print("references: ok")
