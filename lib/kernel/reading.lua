-- What people can read: messages, threads, reactions, evidence and notifications. The
-- rules say who sees what, and these methods ask the rules.
local Text = require("text")
local references = require("references")
local views = require("kernel.views")
local errors = require("errors")
local actions = require("kernel.actions")
local short, describe = errors.short, errors.describe
local SENT, REPORTED, DEFINED = actions.SENT, actions.REPORTED, actions.DEFINED

local MAX_SCANNED = 1000 -- the most messages that the kernel looks at for one person's chat
-- The events after which people might see older messages differently: hiding a message,
-- showing it again, and changing a definition, like the rules' (what $player sees of
-- $message) (see Kernel:changed_what_people_see)
local SEEING = {"1 was hidden 2 by", "1 was shown again", DEFINED}
-- The rules' action that says what a person sees of a message (see Kernel:seen)
local SEES = "what 1 sees of"
-- The rules' actions that say whether a person may message another person, and whether a
-- person can read the evidence of a report (see Kernel:permits)
local MAY_MESSAGE, CAN_READ_EVIDENCE = "1 may message", "1 can read the evidence of"
-- The rules' action that lists the reactions that a person sees on a message (see
-- Kernel:reactions_seen), and the most reactions that a message shows
local REACTIONS, MAX_REACTIONS = "the reactions 1 sees on", 20
-- The rules' actions that give a post's body and the post's author (see
-- Kernel:post_preview and Kernel:post_author)
local BODY, AUTHOR = "the body of", "the author of the post"
local MAX_PREVIEW = 600 -- the most bytes of a post's body that a feed shows
-- The events that change the reactions on a message (see Kernel:reacted_messages)
local REACTED, TOOK_BACK = "1 reacted 2 to", "1 took back 2 from"
-- The events that notify a person and mark notifications read (see Kernel:notifications)
local NOTIFIED, READ_UPTO = "1 was notified 2 about", "1 read notifications up to"

local reading = {}

-- The methods that this module adds to the kernel (see kernel/init.lua)
local methods = {}
reading.methods = methods

-- A message as a person sees it, or nil if the person doesn't see it. `handle` is the
-- message's handle, like "(Message 12)". The message is the event ($sender sent $content
-- to $audience in $thread). The rules' (what $player sees of $message) says what the
-- person sees: the content, nil, or {hidden} for a hidden message, with the reason. If
-- the rules' action fails, or the rules don't define it, the person sees the content if
-- they're the sender or in the audience. Then the second result is the problem. This
-- function runs in a transaction like a panel's (see Kernel:worked_out). The format is
-- {id, seq, time, from, private, thread, text, parts, censored}. `id` is the message's
-- number, and `seq` is the number of the entry that sent it. `from` is the sender's ID,
-- or nil. `private` is true for a message from a person that isn't for everyone. `parts`
-- is non-nil only for a view. `censored` is the reason that a hidden message was hidden.
-- `reactions` is the list from Kernel:reactions_seen, or nil for a hidden message.
function methods:seen(viewer, handle)
    local sequence, stub, time = self:occurrence(handle)
    if not sequence or stub ~= SENT then return nil end
    local person = self:person(viewer)
    local _, _, _, entry = self.event_log:by_sequence(sequence)
    local sender, content, audience, thread = self.event_log:arguments(sequence, self.person_of)
    local fn, ok, result = rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(SEES)), false, nil
    if type(fn) == "function" then
        self.viewing = {fn=fn, viewer=person, message=handle}
        ok, result = self:run("return (kernel view message)", self.VIEWING)
        self.viewing = nil
    end
    local problem
    if not ok then
        problem = type(fn) == "function" and short(result) or nil
        local listed = false
        for _, member in ipairs(type(audience) == "table" and audience or {}) do
            if member == person then listed = true end
        end
        if not (audience == "everyone" or listed or sender == person) then return nil, problem end
        result = self:plain(content)
    end
    if result == nil then return nil, problem end
    local shown = {id=tonumber(string.match(handle, "(%d+)%)$")), seq=entry, time=time,
        from=sender and self.people.ids[sender] or nil, private=sender ~= nil and audience ~= "everyone" or nil,
        thread=thread}
    if type(result) == "table" and type(result.parts) == "table" then
        shown.parts, shown.text = result.parts, views.text_of(result.parts)
    elseif type(result) == "table" and result.hidden ~= nil then
        shown.text, shown.censored = "", Text(result.hidden)
    else
        shown.text = Text(result)
    end
    if shown.censored == nil then
        local reactions, why = self:reactions_seen(person, handle)
        shown.reactions, problem = reactions, problem or why
    end
    return shown, problem
end

-- Whether the rules allow something that the kernel asks about with an action of theirs.
-- `action` is the action's stub, and `args` are the action's arguments. The action
-- returns yes, or it denies with a reason. The result is true if the rules allow it.
-- Otherwise, the result is false and the reason that the person sees. If the rules don't
-- define the action, the result is `default`. If the action fails for another reason than
-- a denial, the third result is the problem for the server's log. This function has to
-- run in a transaction like a panel's (see Kernel:worked_out), so the question leaves
-- nothing in the game.
function methods:permits(action, args, default)
    local fn = rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(action))
    if type(fn) ~= "function" then return default end
    self.viewing = {fn=function() return fn(table.unpack(args)) end}
    local ok, result = self:run("return (kernel view permission)", self.VIEWING)
    self.viewing = nil
    if ok and result then return true end
    if ok then return false, "The rules don't allow that." end
    if errors.is_denial(result) then return false, short(result) end
    return false, "The rules couldn't say whether that's allowed.", describe(result)
end

-- Whether the rules let a person send a direct message to another person, with ($sender
-- may message $recipient) (see Kernel:permits). `sender` and `recipient` are the people's
-- IDs. If the rules don't define the action, people may message each other.
function methods:may_message(sender, recipient)
    return self:permits(MAY_MESSAGE, {self:person(sender), self:person(recipient)}, true)
end

-- The number of a report's evidence (see DirectMessages:evidence), if a handle is the
-- handle of a time that someone reported someone, like "(Report 3)". Otherwise, nil.
function methods:evidence_number(handle)
    local sequence, stub = self:occurrence(handle)
    if stub ~= REPORTED then return nil end
    local _, _, evidence = self.event_log:arguments(sequence, self.person_of)
    return math.tointeger(evidence)
end

-- Whether the rules let a person read the evidence of a report, with ($person can read
-- the evidence of $report) (see Kernel:permits). `person` is the person's ID, and
-- `handle` is the report's handle. If the rules don't define the action, nobody can read
-- the evidence.
function methods:can_read_evidence(person, handle)
    return self:permits(CAN_READ_EVIDENCE, {self:person(person), handle}, false)
end

-- The reactions that a person sees on a message or a post, as a list of {emoji, count,
-- mine}, or nil if the rules don't define (the reactions $viewer sees on $target).
-- `handle` is the message's or the post's handle. The second result is the problem if the
-- rules' action fails or gives something else. The list has at most MAX_REACTIONS items.
-- `emoji` is text of at most 32 bytes, `count` is a whole number of at least 0, and
-- `mine` is true or false. The page shows a count of 0 as a reaction that nobody chose
-- yet.
function methods:reactions_seen(person, handle)
    local fn = rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(REACTIONS))
    if type(fn) ~= "function" then return nil end
    self.viewing = {fn=fn, viewer=person, message=handle}
    local ok, result = self:run("return (kernel view message)", self.VIEWING)
    self.viewing = nil
    if not ok then return nil, short(result) end
    local plain_ok, listed = pcall(self.plain, self, result)
    if not (plain_ok and type(listed) == "table" and #listed <= MAX_REACTIONS) then
        return nil, "the reactions on " .. handle .. " aren't a short list"
    end
    local reactions = {}
    for _, item in ipairs(listed) do
        local emoji, count = type(item) == "table" and item.emoji, type(item) == "table" and item.count
        if type(emoji) ~= "string" or #emoji > 32 or math.type(count) ~= "integer" or count < 0 then
            return nil, "the reactions on " .. handle .. " have an item that isn't {emoji, count, mine}"
        end
        reactions[#reactions + 1] = {emoji=emoji, count=count, mine=item.mine == true}
    end
    return reactions
end

-- The result of one of the rules' actions that takes a post, or nil if the action fails
-- or the rules don't define it. `stub` is the action's stub, and `post` is the post's
-- reference. The action runs like the other actions that say what people see.
local function about_post(self, stub, post)
    local fn = rawget(self.nomsu.environment.RUNTIME_ENV, Text.as_lua_id(stub))
    if type(fn) ~= "function" then return nil end
    self.viewing = {fn=function(_, given) return fn(given) end, message=post}
    local ok, result = self:run("return (kernel view message)", self.VIEWING)
    self.viewing = nil
    if ok then return result end
end

-- The start of a post's body for a feed, or nil if the post has no body or the rules
-- don't define (the body of $post). `post` is the post's reference. The start has at most
-- MAX_PREVIEW bytes, and it doesn't cut a codepoint in two.
function methods:post_preview(post)
    local body = about_post(self, BODY, post)
    if type(body) ~= "string" then return nil end
    if #body <= MAX_PREVIEW then return body end
    local cut = MAX_PREVIEW
    while cut > 0 and string.byte(body, cut + 1) >= 0x80 and string.byte(body, cut + 1) < 0xC0 do cut = cut - 1 end
    return string.sub(body, 1, cut) .. "…"
end

-- The ID of a post's author, or nil for a post from the game or if the rules don't define
-- (the author of the post $post). `post` is the post's reference.
function methods:post_author(post)
    local author = about_post(self, AUTHOR, post)
    if type(author) == "string" then return references.person_id(author) end
end

-- The handles of the messages whose reactions changed after the event numbered `after`. A
-- message is in the list once. The kernel reads the reaction events by their stubs, and
-- the message is each event's last argument.
function methods:reacted_messages(after)
    local list, listed = {}, {}
    for _, stub in ipairs({REACTED, TOOK_BACK}) do
        if self.events[stub] then
            local next_event = self.event_log:each(stub, "__?", {n=0}, self.id_of, nil, self.event_count, true)
            while #list < MAX_SCANNED do
                local sequence, _, _, _, message = next_event()
                if not sequence or sequence <= after then break end
                if type(message) == "string" and not listed[message] then
                    listed[message] = true
                    list[#list + 1] = message
                end
            end
        end
    end
    return list
end

-- The messages that a person sees, newest first, as Kernel:seen gives them (max:
-- `limit`). The kernel looks at no more than MAX_SCANNED messages. The second result
-- lists the problems with the rules' (what $player sees of $message).
function methods:recent_messages(viewer, limit)
    local handles, i = self:message_handles(nil, true), 0
    local list, _, problems = self:seen_messages(viewer, function()
        i = i + 1
        return handles[i]
    end, limit)
    return list, problems
end

-- The messages that a person sees, as Kernel:seen gives them (max: `limit`), from the
-- handles that next_handle() gives until it gives nil. The kernel looks at no more than
-- MAX_SCANNED messages. The second result says whether more handles were left. The third
-- result lists the problems with the rules' (what $player sees of $message).
function methods:seen_messages(viewer, next_handle, limit)
    local list, problems, scanned = {}, {}, 0
    while true do
        local handle = next_handle()
        if not handle then return list, false, problems end
        if #list >= limit or scanned >= MAX_SCANNED then return list, true, problems end
        scanned = scanned + 1
        local shown, problem = self:seen(viewer, handle)
        if shown then list[#list + 1] = shown end
        if problem then problems[#problems + 1] = problem end
    end
end

-- Whether people might see the older messages differently since the event numbered
-- `after`, because one of the events in SEEING happened. A page that's open doesn't show
-- a change that other events make until the person connects again.
function methods:changed_what_people_see(after)
    for _, stub in ipairs(SEEING) do
        if self.events[stub] and self.event_log:last(stub, "", {n=0}, self.id_of, nil, after, self.event_count) then
            return true
        end
    end
    return false
end

-- The reference of every thread that has a message, whoever the message is for (see
-- EventLog:thread_names), and the handle of every time of an event with a name that the
-- rules give titles to, like "(Post 3)". So a post has a title before its thread has
-- messages.
function methods:thread_names()
    local names = self.events[SENT] and self.event_log:thread_names(SENT, self.event_count) or {}
    local listed = {}
    for _, name in ipairs(names) do listed[name] = true end
    for name, stub in next, self.named_events do
        local clickable = self.clickables[name]
        if clickable and clickable.title and self.events[stub] then
            for ordinal = 1, self.event_log:next_ordinal(stub) - 1 do
                local handle = self:handle_of(stub, nil, ordinal)
                if not listed[handle] then
                    listed[handle] = true
                    names[#names + 1] = handle
                end
            end
        end
    end
    return names
end

-- A summary of each thread that has messages for everyone (see EventLog:threads)
function methods:threads()
    if not self.events[SENT] then return {} end
    return self.event_log:threads(SENT, self.event_count)
end

-- The messages in a thread that a person sees, newest first, as Kernel:seen gives them
-- (max: `limit`). `thread` is the thread's reference. If `before` is given, only the
-- messages before message number `before` count. The kernel looks at no more than
-- MAX_SCANNED messages. The second result says whether the thread has older messages. The
-- third result lists the problems with the rules' (what $player sees of $message).
function methods:thread_messages(viewer, thread, before, limit)
    if not self.events[SENT] then return {}, false, {} end
    local upto = self:visible_count()
    if before then
        local sequence = self.event_log:by_ordinal(SENT, before)
        if not sequence then return {}, false, {} end
        upto = math.min(upto, sequence - 1)
    end
    local next_time = self.event_log:each(SENT, "___=", {n=4, [4]=thread}, self.id_of, nil, upto, true)
    return self:seen_messages(viewer, function()
        local sequence, ordinal = next_time()
        return sequence and self:handle_of(SENT, sequence, ordinal)
    end, limit)
end

-- The number of the last message, which is the message event's ordinal, or 0
function methods:latest_message()
    if not self.events[SENT] or self.setting_up then return 0 end
    return self.event_log:next_ordinal(SENT) - 1
end

-- The number of the last message before an event, or 0. `handle` is the event's handle,
-- like "(Post 3)".
function methods:last_message_before(handle)
    local sequence = self:occurrence(handle)
    if not sequence or not self.events[SENT] then return 0 end
    local _, ordinal = self.event_log:last(SENT, "", {n=0}, self.id_of, nil, 0, sequence)
    return ordinal or 0
end

-- The handles of the messages that the rules can see after the event numbered `after`, if
-- given, in chronological order or newest first (max: MAX_SCANNED)
function methods:message_handles(after, newest_first)
    if not self.events[SENT] then return {} end
    local next_time = self.event_log:each(SENT, "", {n=0}, self.id_of, nil, self:visible_count(), true)
    local list = {}
    while #list < MAX_SCANNED do
        local sequence, ordinal = next_time()
        if not sequence or (after and sequence <= after) then break end
        list[#list + 1] = self:handle_of(SENT, sequence, ordinal)
    end
    if not newest_first then
        for i = 1, #list // 2 do list[i], list[#list + 1 - i] = list[#list + 1 - i], list[i] end
    end
    return list
end

-- A person's latest notifications, newest first (max: `limit`), and the number of
-- notifications that the person hasn't read. A notification is the event ($person was
-- notified $text about $ref). The format is {id, text, ref, time, unread}. `id` is the
-- notification's number, like 3 for (Notification 3), and `time` is in milliseconds. A
-- notification is unread if it came after the notification that the person's last
-- ($person read notifications up to $notification) event names. The result is empty if
-- the rules don't define those events.
function methods:notifications(person_id, limit)
    if not self.events[NOTIFIED] then return {}, 0 end
    local person = self:person(person_id)
    local read_through = 0
    if self.events[READ_UPTO] then
        local _, _, _, handle = self.event_log:last(READ_UPTO, "=?", {n=2, person}, self.id_of, self.person_of, 0,
            self.event_count)
        read_through = handle and self:occurrence(handle) or 0
    end
    local unread = self.event_log:count(NOTIFIED, "=__", {n=3, person}, self.id_of, read_through, self.event_count)
    local list = {}
    local each = self.event_log:each(NOTIFIED, "=??", {n=3, person}, self.id_of, self.person_of, self.event_count, true)
    while #list < limit do
        local sequence, ordinal, _, text, ref = each()
        if not sequence then break end
        local _, _, time = self.event_log:by_sequence(sequence)
        list[#list + 1] = {id=ordinal, text=Text(text), ref=Text(ref), time=time, unread=sequence > read_through}
    end
    return list, unread
end

return reading
