-- Conversion of plain data to Lua source, and back exactly. Plain data is strings,
-- numbers, booleans and tables of plain data, with no cycles, shared tables or
-- metatables. The history is saved this way (see storage.lua). The game also uses this
-- module to check and measure the values that leave the game's sandbox, like requests,
-- answers and panels. The tables that the rules keep in events and timers need more than
-- plain data, so they have functions of their own (see store.serialize_state).
local store = {}

-- Lua can't parse table literals nested ~200 deep
local MAX_DEPTH = 100

local keywords = {}
local KEYWORDS = "and break do else elseif end false for function global goto if in local nil not or repeat return"
    .. " then true until while"
for word in string.gmatch(KEYWORDS, "%S+") do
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

local key_type_order = {boolean=1, number=2, string=3}
local function key_less(a, b)
    local ta, tb = type(a), type(b)
    if ta ~= tb then return key_type_order[ta] < key_type_order[tb] end
    if ta == "boolean" then return not a and b end
    return a < b
end

-- Some plain data as Lua source. If the value isn't plain data, raises an error that
-- names the place that isn't plain, like "value.f is a function".
function store.serialize(value)
    local out, seen = {}, {}
    local function write(v, path, depth)
        local t = type(v)
        if t == "string" then
            out[#out + 1] = string.format("%q", v)
        elseif t == "number" then
            out[#out + 1] = format_number(v)
        elseif t == "boolean" then
            out[#out + 1] = tostring(v)
        elseif t == "table" then
            if seen[v] then
                error(path .. " is the same table as " .. seen[v]
                    .. " (plain data can't share tables or have cycles)", 0)
            end
            if debug.getmetatable(v) ~= nil then
                error(path .. " has a metatable (plain data can only have plain tables)", 0)
            end
            if depth > MAX_DEPTH then error(path .. " is nested too deeply", 0) end
            seen[v] = path
            local keys = {}
            for k in next, v do
                if not key_type_order[type(k)] then
                    error(path .. " has a " .. type(k) .. " key (keys must be strings, numbers or booleans)", 0)
                end
                keys[#keys + 1] = k
            end
            if #keys == 0 then
                out[#out + 1] = "{}"
                return
            end
            table.sort(keys, key_less)
            local indent = string.rep("  ", depth)
            out[#out + 1] = "{\n"
            for _, k in ipairs(keys) do
                out[#out + 1] = indent .. "  "
                if is_identifier(k) then
                    out[#out + 1] = k
                else
                    out[#out + 1] = "["
                    write(k, path, depth + 1)
                    out[#out + 1] = "]"
                end
                out[#out + 1] = "="
                write(rawget(v, k), path_to(path, k), depth + 1)
                out[#out + 1] = ",\n"
            end
            out[#out + 1] = indent .. "}"
        else
            error(path .. " is a " .. t .. " (plain data can only be strings, numbers, booleans and tables)", 0)
        end
    end
    write(value, "value", 0)
    return table.concat(out)
end

-- Conversion of the rules' tables to Lua source, and back, with the same shape (see I1,
-- and the table arguments in events.lua and timer_log.lua). The tables can share tables,
-- have cycles, and have people in them.
--   store.serialize_state(value, id_of) gives the text. id_of(v) is the ID of the person
--   v, or nil if v isn't a person. The text has each person's ID in place of the person.
--   store.deserialize_state(text, person) gives the value again. person(id) is the person
--   with the ID `id`.
-- The text makes every table first, in the order that the tables are first reached,
-- breadth first. Then the text sets the tables' keys. It sets each table's keys in the
-- order that the fork of Lua visits them (see vendor/lua/CHANGES-FROM-LUA.md). So the
-- copy visits its keys in the same order as the original. The same state also always
-- gives the same text. The text looks like this:
--     local T = {} for i = 1, 3 do T[i] = {} end
--     T[1].players = T[2]
--     T[2][1] = P("rc:1234")
--     ...
--     return T[1]
-- store.serialize_state raises an error that names the place that can't be saved, like
-- "value.f is a function". store.check_state(value, id_of, name) only checks that the
-- value can be saved. store.check_state is quicker, and it names the place that can't be
-- saved with `name` in place of "value".
local function walk_state(value, id_of, name, write)
    -- The place where each table was first reached, as the number of the parent table and
    -- the table's key in the parent. The function builds the path as text only for an
    -- error, because the path can be long.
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
        local t = type(v)
        if t == "string" or t == "number" or t == "boolean" then
            if not write then return nil end
            if t == "string" then return string.format("%q", v)
            elseif t == "number" then return format_number(v)
            else return tostring(v) end
        end
        local function path()
            if not where then return name end
            if is_key then return path_of(where) .. " (a key)" end
            local n = #tables + 1
            parents[n], keys[n] = where, key
            return path_of(n)
        end
        if t == "table" then
            local id = id_of(v)
            if id ~= nil then return write and "P(" .. string.format("%q", id) .. ")" or nil end
            if debug.getmetatable(v) ~= nil then
                error(path() .. " has a metatable (only plain tables and people can be saved)", 0)
            end
            local n = numbers[v]
            if not n then
                n = #tables + 1
                numbers[v], tables[n], parents[n], keys[n] = n, v, where, key
            end
            return write and "T[" .. n .. "]" or nil
        end
        error(path() .. " is a " .. t .. " (only strings, numbers, booleans, tables and people can be saved)", 0)
    end
    local root = expression(value)
    local sets = {}
    local i = 1
    while i <= #tables do
        for k, v in next, tables[i] do
            local key = expression(k, i, nil, true)
            local val = expression(v, i, k)
            if write then
                local target = is_identifier(k) and "T[" .. i .. "]." .. k or "T[" .. i .. "][" .. key .. "]"
                sets[#sets + 1] = target .. " = " .. val
            end
        end
        i = i + 1
    end
    if not write then return end
    return "local T = {} for i = 1, " .. #tables .. " do T[i] = {} end\n" .. table.concat(sets, "\n")
        .. (#sets > 0 and "\n" or "") .. "return " .. root .. "\n"
end

function store.serialize_state(value, id_of)
    return walk_state(value, id_of, "value", true)
end

function store.check_state(value, id_of, name)
    walk_state(value, id_of, name or "value", false)
end

-- (The text runs as Lua code. The code only makes tables and sets their keys, so it runs
-- a few instructions for each byte. serialize_state never writes text that runs much
-- more, like a loop that never ends. So this function stops such text with an error.)
local INSTRUCTIONS_PER_BYTE = 10
function store.deserialize_state(text, person)
    local fn, err = load(text, "=state", "t", {P=person})
    if not fn then error("corrupt state: " .. err, 0) end
    local runner = coroutine.create(fn)
    debug.sethook(runner, function() error("corrupt state: it does too much to be a saved state", 0) end, "",
        INSTRUCTIONS_PER_BYTE * #text + 1000)
    local ok, value = coroutine.resume(runner)
    if not ok then error(value, 0) end
    if coroutine.status(runner) ~= "dead" then error("corrupt state: it yields", 0) end
    return value
end

function store.deserialize(text)
    local fn, err = load("return " .. text, "=data", "t", {})
    if not fn then error("corrupt data: " .. err, 0) end
    local value = fn()
    if type(value) ~= "table" then error("corrupt data: not a table", 0) end
    return value
end

return store
