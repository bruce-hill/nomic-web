-- Trying some code in a copy of the game, to find the problem with it, like a proposal's.
local Sandbox = require("sandbox")
local checkpoint = require("checkpoint")
local analysis = require("rule_analysis")
local Limits = require("nomsu_limits")
local store = require("store")
local unistd = require("posix.unistd")
local poll = require("posix.poll")
local signal = require("posix.signal")
local wait = require("posix.sys.wait")
local time = require("posix.time")
local errno = require("posix.errno")

local SILENT, LIVE_LIMITS, short, describe = Sandbox.SILENT, Sandbox.LIVE_LIMITS, Sandbox.short, Sandbox.describe

local function now()
    local t = time.clock_gettime(time.CLOCK_MONOTONIC)
    return t.tv_sec + t.tv_nsec / 1e9
end

-- Try running some code in a copy of the game, and return the problem with it (or nil
-- if there isn't one), and whether it's a mistake in the code to fix: that it couldn't be
-- compiled, or that it calls an action that nothing defines.
-- The copy is a fork of this process, made while the game's sandbox is handling an
-- entry, so it's the game as it is then, partway through that entry. The child runs the
-- code, sends back {problem, uncompiled, description} over a pipe, and exits without
-- touching anything else it inherited (like the server's sockets). Making the copy is
-- the kernel's work, so it doesn't count against the limits of the running code. The copy
-- gets `timeout` seconds of real time, and the whole of the problem goes to log(text).
return function(sandbox, code, timeout, log)
    return Limits.run_unlimited(function()
        local r, w = unistd.pipe()
        local pid, why = nil, "couldn't make a pipe"
        if r then pid, why = unistd.fork() end
        if pid == 0 then
            unistd.close(r)
            pcall(function()
                sandbox.limits = LIVE_LIMITS
                sandbox.enacting = 1  -- (the code is tried as if it was being enacted)
                local result = {}
                local calls = {}
                local before = sandbox:actions_now()
                local ok, err = analysis.with_calls_gathered(sandbox, calls, function()
                    return sandbox:run(code, SILENT)
                end)
                if ok then ok, err = pcall(sandbox.check_new_actions, sandbox, before) end
                if not ok then
                    local problem, uncompiled = short(err)
                    result = {problem, uncompiled == true, describe(err)}
                else
                    -- Calling an action that isn't defined is a mistake to fix, like code
                    -- that doesn't compile
                    local problem = analysis.problem_with_calls(sandbox, calls, code)
                    if problem then
                        result = {problem, true, problem}
                    else
                        -- It has to work the same after a restart, like an enactment (see
                        -- Sandbox:enact). This copy is thrown away, so it can be one of
                        -- the rules here.
                        sandbox.code[#sandbox.code + 1] = code
                        sandbox.rules[#sandbox.rules + 1] = code
                        local restart = checkpoint.restart_problem(sandbox, sandbox.now)
                        if restart then
                            problem = "This wouldn't work the same after the game restarts: " .. restart
                            result = {problem, false, problem}
                        end
                    end
                end
                local text = store.serialize(result)
                local sent = 0
                while sent < #text do
                    local n = unistd.write(w, string.sub(text, sent + 1))
                    if not n then break end
                    sent = sent + n
                end
            end)
            unistd._exit(0)
        end
        if w then unistd.close(w) end
        -- Read what the child sends until it exits (which closes the pipe), or it's stuck
        local chunks = {}
        if pid then
            why = "the copy of the game didn't answer"
            local deadline = now() + timeout
            while true do
                local left = deadline - now()
                if left <= 0 then
                    signal.kill(pid, signal.SIGKILL)
                    why = "the copy of the game took too long"
                    break
                end
                local ready, _, poll_errno = poll.rpoll(r, math.ceil(left * 1000))
                if ready == 1 then
                    local chunk = unistd.read(r, 64 * 1024)
                    if not chunk or chunk == "" then break end
                    chunks[#chunks + 1] = chunk
                elseif not ready and poll_errno ~= errno.EINTR then
                    signal.kill(pid, signal.SIGKILL)
                    why = "couldn't wait for the copy of the game"
                    break
                end
                -- Otherwise poll ran out of time or was interrupted, so the time is checked again
            end
        end
        -- Closed before waiting, so a child that's still writing gets an error instead of waiting too
        if r then unistd.close(r) end
        if pid then wait.wait(pid) end
        local ok, result = pcall(store.deserialize, table.concat(chunks))
        if not ok or type(result) ~= "table" then
            log("trying some code failed: " .. tostring(why))
            return "Trying that in a copy of the game didn't work."
        end
        if result[1] then
            log("trying some code failed: " .. tostring(result[3]))
            return result[1], result[2]
        end
    end)
end
