-- Checks that plain data survives a round trip through the serializer
package.path = "lib/?.lua;" .. package.path
local store = require("store")

local failures = 0
local function expect(cond, what)
    if not cond then
        failures = failures + 1
        print("FAIL " .. what)
    end
end

local original = {
    ["end"]="keyword key", ["with space"]=1, [true]=false, [1.5]="float key",
    big=2^60, small=-0.1, inf=math.huge, ninf=-math.huge, nan=0/0,
    text="quote \" backslash \\ newline \n nul \0 high \255",
    list={1, 2, {3, {4}}},
    int=3, float=3.0, negzero=-0.0, maxint=math.maxinteger, minint=math.mininteger,
    global="reserved in some Lua 5.5 builds",
}
local text = store.serialize(original)
local copy = store.deserialize(text)
expect(copy["end"] == "keyword key" and copy["with space"] == 1 and copy[true] == false
    and copy[1.5] == "float key", "keys")
expect(copy.big == 2^60 and copy.small == -0.1 and copy.inf == math.huge and copy.ninf == -math.huge
    and copy.nan ~= copy.nan, "numbers")
expect(copy.text == original.text, "string escapes")
expect(math.type(copy.int) == "integer" and math.type(copy.float) == "float" and copy.float == 3
    and 1 / copy.negzero == -math.huge and copy.maxint == math.maxinteger and copy.minint == math.mininteger
    and copy.global == original.global, "integers and floats")
expect(copy.list[3][2][1] == 4, "nested lists")
expect(store.serialize(copy) == text, "serializing is deterministic")

local function rejects(value, message)
    local ok, err = pcall(store.serialize, value)
    expect(not ok and string.find(err, message, 1, true), "rejects " .. message .. " (got " .. tostring(err) .. ")")
end
local cycle = {}
cycle.self = cycle
rejects(cycle, "value.self is the same table as value")
rejects({f=print}, "value.f is a function")
rejects({[{}]=1}, "has a table key")
rejects({t=setmetatable({}, {})}, "value.t has a metatable")
local deep = {}
for _ = 1, 150 do deep = {deep} end
rejects(deep, "nested too deeply")

-- The rules' tables can share tables, have cycles, and have people in them.
do
    local ids = setmetatable({}, {__mode="k"})
    local objects = {}
    local function person(id)
        if not objects[id] then
            objects[id] = setmetatable({}, {__index=function() return id end})
            ids[objects[id]] = id
        end
        return objects[id]
    end
    local function id_of(v) return ids[v] end
    local function save(v) return store.serialize_state(v, id_of) end
    local function load_state(saved) return store.deserialize_state(saved, person) end
    local alice, bob = person("rc:1"), person("guest:bob")

    local shared = {1, 2}
    local state = {players={alice, bob}, points={[alice]=3, [bob]=5}, a=shared, b=shared,
        ["end"]="keyword", [true]=false, [1.5]="float key", nested={{{}}}, int=3, float=3.0,
        nan=0/0, inf=math.huge, text="quote \" newline \n nul \0"}
    state.self = state
    state.points.history = {state.points, shared}
    local restored = load_state(save(state))
    expect(restored.a == restored.b and restored.a ~= shared and restored.a[2] == 2, "shared tables stay shared")
    expect(restored.self == restored and restored.points.history[1] == restored.points
        and restored.points.history[2] == restored.a,
        "cycles survive")
    expect(restored.players[1] == alice and restored.players[2] == bob and restored.points[alice] == 3
        and restored.points[bob] == 5, "people come back as the same person objects, as keys and values")
    expect(restored["end"] == "keyword" and restored[true] == false and restored[1.5] == "float key"
        and math.type(restored.int) == "integer" and math.type(restored.float) == "float"
        and restored.nan ~= restored.nan
        and restored.inf == math.huge and restored.text == state.text and #restored.nested[1] == 1,
        "keys and values of every kind survive")
    expect(load_state(save(42)) == 42 and load_state(save("x")) == "x" and load_state(save({})) ~= nil,
        "values that aren't tables survive")

    -- Keys come back in the order the game visits them, and the same state gives the same text
    local ordered = {}
    for _, k in ipairs({"zebra", "apple", "mango"}) do ordered[k] = #k end
    ordered[alice], ordered[10], ordered[2] = "a", "ten", "two"
    ordered.apple = nil
    ordered.apple = 1
    local function order(t)
        local keys = {}
        for k in next, t do keys[#keys + 1] = ids[k] or tostring(k) end
        return table.concat(keys, " ")
    end
    local back = load_state(save(ordered))
    expect(order(back) == order(ordered) and order(back) == "2 10 zebra mango rc:1 apple",
        "keys come back in the order the game visits them (" .. order(back) .. ")")
    expect(save(back) == save(ordered) and save(load_state(save(state))) == save(state),
        "the same state gives the same text")

    -- Errors name the value that can't be saved.
    local function problem(value)
        local ok, err = pcall(save, value)
        return not ok and err
    end
    expect(problem({f=print})
        == "value.f is a function (only strings, numbers, booleans, tables and people can be saved)",
        "a function can't be saved")
    local long = {}
    local inner = long
    for _ = 1, 50 do inner.next = {}; inner = inner.next end
    inner.f = print
    expect(string.find(problem(long), "^value%.%.%.%.next%.next") and #problem(long) < 200,
        "a long path only shows its end")
    expect(string.find(problem({list={1, {coroutine.create(print)}}}), "value.list[2][1] is a thread", 1, true),
        "errors name the path to a value that can't be saved")
    expect(string.find(problem({points={[alice]={print}}}), "value.points[rc:1][1] is a function", 1, true),
        "a person as a key is named by their ID")
    expect(string.find(problem({setmetatable({}, {})}), "value[1] has a metatable", 1, true),
        "a table with a metatable can't be saved")
    expect(string.find(problem({[print]=1}), "value (a key) is a function", 1, true), "a function can't be a key")

    -- Loading stops text that does much more work than a saved state would, like a loop.
    local function loads(source) return (pcall(store.deserialize_state, source, person)) end
    expect(not loads("while true do end") and not loads("local t = {} for i = 1, 1e9 do t[i] = i end return t"),
        "text that does too much isn't loaded")
    expect(not loads("return os.exit()") and loads("return P('rc:1')"),
        "loading a state can only use people")

    -- Deep and big states don't need deep recursion, and aren't slow
    local chain = {}
    inner = chain
    for _ = 1, 100000 do inner.next = {}; inner = inner.next end
    local depth, t = 0, load_state(save(chain))
    while t.next do depth, t = depth + 1, t.next end
    expect(depth == 100000, "a deeply nested state survives")
    local big = {}
    for i = 1, 20000 do big["player" .. i] = {points=i, person=person("p" .. i % 50), list={i}} end
    local start = os.clock()
    local saved = save(big)
    local loaded = load_state(saved)
    local took = os.clock() - start
    expect(loaded.player20000.points == 20000 and loaded.player7.person == person("p7"),
        "a big state survives")
    expect(took < 2, "a state of 80,000 values is saved and loaded quickly (" .. took .. " seconds)")
end

if failures > 0 then
    print(failures .. " store test(s) failed")
    os.exit(1)
end
print("store: ok")
