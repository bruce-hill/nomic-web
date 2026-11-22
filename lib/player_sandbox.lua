-- The sandboxes that people's code runs in, which have Nomsu (except for defining
-- actions), the first part of the kernel (player_kernel.nom), and the actions that players
-- can use in the game's sandbox. Those send the same requests as they do there, but
-- nothing else of the game is here (I6). They're like the game's sandbox otherwise (see
-- sandbox.lua).
local nomsu = require("nomsu")
local Text = require("text")
local LuaCode = require("code_obj").LuaCode
local Sandbox = require("sandbox")
local analysis = require("rule_analysis")
local references = require("references")
local views = require("views")
local Limits = require("nomsu_limits")

local PlayerSandbox = setmetatable({}, {__index=Sandbox})
PlayerSandbox.__index = PlayerSandbox

-- A sandbox for a person's code, for the game's sandbox `game`. origins maps each of the
-- actions that players can use to the function in the game's sandbox that it stands for,
-- and action_rules are the compile rules for those actions.
function PlayerSandbox.new(game)
    local self = setmetatable({rules={}, rule_numbers={}, player_actions={}, quoted=game.quoted, action_rules={},
        origins={}, game=game, clickables=game.clickables, effects=Sandbox.SILENT, people=game.people,
        enacting=0}, PlayerSandbox)
    self.nomsu = nomsu.Runtime{
        environment={PERSON=function(id) return self:person(id) end, MESSAGE=references.message,
            TIMESTAMP=references.timestamp, RULE=references.rule},
        modules={kernel=Sandbox.PLAYER_KERNEL},
        limits=Sandbox.LIVE_LIMITS,
    }
    self.limits = Sandbox.LIVE_LIMITS
    assert(self.nomsu:run("use \"kernel\""))
    self.nomsu:seal()
    -- Players can only use actions, not define them. Their code shows things to people with
    -- what the rules let it do, like (say $message), which replaces Nomsu's (say) if the
    -- rules define it, so it can't print, ask for input or exit.
    local rules = self.nomsu.environment.COMPILE_RULES
    rules["1 means"] = nil
    local runtime = self.nomsu.environment.RUNTIME_ENV
    runtime.say = nil
    runtime.say_1_inline = nil
    runtime.ask = nil
    runtime.exit = nil
    runtime.quit = nil
    for stub, fn in pairs(game.player_actions) do
        local n = debug.getinfo(fn, "u").nparams
        local action = function(...)
            return self.effects.send({type=stub, args={n=n, ...}})
        end
        -- Where it's used, an argument that's code is passed as its text, like
        -- propose("do nothing"). Writing it out is the kernel's work, which doesn't count
        -- against the person's limits, so they can propose a big rule (as big as a message).
        local id, quoted = Text.as_lua_id(stub), game.quoted[stub]
        local compile_rule = function(compiler, tree, ...)
            local call = LuaCode:from(tree.source, id, "(")
            for i, arg in ipairs({...}) do
                if i > 1 then call:add(", ") end
                local code = quoted[i] and Limits.run_unlimited(views.code_text, arg)
                call:add(code and Text.as_lua(code) or compiler:compile(arg))
            end
            call:add(")")
            return call
        end
        rules[stub] = compile_rule
        self.action_rules[compile_rule] = true
        runtime[id] = action
        self.origins[action] = fn
    end
    -- A call of what the rules made clickable is its text, like "(Proposal 15)", which the
    -- rules read (see ($text as a reference to $name)). The kernel's are in its first part.
    for stub, clickable in pairs(game.clickables) do
        local id = Text.as_lua_id(stub)
        if not game.player_actions[stub] and rawget(runtime, id) == nil then
            runtime[id] = function(...) return references.call(clickable.pattern, {...}) end
        end
    end
    return self
end

-- Whether what a player sent is code, rather than table talk. It's code if it has an
-- indented line (like a block's), starts with "do:", or uses a variable (like $x, but not $5) or any of
-- the game's actions (like (approve) or (say $message)), even if some of it doesn't parse,
-- so that mistakes in code are only shown to the player who made them. (Blocks don't make
-- it code, since smileys like ":P" are blocks, and neither do references, like
-- "see (Proposal 15)".)
-- Table talk can show code in a fenced block, which starts with a line of ``` (or
-- ```nomsu), so a line like that means it isn't code.
function PlayerSandbox:is_code(text)
    text = string.match(text, "^%s*(.-)%s*$")
    if string.find("\n" .. text, "\n%s*```") then return false end
    if string.find(text, "\n[ \t]+%S") or string.match(text, "^do%s*:") then return true end
    local ok, tree = pcall(self.nomsu.environment._1_parsed, text)
    if not ok then return false end
    local function is_code(t)
        if type(t) ~= "table" then return false end
        -- (References don't make it code, like "see (Proposal 15)", unless they're what
        -- players can say, too)
        if self:literal_args(t) and not self.game.player_actions[t:get_stub()] then return false end
        if t.type == "Var" and (type(t[1]) ~= "string" or string.match(t[1], "^[%a_]")) then return true end
        if t.type == "Action" and analysis.is_the_games(self, t:get_stub()) then return true end
        for _, child in ipairs(t) do
            if is_code(child) then return true end
        end
        return false
    end
    return is_code(tree)
end

return PlayerSandbox
