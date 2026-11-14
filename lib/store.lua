-- Plain data (strings, numbers, booleans and tables of them, with no cycles, shared
-- tables or metatables) as Lua source, and back exactly. It's how the history file is
-- saved (see history.lua), and how what leaves the game's sandbox (requests, answers and
-- panels) is checked and measured.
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

-- Some plain data as Lua source. Raises an error naming where it isn't plain data, like
-- "value.f is a function".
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

function store.deserialize(text)
    local fn, err = load("return " .. text, "=data", "t", {})
    if not fn then error("corrupt data: " .. err, 0) end
    local value = fn()
    if type(value) ~= "table" then error("corrupt data: not a table", 0) end
    return value
end

return store
