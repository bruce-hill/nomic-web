-- This file works out the data that the rules page shows. The data includes each rule
-- with its versions, the enactments that defined the rules, the events, the panel
-- definitions and the actions that people can use. rule_info works all of this out once
-- and keeps it until the rules change.
local PlayerSandbox = require("kernel.player_sandbox")
local analysis = require("kernel.analysis")

local Game = {}

-- The code of each rule, in order of the rules' numbers. The list includes the rules that
-- aren't in force any more (see Kernel:rule_in_force). A removal's code is "".
function Game:rules()
    return self.sandbox:rule_texts()
end

-- Each rule, for the rules page, by number. Each rule is a definition event (see
-- Kernel.rules). The format is {versions, in_force}. `versions` lists the rules that
-- defined the same thing up to this rule, in order, ending with this rule. The version
-- format is {code, kind, enactment}. `kind` is "definition", or "removal" for a rule that
-- removed a definition. `enactment` is the number of the version's enactment (see
-- Game:enactments).
function Game:rule_list()
    local sandbox, list, history = self.sandbox, {}, {}
    local _, enactments = self:enactment_groups()
    for number, rule in ipairs(sandbox.rules) do
        local versions = history[rule.key] or {}
        versions = {table.unpack(versions)}
        versions[#versions + 1] = {code=rule.code or "", kind=rule.code and "definition" or "removal",
            enactment=enactments[number]}
        history[rule.key] = versions
        list[number] = {versions=versions, in_force=sandbox:rule_in_force(number)}
    end
    return list
end

-- The groups of rules that came from the same proposal, or from the starting rules, in
-- the order that the rules were defined. The format is {list, numbers}. `list` has each
-- group as {definer, time, rules}. `rules` lists the group's rules as {number, version}.
-- `numbers` has each rule's group number, by the rule's number.
function Game:enactment_groups()
    local sandbox, list, numbers, versions = self.sandbox, {}, {}, {}
    for number, rule in ipairs(sandbox.rules) do
        versions[rule.key] = (versions[rule.key] or 0) + 1
        local last = list[#list]
        if not last or last.definer ~= rule.definer then
            last = {definer=rule.definer, time=rule.time, rules={}}
            list[#list + 1] = last
        end
        last.rules[#last.rules + 1] = {number, versions[rule.key]}
        numbers[number] = #list
    end
    return list, numbers
end

-- Each enactment: the rules that one proposal defined, or the starting rules. The format
-- is {author, proposal, time, rules}. `author` is the ID of the person who proposed the
-- code, or false. `proposal` is the proposal's reference, or false. `time` is the time
-- that the proposal was enacted, in milliseconds since 1970, or false for the starting
-- rules. `rules` lists the enactment's rules in order, as {number, version}.
function Game:enactments()
    local list = {}
    for i, group in ipairs((self:enactment_groups())) do
        local author = false
        if group.definer then
            local ok, person = pcall(self.sandbox.proposal_of, self.sandbox, group.definer)
            author = ok and self.sandbox.people.ids[person] or false
        end
        list[i] = {author=author, proposal=group.definer or false, time=group.time or false, rules=group.rules}
    end
    return list
end

-- The places where each rule uses actions that rules define. The result has a list for
-- each rule (see analysis.rule_links).
function Game:rule_links()
    local links, definitions, rules = {}, {}, self:rules()
    for i, rule in ipairs(rules) do definitions[i] = analysis.definitions(self.sandbox, rule) end
    for i, rule in ipairs(rules) do
        links[i] = analysis.rule_links(self.sandbox, rule, i, definitions)
    end
    return links
end

-- The events that the rules declared, sorted by pattern. The format is {pattern, rule,
-- listeners}. `rule` is the number of the rule that declares the event, or false.
-- `listeners` lists what happens after the event, in order, as {rule, label}. `rule` is
-- the number of the listener's rule, and `label` is the listener's call, like "check the
-- outcome of $prop".
function Game:events()
    local sandbox, list = self.sandbox, {}
    for stub, listeners in next, sandbox.events do
        local after = {}
        for i, listener in ipairs(listeners) do after[i] = {rule=listener.rule or false, label=listener.label} end
        list[#list + 1] = {pattern=analysis.event_pattern(sandbox, stub),
            rule=sandbox.owners["event: " .. stub] or false, listeners=after}
    end
    table.sort(list, function(a, b) return a.pattern < b.pattern end)
    return list
end

-- The definitions of the panels that are in force now. The item format is {name, code}.
-- `code` is the code of the panel's rule. People can edit the definition.
function Game:panel_definitions()
    local sandbox, definitions = self.sandbox, {}
    for _, panel in ipairs(sandbox.panels) do
        local number = sandbox.owners["panel: " .. panel.name]
        if number then definitions[#definitions + 1] = {panel.name, sandbox:rule_code(number)} end
    end
    return definitions
end

-- The actions that people can use (see analysis.actions)
function Game:actions()
    return analysis.actions(PlayerSandbox.new(self.sandbox))
end

-- The actions that the rules can use, like ones in a proposal (see analysis.actions)
function Game:rule_actions()
    return analysis.actions(self.sandbox)
end

-- The actions that people can use and that rules define, sorted by pattern. The format is
-- {pattern, rule}, like "vote yes on $prop" and the number of the rule that defines it.
function Game:commands()
    local list = {}
    for _, action in ipairs(self:actions()) do
        if action.rule then list[#list + 1] = {pattern=action.pattern, rule=action.rule} end
    end
    return list
end

-- The rules and the information that the game works out from the rules, for showing
-- people. The format is {rules, enactments, links, events, commands, panels, actions,
-- rule_actions, clickables}. `rules` comes from Game:rule_list. The other fields come
-- from the methods above and from Kernel:clickable_list. Working out the fields takes a
-- while. So the game works them out again only when the rules change, like when a rule is
-- enacted or the game is put back.
function Game:rule_info()
    local sandbox, cached = self.sandbox, self.rule_info_cache
    if not (cached and cached.sandbox == sandbox and cached.count == sandbox:rule_count()) then
        cached = {sandbox=sandbox, count=sandbox:rule_count(), info={rules=self:rule_list(),
            enactments=self:enactments(), links=self:rule_links(), events=self:events(), commands=self:commands(),
            panels=self:panel_definitions(), actions=self:actions(), rule_actions=self:rule_actions(),
            clickables=sandbox:clickable_list()}}
        self.rule_info_cache = cached
    end
    return cached.info
end

return Game
