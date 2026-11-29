-- Conversion of the game's data to Lua source, and back, with the same shape (see the
-- replay invariant). The history, the rules' events and timers, and the values that leave
-- the game's sandbox are all saved this way. Plain data is strings, numbers, booleans and
-- tables of plain data. The rules' tables can also share tables, have cycles, and have
-- people in them.
local plain_data = {}

local keywords = {}
for word in string.gmatch("and break do else elseif end false for function global goto if in local nil not or repeat"
        .. " return then true until while", "%S+") do
    keywords[word] = true
end

local function is_identifier(k)
    return type(k) == "string" and not keywords[k] and string.find(k, "^[%a_][%w_]*$") ~= nil
end

local function path_to(path, k)
    if is_identifier(k) then return path .. "." .. k end
    return path .. "[" .. (type(k) == "string" and string.format("%q", k) or tostring(k)) .. "]"
end

local function format_number(n)
    if math.type(n) == "integer" then return string.format("%q", n) end
    if n ~= n then return "0/0" end
    if n == math.huge then return "1/0" end
    if n == -math.huge then return "-1/0" end
    local text = string.format("%.17g", n)
    -- Keep floats like 3.0 from coming back as integers
    return string.find(text, "^-?%d+$") and text .. ".0" or text
end

-- A string, number or boolean as Lua source, or nil for any other value
local function scalar_source(v)
    local t = type(v)
    if t == "string" then return string.format("%q", v)
    elseif t == "number" then return format_number(v)
    elseif t == "boolean" then return tostring(v) end
end

-- plain_data.serialize(value, id_of, name) gives the text. id_of(v) is the ID of the
-- person v, or nil if v isn't a person. The text has each person's ID in place of the
-- person. Without id_of, the value is plain data that goes to the browser, so a table
-- can't be a key.
-- plain_data.deserialize(text, person) gives the value again. person(id) is the person
-- with the ID `id`.
-- The text makes every table first, in the order that the tables are first reached,
-- breadth first. Then the text sets the tables' keys. It sets each table's keys in the
-- order that the fork of Lua visits them (see vendor/lua/CHANGES-FROM-LUA.md). So the
-- copy visits its keys in the same order as the original. The same value also always
-- gives the same text. The text looks like this:
--     local T = {} for i = 1, 3 do T[i] = {} end
--     T[1].players = T[2]
--     T[2][1] = P("rc:1234")
--     ...
--     return T[1]
-- plain_data.serialize raises an error that names the place that can't be saved, like
-- "value.f is a function". The error uses `name` in place of "value" if `name` is given.
function plain_data.serialize(value, id_of, name)
    name = name or "value"
    local plain = id_of == nil
    id_of = id_of or function() end
    -- The place where each table was first reached, as the number of the parent table and
    -- the table's key in the parent. The path is built as text only for an error.
    local numbers, tables, parents, keys = {}, {}, {}, {}
    local function path_of(n)
        local chain = {}
        while n ~= 1 do
            chain[#chain + 1] = n
            n = parents[n]
        end
        -- (A long path shows only its end.)
        local path, from = name, #chain
        if from > 12 then path, from = name .. "...", 10 end
        for j = from, 1, -1 do
            local k = keys[chain[j]]
            if type(k) == "table" then
                local id = id_of(k)
                path = path .. (id and "[" .. id .. "]" or "[a table]")
            else
                path = path_to(path, k)
            end
        end
        return path
    end
    -- 'where' is the number of the table that holds v, or nil for the root value. 'key' is
    -- v's key in that table. If 'is_key' is true, v is the key itself.
    local function expression(v, where, key, is_key)
        local t, scalar = type(v), scalar_source(v)
        if scalar then return scalar end
        local function path()
            if not where then return name end
            if is_key then return path_of(where) .. " (a key)" end
            local n = #tables + 1
            parents[n], keys[n] = where, key
            return path_of(n)
        end
        if t == "table" then
            local id = id_of(v)
            if plain and is_key then error(path() .. " is a table (a key can't be a table)", 0) end
            if id ~= nil then return "P(" .. string.format("%q", id) .. ")" end
            if debug.getmetatable(v) ~= nil then
                error(path() .. " has a metatable (only plain tables and people can be saved)", 0)
            end
            local n = numbers[v]
            if not n then
                n = #tables + 1
                numbers[v], tables[n], parents[n], keys[n] = n, v, where, key
            end
            return "T[" .. n .. "]"
        end
        error(path() .. " is a " .. t .. " (only strings, numbers, booleans, tables and people can be saved)", 0)
    end
    local root = expression(value)
    local sets = {}
    local i = 1
    -- `tables` grows as the loop reaches new tables
    while i <= #tables do
        for k, v in next, tables[i] do
            local key = expression(k, i, nil, true)
            local target = is_identifier(k) and "T[" .. i .. "]." .. k or "T[" .. i .. "][" .. key .. "]"
            sets[#sets + 1] = target .. " = " .. expression(v, i, k)
        end
        i = i + 1
    end
    return "local T = {} for i = 1, " .. #tables .. " do T[i] = {} end\n" .. table.concat(sets, "\n")
        .. (#sets > 0 and "\n" or "") .. "return " .. root .. "\n"
end

-- (The text runs as Lua code. The code only makes tables and sets their keys, so it runs
-- a few instructions for each byte. serialize never writes text that runs much
-- more, like a loop that never ends. So this function stops such text with an error.)
local INSTRUCTIONS_PER_BYTE = 10
function plain_data.deserialize(text, person)
    local fn, err = load(text, "=args", "t", {P=person})
    if not fn then error("corrupt arguments: " .. err, 0) end
    local runner = coroutine.create(fn)
    debug.sethook(runner, function() error("corrupt arguments: they do too much to be saved arguments", 0) end, "",
        INSTRUCTIONS_PER_BYTE * #text + 1000)
    local ok, value = coroutine.resume(runner)
    if not ok then error(value, 0) end
    if coroutine.status(runner) ~= "dead" then error("corrupt arguments: they yield", 0) end
    return value
end

return plain_data
