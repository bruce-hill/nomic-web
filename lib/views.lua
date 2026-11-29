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
-- can call it (see the stdlib in kernel.lua).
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

-- The text of some code that's passed to an action, like the block in (propose: ...).
-- The text is formatted like a rule's file, without the block's indentation.
function views.code_text(tree)
    return tree_to_nomsu(tree, CODE_WIDTH):text()
end

-- The widgets that views show, by kind, with each widget's fields (see the views in
-- kernel_md). Each field has a type. "text" is text, and "text?" is text that can be left
-- out. "number" is a number that isn't negative. "cells" is a list of text. "yes or no?"
-- is yes or no, and it can be left out.
-- "rule" is a rule's number, and "rule?" is a rule's number that can be left out.
local WIDGETS = {
    text={text="text"}, heading={text="text"}, code={code="text"},
    header={cells="cells"}, row={cells="cells"}, rule={number="rule"},
    change={code="text", old="text?", rule="rule?", amends="yes or no?"},
    button={label="text", run="text?", fill="text?", opens="text?", proposal_title="text?",
        proposal_description="text?", proposal_code="text?", disabled="yes or no?", reason="text?"},
    details={summary="text", parts="widgets"},
    bar={label="text", count="number", total="number", meaning="text?"},
}

-- A copy of a widget with only its fields (see WIDGETS). This function raises an
-- error if `part` isn't a widget.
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
        elseif (kind == "text" and type(value) == "string")
            or (kind == "text?" and (value == nil or type(value) == "string"))
            or (kind == "rule?" and value == nil) then
            copy[field] = value
        else
            local should = ({cells="a list of text", widgets="a list of widgets", ["yes or no?"]="yes or no",
                number="a number that isn't negative",
                rule="a rule's number", ["rule?"]="a rule's number"})[kind] or "text"
            error("A widget's " .. field .. " has to be " .. should .. ", not " .. type(value) .. ".", 0)
        end
    end
    -- A button that isn't disabled does exactly one thing. The only page that a button
    -- opens is the proposal editor.
    if part.kind == "button" then
        local actions = (copy.run and 1 or 0) + (copy.fill and 1 or 0) + (copy.opens and 1 or 0)
        if copy.disabled and actions > 0 then
            error("A disabled button doesn't run code, fill the editor or open a page.", 0)
        elseif not copy.disabled and actions ~= 1 then
            error("A button either runs some code, fills the editor with some text, or opens a page.", 0)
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
-- views.button_code (see Sandbox.new).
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
            elseif part.type == "Action" and type(part[1]) == "string" and string.match(part[1], "^%u")
                and #part:get_args() > 0 then
                -- An action like (Proposal $id) that looks clickable but isn't clickable yet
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

-- A syntax tree of Nomsu code that means some plain data, like (yes), 15, "hi" or
-- {1, .x = 2}. A person, a message, or text that's a reference becomes a reference, like
-- (Person "guest:alice") or (Proposal 15). This function raises an error if the value
-- isn't plain data.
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
-- (see views.literal). The code has one call per line. Each call has to be an action
-- that players can say.
function views.button_code(sandbox, templates, values)
    local function tree(template)
        local call = {type="Action"}
        for i, part in ipairs(template) do
            if type(part) == "string" then call[i] = part
            elseif part.hole then call[i] = views.literal(sandbox, values[part.hole])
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

-- Fail unless a value fits in MAX_PANEL bytes as data. The error is `what` and the
-- problem.
function views.check_size(value, what)
    local ok, serialized = pcall(plain_data.serialize, value)
    if not ok or #serialized > MAX_PANEL then error(what .. (ok and "it's too big" or serialized), 0) end
end

return views
