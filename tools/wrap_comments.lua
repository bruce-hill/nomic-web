-- Rewraps comments to at most 90 columns. Usage: lua tools/wrap_comments.lua [file...]
-- With no files, this script rewraps the changed files in the current git repository. The
-- script only rewraps a paragraph of a comment if the paragraph has a line that changed
-- since the last commit, so comments that nobody touched stay the same. A file that git
-- doesn't track counts as changed everywhere. The script knows comments in Lua (--),
-- Nomsu (#) and JavaScript (//) files. The script prints each file that it changes.
--
-- A comment is a run of comment lines with the same indentation. Blank comment lines
-- split a comment into paragraphs. A line that starts with "- ", "* ", "+ " or a number
-- like "1. " starts a list item. An indented line that starts with a word and a colon,
-- like " log: ", starts a list item too. The lines after a list item's first line line up
-- with the text after the marker. A line that ends a sentence 10 or more columns before
-- the next word would need ends a paragraph. The script leaves some lines alone. These
-- lines are the lines after a line that ends with a colon and has room for the next word,
-- and lines that are indented by 4 or more spaces without a marker. Code examples look
-- like this.
local WIDTH = 90

local PREFIXES = {lua = "--", nom = "#", js = "//"}

local function shell_quoted(text) return "'" .. text:gsub("'", "'\\''") .. "'" end

local function run(command)
    local pipe = assert(io.popen(command))
    local output = pipe:read("a")
    local ok = pipe:close()
    return ok and output or nil
end

local function columns(text) return utf8.len(text) or #text end

-- The set of line numbers in a file that changed since the last commit, or true if every
-- line counts as changed
local function changed_lines(path)
    local dir, name = path:match("^(.*)/([^/]*)$")
    local git = "git -C " .. shell_quoted(dir or ".")
    name = shell_quoted(name or path)
    if not run(git .. " ls-files --error-unmatch -- " .. name .. " 2>/dev/null") then return true end
    local diff = run(git .. " diff -U0 HEAD -- " .. name) or ""
    local changed = {}
    for start_text, count_text in diff:gmatch("\n@@ %-[%d,]+ %+(%d+),?(%d*) @@") do
        local start, count = tonumber(start_text), tonumber(count_text) or 1
        if count == 0 then
            -- A deletion after line `start` touches the lines on both sides
            changed[start], changed[start + 1] = true, true
        end
        for line = start, start + count - 1 do changed[line] = true end
    end
    return changed
end

-- The marker at the start of a list item's text, or nil. `indent` is the number of spaces
-- before the text.
local function list_marker(text, indent)
    return text:match("^[-*+] ") or text:match("^%d+[.)] ") or (indent > 0 and text:match("^[%w_]+: ") or nil)
end

-- Whether a line that starts with `word` would look like the start of a list item
local function looks_like_marker(word, indent)
    return list_marker(word .. " ", indent) ~= nil
end

-- The comment lines of a file. Each comment line is {indent, prefix, inner, text}.
-- `indent` is the whitespace before the prefix. `inner` is the number of spaces after
-- "prefix ". `text` is the rest of the line. A line that isn't a comment line is nil.
local function parse_comment_lines(lines, prefix)
    local escaped = prefix:gsub("%p", "%%%0")
    local comments = {}
    for i, line in ipairs(lines) do
        local indent, rest = line:match("^([ \t]*)" .. escaped .. "(.*)$")
        if indent and (rest == "" or rest:sub(1, 1) == " ") then
            local inner, text = rest:sub(2):match("^( *)(.*)$")
            comments[i] = {indent = indent, prefix = prefix, inner = #inner, text = text}
        end
    end
    return comments
end

-- Whether a line ends a sentence well before the line needs to end. A comment can list
-- items on lines of their own without markers, and a line like this ends an item. A line
-- that a rename shortened by a few columns doesn't count.
local function ends_early(line, next_text)
    return line:match("[.?!][)\"'`]?$") and columns(line .. " " .. next_text:match("^%S+")) <= WIDTH - 10
end

-- The paragraphs of the comments in a file. Each paragraph is {first, last, verbatim,
-- hang}. `hang` is the number of spaces after "prefix " on the paragraph's lines after
-- the first.
local function find_paragraphs(lines, comments)
    local paragraphs = {}
    local paragraph
    for i = 1, #lines do
        local line, previous = comments[i], comments[i - 1]
        if not line or line.text == "" or (previous and previous.indent ~= line.indent) then
            paragraph = nil
        end
        if line and line.text ~= "" then
            local marker = list_marker(line.text, line.inner)
            local after_colon = paragraph and previous.text:match(":$")
                and columns(lines[i - 1] .. " " .. line.text:match("^%S+")) <= WIDTH
            if paragraph and paragraph.verbatim and line.inner >= paragraph.hang then
                paragraph.last = i
            elseif paragraph and not paragraph.verbatim and not after_colon and line.inner == paragraph.hang
                and not (marker and not marker:match("^%d")) and not ends_early(lines[i - 1], line.text) then
                paragraph.last = i
            else
                paragraph = {first = i, last = i}
                if after_colon and not marker or not marker and line.inner >= 4 then
                    paragraph.verbatim, paragraph.hang = true, line.inner
                else
                    paragraph.hang = line.inner + (marker and #marker or 0)
                end
                table.insert(paragraphs, paragraph)
            end
        end
    end
    return paragraphs
end

-- The lines of a paragraph, wrapped to WIDTH columns. A line doesn't start with a word
-- that looks like a list marker.
local function wrapped_paragraph(comment, words, hang)
    local first_prefix = comment.indent .. comment.prefix .. " " .. (" "):rep(comment.inner)
    local rest_prefix = comment.indent .. comment.prefix .. " " .. (" "):rep(hang)
    local wrapped, line = {}, {}
    local function prefix() return #wrapped == 0 and first_prefix or rest_prefix end
    for _, word in ipairs(words) do
        if #line > 0 and columns(prefix() .. table.concat(line, " ") .. " " .. word) > WIDTH then
            local next_line = {word}
            while #line > 1 and looks_like_marker(next_line[1], hang) do
                table.insert(next_line, 1, table.remove(line))
            end
            table.insert(wrapped, prefix() .. table.concat(line, " "))
            line = next_line
        else
            table.insert(line, word)
        end
    end
    table.insert(wrapped, prefix() .. table.concat(line, " "))
    return wrapped
end

-- Rewraps the changed paragraphs of a file's comments. Returns the new lines, and the
-- ranges of the new lines that changed.
local function wrap_lines(lines, prefix, changed)
    local comments = parse_comment_lines(lines, prefix)
    local result, ranges = {}, {}
    local next_line = 1
    for _, paragraph in ipairs(find_paragraphs(lines, comments)) do
        for i = next_line, paragraph.first - 1 do table.insert(result, lines[i]) end
        next_line = paragraph.last + 1
        local touched = changed == true
        for i = paragraph.first, paragraph.last do touched = touched or changed[i] end
        local new_lines
        if touched and not paragraph.verbatim then
            local words = {}
            for i = paragraph.first, paragraph.last do
                for word in comments[i].text:gmatch("%S+") do table.insert(words, word) end
            end
            new_lines = wrapped_paragraph(comments[paragraph.first], words, paragraph.hang)
        end
        local old = table.concat(lines, "\n", paragraph.first, paragraph.last)
        if new_lines and table.concat(new_lines, "\n") ~= old then
            table.insert(ranges, {#result + 1, #result + #new_lines})
            for _, line in ipairs(new_lines) do table.insert(result, line) end
        else
            for i = paragraph.first, paragraph.last do table.insert(result, lines[i]) end
        end
    end
    for i = next_line, #lines do table.insert(result, lines[i]) end
    return result, ranges
end

local function wrap_file(path)
    local prefix = PREFIXES[path:match("%.(%w+)$")]
    if not prefix or path:match("^vendor/") or path:match("/vendor/") or path:match("node_modules/") then return end
    local file = io.open(path)
    if not file then return end
    local text = file:read("a")
    file:close()
    local lines = {}
    for line in (text:match("\n$") and text or text .. "\n"):gmatch("([^\n]*)\n") do table.insert(lines, line) end
    local result, ranges = wrap_lines(lines, prefix, changed_lines(path))
    if #ranges == 0 then return end
    file = assert(io.open(path, "w"))
    file:write(table.concat(result, "\n"), text:match("\n$") and "\n" or "")
    file:close()
    local described = {}
    for _, range in ipairs(ranges) do
        table.insert(described, range[1] == range[2] and tostring(range[1]) or range[1] .. "-" .. range[2])
    end
    print(path .. ": rewrapped comments on lines " .. table.concat(described, ", ") .. ".")
end

local paths = {...}
if #paths == 0 then
    local changed = (run("git diff --name-only --relative HEAD") or "")
        .. (run("git ls-files --others --exclude-standard") or "")
    for path in changed:gmatch("[^\n]+") do table.insert(paths, path) end
end
for _, path in ipairs(paths) do wrap_file(path) end
