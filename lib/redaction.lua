-- Redaction removes text from the whole record of a game: the journal, the events,
-- `texts` and the direct messages. Only the operator runs it, from the server's host (see
-- bin/redact.lua), with the server stopped. No rule can call it.
--
-- The operator picks the text in one of three ways:
--   entry and field: the whole text value at a field of an entry of the journal, like
--                    entry 12 and the field "request.args.1". The operator never has to
--                    see the text.
--   hash: the SHA-256 hash of a whole text value, in hex
--   text: an exact string, which is removed wherever it appears inside a text value
-- The first two replace every whole text value that's identical. Each removed value
-- becomes the placeholder, like "[removed]".
--
-- Stage 1 (redaction.scrub) replaces the text in place, with no replay. Then SQLite's
-- secure_delete, a truncating checkpoint of the write-ahead log and VACUUM take the bytes
-- out of the file. Stage 2 (redaction.rebuild) forgets the events, purges `texts` and
-- replays the redacted journal. The entry numbers, the sequence numbers and the ordinals
-- stay the same, so handles don't shift. Stage 2 lists the events whose shape changed.
local digest = require("openssl.digest")
local plain_data = require("plain_data")
local codec = require("storage.argument_codec")
local blob = require("attestation_blob")

local redaction = {}

redaction.PLACEHOLDER = "[removed]"

-- The SHA-256 hash of some text, in hex
function redaction.hash(text)
    return (string.gsub(digest.new("sha256"):final(text), ".",
        function(c) return string.format("%02x", string.byte(c)) end))
end
local hash = redaction.hash

-- The value at a dotted field of a table, like "request.args.1"
local function field_of(value, field)
    for key in string.gmatch(field, "[^.]+") do
        if type(value) ~= "table" then return nil end
        local number = math.tointeger(tonumber(key))
        if number ~= nil and value[number] ~= nil then value = value[number] else value = value[key] end
    end
    return value
end

-- The target of a redaction as a function that gives a string's replacement, or nil if
-- the string has no text to remove. `how` is {entry, field}, {hash} or {text}. `storage`
-- is the game's database (see storage/init.lua).
function redaction.target(storage, how, placeholder)
    placeholder = placeholder or redaction.PLACEHOLDER
    if how.text then
        local text = how.text
        if text == "" then error("The text to remove can't be empty.", 0) end
        return function(s)
            if not string.find(s, text, 1, true) then return nil end
            local parts, start = {}, 1
            while true do
                local i, j = string.find(s, text, start, true)
                if not i then break end
                parts[#parts + 1] = string.sub(s, start, i - 1)
                parts[#parts + 1] = placeholder
                start = j + 1
            end
            parts[#parts + 1] = string.sub(s, start)
            return table.concat(parts)
        end, hash(text)
    end
    local wanted = how.hash
    if how.entry then
        local value = field_of(storage:entry(how.entry), how.field or "")
        if type(value) ~= "string" then
            error("Entry " .. how.entry .. " has no text at the field " .. tostring(how.field) .. ".", 0)
        end
        wanted = hash(value)
    end
    if not wanted then error("Say which text to remove: an entry and a field, a hash or the text.", 0) end
    wanted = string.lower(wanted)
    return function(s)
        if s ~= placeholder and hash(s) == wanted then return placeholder end
    end, wanted
end

-- A copy of plain data with each string replaced as `replace` says, and whether anything
-- changed. Keys stay as they are.
local function scrubbed(value, replace, seen)
    if type(value) == "string" then
        -- An attestation keeps its text in fields with lengths, so the text is replaced in
        -- each field, and the attestation says that its text was removed
        if string.sub(value, 1, #blob.HEADER) == blob.HEADER then
            local new = blob.redact(value, replace)
            if new then return new, true end
            return value, false
        end
        local new = replace(value)
        if new then return new, true end
        return value, false
    end
    if type(value) ~= "table" or value.__person then return value, false end
    seen = seen or {}
    if seen[value] then return seen[value], false end
    local copy, changed = {}, false
    seen[value] = copy
    for k, v in pairs(value) do
        local new, did = scrubbed(v, replace, seen)
        copy[k] = new
        changed = changed or did
    end
    return copy, changed
end

-- People in the record as stand-ins that keep only the ID (see
-- storage/argument_codec.lua)
local function person(id) return {__person=id} end
local function id_of(v) return type(v) == "table" and v.__person or nil end

-- An argument as the record keeps it, with the text replaced. Returns the new kept form
-- and its long text, or nil if nothing changed. `long_text(hash)` reads `texts`.
local function scrub_kept(kept, replace, long_text)
    if type(kept) ~= "string" then return nil end
    local kind = string.sub(kept, 1, 1)
    if kind == "h" then
        local new, long = scrub_kept(long_text(string.sub(kept, 2)), replace, long_text)
        if not new then return nil end
        return new, long
    end
    local value
    if kind == "s" then value = string.sub(kept, 2)
    elseif kind == "t" then value = plain_data.deserialize(string.sub(kept, 2), person)
    else return nil end
    local new, changed = scrubbed(value, replace)
    if not changed then return nil end
    return codec.encode(new, id_of)
end

-- Every table of the database whose rows hold people's text, other than the journal and
-- the record of events, with the columns of text
local TEXT_TABLES = {dm_messages={"text"}, dm_reports={"note"}}

-- Stage 1: replace the text everywhere in the database, and take the old bytes out of the
-- file. `export`, if set, is a path where the removed values are written first, with the
-- entry numbers. Returns a report {entries, events, rows, blocked}. `entries` lists the
-- journal entries that changed, `events` counts the changed events and `rows` counts the
-- other changed rows. `blocked` is the hash that the blocklist now has.
function redaction.scrub(storage, replace, blocked_hash, export)
    local db = storage.db
    local log = storage.events
    local report = {entries={}, events=0, rows=0, blocked=blocked_hash}
    local found = {}
    local function exec(sql)
        if db:exec(sql) ~= 0 then error("Redacting failed: " .. db:errmsg(), 0) end
    end
    exec("PRAGMA secure_delete = ON")
    exec("BEGIN")
    local ok, err = pcall(function()
        -- The journal. Each entry is plain data.
        local update = db:prepare("UPDATE journal SET entry = ? WHERE seq = ?")
        local rows = {}
        for seq, text in db:urows("SELECT seq, entry FROM journal ORDER BY seq") do rows[#rows + 1] = {seq, text} end
        for _, row in ipairs(rows) do
            local entry = plain_data.deserialize(row[2])
            local new, changed = scrubbed(entry, function(s)
                local r = replace(s)
                if r then found[#found + 1] = {entry=row[1], text=s} end
                return r
            end)
            if changed then
                update:bind_values(plain_data.serialize(new), row[1])
                update:step()
                update:reset()
                report.entries[#report.entries + 1] = row[1]
            end
        end
        update:finalize()
        -- The events, and the long texts that they keep
        local columns = {}
        for i = 1, 6 do columns[i] = "a" .. i end
        local events = {}
        for row in db:rows("SELECT sequence, " .. table.concat(columns, ", ") .. " FROM events") do
            events[#events + 1] = row
        end
        local insert_text = db:prepare("INSERT OR IGNORE INTO texts (hash, kept) VALUES (?, ?)")
        for _, row in ipairs(events) do
            for i = 1, 6 do
                local new, long = scrub_kept(row[1 + i], replace, log.long_text)
                if new then
                    if long then
                        insert_text:bind_values(string.sub(new, 2), long)
                        insert_text:step()
                        insert_text:reset()
                    end
                    local set = db:prepare("UPDATE events SET a" .. i .. " = ? WHERE sequence = ?")
                    set:bind_values(new, row[1])
                    set:step()
                    set:finalize()
                    report.events = report.events + 1
                end
            end
        end
        insert_text:finalize()
        -- The long texts that held the text, which no event keeps now
        local stale = {}
        for h, kept in db:urows("SELECT hash, kept FROM texts") do
            if scrub_kept(kept, replace, log.long_text) then stale[#stale + 1] = h end
        end
        for _, h in ipairs(stale) do
            local delete = db:prepare("DELETE FROM texts WHERE hash = ?")
            delete:bind_values(h)
            delete:step()
            delete:finalize()
        end
        -- The other tables of people's text
        for name, text_columns in pairs(TEXT_TABLES) do
            for _, column in ipairs(text_columns) do
                -- (Some of these tables have no rowid, so each update picks the rows by
                -- their old text.)
                local changes = {}
                for text in db:urows("SELECT DISTINCT " .. column .. " FROM " .. name) do
                    local new = type(text) == "string" and replace(text)
                    if new then changes[#changes + 1] = {text, new} end
                end
                for _, change in ipairs(changes) do
                    local set = db:prepare("UPDATE " .. name .. " SET " .. column .. " = ? WHERE " .. column .. " = ?")
                    set:bind_values(change[2], change[1])
                    set:step()
                    set:finalize()
                    report.rows = report.rows + db:changes()
                end
            end
        end
        log:block(blocked_hash)
    end)
    if not ok then
        db:exec("ROLLBACK")
        error(err, 0)
    end
    -- The evidence leaves the database only after the export is written
    if export then
        local f = assert(io.open(export, "w"))
        for _, item in ipairs(found) do f:write("entry ", item.entry, ": ", item.text, "\n") end
        f:close()
    end
    exec("COMMIT")
    exec("PRAGMA wal_checkpoint(TRUNCATE)")
    exec("VACUUM")
    exec("PRAGMA wal_checkpoint(TRUNCATE)")
    return report
end

-- The shape of the record of events: each event's sequence number, entry, stub and
-- ordinal
local function shape(db)
    local rows = {}
    for sequence, entry, stub, ordinal in db:urows("SELECT e.sequence, e.entry, s.stub, e.ordinal FROM events e "
        .. "JOIN stubs s ON s.id = e.stub ORDER BY e.sequence") do
        rows[sequence] = table.concat({tostring(entry), stub, tostring(ordinal)}, " ")
    end
    return rows
end

-- Stage 2: forget the events, purge `texts` and replay the redacted journal. `new_game`
-- makes the game from the database with a replay (see bin/redact.lua). Returns the list
-- of differences in the shape of the events, as text, and the problems that the replay
-- logged.
function redaction.rebuild(storage, new_game)
    local db = storage.db
    local before = shape(db)
    if db:exec("DELETE FROM texts") ~= 0 then error("Purging the texts failed: " .. db:errmsg(), 0) end
    local problems = {}
    new_game(function(text)
        if string.find(text, "didn't load", 1, true) or string.find(text, "running the rules again", 1, true)
            or string.find(text, "failures", 1, true) and not string.find(text, " 0 failures", 1, true) then
            problems[#problems + 1] = text
        end
    end)
    local after = shape(db)
    local differences = {}
    for sequence, was in pairs(before) do
        local now = after[sequence]
        if now ~= was then
            differences[#differences + 1] = "event " .. sequence .. ": " .. was .. " became " .. tostring(now)
        end
    end
    for sequence, now in pairs(after) do
        if not before[sequence] then differences[#differences + 1] = "event " .. sequence .. " is new: " .. now end
    end
    table.sort(differences)
    db:exec("PRAGMA wal_checkpoint(TRUNCATE)")
    db:exec("VACUUM")
    db:exec("PRAGMA wal_checkpoint(TRUNCATE)")
    return differences, problems
end

-- Add a line to the operator's log: the time, the entries that changed and the hash of
-- the removed text. The log never keeps the text, and only the operator can read it.
function redaction.note(path, report, time)
    local f = assert(io.open(path, "a"))
    f:write(os.date("!%Y-%m-%dT%H:%M:%SZ", time), "\tentries ", table.concat(report.entries, ","), "\t",
        report.blocked, "\n")
    f:close()
    require("posix.sys.stat").chmod(path, tonumber("600", 8))
end

return redaction
