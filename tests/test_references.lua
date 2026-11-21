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

expect(references.person("guest:alice") == '(Person "guest:alice")', "a person is their ID")
expect(references.person_id('(Person "guest:alice")') == "guest:alice", "a person's ID can be read back")
expect(references.person_id('hi (Person "guest:alice")') == nil, "only text that's a person alone is one")
expect(references.timestamp(1763560000.75) == "(Timestamp 1763560000)", "a time is in whole seconds")
for _, bad in ipairs({"soon", 1/0, 0/0}) do
    expect(not pcall(references.timestamp, bad), "a time has to be a number of seconds, not " .. tostring(bad))
end
expect(references.message(42) == "(Message 42)" and references.message(42.0) == "(Message 42)",
    "a message is its number")
for _, bad in ipairs({0, 4.5, "4x"}) do
    expect(not pcall(references.message, bad), "a message's number has to be a whole number, not " .. tostring(bad))
end
expect(references.rule(8) == "(Rule 8)", "a rule is its number")
for _, bad in ipairs({0, 2.5, "8x"}) do
    expect(not pcall(references.rule, bad),
        "a rule's number has to be a whole number, not " .. tostring(bad))
end
expect(references.call("Proposal $", {15}) == "(Proposal 15)"
    and references.call("vote $ on $", {"yes", 2.5}) == '(vote "yes" on 2.5)',
    "a call is its pattern with its arguments")
for _, bad in ipairs({'say "hi"', "a\nb", "$x", {}, -1, 1/0, 0/0, 1e20}) do
    expect(not pcall(references.call, "x $", {bad}), "a call's text can't be " .. tostring(bad))
end
expect(references.is_quotable("rc:1234") and not references.is_quotable('a"b'), "IDs have to fit in quotes")

if failures > 0 then
    print(failures .. " reference test(s) failed")
    os.exit(1)
end
print("references: ok")
