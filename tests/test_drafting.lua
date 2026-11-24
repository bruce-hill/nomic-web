-- Checks the drafting helper's requests, limits, prompt and answers (see lib/drafting.lua)
package.path = "lib/?.lua;" .. package.path
local drafting = require("drafting")

local failures = 0
local function expect(cond, what)
    if not cond then
        failures = failures + 1
        print("FAIL " .. what)
    end
end

-- Requests
local request = drafting.request({description="Win at 25 points.", code="  ", problems={"x"}})
expect(request and request.description == "Win at 25 points." and request.code == nil and request.problems == nil,
    "blank code is no code, and problems need code")
request = drafting.request({description="Fix it.", code="(winning points) means 25", problems={"bad", 3}})
expect(request and request.code and #request.problems == 1 and request.problems[1] == "bad",
    "a request keeps its code and its text problems")
expect(drafting.request({description="   "}) == nil, "a request needs a description")
expect(drafting.request("text") == nil, "a request has to be a table")
expect(drafting.request({description=string.rep("a", drafting.MAX_DESCRIPTION + 1)}) == nil,
    "a long description is refused")
expect(drafting.request({description="a", code=string.rep("a", drafting.MAX_CODE + 1)}) == nil,
    "long code is refused")

-- Limits
local limiter = drafting.limiter({per_hour=2, per_day=3, total_per_day=4})
expect(limiter:start("a", 0), "the first request starts")
expect(not limiter:start("a", 1), "a person waits for one draft at a time")
limiter:finish("a")
expect(limiter:start("a", 2), "a person can ask again after a draft")
limiter:finish("a")
expect(not limiter:start("a", 3), "the hourly limit holds")
expect(limiter:start("a", 3601), "the hourly limit passes after an hour")
limiter:finish("a")
expect(not limiter:start("a", 7200), "the daily limit holds")
expect(limiter:start("b", 7200), "another person has their own limits")
limiter:finish("b")
expect(not limiter:start("c", 7200), "the limit for everyone holds")
expect(limiter:start("a", 24 * 3600 + 3602), "the daily limits pass after a day")

-- The prompt
local readme = "# Game\n\n## Writing rules\nRules are code.\n\n## Admins\nNone.\n"
expect(drafting.writing_rules(readme) == "## Writing rules\nRules are code.\n", "finds the README's section")
local messages = drafting.messages("DOCS", {
    {number=1, code="(a) means 1"},
    {number=2, code="(a) means 2", author="rc:1", proposal="(Proposal 3)"},
}, {description="Make a 3.", code="(a) means 4", problems={"It broke."}})
local system, user = messages[1].content, messages[2].content
expect(messages[1].role == "system" and messages[2].role == "user", "a system message and a user message")
expect(string.find(system, "DOCS", 1, true) and string.find(system, "## Enactment 1 (a starting file)", 1, true)
    and string.find(system, "## Enactment 2, (Proposal 3), by rc:1", 1, true), "the prompt has the docs and rules")
expect(string.find(user, "Make a 3.", 1, true) and string.find(user, "(a) means 4", 1, true)
    and string.find(user, "- It broke.", 1, true), "the request has the description, draft and problems")

-- Answers
expect(drafting.code("(a) means 3\n") == "(a) means 3", "plain code")
expect(drafting.code("Here:\n```nomsu\n(a) means 3\n```\nDone.") == "(a) means 3", "code in a code block")
expect(drafting.code("<think>hmm</think>\n(a) means 3") == "(a) means 3", "reasoning is dropped")
expect(drafting.code("  \n") == nil and drafting.code(nil) == nil, "no code")
expect(drafting.code(string.rep("a", drafting.MAX_ANSWER + 1)) == nil, "a long answer is refused")

-- The end of an answer
local answer = "Sure.\n```nomsu\n(a) means 3\n```\n\n# Chat log\n```\nmore\n```"
expect(drafting.block_end(answer) == #"Sure.\n```nomsu\n(a) means 3\n```", "the answer ends after its first code block")
expect(drafting.block_end("```nomsu\n(a) means 3\n") == nil, "an open code block hasn't ended")
expect(drafting.block_end("<think>```\nx\n```</think>\n```nomsu\n(a) means 3") == nil,
    "a code block in reasoning doesn't end the answer")
expect(drafting.block_end("<think>```\nx\n```") == nil, "unfinished reasoning doesn't end the answer")

-- Streamed answers
local pieces, unread = drafting.read_events(
    'data: {"choices":[{"delta":{"reasoning_content":"Hmm."}}]}\n\n'
    .. 'data: {"choices":[{"delta":{"content":"(a) "}}]}\n'
    .. ': a comment\n'
    .. 'data: {"choices":[{"delta":{"reasoning":"Also."}}]}\n'
    .. 'data: {"choices":[{"delta":{"content":""}}]}\n'
    .. 'data: {"choices":[{"delta":{"content":"means')
expect(#pieces == 3 and pieces[1].reasoning == "Hmm." and pieces[2].content == "(a) "
    and pieces[3].reasoning == "Also.", "reads whole events and both names of reasoning")
pieces, unread = drafting.read_events(unread .. ' 3"}}]}\ndata: [DONE]\n')
expect(#pieces == 2 and pieces[1].content == "means 3" and pieces[2].done and unread == "",
    "an event split across chunks is read whole")

pieces = drafting.read_events('data: {"choices":[{"delta":{},"finish_reason":"length"}]}\n')
expect(#pieces == 1 and pieces[1].finish == "length", "reads the reason that the answer stopped")

if failures > 0 then os.exit(1) end
print("drafting: ok")
