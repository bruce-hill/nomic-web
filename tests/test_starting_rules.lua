-- Plays a game with the starting rules in rules/*.nom (see harness.lua). The starting
-- rules change often, so these tests only check that the rules run without errors. They
-- don't check what the rules decide or what the views show (see "Tests" in AGENTS.md).
--
-- The players act the way the page lets them. They post with the code that the proposal
-- editor sends (see static/js/proposal.js). Then they click the buttons and fill in the
-- inputs that the views show them, chosen at random with a fixed seed.
package.path = "tests/?.lua;" .. package.path
local h = require("harness")

local out, test, expect, new_game, join = h.out, h.test, h.expect, h.new_game, h.join

local PLAYERS = {"alice", "bob", "carol", "dave"}
local STEPS = 60
-- The number of menus that a player opens at each step. At the end, every player opens
-- every menu.
local MENUS_PER_STEP = 6
-- The text that a player types in an input. The input's code gets the text in place of
-- (the typed text) (see input in static/js/widgets.js).
local TYPED = '"Hello there."'

-- The log's lines that show a problem. The rules can deny a request, like a vote on a
-- proposal that's no longer open, so a denial isn't a problem. A replay without failures
-- isn't a problem either.
local function problems_in_log()
    local found = {}
    for _, line in ipairs(out.logged) do
        if not string.find(line, "^the rules denied ") and not string.find(line, " finished with 0 failures$") then
            found[#found + 1] = line
        end
    end
    out.logged = {}
    return found
end

-- Each widget in a list of widgets, and each widget inside those widgets, in order
local function each_widget(parts, fn)
    for _, part in ipairs(parts or {}) do
        fn(part)
        each_widget(part.parts, fn)
    end
end

-- Works out what a person sees: the person's panels, feeds and menus, and the titles.
-- Each view that fails is a problem. The person can open the menu of each clickable
-- reference that a view mentions, and of each reference with a thread. The person opens
-- every menu, or only `limit` menus at random. The result is the code that the person can
-- run by clicking a button or filling in an input, and the list of problems.
local function look(g, person, limit)
    local codes, problems = {}, {}
    local pending, mentioned = {}, {}
    local function mention(text)
        for reference in string.gmatch(text, "%b()") do
            local stub = g.sandbox:reference(reference)
            if stub and g.sandbox.clickables[stub] and not mentioned[reference] then
                mentioned[reference] = true
                pending[#pending + 1] = reference
            end
        end
    end
    local function check(parts)
        each_widget(parts, function(part)
            for _, value in pairs(part) do
                if type(value) == "string" then mention(value) end
            end
            for _, cell in ipairs(part.cells or {}) do mention(cell) end
            if part.kind == "button" and part.run and not part.disabled then
                codes[#codes + 1] = part.run
            elseif part.kind == "input" then
                codes[#codes + 1] = (string.gsub(part.run, "%(the typed text%)", TYPED))
            end
        end)
    end
    for _, panel in ipairs(g:panels(person)) do
        if panel.error then problems[#problems + 1] = "the panel " .. panel.name .. " failed: " .. panel.error end
        check(panel.parts)
    end
    for _, feed in ipairs(g:feeds(person)) do
        if feed.error then problems[#problems + 1] = "the feed " .. feed.name .. " failed: " .. feed.error end
        for _, item in ipairs(feed.items or {}) do mention(item.post) end
    end
    local titles = g:titles()
    local threads = g.sandbox:thread_names()
    table.sort(threads)
    for _, reference in ipairs(threads) do
        if not titles[reference] then problems[#problems + 1] = reference .. " has no title" end
        mention(reference)
    end
    for _, id in ipairs(g:everyone_ids()) do mention('(Person "' .. id .. '")') end
    -- A reference's page has the reference's menu and the page's own sections. (Opening a
    -- page can mention more references, so the list grows in the loop.)
    local opened = 0
    while #pending > 0 and opened < (limit or math.huge) do
        local reference = table.remove(pending, limit and math.random(#pending) or 1)
        opened = opened + 1
        local sections, problem = g:menu(person, reference, true)
        if not sections then problems[#problems + 1] = "the page of " .. reference .. " failed: " .. problem end
        for _, section in ipairs(sections or {}) do
            if section.error then
                problems[#problems + 1] = "the page of " .. reference .. " failed in " .. section.name .. ": "
                    .. section.error
            end
            check(section.parts)
        end
    end
    return codes, problems
end

-- The codes grouped by their shape: the code without its references and its text. So the
-- six buttons that react to a post with each emoji are one group. The groups are in the
-- order of their first codes.
local function grouped(codes)
    local groups, by_shape = {}, {}
    for _, code in ipairs(codes) do
        local shape = string.gsub(string.gsub(code, "%b()", "()"), '"[^"]*"', '""')
        if not by_shape[shape] then
            by_shape[shape] = {}
            groups[#groups + 1] = by_shape[shape]
        end
        table.insert(by_shape[shape], code)
    end
    return groups
end

test("a game with the starting rules runs without errors", function()
    -- (The harness's record of the messages is slow, and this test doesn't read it)
    local game = new_game(nil, nil, nil, {record=h.ignore})
    for _, name in ipairs(PLAYERS) do join(game, name) end
    -- The code that the proposal editor sends for a post, and for a post with a proposal
    -- (see static/js/proposal.js)
    local posts = {
        {"alice", 'start a post about "A post" saying "Some words."'},
        {"bob", 'start a post about "A proposal" saying "Some reasons." proposing:\n    (a smoke test number) means 1'},
        {"carol", 'start a post about "More" saying "" proposing:\n    (a second smoke test number) means 2'},
    }
    for _, post in ipairs(posts) do
        local errors = {}
        local function reply(text, kind)
            if kind == "error" then errors[#errors + 1] = text end
        end
        game:submit(post[1], post[2], reply)
        expect(#errors == 0, post[1] .. " can post: " .. table.concat(errors, "\n"))
    end
    -- Each step, a player looks at the views. Then the player picks a group of codes at
    -- random, and runs a code from the group at random. The failures list the steps, so a
    -- failure can be followed.
    math.randomseed(1)
    local steps = {}
    local function failed(problems, when)
        local logged = problems_in_log()
        table.move(logged, 1, #logged, #problems + 1, problems)
        if #problems == 0 then return false end
        expect(false, when .. " has problems: " .. table.concat(problems, "\n")
            .. "\nThe steps were:\n" .. table.concat(steps, "\n"))
        return true
    end
    for step = 1, STEPS do
        local person = PLAYERS[(step - 1) % #PLAYERS + 1]
        local codes, problems = look(game, person, MENUS_PER_STEP)
        if failed(problems, "step " .. step) then return end
        local groups = grouped(codes)
        if #groups > 0 then
            local group = groups[math.random(#groups)]
            local code = group[math.random(#group)]
            steps[#steps + 1] = person .. ": " .. code
            game:submit(person, code, h.ignore)
        end
    end
    for _, person in ipairs(PLAYERS) do
        local _, problems = look(game, person)
        if failed(problems, "the end of the game for " .. person) then return end
    end
end)

h.finish("starting rules")
