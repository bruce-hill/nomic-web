-- The sandboxes that people's code runs in. A person's sandbox has Nomsu, except for
-- defining actions. The sandbox also has the kernel's references, like (Person $id), and
-- the actions that players can use in the game's sandbox. Those actions send the same
-- requests in a person's sandbox as in the game's sandbox, but a person's sandbox has
-- nothing else of the game (the player-sandbox invariant). Otherwise, a person's sandbox
-- is like the game's sandbox (see sandbox/init.lua).
local nomsu = require("nomsu")
local Text = require("text")
local LuaCode = require("code_obj").LuaCode
local Sandbox = require("sandbox")
local analysis = require("kernel.analysis")
local references = require("references")
local views = require("kernel.views")
local Limits = require("nomsu_limits")

local PlayerSandbox = setmetatable({}, {__index=Sandbox})
PlayerSandbox.__index = PlayerSandbox

-- A sandbox for a person's code. `game` is the game's sandbox. `origins` maps each action
-- that players can use to the function in the game's sandbox that the action stands for.
-- `action_rules` has the compile rules for those actions.
function PlayerSandbox.new(game)
    local self = setmetatable({rules={}, rule_numbers={}, player_actions={}, quoted=game.quoted, action_rules={},
        origins={}, game=game, clickables=game.clickables, effects=Sandbox.SILENT, people=game.people,
        enacting=0}, PlayerSandbox)
    -- The kernel's references. In a person's sandbox, (Message $id) is the message's
    -- reference as text, like "(Message 42)", since the sandbox can't read messages. The
    -- rules read the message from that text with (Message $ref).
    self.nomsu = nomsu.Runtime{
        environment={Person=function(id) return self:person(id) end, Message=references.message,
            Timestamp=references.timestamp, Rule=references.rule,
            Proposal=references.proposal},
        limits=Sandbox.LIVE_LIMITS,
    }
    self.limits = Sandbox.LIVE_LIMITS
    self.nomsu:seal()
    -- Players can only use actions, not define actions. Players' code can't print, ask
    -- for input or exit. Players' code shows things to people with the actions that the
    -- rules give players, like (say $message). If the rules define (say $message), the
    -- rules' action replaces Nomsu's (say).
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
        -- Where code calls the action, the compile rule passes each code argument as the
        -- code's text, like propose("do nothing"). Writing out the text is the kernel's
        -- work and doesn't count against the person's limits. So a person can propose a
        -- rule as big as a message.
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
    -- A call of an action that the rules made clickable gives the call's text, like
    -- "(Proposal 15)". The rules read that text (see ($text as a reference to $name)).
    -- The kernel's own references are in the sandbox's environment.
    for stub, clickable in pairs(game.clickables) do
        local id = Text.as_lua_id(stub)
        if not game.player_actions[stub] and rawget(runtime, id) == nil then
            runtime[id] = function(...) return references.call(clickable.pattern, {...}) end
        end
    end
    return self
end

-- Whether a player's text is code, rather than table talk. Text is code if it has an
-- indented line, like a block's, or starts with "do:". Text is also code if it uses a
-- variable or any of the game's actions. A variable is like $x, but not $5. The game's
-- actions are like (everyone) or (say $message). Text can be code even if some of it
-- doesn't parse, so only the player who made a mistake in code sees the mistake. A block
-- doesn't make text code, since smileys like ":P" are blocks. A reference, like "see
-- (Proposal 15)", doesn't make text code either.
-- Table talk can show code in a fenced block. A fenced block starts with a line of ``` or
-- ```nomsu. Text with a line like that isn't code.
function PlayerSandbox:is_code(text)
    text = views.trimmed(text)
    if string.find("\n" .. text, "\n[^%S\n]*```") then return false end
    if string.find(text, "\n[ \t]+%S") or string.match(text, "^do%s*:") then return true end
    local ok, tree = pcall(self.nomsu.environment._1_parsed, text)
    if not ok then return false end
    local function is_code(t)
        if type(t) ~= "table" then return false end
        -- A reference, like "see (Proposal 15)", doesn't make text code. The exception is
        -- a reference that's also an action that players can use.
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
