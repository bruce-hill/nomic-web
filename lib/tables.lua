-- Helpers for Lua tables
local tables = {}

-- The first item in a list whose field `field` is `value`, and its index
function tables.find_by(list, field, value)
    for i, item in ipairs(list) do
        if item[field] == value then return item, i end
    end
end

-- A shallow copy of a table
function tables.copy_of(t)
    local c = {}
    for k, v in next, t do c[k] = v end
    return c
end

-- The keys of a set, as a sorted list
function tables.sorted_keys(set)
    local list = {}
    for key in next, set do list[#list + 1] = key end
    table.sort(list)
    return list
end

return tables
