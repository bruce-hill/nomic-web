-- Views: what panels, menus and messages from the game show, which are widgets (see the
-- views in KERNEL.md), and the code that buttons run, which is written out as it's shown.
local Text = require("text")
local LuaCode = require("code_obj").LuaCode
local references = require("references")
local SyntaxTree = require("syntax_tree")
local tree_to_nomsu = require("nomsu_printer").tree_to_nomsu

local views = {}

local CODE_WIDTH = 80         -- columns that code passed to actions is formatted to fit

-- A short summary of some code, for a title: its first line that isn't blank, without a
-- comment's "#", or with "…" in place of a block that it starts, like "when $p says (foo)…"
-- for "when $p says (foo): do something", cut short at a word if it's longer than `limit`
-- bytes
function views.summary(code, limit)
    local line = string.match(string.match(code, "[^\n]*%S[^\n]*") or "", "^%s*(.-)%s*$")
    local comment, block = string.match(line, "^#+%s*(.*)$"), nil
    if comment then
        line = comment
    else
        block = string.match(line, "^(.-):%s") or string.match(line, "^(.-):$")
        line = block or line
    end
    -- It's measured as it shows: each character counts once, and a person counts as "@" and
    -- their name, like "@alice" for (Person "guest:alice"). It's cut at the last space that
    -- fits and isn't in parentheses or quotes, so a reference, like (because "no reason"),
    -- isn't cut in two, or else after the last whole character or person that fits.
    local i, shown, depth, quoted, cut, fits = 1, 0, 0, false, nil, 0
    while i <= #line do
        local person_end = not quoted and select(2, string.find(line, '^%(Person "[^"\n]*"%)', i))
        local c, next_i = string.sub(line, i, i), i + 1
        if person_end then
            shown, next_i = shown + 1 + #string.match(string.sub(line, i + 9, person_end - 2), "[^:]*$"), person_end + 1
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
    -- (A character that's cut off partway, after its first byte, is left out)
    text = string.match(text, "^(.-)[\192-\255]?$")
    return string.match(text, "^(.-)%s*$") .. "…"
end

-- The text of some code that's passed to an action, like the block in (propose: ...),
-- which is its statements, one per line
function views.code_text(tree)
    local statements = tree.type == "Block" and tree or {tree}
    local lines = {}
    for i, statement in ipairs(statements) do lines[i] = tree_to_nomsu(statement, CODE_WIDTH):text() end
    return table.concat(lines, "\n")
end

-- The widgets that views show (see the views in KERNEL.md), by kind, with their fields,
-- which are text ("text", or "text?" if it can be left out), lists of text ("cells"), yes
-- or no ("yes or no?", which can be left out), or a rule's number ("rule", or "rule?")
local WIDGETS = {
    text={text="text"}, heading={text="text"}, code={code="text"},
    header={cells="cells"}, row={cells="cells"}, rule={number="rule"},
    change={code="text", old="text?", rule="rule?"},
    button={label="text", run="text?", fill="text?", disabled="yes or no?", reason="text?"},
}

-- A copy of a widget (see WIDGETS) with only its fields, or an error if it isn't one
function views.widget(part)
    local fields = type(part) == "table" and WIDGETS[part.kind]
    if not fields then error("Only a widget, like (show $text), can be shown.", 0) end
    local copy = {kind=part.kind}
    for field, kind in pairs(fields) do
        local value = part[field]
        if kind == "cells" and type(value) == "table" then
            copy[field] = {}
            for i, cell in ipairs(value) do
                if type(cell) ~= "string" then error("A table's cells have to be text.", 0) end
                copy[field][i] = cell
            end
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
            local should = ({cells="a list of text", ["yes or no?"]="yes or no",
                rule="a rule's number", ["rule?"]="a rule's number"})[kind] or "text"
            error("A widget's " .. field .. " has to be " .. should .. ", not " .. type(value) .. ".", 0)
        end
    end
    if part.kind == "button" then
        if copy.disabled and (copy.run or copy.fill) then
            error("A disabled button doesn't run code or fill the editor.", 0)
        elseif not copy.disabled and (copy.run ~= nil) == (copy.fill ~= nil) then
            error("A button either runs some code or fills the editor with some text.", 0)
        end
    end
    return copy
end

-- The text of a message from the game that's a view: what its text and headings say, its
-- code, in a block of code like chat has (with changes in a row as one, as they'd be), and
-- its rules, as references to them
function views.text_of(parts)
    local lines = {}
    for i, part in ipairs(parts) do
        if part.kind == "text" or part.kind == "heading" then lines[#lines + 1] = part.text end
        if part.kind == "code" then lines[#lines + 1] = "```nomsu\n" .. part.code .. "\n```" end
        if part.kind == "change" and (parts[i - 1] or {}).kind == "change" then
            lines[#lines] = string.sub(lines[#lines], 1, -5) .. part.code .. "\n```"
        elseif part.kind == "change" then
            lines[#lines + 1] = "```nomsu\n" .. part.code .. "\n```"
        end
        if part.kind == "rule" then lines[#lines + 1] = references.rule(part.number) end
    end
    return table.concat(lines, "\n")
end

-- The Lua code for the code that a button runs (see (button $label $body) in kernel.nom),
-- from its body: calls (one, or a block of them), each of which is kept as a template, a
-- list of its words and arguments, where an argument is {hole = $n}, the nth value that's
-- worked out as the button is shown, or a template itself, for a call of something
-- clickable. BUTTON_CODE (see Sandbox.new) makes the code from the templates and values,
-- with views.button_code.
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
                -- Like (Proposal $id), which would be clickable, but isn't yet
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
                .. " (vote \"approve\" on (Proposal $id)).")
        end
        templates[i] = template(statement)
    end
    local lua = LuaCode("BUTTON_CODE({", table.concat(templates, ", "), "}, {n = ", tostring(#values))
    for _, value in ipairs(values) do lua:add(", ", value) end
    lua:add("})")
    return lua
end

-- Some plain data as Nomsu code (a syntax tree) that means it, like (yes), 15, "hi",
-- {1, .x = 2}, or a reference, for a person, a message, or text that's a reference, like
-- (Person "guest:alice") or (Proposal 15), or an error if it isn't plain data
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
    local message = sandbox.messages.rows[value]
    if message then return SyntaxTree{type="Action", "Message", SyntaxTree{type="Number", message.id}} end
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

-- The code that a button runs (see views.button_lua), from its templates and the values of
-- their holes, each written as a literal (see views.literal), one call per line. Each
-- call has to be of something that players can say.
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

return views
