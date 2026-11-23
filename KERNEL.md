# The kernel

The kernel gives the rules abilities that a sandbox doesn't have on its own. The kernel is
lib/kernel.nom, which runs after lib/player_kernel.nom. People's sandboxes only have
lib/player_kernel.nom. Both files use the functions that `Sandbox.new` (lib/sandbox.lua)
gives them. README.md says how rules use the kernel, and why some parts of the kernel work
the way they do.

## What the rules can use

People are everyone who has come to the game.

- `(print $text)`: Write some text in the server's log. People's code can't print.
  People's code shows things to people with the actions that the rules give it, like
  (say $message).
- `(Person $id)`: The person with an ID, like "guest:alice", or with the text of a person
  reference, like '(Person "guest:alice")'. Each person is one object, so rules can
  compare people and use people as keys. Rules can read $person.id, $person.username and
  the rest of the person's profile (see Game:set_profile), but can't change them. As text,
  a person is a reference (see references.lua), like '(Person "guest:alice")'. The page
  shows a person reference as the person's name.
- `(everyone)`: Everyone who has come to the game, sorted by ID.
- `($value is a person)`: Whether a value is a person.
- `(system message $text)`, `(chat message $text from $person)`, `(private message $text
  from $person)`: A message to post. The first form makes a message from the game. The
  second form makes a person's chat message (table talk). The third form makes a private
  chat message, which goes to only some people and shows differently. A message is plain
  data. The message format is {.text, .from, .private}. `.from` is the person for chat
  messages, and nil otherwise. `.private` is (yes) for private chat messages, and nil
  otherwise.
- `(post $message to $people)`: Show a message in the chat of each of some people, or of
  one person. A message from a person goes in a thread if the request being handled came
  from that thread's page (see Game:submit). Every other message goes in the general
  chat.
- `(post $message to $people in $thread)`: Post a message in a thread (see below). A
  thread is for everyone. A non-private message in a thread goes to everyone, whatever
  people it's posted to. People who come to the game later can read the message too.
- `(new thread $title)`, `(new thread $title about $topic)`: Start a thread, and return
  it. A thread is a discussion apart from the general chat. Each thread has a page of its
  own, with the thread's messages. The page lists threads by their latest activity. A
  thread's latest activity is its last message, or its start if it has no messages.
  Threads are numbered from 1. A thread is a reference, like "(Thread 3)", and the page
  shows a thread reference as a link to the thread's page. A thread's topic is an optional
  reference, like (Proposal 7). The thread's page shows the topic's menu at the top. The
  list of threads shows each thread by its title, and the title never changes. Threads are
  part of the game's data, and they stay for good.
- `(summary of $code)`: A short summary of some code, for a title. The summary is the
  code's first non-blank line, without a comment's "#". If the line starts a block, "…"
  replaces the block. A long summary is cut short at a word.
- `post to $people: ...`, `post to $people in $thread: ...`: Post a message from the game
  that's a view (see below). The game works out the view once, as the message is posted,
  so every recipient sees the same widgets. The message's text is the text of its widgets,
  without the buttons. The rules read that text.
- `(Message $id)`: A message in the chat, by its number or by the text of a message
  reference, like "(Message 42)". The message has to have been posted before the entry
  that the game is handling. Otherwise, `(Message $id)` returns nil. Text that's a
  reference to something else is an error. Each message is one object, like a person.
  Rules can read $message.id, .from, .text, .time, .private and .thread, but can't change
  them. `.from` is a person, or nil for a message from the game. `.time` is a time like
  (now). `.thread` is nil for a message in the general chat. As text, a message is a
  reference (see references.lua), like "(Message 42)". The page shows a message reference
  as a quote of the message. People's sandboxes can't read messages, so in people's
  sandboxes, `(Message $id)` returns the reference's text. A request has that text, and
  the rules read it with `(Message $id)`. The game's data can't keep a message, so it
  keeps $message.id instead.
- `($text as a reference to $name)`: The argument of a reference of the named kind. For
  example, ("(Proposal 15)" as a reference to "Proposal") is 15. A reference with more
  than one argument gives a list of the arguments. Text that isn't a reference of that
  kind is an error. Clickable actions are capitalized, like types, so they don't clash
  with variables. For example, Nomsu would give the variable $message the same Lua name
  as an action named (message $id).
- `($value is a message)`: Whether a value is a message.
- `($person was sent $message)`: Whether a message was posted to a person.
- `(censor $message $why)`, `(uncensor $message)`: Censoring a message shows the reason in
  place of the message's text. Uncensoring the message shows the text again. `$why` is
  text, or a reason from `(because $reason)`, like (censor (Message 42) (because "spam")).
  A reason from `(because $reason)` also shows the rule that censored the message. The
  game keeps a censored message's text, and the rules can still read it.
- `(send $request)`: Send a request (plain data) to the game, and return the game's
  answer. In the game's own sandbox, `(send $request)` does nothing.
- `(enact $code)`: Run some code (as text) in this sandbox, which makes it one of the
  rules. If the code fails, the enactment does nothing.
- `(enact $prop)`: Enact a proposal, like (Proposal 3). The kernel checks the proposal's
  requirements again, enacts the proposal's code and closes the proposal. The page shows
  the proposal's author with the rule. The proposal has to be open. If enacting fails, the
  proposal stays open, and the caller gets the error.
- `(a new proposal of $code)`: Make a proposal of some code, and return it as a reference,
  like "(Proposal 3)". A proposal is code that people vote on. The kernel seals the code,
  so the code that's enacted is the code that people voted on. The request being handled
  might have the same code as a code argument, like `$code` in (propose: $code). Then the
  person who sent the request is the proposal's author. Otherwise, the proposal has no
  author. Proposals are part of the game's data, and they stay for good. The game's
  database keeps them (see lib/proposals.lua).
- `(the code of $prop)`, `(the author of $prop)`, `(the time $prop was made)`, `($prop is
  open)`, `(close $prop)`, `($value is a proposal)`: A proposal's code, author (or nil),
  and time, whether it's open, closing it, and whether a value is a proposal. Nobody can
  enact a closed proposal.
- `($prop would pass)`, `($prop would pass if $people voted yes)`: Whether a proposal's yes
  voters would earn the requirements for enacting its code now (see "Authority" below).
  The kernel learns who voted yes from the rules' action `(the yes voters on $prop)`. The
  second form also counts the given people as yes voters. The kernel finds the code's
  requirements by running it and undoing its changes. If the code fails now, it needs
  what `(anything else)` needs.
- `(what $prop needs)`: The requirements for enacting a proposal's code now, as a list of
  text. Each line is one requirement, like "Needs (majority approval), to change (winning
  points)." Warnings come after the requirements. One warning is for a definition that
  calls an action that the rule wouldn't hold the mandate for. Another warning is for
  mandates that the code asks for but doesn't use.
- `(try enacting $code)`: Run some code in the game, and then undo the code's changes.
  Return the problem with the code, or nil if it has no problem. One possible problem is
  that the code calls an action that nothing defines. A run can try code twice. Each
  enactment of a proposal in the run allows one more try for each proposal that's still
  open. If the code works and the rules define `(check the game)`, the trial calls
  `(check the game)` with the code in force. In the check, the code is like an enacted
  rule that holds each mandate that it asks for. A failure of the check is the problem
  with the code, but only if the check finished within its limits, and only if the check
  passes in the game without the code. So a check that can't pass never stops a proposal,
  and the check can't stop the game. The check can try code 32 times, and those trials
  don't check the game again. The game is only checked while the game handles an entry.
- `(hypothetically: ...)`: Run the body, and then undo the body's work. The result is the
  body's result, and it has to be data. Only a check of the game can use hypotheticals.
  Nothing in a hypothetical lasts, so code that's enacted or tried in a hypothetical
  doesn't have to work the same after a restart.
- `(suppose $person says $request)`: In a hypothetical, have the rules handle a request
  as if the person sent it, like (suppose $p says (vote yes on $prop)). The request is
  written the way that a player writes it, so an argument that's code is code, like $code
  in (propose: $code). The request goes through `(handle $event)`. The request has its
  own limits, like a player's request, but the time that it takes counts against the check.
  The result is the request's problem as text, or nil if the rules handled the request.
  A request that fails does nothing.
- `(now)`: The time of the entry that the game is handling, in seconds since 1970. While a
  timer goes off, `(now)` is the timer's own due time.
- `(schedule $action in $delay)`, `(schedule $action every $interval)`: Do an action
  later, like (schedule (tick) every (1 hour)). The first form does the action once. The
  second form does it again and again, at most once every 10 minutes. A repeating action
  keeps its schedule. If it missed some times, like while the server was down, it's done
  once. The kernel works out the action's arguments when it's scheduled, and the
  arguments have to be data.
- `(cancel scheduled $action)`: Cancel the timers that do an action.
- `($n seconds)`, `($n minutes)`, `($n hours)`, `($n days)`: A length of time, in seconds.
- `(Timestamp $seconds)`: A time (like (now)) as text. The text is a reference (see
  references.lua). The page shows a timestamp like "3 hours ago", and keeps it up to date.
- `(how long $seconds is)`: A length of time as text, like "2 hours, 3 minutes".
- `(Rule $number)`: A rule as text. The text is a reference (see references.lua), like
  "(Rule 8)". The page shows a rule reference as a link to the rule.
- `(this rule)`: A reference to the rule that contains the code. The kernel works out the
  rule as the code is compiled. `(this rule)` is an error in code that isn't a rule.
- `(because $reason)`: A reason for an action, with the rule that took the action. The
  reason format is {.text = $reason, .rule = (this rule)}, like {.text = "a successful
  proposal", .rule = "(Rule 8)"}. Rules pass reasons along, like (give $author 3 points
  (because "a successful proposal")).
- `when $person says (...action...): ...`: Define (...action...), and let people use it.
  The action sends a request to the game, and returns the body's result for that request.
  The kernel passes the body to (set the handler for $type to $handler) as the handler for
  the request. An argument that's a block, like $code in (when $person says (propose:
  $code): ...), is code. People pass a block or other code, and $code is the code's text.

## Views

Panels, menus and the game's messages show views. A view is code that adds widgets in
order. These are the widgets:

- `(show $text)`, `(show heading $text)`, `(show code $code)`: Some text, a heading, or
  some Nomsu code. The text can have references, *bold*, and the rest of chat's
  formatting.
- `(show rule $number)`: A rule, by its number. The page shows the rule's code, with a
  button that goes to the rule on the Rules page.
- `(show changes $code)`: Some code, like a proposal, shown as the changes that the code
  would make to the rules if the code were enacted now. Each part of the code that
  replaces a definition in force shows the old definition and the rule that contains it.
  The rest of the code shows as new.
- `(show header $cell ...)`, `(show row $cell ...)`: A row of a table, with headings or
  with cells (as text). Consecutive rows form one table, and a header starts a new table.
- `button $label: ...`: A button that runs its body as if the person who clicks it typed
  the body. The body is calls of actions that players can say. The kernel works out each
  argument as the view is shown, and writes it as a literal. For example, (vote yes on
  (Proposal $id)) becomes (vote yes on (Proposal 15)). A call of a clickable
  action stays a call. Consecutive buttons form one bar.
- `(button $label fills $text)`: A button that puts some text in the person's editor.
- `(disabled button $label)`, `(disabled button $label because $reason)`: A button that
  can't be clicked. The button shows the reason when someone hovers over it.

The page doesn't show a view that adds no widgets. Actions that a view calls can add
widgets, so views can share widgets. Code outside a view can't add widgets.

## What rules define

- `panel $name for $viewer: ...`: Define a panel. Everyone who has come to the game sees
  the panel. The panel is a view, and the game works it out for each viewer. A new panel
  with an existing panel's name replaces the old one, in its place.
- `(remove panel $name)`: Stop showing a panel.
- `($call is clickable)`: Make calls of an action clickable, like (Proposal $n). The page
  shows a call of the action with literal arguments, like (Proposal 15), as a pill
  wherever text contains the call. Clicking the pill opens the call's menu. Unless
  something defines the action, a call of the action returns the call's text, like
  "(Proposal 15)". So a request has the text, and the rules look up the text (see
  `($text as a reference to $name)`). People, messages and timestamps are clickable.
- `menu $name on $call for $viewer: ...`: Make a call clickable, and define a section of
  its menu. Like a panel, the section is a view for one person. The section also gets the
  call's arguments. For a person reference, the argument is the person. For a message
  reference, the argument is the message. Only the people who were sent a message see its
  menu. Each section has a name. A new section with the name of an existing section for
  the same action replaces the old one, in its place.
- `title of $call: ...`: Define the title of a clickable action, like (Proposal $n), from
  the call's arguments. A title is text, like "Proposal 7: More points", or nil for no
  title. The page shows the title where there's room, like in the list of threads, and
  when someone hovers over the pill. The game works out titles like panels, so no change
  that the definition makes lasts. A new title definition replaces the old one. The game
  works out the titles of thread topics.
- `(stop showing $name on $call)`: Stop showing a section of a call's menu, like (stop
  showing "Vote" on (Proposal $n)).
- `($event is an event)`: Define ($event), like ($player voted $vote). When the event
  happens, the game runs the code that rules say to run after the event, in order.
  Declaring the event again keeps that code. An event has at most 8 arguments, and each
  text argument is at most 1024 bytes (see events.lua).
- `after $event do $name: ...`, `after {$event, ...} do $name: ...`: Run the body after an
  event, or after each event in a list, with the event's arguments. The name lets a rule
  replace the body, by defining another body with the same name, or stop the body. If the
  body fails, the game tells the person who sent the request, and the rest of the request
  still happens. An argument of $event that isn't a variable, like 0 in ($player's points
  went from 0 to $new), has to equal the event's argument, or the body doesn't run. A
  variable that's used twice has to get equal values in both places, or the body doesn't
  run.
- `(strictly $event)`: Make an event happen, like (strictly (checking the game started)).
  Unlike the event's own action, this fails if a body after the event fails. The failure
  stops the later bodies.
- `(stop doing $name after $event)`, `(stop doing $name after {$event, ...})`: Stop
  running the named body after an event, or after each event in a list.
- `(the last time $event)`: The time when an event last happened, like (now), or nil if
  the event hasn't happened.
- `for each time $event: ...`, `for each time $event newest first: ...`, `(the number of
  times $event)`, `(the number of times $event since $other)`: Run the body for each time
  an event has happened, or count the times. `for each time` goes in chronological order,
  and `newest first` goes in reverse chronological order. Both include the event that's
  happening now, if there is one. `(the number of times $event since $other)` only counts
  the times since the last time $other happened, if $other has happened. The event is a
  pattern, like ($person made proposal ?$prop). In a pattern, (?) matches
  any argument, and ?$var captures an argument in $var. $var is nil if nothing matches.
  Every other argument, like $person or 0, has to equal the event's argument. Captured
  arguments are copies of the event's arguments, so changing a captured argument doesn't
  change the past.
- `(handle $event)`: Run the handler for $event.request, with $event.person and the
  request's arguments. Rules can redefine `(handle $event)` to change how every request is
  handled. The kernel's `handle` only handles the request that the game is handling, which
  is $event. So a rule can't make up a request, like one from someone else. The exception
  is a hypothetical request (see `suppose`), which doesn't last.

## Authority

Authority covers the requirements for calling actions and for changing actions.
AUTHORITY.md has the design. The rules define authority, and the kernel enforces it.

- `$mandate is when $test`: Define a mandate, like `(majority approval) is when ($voters
  are a majority on $prop)`. The test is an action with two variables. The kernel calls
  the test with a proposal's yes voters and the proposal. The yes voters earn the mandate
  if the test returns yes. Everywhere else, `(majority approval)` says whether the rule
  being checked holds the mandate. Requirements use mandates in that second sense.
- `$action needs $requirement`: The requirement for calling an action, like `(censor
  $message $why) needs ((moderator approval) or (majority approval))`. The kernel checks
  the requirement as the action is called. The kernel's own functions, `CENSOR` and `FIRE`
  (for events), check their requirements too, so calling them directly doesn't skip the
  check.
- `changing $actions needs $requirement`: The requirement for defining some actions
  again. The declaration names one action or a list of actions, like `changing {(censor
  $message $why), (uncensor $message)} needs (supermajority approval)`.
- `(anything else)`: The requirements for `(anything else)` cover everything that no
  other requirement covers. Rules declare what `(anything else)` needs, and what changing
  `(anything else)` needs. A proposal needs what `(anything else)` needs, unless the
  proposal only calls actions that need something, with the arguments written out. An
  example is `censor (Message 7) (because "spam")`. Changing an action with no
  requirement of its own needs what changing `(anything else)` needs.
- `the constitution has $actions`, `changing (the constitution) needs $requirement`: The
  actions that are part of the constitution, and the requirement for changing it. Every
  mandate and its test are part of the constitution too. So are the two declarations for
  `(anything else)`, and these two declarations. Every action that any part of the
  constitution calls is part of the constitution as well. So changing an action that the
  constitution uses counts as changing the constitution.
- `authorize with $requirement`: Ask for mandates for a rule's code, like
  `authorize with (majority approval)`. This declaration goes at the top level of a rule.
  The rule's proposal has to earn the requirement. The rule holds the mandates in the
  requirement that the proposal earned. The rule keeps those mandates for good, even as
  people come and go.
- `$event can only happen in $actions`: Restrict an event to the code of some actions,
  like `($player's karma became $karma) can only happen in (roll the dice)`. Local actions
  inside that code can make the event happen too. No vote can make the event happen
  anywhere else. Rules keep data that only some code may change in events like this. The
  event can't happen at the top level of a rule as the rule is enacted. The event also
  can't happen in code that runs after another event. Changing where the event can happen
  counts as changing the event. The change also counts as changing each named action,
  both the old actions and the new ones.
- `authorization $auth includes $included`: Declare that a rule that asks for one mandate
  also holds another mandate, if its proposal earned both mandates. An example is
  `authorization (supermajority approval) includes (majority approval)`. Changing this
  declaration only needs what `(anything else)` needs. The declaration can't give a rule a
  mandate that the rule's proposal didn't earn.

Enacting a proposal (see `(a new proposal of $code)`) has three requirements. First, the
enactment needs the requirements of the guarded actions and events in the proposal's code,
as the code runs. Second, the enactment needs the requirement for changing each thing that
the code changes. Declaring an action's requirement counts as changing that action. Third,
the enactment needs what `(anything else)` needs, unless the code only calls actions that
need something. The kernel uses the requirements from before the code ran, and checks them
against the mandates that the proposal's yes voters earned. If the proposal didn't earn
the mandates, the enactment fails and does nothing. Code that's enacted without a proposal
earns no mandates.

Outside an enactment, the kernel checks a guarded action against the mandates of the rule
whose code calls it. The starting rules hold no mandates. The kernel checks a guarded
action that a rule defines as it's called, like the kernel's own functions. The kernel
wraps each function that a rule defines, to keep track of which rule's code is running.
Lua's stack can't tell which rule's code is running, since a tail call like `(return
(censor ...))` leaves out the caller.

Changing an action that the code of a rule with mandates calls needs every mandate that
the rule holds. The requirement also covers the actions that those actions call, and so
on. So nobody can make a rule's code do more by changing the actions that it uses.
