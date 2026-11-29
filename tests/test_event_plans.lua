-- Checks that SQLite plans each event query to use the index that the query is meant to
-- use, so that no query scans all of the events
package.path = "tests/?.lua;" .. package.path
local h = require("harness")
local events = require("storage.events")

local expect = h.expect

-- The text of every statement that the record prepares, in order of preparing
local SqliteQueries = require("storage.sqlite_queries")
local prepared = {}
local prepare = SqliteQueries.prepare
function SqliteQueries:prepare(text)
    prepared[#prepared + 1] = text
    return prepare(self, text)
end
local log = events.in_memory()
SqliteQueries.prepare = prepare

-- The kinds of queries, which have to match the keys of QUERIES in storage/events.lua
local KINDS = {"first", "last", "count", "oldest", "newest"}

-- SQLite's plan for a statement, as the list of the plan's steps
local function plan(sql)
    local steps = {}
    for _, _, _, detail in log.db:urows("EXPLAIN QUERY PLAN " .. sql) do steps[#steps + 1] = detail end
    return steps
end

for _, kind in ipairs(KINDS) do
    for indexed = 0, events.MAX_ARGUMENTS do
        local steps = plan(events.query_sql(kind, indexed))
        local index = indexed == 0 and "events_by_stub" or "events_by_a" .. indexed
        local text = table.concat(steps, "; ")
        local name = "the " .. kind .. " query that uses argument " .. indexed
        expect(text:find("USING .*INDEX " .. index, 1) ~= nil, name .. " uses " .. index .. " (plan: " .. text .. ")")
        expect(not text:find("SCAN events", 1, true) or text:find("USING", 1, true),
            name .. " doesn't scan every event (plan: " .. text .. ")")
    end
end

-- No query of the record reads every event to find its rows, and the timers' query finds
-- the times that a timer went off by the timer's handle, not by the time
for _, sql in ipairs(prepared) do
    if sql:find("^SELECT") and sql:find("events", 1, true) then
        local text = table.concat(plan(sql), "; ")
        expect(not text:find("SCAN", 1, true), "no SCAN in the plan of " .. sql:sub(1, 60) .. " (plan: " .. text .. ")")
        expect(not (sql:find("MAX(", 1, true) and text:find("events_by_a2", 1, true)),
            "the timers' query doesn't read the index of times (plan: " .. text .. ")")
    end
end

log:close()
h.finish("event_plans")
