-- Views are the widgets that panels, menus and messages from the game show (see the views
-- in kernel_md). This module also makes the code that buttons run. The game writes out a
-- button's code when it shows the button.
local Text = require("text")
local LuaCode = require("code_obj").LuaCode
local references = require("references")
local SyntaxTree = require("syntax_tree")
local tree_to_nomsu = require("nomsu_printer").tree_to_nomsu
local plain_data = require("plain_data")
local tables = require("tables")
local short = require("errors").short
local events = require("storage.events")
local read_key, MAX_ARGUMENTS = events.read_key, events.MAX_ARGUMENTS

local views = {}

local CODE_WIDTH = 80         -- width in columns of the code that's passed to actions
local MAX_PERSON = 1100       -- the most bytes in a person reference, like (Person "guest:alice")

-- Text without whitespace at the start or the end. This function takes time linear in the
-- text's length. A pattern like "^%s*(.-)%s*$" backtracks over each run of whitespace and
-- takes quadratic time, outside the limits of the rules' code.
function views.trimmed(text)
    local first = string.find(text, "%S")
    if not first then return "" end
    local last = #text
    while string.find(string.sub(text, last, last), "%s") do last = last - 1 end
    return string.sub(text, first, last)
end

-- A short summary of some code, for a title. The summary is the code's first line that
-- isn't blank, without a comment's "#". If the line starts a block, the summary has "…"
-- in place of the block, like "when $p says (foo)…" for "when $p says (foo): do
-- something". If the summary shows more than `limit` codepoints, this function cuts it
-- short at a word. This function takes time linear in the code's length, since the rules
-- can call it (see the stdlib in kernel/actions.lua).
function views.summary(code, limit)
    local line = ""
    for each in string.gmatch(code, "[^\n]+") do
        line = views.trimmed(each)
        if line ~= "" then break end
    end
    local comment, block = string.match(line, "^#+%s*(.*)$"), nil
    if comment then
        line = comment
    else
        block = string.match(line, "^(.-):%s") or string.match(line, "^(.-):$")
        line = block or line
    end
    -- The loop measures the line in codepoints, as the page shows it. A person counts as
    -- "@" and the person's name, like "@alice" for (Person "guest:alice"). Each byte that
    -- isn't a UTF-8 continuation byte counts as one codepoint. The cut is at the last
    -- space that fits and isn't in parentheses or quotes, so the cut doesn't split a
    -- reference like (Rule 6). If there's no such space, the cut is after the last whole
    -- codepoint or person that fits.
    local i, shown, depth, quoted, cut, fits = 1, 0, 0, false, nil, 0
    while i <= #line do
        local person_end = not quoted and string.sub(line, i, i) == "("
            and select(2, string.find(string.sub(line, i, i + MAX_PERSON), '^%(Person "[^"\n]*"%)'))
        if person_end then person_end = person_end + i - 1 end
        local c, next_i = string.sub(line, i, i), i + 1
        if person_end then
            local name = string.match(string.sub(line, i + 9, person_end - 2), "[^:]*$")
            shown, next_i = shown + 1 + select(2, string.gsub(name, "[^\128-\191]", "")), person_end + 1
        else
            if c == '"' then quoted = not quoted
            elseif not quoted and c == "(" then depth = depth + 1
            elseif not quoted and c == ")" then depth = math.max(0, depth - 1)
            elseif c == " " and depth == 0 and not quoted and i > 1 then cut = i - 1 end
            if string.byte(c) < 128 or string.byte(c) >= 192 then shown = shown + 1 end
        end
        if shown > limit then break end
        fits, i = next_i - 1, next_i
    end
    if i > #line then return block and line .. "…" or line end
    local text = string.sub(line, 1, cut or fits)
    -- If the cut splits a codepoint after the codepoint's first byte, leave out that byte
    text = string.match(text, "^(.-)[\192-\255]?$")
    return views.trimmed(text) .. "…"
end

-- The text of some code that's passed to an action, like the block in (propose: ...). The
-- text is formatted like a rule's file, without the block's indentation.
function views.code_text(tree)
    return tree_to_nomsu(tree, CODE_WIDTH):text()
end

-- The widgets that views show, by kind, with each widget's fields (see the views in
-- kernel_md). Each field has a type. "text" is text, and "text?" is text that can be left
-- out. "number" is a number that isn't negative. "cells" is a list of text. "yes or no?"
-- is yes or no, and it can be left out.
-- "rule" is a rule's number, and "rule?" is a rule's number that can be left out. "name?"
-- is a name that can be left out. A name has at most 20 lowercase letters, digits and
-- hyphens, and it starts with a letter.
local WIDGETS = {
    text={text="text"}, heading={text="text"}, code={code="text"},
    header={cells="cells"}, row={cells="cells"}, rule={number="rule"},
    change={code="text", old="text?", rule="rule?", amends="yes or no?", once="yes or no?"},
    button={label="text", class="name?", run="text?", opens="text?", proposal_title="text?",
        proposal_description="text?", proposal_code="text?", disabled="yes or no?", reason="text?"},
    details={summary="text", parts="widgets"},
    input={label="text", class="name?", placeholder="text", run="text"}, tab={label="text", parts="widgets"},
    stack={parts="widgets"},
    list={parts="widgets"}, presence={person="text"},
    message={reference="text", from="text?", time="number", parts="widgets"},
    bar={label="text", count="number", total="number", meaning="text?"},
    link={text="text", reference="text"},
}

-- A copy of a widget with only its fields (see WIDGETS). This function raises an error if
-- `part` isn't a widget.
function views.widget(part)
    local fields = type(part) == "table" and WIDGETS[part.kind]
    if not fields then error("Only a widget, like (show $text), can be shown.", 0) end
    local copy = {kind=part.kind}
    for field, kind in pairs(fields) do
        local value = part[field]
        if kind == "widgets" and type(value) == "table" then
            copy[field] = {}
            for i, widget in ipairs(value) do copy[field][i] = views.widget(widget) end
        elseif kind == "cells" and type(value) == "table" then
            copy[field] = {}
            for i, cell in ipairs(value) do
                if type(cell) ~= "string" then error("A table's cells have to be text.", 0) end
                copy[field][i] = cell
            end
        elseif kind == "number" and type(value) == "number" and value >= 0 and value < math.huge then
            copy[field] = value
        elseif kind == "yes or no?" and (value == nil or type(value) == "boolean") then
            copy[field] = value or nil
        elseif (kind == "rule" or (kind == "rule?" and value ~= nil)) and type(value) == "number"
                and math.tointeger(value) and value >= 1 then
            copy[field] = math.tointeger(value)
        elseif kind == "name?" and (value == nil or (type(value) == "string" and #value <= 20
                and string.match(value, "^[a-z][a-z0-9-]*$"))) then
            copy[field] = value
        elseif (kind == "text" and type(value) == "string")
            or (kind == "text?" and (value == nil or type(value) == "string"))
            or (kind == "rule?" and value == nil) then
            copy[field] = value
        else
            local should = ({cells="a list of text", widgets="a list of widgets", ["yes or no?"]="yes or no",
                ["name?"]="a name of lowercase letters, digits and hyphens", number="a number that isn't negative",
                rule="a rule's number", ["rule?"]="a rule's number"})[kind] or "text"
            error("A widget's " .. field .. " has to be " .. should .. ", not " .. type(value) .. ".", 0)
        end
    end
    -- A button that isn't disabled does exactly one thing. The only page that a button
    -- opens is the proposal editor.
    if part.kind == "button" then
        local actions = (copy.run and 1 or 0) + (copy.opens and 1 or 0)
        if copy.disabled and actions > 0 then
            error("A disabled button doesn't run code or open a page.", 0)
        elseif not copy.disabled and actions ~= 1 then
            error("A button either runs some code or opens a page.", 0)
        elseif copy.opens and copy.opens ~= "proposal editor" then
            error("A button can only open the proposal editor.", 0)
        elseif not copy.opens and (copy.proposal_title or copy.proposal_description or copy.proposal_code) then
            error("Only a button that opens the proposal editor has a draft.", 0)
        end
    end
    return copy
end

-- The text of a message from the game that's a view. The text has the view's text and
-- headings, the view's code, and references to the view's rules. The code goes in blocks
-- of code like chat's blocks of code. Consecutive changes share one block of code.
function views.text_of(parts)
    local lines = {}
    for i, part in ipairs(parts) do
        local kind = part.kind
        if kind == "text" or kind == "heading" then lines[#lines + 1] = part.text end
        -- A collapsed section's text is its summary, so a message's text stays short
        if kind == "details" then lines[#lines + 1] = part.summary end
        -- A tab, a stack and a list show their widgets
        if kind == "tab" then lines[#lines + 1] = part.label end
        if kind == "tab" or kind == "stack" or kind == "list" then
            local inner = views.text_of(part.parts)
            if inner ~= "" then lines[#lines + 1] = inner end
        end
        -- A message's text starts with the message's reference
        if kind == "message" then lines[#lines + 1] = part.reference .. ": " .. views.text_of(part.parts) end
        if kind == "change" and (parts[i - 1] or {}).kind == "change" then
            lines[#lines] = string.sub(lines[#lines], 1, -5) .. part.code .. "\n```"
        elseif kind == "code" or kind == "change" then
            lines[#lines + 1] = "```nomsu\n" .. part.code .. "\n```"
        end
        if kind == "rule" then lines[#lines + 1] = references.rule(part.number) end
        if kind == "bar" then
            lines[#lines + 1] = part.label .. ": " .. (math.tointeger(part.count) or part.count)
                .. " of " .. (math.tointeger(part.total) or part.total)
        end
    end
    return table.concat(lines, "\n")
end

-- The Lua code for the code that a button runs (see (button $label $body) in kernel.nom).
-- The button's body is one call or a block of calls. This function keeps each call as a
-- template. A template is a list of the call's words and arguments. An argument that's a
-- call of a clickable action is a template itself. Any other argument is {hole = $n}. A
-- hole stands for the nth value, and the game computes the values when it shows the
-- button. kernel_button_code makes the code from the templates and values with
-- views.button_code (see Kernel.new).
function views.button_lua(env, body, clickables)
    local fail = env.at_1_fail
    local values = {}
    local function template(call)
        local parts = {}
        for i, part in ipairs(call) do
            if type(part) == "string" then
                parts[i] = Text.as_lua(part)
            elseif part.type == "Action" and clickables[part:get_stub()] then
                parts[i] = template(part)
            elseif part.type == "Action" and part:get_stub() == "the typed text" then
                -- A text input's button puts the person's text here (see (text input
                -- $label $body))
                parts[i] = "{typed = true}"
            elseif part.type == "Action" and type(part[1]) == "string" and string.match(part[1], "^%u")
                and #part:get_args() > 0 then
                -- An action like (Proposal $id) that looks clickable but isn't clickable
                -- yet
                fail(part, "Compile error: A button can only use (" .. part:get_stub() .. ") once it's"
                    .. " clickable, like ((Proposal $n) is clickable), which has to come first.")
            elseif part.type == "Block" then
                fail(part, "Compile error: A button can't give code to an action, since it's written out"
                    .. " as it's shown.")
            else
                values[#values + 1] = env:compile(part)
                parts[i] = "{hole = " .. #values .. "}"
            end
        end
        return "{" .. table.concat(parts, ", ") .. "}"
    end
    local templates = {}
    for i, statement in ipairs(body.type == "Block" and body or {body}) do
        if statement.type ~= "Action" then
            fail(statement, "Compile error: A button runs calls of what players can say, like"
                .. " (vote yes on (Proposal $id)).")
        end
        templates[i] = template(statement)
    end
    local lua = LuaCode("kernel_button_code({", table.concat(templates, ", "), "}, {n = ", tostring(#values))
    for _, value in ipairs(values) do lua:add(", ", value) end
    lua:add("})")
    return lua
end

-- A syntax tree of Nomsu code that means some plain data, like (yes), 15, "hi" or {1, .x
-- = 2}. A person, a message, or text that's a reference becomes a reference, like (Person
-- "guest:alice") or (Proposal 15). This function raises an error if the value isn't plain
-- data.
function views.literal(sandbox, value, seen)
    local kind = type(value)
    if value == nil or kind == "boolean" then
        return SyntaxTree{type="Action", value == nil and "nil" or value and "yes" or "no"}
    elseif kind == "number" then
        if value ~= value or value == math.huge or value == -math.huge then
            error("A button can't use " .. tostring(value) .. ".", 0)
        end
        return SyntaxTree{type="Number", value}
    elseif kind == "string" then
        if sandbox:reference(value) then return sandbox.nomsu.environment._1_parsed(value)[1] end
        return SyntaxTree{type="Text", value ~= "" and value or nil}
    end
    local id = sandbox.people.ids[value]
    if id then return SyntaxTree{type="Action", "Person", SyntaxTree{type="Text", id}} end
    if kind ~= "table" or getmetatable(value) ~= nil then error("A button can't use " .. kind .. ".", 0) end
    seen = seen or {}
    if seen[value] then error("A button can't use a table with a cycle.", 0) end
    seen[value] = true
    local items, count = SyntaxTree{type="Block"}, #value
    for i = 1, count do items[i] = views.literal(sandbox, value[i], seen) end
    for k, v in pairs(value) do
        if type(k) == "string" then
            local item = views.literal(sandbox, v, seen)
            items[#items + 1] = SyntaxTree{type="Action", SyntaxTree{type="Text", k}, "=", item}
        elseif not (math.type(k) == "integer" and k >= 1 and k <= count) then
            error("A button can only use a table whose keys are text, or a list.", 0)
        end
    end
    seen[value] = nil
    return SyntaxTree{type="Action", "table", items}
end

-- The code that a button runs (see views.button_lua). The code comes from the button's
-- templates and the values of the templates' holes. Each value is written as a literal
-- (see views.literal). The code has one call per line. Each call has to be an action that
-- players can say.
function views.button_code(sandbox, templates, values)
    local function tree(template)
        local call = {type="Action"}
        for i, part in ipairs(template) do
            if type(part) == "string" then call[i] = part
            elseif part.hole then call[i] = views.literal(sandbox, values[part.hole])
            elseif part.typed then call[i] = SyntaxTree{type="Action", "the", "typed", "text"}
            else call[i] = tree(part) end
        end
        return SyntaxTree(call)
    end
    local lines = {}
    for i, template in ipairs(templates) do
        local call = tree(template)
        if not sandbox.player_actions[call.stub] then
            error("A button can only do what players can say, and (" .. call.stub .. ") isn't that.", 0)
        end
        lines[i] = views.code_text(call)
    end
    return table.concat(lines, "\n")
end

-- The item with a name in a list of {name, fn}, like the panels, and its index
function views.named(list, name) return tables.find_by(list, "name", name) end

-- Define an item with a name in a list of {name, fn}. A new function for a name replaces
-- the old one in the same place. A new name goes at the end.
function views.define_named(list, name, fn)
    local item = views.named(list, name)
    if item then
        item.fn = fn
    else
        list[#list + 1] = {name=name, fn=fn}
    end
end

-- Remove the item with a name from a list of {name, fn}, if an item has the name
function views.remove_named(list, name)
    local _, i = views.named(list, name)
    if i then table.remove(list, i) end
end

local MAX_PANEL = 16 * 1024   -- the most bytes in one panel's contents for one person
local MAX_FEED = 200          -- the most items that a feed shows
local MAX_KEPT_TITLES = 10000 -- the most titles that the sandbox keeps (see methods:titles)

-- Fail unless a value fits in MAX_PANEL bytes as data. The error is `what` and the
-- problem.
function views.check_size(value, what)
    local ok, serialized = pcall(plain_data.serialize, value)
    if not ok or #serialized > MAX_PANEL then error(what .. (ok and "it's too big" or serialized), 0) end
end

-- Note that some code read the events with a stub. `key` is nil if the code read every
-- event with the stub. Otherwise the code read only the events that match the key (see
-- events.read_key). `stubs` has true for a stub whose every event was read, or the set of
-- keys that were read.
local function note_stub(stubs, stub, key)
    local read = stubs[stub]
    if read == true then return end
    if key == nil then stubs[stub] = true return end
    read = read or {}
    read[key] = true
    stubs[stub] = read
end

-- Add the reads of some code to the reads of the code that runs it (see
-- methods:noting_reads)
function views.merge_reads(into, reads)
    for stub, read in pairs(reads.stubs) do
        if read == true then
            into.stubs[stub] = true
        else
            for key in pairs(read) do note_stub(into.stubs, stub, key) end
        end
    end
    into.every = into.every or reads.every
end

-- The methods that this module adds to the kernel (see kernel/init.lua)
local methods = {}
views.methods = methods

-- The list of widgets that a view adds as fn(...) runs, in order (see WIDGETS in
-- kernel/views.lua). A view can compute another view, like a menu that posts a view.
function methods:collect(fn, ...)
    local parts = {}
    table.insert(self.building, parts)
    local ok, err = pcall(fn, ...)
    table.remove(self.building)
    if not ok then error(err, 0) end
    return parts
end

-- Run fn() as the rules' code, the way that panels run, and return whether fn worked and
-- then fn's result or error. While fn runs, `self.viewing` is fn.
function methods:run_view(fn)
    self.viewing = fn
    local ok, result = self:run("return (kernel view)", self.VIEWING)
    self.viewing = nil
    return ok, result
end

-- The reader of a view for a viewer: the viewer's ID, or nil while the views read only
-- public events (see Kernel:broken_views)
local function view_reader(self, viewer)
    if self.public_views or not viewer then return nil end
    return self.people.ids[viewer]
end

-- One panel's contents for one person. The format is {name, parts}, or {name, error} if
-- the panel failed. `parts` is the list of the panel's widgets, empty for a hidden panel.
function methods:view_panel(panel, viewer)
    -- A view reads the public events and the viewer's private events
    local _ <close> = self:in_scope(view_reader(self, viewer), nil)
    local outer = self.viewing_for
    self.viewing_for = viewer
    local ok, result = self:run_view(function() return self:collect(panel.fn, viewer) end)
    self.viewing_for = outer
    if ok then
        local fits, problem = pcall(views.check_size, result, "What this panel shows can't be sent: ")
        if not fits then ok, result = false, problem end
    end
    if not ok then return {name=panel.name, error=short(result)} end
    return {name=panel.name, parts=result}
end

-- The result of fn(). fn runs the same way that panels run, in a transaction that's
-- always rolled back (see Kernel:view). While fn runs, the rules can't read the current
-- time (the view-reads invariant).
function methods:worked_out(time, fn)
    local outer = self.viewing_views
    self.viewing_views = true
    local _ <close> = setmetatable({}, {__close=function() self.viewing_views = outer end})
    local _, result = self:rolled_back(function()
        self.now = time
        return fn()
    end)
    return result
end

-- The views that the sandbox keeps until a rule changes. The format is {rules, panels,
-- titles, title_count}. `rules` is the number of rules when the sandbox started keeping
-- the views. `panels` has each person's panels by ID and then by panel. `titles` has the
-- titles by the references' text. Each kept view is {reads, result}.
function methods:kept_views()
    local kept = self.views_kept
    if not (kept and kept.rules == #self.rules) then
        kept = {rules=#self.rules, panels={}, feeds={}, titles={}, title_count=0}
        self.views_kept = kept
    end
    return kept
end

-- Work out the views that the sandbox doesn't keep, and the kept views that might have
-- changed (the view-reads invariant). `wanted` lists the views as {kept, key, fn}. fn()
-- gives the view's result, and it runs like a panel. Afterward, kept[key] is the view
-- with its reads.
function methods:work_out_kept(time, wanted)
    local stale = {}
    for _, want in ipairs(wanted) do
        local old = want.kept[want.key]
        if not old or self:changed_since(old.reads) then stale[#stale + 1] = want end
    end
    if #stale == 0 then return end
    local worked = self:worked_out(time, function()
        local list = {}
        for i, want in ipairs(stale) do
            local reads, result = self:noting_reads(want.fn)
            list[i] = {reads=reads, result=result}
        end
        return list
    end)
    for i, want in ipairs(stale) do want.kept[want.key] = worked[i] end
end

-- One feed's items for one person. The format is {name, items}, or {name, error} if the
-- feed failed. `items` is a list of at most MAX_FEED plain tables, from best to worst.
-- The rules decide each item's fields, and the page shows the fields that it knows. Each
-- item has a `post`, a reference of a clickable action, like "(Post 3)".
function methods:view_feed(feed, viewer)
    local _ <close> = self:in_scope(view_reader(self, viewer), nil)
    local outer = self.viewing_for
    self.viewing_for = viewer
    local ok, result = self:run_view(function() return feed.fn(viewer) end)
    self.viewing_for = outer
    if ok then
        local plain_ok, items = pcall(self.plain, self, result)
        local valid = plain_ok and type(items) == "table" and #items <= MAX_FEED
        for i = 1, valid and #items or 0 do
            local post = type(items[i]) == "table" and items[i].post
            if type(post) ~= "string" or not self:reference(post) then valid = false end
        end
        if not valid then
            ok, result = false, "A feed has to return a list of at most " .. MAX_FEED
                .. " items, each a table with a .post that is a reference."
        else
            result = items
        end
    end
    if not ok then return {name=feed.name, error=short(result)} end
    return {name=feed.name, items=result}
end

-- The views of some definitions, like the panels, that some people see, by ID. Each
-- person's view is a list with view_one(self, definition, viewer) for each definition.
-- `kept` has the kept views by the person's ID, and then by the definition (see
-- Kernel:kept_views).
function methods:view_each(kept, definitions, view_one, ids, time)
    local wanted = {}
    for _, id in ipairs(ids) do
        kept[id] = kept[id] or {}
        for _, definition in ipairs(definitions) do
            wanted[#wanted + 1] = {kept=kept[id], key=definition,
                fn=function() return view_one(self, definition, self:person(id)) end}
        end
    end
    self:work_out_kept(time, wanted)
    local shown = {}
    for _, id in ipairs(ids) do
        local view = {}
        for _, definition in ipairs(definitions) do view[#view + 1] = kept[id][definition].result end
        shown[id] = view
    end
    return shown
end

-- The feeds that some people see, by ID, as lists of {name, posts} (see
-- Kernel:view_feed). Feeds work like panels: they run in a transaction that's always
-- rolled back, and the sandbox keeps each feed until a new rule or a new event of a kind
-- that the feed read.
function methods:view_feeds(ids, time)
    return self:view_each(self:kept_views().feeds, self.feeds, methods.view_feed, ids, time)
end

function methods:view(ids, time)
    return self:view_each(self:kept_views().panels, self.panels, methods.view_panel, ids, time)
end

-- What fn(...) reads, followed by fn's results. The reads format is {stubs, every, upto,
-- rules, sandbox}. `stubs` is the set of the stubs of the events that fn queries. `every`
-- is true if any new event might change fn's results, like for an unnamed event that
-- hasn't happened yet. `upto` is the number of the last event, and `rules` is the number
-- of rules. The reads of the code that runs fn include fn's reads.
function methods:noting_reads(fn, ...)
    local outer, log = self.reads, self.event_log
    local watch = log.watch
    local reads = {stubs={}, every=false, upto=self.event_count, rules=#self.rules, sandbox=self}
    self.reads, log.watch = reads, function(stub, key) note_stub(reads.stubs, stub, key) end
    local _ <close> = setmetatable({}, {__close=function()
        self.reads, log.watch = outer, watch
        if outer then views.merge_reads(outer, reads) end
    end})
    return reads, fn(...)
end

-- Whether something that some code read might have changed since the code ran. `reads` is
-- the code's reads, or nil. A new rule or a new sandbox can change anything. Otherwise,
-- only a new event that the code queried can change what the code read. A query that
-- needed an argument to equal a value only changes with a new event that has the value
-- (see EventLog:note_read). If nothing changed, the next check looks only at newer events.
function methods:changed_since(reads)
    if not reads or reads.sandbox ~= self or reads.rules ~= #self.rules then return true end
    local upto = self.event_count
    if reads.upto == upto then return false end
    if reads.every then return true end
    -- The new events are kept by stub until another event happens, since many reads are
    -- usually checked after each entry
    local new = self.new_events
    if not (new and new.upto == upto) then
        new = {upto=upto, after={}}
        self.new_events = new
    end
    local by_stub = new.after[reads.upto]
    if not by_stub then
        by_stub = {}
        for _, row in ipairs(self.event_log:between(reads.upto, upto)) do
            by_stub[row[1]] = by_stub[row[1]] or {}
            table.insert(by_stub[row[1]], row)
        end
        new.after[reads.upto] = by_stub
    end
    for stub, read in pairs(reads.stubs) do
        local rows = by_stub[stub]
        if rows and read == true then return true end
        for _, row in ipairs(rows or {}) do
            if read[read_key("o", row[2])] then return true end
            for i = 1, MAX_ARGUMENTS do
                if read[read_key(i, row[2 + i])] then return true end
            end
        end
    end
    reads.upto = upto
    return false
end

-- Like worked_out, with fn's reads as the second result (see Kernel:noting_reads). The
-- transaction undoes changes to tables that were made outside it, so the reads have to be
-- noted inside it.
function methods:worked_out_noting_reads(time, fn)
    local worked = self:worked_out(time, function()
        local reads, result = self:noting_reads(fn)
        return {reads=reads, result=result}
    end)
    return worked.result, worked.reads
end

-- Add the reads of some finished code to the reads of the code that's running now, if the
-- running code is noting its reads
function methods:add_reads(reads)
    if self.reads then views.merge_reads(self.reads, reads) end
end

-- The menu that a person sees when they click a reference, or the reference's page if
-- `page` is true, worked out like panels. The second result is the reads of the work (see
-- Kernel:noting_reads). `viewer` is the person's ID. The result lists the sections that
-- show something, in the same format as panels. A page has the menu's sections and then
-- the page's own sections, and each of the page's own sections has `page` set to true. A
-- person's menu and page get the person.
function methods:menu(stub, args, viewer, time, page)
    return self:worked_out_noting_reads(time, function()
        local clickable = self.clickables[stub]
        if not clickable then error("That isn't clickable.", 0) end
        local targets = {table.unpack(args)}
        if stub == "Person" then
            targets[1] = self:person(args[1])
        end
        local sections = {}
        local function show(section, on_page)
            local function fn(v)
                local given = {table.unpack(targets, 1, #args)}
                given[#args + 1] = v
                return section.fn(table.unpack(given, 1, #args + 1))
            end
            local shown = self:view_panel({name=section.name, fn=fn}, self:person(viewer))
            shown.page = on_page or nil
            if shown.error or #shown.parts > 0 then sections[#sections + 1] = shown end
        end
        for _, section in ipairs(clickable.menu) do show(section, false) end
        if page then
            for _, section in ipairs(clickable.page) do show(section, true) end
        end
        return sections
    end)
end

-- The titles of some references, by the references' text (see (title of $call $body)).
-- The sandbox works out and keeps titles like panels. A reference has no title if nothing
-- titles it, or if the title fails or isn't text.
function methods:titles(references_list, time)
    local all = self:kept_views()
    -- Anyone can ask about the title of any reference, like a thread that someone posts
    -- in. So the sandbox starts over once it keeps too many titles.
    if all.title_count > MAX_KEPT_TITLES then all.titles, all.title_count = {}, 0 end
    local kept = all.titles
    local wanted = {}
    for _, reference in ipairs(references_list) do
        local stub, args = self:reference(reference)
        local clickable = stub and self.clickables[stub]
        if clickable and clickable.title then
            if not kept[reference] then all.title_count = all.title_count + 1 end
            wanted[#wanted + 1] = {kept=kept, key=reference, fn=function()
                local ok, title = self:run_view(function() return clickable.title(table.unpack(args)) end)
                if ok and type(title) == "string" and #title <= self.MAX_FIELD then return title end
            end}
        end
    end
    self:work_out_kept(time, wanted)
    local titles = {}
    for _, want in ipairs(wanted) do
        titles[want.key] = kept[want.key].result
        -- Code that notes its reads depends on what each title read, even a kept title
        self:add_reads(kept[want.key].reads)
    end
    return titles
end

-- The clickable actions, sorted by stub (see Kernel:clickable). The entry format is
-- {stub, pattern, rule}. `rule` is the rule that defines the first section of the
-- action's menu, or of the action's page if the menu has no sections, or nil if no rule
-- does.
function methods:clickable_list()
    local list = {}
    for stub, clickable in next, self.clickables do
        local kind = clickable.menu[1] and "menu" or "page"
        local first = clickable[kind][1]
        list[#list + 1] = {stub=stub, pattern=clickable.pattern,
            rule=first and self.owners[kind .. ": " .. stub .. ": " .. first.name]}
    end
    table.sort(list, function(a, b) return a.stub < b.stub end)
    return list
end

return views
