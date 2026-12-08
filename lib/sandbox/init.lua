-- A sandbox, where code runs as Nomsu code with limits, in transactions that can roll
-- back, and with no way out except its effects. People are the only values that aren't
-- plain data. The game's kernel is a sandbox (see kernel/init.lua), and so is each
-- person's sandbox (see kernel/player_sandbox.lua).
require("nomsu_install")
local nomsu = require("nomsu")
local Text = require("text")
local Limits = require("nomsu_limits")
local references = require("references")
local copy_of = require("tables").copy_of
local enhance_error = require("error_handling").enhance_error

-- Call fn in a Nomsu runtime's limits, like the runtime's run method. fn counts against
-- the limits of the code that's running. Return whether fn worked, and then fn's result.
local function run_in_limits(runtime, fn)
    return Limits.run_limited(runtime.limits, function() return xpcall(fn, enhance_error) end)
end

local MAX_COPY = 1e6          -- the most values in one copy of a value that leaves a sandbox
local MAX_FIELD = 1024        -- the most bytes in a person's ID or in one field of a profile
local MAX_REFERENCE = 4096    -- the most bytes in a reference, like (Person "guest:alice")
local REPLAYED_LIMITS = {instructions=1e6, memory=256 * 1024}

local LIVE_LIMITS = {instructions=1e6, memory=256 * 1024, seconds=1}

-- Sandboxed code reaches the outside world only through the effects that each run gets:
-- - print(text) gets the text that the code prints.
-- - notice(recipient, text) gets a notice from the kernel to one person, like a
--   listener's failure. A notice isn't kept.
-- - reply(reply) gets each view that the rules send back to the person whose request the
--   sandbox is handling. The reply format is {title, parts}. A reply isn't kept.
-- - send(request) gets each request that the code sends, and returns the answer.
-- - try(prop, code, n) returns the problem with enacting some code as a proposal for the
--   run's nth try, or nil. The entry records each try's result for replays.
local function ignore() end

-- Effects that do nothing, with `try` as the `try` effect
local function inert(try)
    return {print=ignore, notice=ignore, reply=ignore, send=ignore, try=try}
end
local function failing(why) return function() error(why, 0) end end
local SILENT = inert(failing("Code that's being tried can't try enacting anything."))
-- The effects of a panel while the game computes it. A panel can only look at the game.
local VIEWING = inert(failing("A panel can't try enacting anything."))

-- The effects for a replay of an entry. A replay gives the first run's results.
local function replaying(entry)
    return inert(function(_, _, n) return entry.recorded[n] or nil end)
end

local Sandbox = {}
Sandbox.__index = Sandbox

-- The people of a game. All of the game's sandboxes share the people. `ids` has each
-- person's ID by the person, and `objects` has each person by ID. A person's fields come
-- from the profile that profile_of(id) gives, like their username.
local function new_people(profile_of)
    -- The tables are weak, so people whom nothing refers to don't pile up. A person who
    -- is made again is a new object, but no code can tell the new object from the old
    -- one.
    local people = {ids=setmetatable({}, {__mode="k"}), objects=setmetatable({}, {__mode="v"})}
    people.meta = {
        __index=function(person, key)
            local id = people.ids[person]
            if key == "id" then return id end
            local profile = profile_of(id)
            return profile and profile[key]
        end,
        __newindex=function() error("People can't be changed.", 2) end,
        __tostring=function(person) return references.person(people.ids[person]) end,
        __lt=function(a, b) return people.ids[a] < people.ids[b] end,
        __metatable=false,
    }
    return people
end

-- Whether a value can be a person's ID. An ID has to fit in quotes (see references.lua).
local function is_id(id)
    return type(id) == "string" and id ~= "" and #id <= MAX_FIELD and references.is_quotable(id)
end

-- The person with an ID. Each ID always gives the same object.
function Sandbox:person(id)
    if not is_id(id) then
        local given = type(id) ~= "string" and type(id)
            or #id > MAX_FIELD and "text that's longer than " .. MAX_FIELD .. " bytes"
            or string.format("%q", id)
        error("A person's ID has to be some text, not " .. given .. ".", 0)
    end
    local people = self.people
    local person = people.objects[id]
    if not person then
        person = setmetatable({}, people.meta)
        people.objects[id], people.ids[person] = person, id
    end
    return person
end

-- A copy of a value that's leaving a sandbox. The copy has each person as their reference
-- text. This function fails if the value isn't plain data.
function Sandbox:plain(value, seen, count)
    local kind = type(value)
    -- (nomsu.plain_copy makes two tables for each call, even for a value that it returns
    -- as it is)
    if kind == "string" or kind == "number" or kind == "boolean" or kind == "nil" then return value end
    if kind ~= "table" then return nomsu.plain_copy(value) end
    local id = self.people.ids[value]
    if id then return references.person(id) end
    if getmetatable(value) ~= nil then
        error("A sandbox value can only be a plain table (one with no metatable).", 0)
    end
    seen, count = seen or {}, count or {n=0}
    if seen[value] then error("A sandbox value can't contain a cycle.", 0) end
    seen[value] = true
    local copy = {}
    for k, v in pairs(value) do
        count.n = count.n + 1
        if count.n > MAX_COPY then error("That value is too big to send.", 0) end
        copy[self:plain(k, seen, count)] = self:plain(v, seen, count)
    end
    seen[value] = nil
    return copy
end

-- A copy of plain data that's coming into a sandbox. The copy has each person's reference
-- text as the person.
function Sandbox:from_plain(value)
    if type(value) == "string" then
        local id = references.person_id(value)
        if is_id(id) then return self:person(id) end
        return value
    end
    if type(value) ~= "table" then return value end
    local copy = {}
    for k, v in pairs(value) do copy[self:from_plain(k)] = self:from_plain(v) end
    return copy
end

-- Call fn(...) in a transaction (see vendor/lua/CHANGES-FROM-LUA.md). The event log joins
-- the transaction, so a rollback also removes the events that fn caused.
function Sandbox:transaction(fn, ...)
    return self.event_log:transaction(fn, ...)
end

-- Call fn(...) in a transaction. If fn fails, the rollback undoes all of fn's work, and
-- this function raises fn's error. The rollback keeps three things:
--   - fn's work still counts against the run's own copy of the limits. The rollback
--     undoes Nomsu's count of instructions too, so this function lowers the limit by the
--     number of instructions that the rollback gave back.
--   - The results of fn's tries stay recorded, because a replay asks for them in order.
--   - The kernel keeps a dry run's lacks too (see kept_by_rollback in
--     kernel/enactment.lua).
-- An error from going over a limit passes through, and Nomsu's (try) doesn't catch it. If
-- the lowered limit is below the instructions that the run has used, Nomsu stops the code
-- at its next check.
local UNDONE = {}
function Sandbox:atomically(fn, ...)
    local ok, err = pcall(self.transaction, self, function(...)
        local worked, problem = pcall(fn, ...)
        if not worked then
            -- This error table is made inside the transaction, so it survives the
            -- rollback.
            error({UNDONE, problem, self:kept_by_rollback()}, 0)
        end
    end, ...)
    if ok then return end
    if type(err) ~= "table" or err[1] ~= UNDONE then error(err, 0) end
    self:keep_after_rollback(err[3])
    error(err[2], 0)
end

-- The work that a rollback keeps, from inside the transaction (see Sandbox:atomically).
-- The format is {remaining, tries, tried}.
function Sandbox:kept_by_rollback()
    return {Limits.remaining_instructions(), self.tries, {table.unpack(self.tried, 1, self.tries)}}
end

-- Put back the work that a rollback keeps (see Sandbox:kept_by_rollback)
function Sandbox:keep_after_rollback(kept)
    local remaining, tries, tried = table.unpack(kept, 1, 3)
    local limits = self.nomsu.limits
    if limits and limits.instructions and remaining ~= math.huge then
        limits.instructions = limits.instructions - (Limits.remaining_instructions() - remaining)
    end
    self.tries = tries
    for i = 1, tries do self.tried[i] = tried[i] end
end

-- Call fn(), and then undo everything that fn did. Return fn's result as plain data, or
-- raise fn's error. The rollback keeps the same things as Sandbox:atomically.
function Sandbox:undone(fn)
    local _, worked, result, kept = self:rolled_back(function()
        local worked, result = pcall(fn)
        if worked then worked, result = pcall(self.plain, self, result) end
        return worked, result, self:kept_by_rollback()
    end)
    self:keep_after_rollback(kept)
    if not worked then error(result, 0) end
    return self:from_plain(result)
end

-- Call fn(...) in a transaction that's always rolled back. Return the instructions that
-- were left when fn finished, and then fn's results, or raise fn's error. The results
-- leave the transaction in an error, so they survive the rollback.
local KEPT = {}
function Sandbox:rolled_back(fn, ...)
    local ok, err = pcall(self.transaction, self, function(...)
        local results = table.pack(fn(...))
        error({KEPT, Limits.remaining_instructions(), results}, 0)
    end, ...)
    assert(not ok)
    if type(err) ~= "table" or err[1] ~= KEPT then error(err, 0) end
    return err[2], table.unpack(err[3], 1, err[3].n)
end

-- Seal the sandbox's Nomsu runtime. Every call in sealed code is written in the code.
-- Sealed code can't get an action as a value with (the action: ...), and it can't call
-- methods with (with $value: ...). Sealed code can't use metatables or loops over
-- iterators, since both call a function with no call in the code. Sealed code can only
-- (call ...) a function that it writes in place with (func ...). Nomsu's chained
-- comparisons, like (1 < $x < 3), compile to a call of a (func ...).
function Sandbox:seal()
    self.nomsu:seal()
    local rules = self.nomsu.environment.COMPILE_RULES
    local call = rules["call"]
    for _, stub in ipairs({"the action", "with", "for 1 in iterator", "for 1 = 2 in iterator"}) do
        rules[stub] = nil
    end
    local runtime = self.nomsu.environment.RUNTIME_ENV
    for _, name in ipairs({"setmetatable", "getmetatable", "set_1_x27s_metatable_to", "_1_x27s_metatable"}) do
        runtime[name] = nil
    end
    rules["call"] = function(env, tree, fn, ...)
        if not (fn and fn.type == "Action" and fn:get_stub() == "func") then
            env.at_1_fail(tree, "Compile error: Code can only call a function that it writes in place, like "
                .. "(call (func $x: return ($x + 1)) 2). To call an action, write the action, like (greet $person).")
        end
        return call(env, tree, fn, ...)
    end
end

-- Run some code, as text or as a function that runs code. Return whether the code worked,
-- and then a plain copy of its result (see Sandbox:plain), or the error. A sealed runtime
-- would copy the result with nomsu.plain_copy, which refuses people. So this function
-- unseals the runtime and copies the result itself.
-- HACK: this function relies on Nomsu's Runtime:run copying the result only when the
-- runtime is sealed.
function Sandbox:run(code, effects)
    self.effects, self.tries, self.tried = effects, 0, {}
    -- Each run gets its own copy of the limits. Sandbox:atomically can lower the copy.
    if self.limits then self.nomsu.limits = copy_of(self.limits) end
    local sealed = self.nomsu.sealed
    self.nomsu.sealed = false
    local ok, a, b = pcall(type(code) == "function" and run_in_limits or self.nomsu.run, self.nomsu, code)
    self.nomsu.sealed = sealed
    if not ok then return false, a end
    if not a then return a, b end
    return pcall(self.plain, self, b)
end

-- The argument of a reference of the kind `stub`, like 42 for "(Reply 42)", or `value`
-- itself if it isn't a reference. This function fails for a reference of another kind.
function Sandbox:referred(value, stub)
    if type(value) ~= "string" or not string.match(value, "^%(.*%)$") then return value end
    local found, args = self:reference(value)
    if not found then return value end
    if found ~= stub then error("That's " .. value .. ", not a " .. string.lower(stub) .. ".", 0) end
    return args[1]
end

-- The stub and the list of arguments of a reference, or nil (see references.lua). A
-- reference is only a call of a clickable action with an argument for each of the
-- pattern's, and each argument is a number or quoted text. Parsing doesn't count against
-- the limits, so text that's too long isn't a reference.
function Sandbox:reference(text)
    if type(text) ~= "string" or #text > MAX_REFERENCE then return nil end
    local usual_stub, usual_args = self:plain_reference(text)
    if usual_stub ~= nil then return usual_stub or nil, usual_args end
    local ok, tree = pcall(self.nomsu.environment._1_parsed, text)
    if not ok or type(tree) ~= "table" or tree.type ~= "File" or #tree ~= 1 then return nil end
    local args = self:literal_args(tree[1])
    if not args then return nil end
    local stub = tree[1]:get_stub()
    local _, arity = string.gsub(self.clickables[stub].pattern, "%$", "")
    if #args == arity then return stub, args end
end

-- Reads the usual form of a reference without Nomsu's parser, which takes twenty times as
-- long. The usual form is a capitalized word, and then arguments that are whole numbers
-- or quoted text with no backslash or control character, each after one space. This
-- function returns the same stub and arguments as the parser, false if the text isn't a
-- reference, or nil for text in another form, which only the parser can read.
function Sandbox:plain_reference(text)
    local name, rest = string.match(text, "^%((%u%a*)(.*)%)$")
    if not name then return nil end
    local args, i = {}, 1
    while i <= #rest do
        local number = string.match(rest, "^ (%d+)", i)
        if number then
            -- (A longer number can lose digits or be a fraction, and the parser decides)
            if #number > 15 then return nil end
            args[#args + 1] = tonumber(number)
            i = i + 1 + #number
        else
            local quoted = string.match(rest, '^ "([^"%c$\\]*)"', i)
            if not quoted or not utf8.len(quoted) then return nil end
            args[#args + 1] = quoted
            i = i + 3 + #quoted
        end
        -- A number is followed by the end or by a space, like "3 4", and not by a letter
        -- or a point
        local following = string.sub(rest, i, i)
        if following ~= "" and following ~= " " then return nil end
    end
    local clickable = self.clickables[name]
    if not clickable then return false end
    local _, arity = string.gsub(clickable.pattern, "%$", "")
    if #args ~= arity then return false end
    return name, args
end

-- The list of arguments of a call of a clickable action, as a syntax tree, or nil unless
-- each argument is a number or quoted text
function Sandbox:literal_args(call)
    local clickables = self.clickables
    if type(call) ~= "table" or call.type ~= "Action" or not clickables[call:get_stub()] then return nil end
    local args = {}
    for _, arg in ipairs(call:get_args()) do
        if arg.type == "Number" and tonumber(arg[1]) then
            args[#args + 1] = tonumber(arg[1])
        elseif arg.type == "Text" and #arg == 1 and references.is_quotable(arg[1]) then
            args[#args + 1] = arg[1]
        elseif arg.type == "Text" and #arg == 0 then
            args[#args + 1] = ""
        else
            return nil
        end
    end
    return args
end

function Sandbox:check_variables()
    local runtime = self.nomsu.environment.RUNTIME_ENV
    for _, name in ipairs(changedkeys(runtime)) do
        local value = rawget(runtime, name)
        if self.base[name] ~= nil and value ~= self.base[name] then error(self:base_problem(name), 0) end
        if value ~= nil and type(value) ~= "function" then
            error("Rules can't keep data in variables, like $" .. Text.from_lua_id(name) .. ". To remember "
                .. "something, make an event happen, and ask about it with (the last time ...).", 0)
        end
    end
end

-- Values that the kernel, people's sandboxes and trials of code use
Sandbox.SILENT, Sandbox.VIEWING, Sandbox.LIVE_LIMITS, Sandbox.MAX_FIELD = SILENT, VIEWING, LIVE_LIMITS, MAX_FIELD
Sandbox.REPLAYED_LIMITS, Sandbox.run_in_limits = REPLAYED_LIMITS, run_in_limits
Sandbox.new_people, Sandbox.replaying = new_people, replaying

return Sandbox
