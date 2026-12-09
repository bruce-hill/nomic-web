-- The rules page keeps each definition once and links its history by rule number.
package.path = "tests/?.lua;" .. package.path
local h = require("harness")
local Game = require("nomic")
local json = require("json")

local expect = h.expect
local rules = {
    {key="a", code="first a"},
    {key="b", code="first b"},
    {key="a", code="second a", definer="(Proposal 1)", time=1000},
    {key="a", definer="(Proposal 1)", time=1000},
    {key="b", code="second b", definer="(Proposal 2)", time=2000},
    {key="a", code="third a", definer="(Proposal 2)", time=2000},
}
local game = setmetatable({sandbox={rules=rules,
    rule_in_force=function(_, n) return n == 5 or n == 6 end}}, Game)
local list = json.decode(json.encode(game:rule_list()))
local enactments = json.decode(json.encode(game:enactments()))
expect(list[1].previous == false and list[2].previous == false, "each definition starts its own history")
expect(list[6].previous == 4 and list[4].previous == 3 and list[3].previous == 1,
    "history links through changes and removals, skipping unrelated definitions")
expect(list[5].previous == 2, "interleaved definitions keep separate histories")
expect(list[4].kind == "removal" and list[4].code == "" and not list[4].in_force,
    "removals remain readable in the history")
expect(list[6].code == "third a" and list[6].in_force, "the current definition keeps its own code and status")
for e, enactment in ipairs(enactments) do
    for _, number in ipairs(enactment.rules) do
        expect(list[number].enactment == e, "enactments refer directly to their definitions")
    end
end
expect(enactments[1].rules[1] == 1 and enactments[2].rules[1] == 3 and enactments[3].rules[2] == 6,
    "enactments keep definition order")

-- Long code makes duplicated history dominate the size of a rules message.
local code = string.rep("x", 1024)
for i = 1, 100 do rules[i] = {key="a", code=code} end
local encoded = json.encode(game:rule_list())
expect(#encoded < 2 * #rules * #code, "the rules message grows linearly with definition history")

h.finish("rules page")
