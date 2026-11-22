# The kernel

What the rules can use that can't be done in a sandbox: lib/kernel.nom, after
lib/player_kernel.nom, which is all that people's sandboxes have, with the help of the
functions that `Sandbox.new` (lib/sandbox.lua) gives them. README.md says how rules use
them, and why some of them are as they are.

## What the rules can use

People are everyone who has come to the game.

- `(print $text)`: Write some text in the server's log. People's code can't print: it
  shows things to people with what the rules let it do, like (say $message).
- `(Person $id)`: The person with some ID, like "guest:alice", or with the text of one,
  like '(Person "guest:alice")'. Each person is one object, so people can be compared and
  used as keys, and $person.id, $person.username and the rest of their profile (see
  Game:set_profile) can be read but not changed. As text, a person is a reference (see
  references.lua), like '(Person "guest:alice")', which the page shows as their name.
- `(everyone)`: Everyone who has come to the game, sorted by ID.
- `($value is a person)`: Whether some value is a person.
- `(system message $text)`, `(chat message $text from $person)`, `(private message $text
  from $person)`: A message, to post: one from the game, someone's chat (table talk), or
  someone's chat that's just for some people, which shows differently. A message is plain
  data: {.text = $text}, with .from = $person for chat, and .private = (yes) for private
  chat.
- `(post $message to $people)`: Show a message in the chat of each of some people, or one
  person. A message from a person goes in the thread that the request being handled was
  sent from, if it was sent from a thread's page (see Game:submit), and anything else goes
  in the general chat.
- `(post $message to $people in $thread)`: The same, in a thread (see below). A thread is
  for everyone: a message in one that isn't private goes to everyone, whoever it's posted
  to, and people who come to the game later can read it too.
- `(new thread $title)`, `(new thread $title about $topic)`: Start a thread, and return it:
  a discussion apart from the general chat, which has a page of its own, with what's said
  in it, and which the page lists by when something was last said in it, or when it was
  started. Threads are numbered from 1, and a thread is a reference, like "(Thread 3)",
  which the page shows as a link to its page. What it's about, if anything, is a reference,
  like (Proposal 7), whose menu its page shows at its top. The list of threads shows each
  thread by its title, which doesn't change. Threads are the game's data, and stay for
  good.
- `(summary of $code)`: A short summary of some code, for a title: its first line that
  isn't blank, without a comment's "#", with "…" in place of a block that it starts, cut
  short at a word if it's long.
- `post to $people: ...`, `post to $people in $thread: ...`: Show a message from the game
  that's a view (see below), which is worked out once, as it's posted, so everyone it's
  posted to sees the same widgets. Its text, which the rules read, is what its widgets say,
  without its buttons.
- `(Message $id)`: A message in the chat, by its number, or by the text of one, like
  "(Message 42)", which was posted before what the game is handling, or nil if there isn't
  one (and an error if the text is a reference to something else). Each message is one
  object, like a person, and $message.id, .from (a person, or nil if it's from the game),
  .text, .time (like (now)), .private and .thread (or nil, in the general chat) can be read
  but not changed. As text, a message
  is a reference (see references.lua), like "(Message 42)", which the page shows as a
  quote of it. In people's sandboxes, which can't read messages, it's that text, so a
  request has the text, which the rules read with this. The game's data can't keep a
  message, so it keeps $message.id.
- `($text as a reference to $name)`: The argument of a reference of some kind, like 15 for
  ("(Proposal 15)" as a reference to "Proposal"), or a list of them if it has more than
  one, or an error if it isn't one. Clickable actions are capitalized, like types, so they
  don't clash with variables, like $message, which Nomsu would give the same Lua name as
  an action named (message $id).
- `($value is a message)`: Whether some value is a message.
- `($person was sent $message)`: Whether a message was posted to someone.
- `(censor $message $why)`, `(uncensor $message)`: Show why a message is censored in place
  of its text, or show its text again. `$why` is some text, or is from `(because
  $reason)`, like (censor (Message 42) (because "spam")), to show the rule that censored
  it too. Its text is kept, and the rules can still read it.
- `(send $request)`: Send a request (plain data) to the game, and return its answer. (The
  game's sandbox ignores what it sends.)
- `(enact $code)`: Run some code (as text) in this sandbox, which makes it one of the
  rules. If it fails, it has done nothing.
- `(enact $code by $author)`: The same, for a rule that someone proposed, which the rules
  are shown with. `$code` can also be a ballot, like (Ballot 3). Then the ballot's code
  is enacted, and the ballot is closed. A ballot has to be open to be enacted.
- `(ballot for $code)`: Open a ballot for some code, and return the ballot as a
  reference, like "(Ballot 3)". A ballot is code that people approve of. The game keeps
  ballots, so no rule can forge an approval. The request being handled might have the
  code as an argument that's code, like `$code` in (propose: $code). Then the person who
  sent the request implicitly approves the ballot. Anyone can approve of a ballot by
  saying `approve of (Ballot 3)`, which makes `($person approved $ballot)` happen. Nothing
  else can approve of a ballot, not even a rule. Ballots are the game's data, and stay for
  good.
- `(the code of $ballot)`, `(the approvers of $ballot)`, `($ballot is open)`, `(close
  $ballot)`: A ballot's code, the people who approved of the ballot in order, and whether
  the ballot is open. Nobody can enact or approve of a closed ballot.
- `($ballot would be allowed)`, `($ballot would be allowed if $people approved)`: Whether
  a ballot's approvals would earn what enacting the ballot's code needs now (see
  "Authority" below). The second form counts some other people's approvals too. The
  kernel finds out what the code needs by running the code and undoing what it did. If the
  code fails now, the code needs what `(anything else)` needs.
- `(what $ballot needs)`: What enacting a ballot's code needs now, as a list of text. Each
  line is one need, like "Needs (a majority), to change (winning points)." Warnings come
  after the needs. One warning is for a definition that calls something that the rule
  couldn't do. Another is for mandates that the code asks for but doesn't use.
- `(try enacting $code)`: Try running some code in the game, which is undone after, and
  return the problem with it (or nil if there isn't one), which can be that it calls an
  action that nothing defines.
- `(now)`: The time of what the game is handling, in seconds since 1970 (or a timer's own
  time, as it goes off).
- `(schedule $action in $delay)`, `(schedule $action every $interval)`: Do an action
  later, like (schedule (tick) every (5 minutes)), once, or again and again (at most once
  a minute). Its arguments are worked out now, and have to be data.
- `(cancel scheduled $action)`: Cancel the timers that do an action.
- `($n seconds)`, `($n minutes)`, `($n hours)`, `($n days)`: A length of time, in seconds.
- `(Timestamp $seconds)`: A time (like (now)) as text, which is a reference (see
  references.lua) that the page shows like "3 hours ago", and keeps up to date.
- `(how long $seconds is)`: A length of time as text, like "2 hours, 3 minutes".
- `(Rule $number)`: A rule as text, which is a reference (see references.lua), like
  "(Rule 8)", which the page shows as a link to the rule.
- `(this rule)`: The rule that the code is in, as a reference to it, which is worked out
  as it's compiled. It's an error in code that isn't a rule.
- `(because $reason)`: Why something was done, with the rule that did it, as
  {.text = $reason, .rule = (this rule)}, like {.text = "a successful proposal", .rule =
  "(Rule 8)"}, for rules to pass along, like (give $author 3 points (because "a successful
  proposal")).
- `when $person says (...action...): ...`: Define (...action...), which sends a request to
  the game and returns what the body returns for it, pass what to do about that request to
  (set the handler for $type to $handler), and let people use (...action...). An argument
  that's a block, like (when $person says (propose: $code): ...), is code: people give it
  a block (or other code), and $code is its text.

## Views

Views are what panels, menus and messages from the game show: code that adds widgets,
in order, which are:

- `(show $text)`, `(show heading $text)`, `(show code $code)`: Some text (which can have
  references, and *bold* and the rest that chat can have), a heading, or some Nomsu code.
- `(show rule $number)`: A rule, by its number, which the page shows as its code, with a
  button that goes to it on the rules page.
- `(show changes $code)`: Some code, like a proposal, as what it would change in the
  rules if it were enacted now: each part of it that replaces a definition in force shows
  what it replaces, and which rule that's in, and the rest shows as new.
- `(show header $cell ...)`, `(show row $cell ...)`: A row of a table, of headings or of
  cells (as text). Rows in a row are one table, and a header starts another.
- `button $label: ...`: A button that runs code as if the person who clicks it typed it,
  which is its body: calls of what players can say, with each argument worked out as it's
  shown and written as a literal, like (vote "approve" on (Proposal 15)) for (vote
  "approve" on (Proposal $id)). A call of something clickable stays a call. Buttons in a
  row are one bar.
- `(button $label fills $text)`: A button that puts some text in the person's editor.
- `(disabled button $label)`, `(disabled button $label because $reason)`: A button that
  can't be clicked, which says why when it's hovered.

A view that adds nothing isn't shown. Widgets can be added by actions that a view
calls, so views can share them, but not outside a view.

## What rules define

- `panel $name for $viewer: ...`: Define a panel, which everyone who has come to the game
  sees, and which is a view, for each of them. Defining a panel with the name of one
  replaces it, in its place.
- `(remove panel $name)`: Stop showing a panel.
- `($call is clickable)`: Make a call of an action, like (Proposal $n), clickable: the
  page shows a call of it with literal arguments, like (Proposal 15), as a pill wherever
  text has one, which opens its menu when it's clicked. Unless something defines it, a
  call of it is its text, like "(Proposal 15)", so a request has that, which the rules
  look up (see `($text as a reference to $name)`). People, messages and timestamps are
  clickable.
- `menu $name on $call for $viewer: ...`: Make a call clickable, and define a section of
  its menu, which is a view for someone, with the call's arguments, like a panel. The
  arguments of a person or a message are the person or the message, and only the people
  who were sent a message have its menu. Each section has a name, and defining one with
  the name of another for the same action replaces it, in its place.
- `title of $call: ...`: Define the title of something clickable, like (Proposal $n), from
  the clickable's arguments. A title is text, like "Proposal 7: More points", or nil for
  none. The page shows the title where there's room, like in the list of threads, and when
  the pill is hovered. Titles are worked out like panels, so nothing the definition does
  lasts. Defining a title again replaces the old definition. The game works out the titles
  of what threads are about.
- `(stop showing $name on $call)`: Stop showing a section of a call's menu, like (stop
  showing "Vote" on (Proposal $n)).
- `($event is an event)`: Define ($event), like ($player voted $vote), which does what
  rules say to do after it, in order. Declaring it again keeps those. An event has at most
  8 arguments, and each one that's text is at most 1024 bytes (see events.lua).
- `after $event do $name: ...`, `after {$event, ...} do $name: ...`: Do something (with
  the event's arguments) after an event, or after each of a list of them, which is named,
  so that it can be replaced (by doing something else with that name) or stopped. If it
  fails, the person whose request it was is told, and the rest still happens. Arguments of
  $event that aren't variables, like 0 in ($player's points went from 0 to $new), and
  variables used again, have to be equal to what it happened with (or to each other), or
  nothing's done.
- `(stop doing $name after $event)`, `(stop doing $name after {$event, ...})`: Stop doing
  something after an event, or a list of them.
- `(the last time $event)`: When an event last happened, like (now), or nil if it hasn't.
- `for each time $event: ...`, `for each time $event newest first: ...`, `(the number of
  times $event)`, `(the number of times $event since $other)`: Do something for each time
  an event has happened (in order, or the newest first, including the one that's
  happening, if it is), or count the times (since the last time $other happened, if it
  has). The event is a pattern, like ($person submitted proposal (?) with ID ?$id): (?)
  matches any argument, ?$var captures one in $var (which is nil if nothing matches), and
  anything else, like $person or 0, has to be equal to it. Captured arguments are copies
  of what the event happened with, so changing them doesn't change the past.
- `(handle $event)`: Do what the handler for $event.request says, with $event.person and
  the request's arguments. Rules can redefine this to change how every request is handled.
  The kernel's `handle` only handles the request that's being handled, which is $event. So
  a rule can't make up a request, like one from someone else.
  (This is syntax, which sandboxed code can't define.)

## Authority

Authority is what doing something needs, and what changing something needs. AUTHORITY.md
has the design. The rules define authority, and the kernel enforces it.

- `$mandate is earned when: ...`: Define a mandate, like `(a majority)`. A ballot's
  approvals earn the mandate if the body returns yes. In the body, and in what the body
  calls, `(the approvers)` are the people who approved of the ballot. `(the author)` is the
  author of the ballot's proposal. Everywhere else, `(a majority)` says whether the rule being
  checked holds the mandate. Requirements are written that way.
- `$action needs $requirement`: What calling an action needs, like `(censor $message $why)
  needs ((a moderator's approval) or (a majority))`. The kernel's own functions check the
  requirement as they're called. Those functions are `CENSOR`, and `FIRE` for an event, so
  calling them directly doesn't skip the check.
- `changing $actions needs $requirement`: What defining some actions again needs. The
  declaration names one action, or a list of actions, like `changing {(censor $message
  $why), (uncensor $message)} needs (a supermajority)`.
- `(anything else)`: Declare what `(anything else)` needs, and what changing `(anything
  else)` needs, to cover everything else. A proposal needs what `(anything else)` needs,
  unless the proposal only calls actions that need something, with their arguments written
  out. `censor (Message 7) (because "spam")` is an example. Changing an action with no
  requirement of its own needs what changing `(anything else)` needs.
- `the constitution has $actions`, `changing (the constitution) needs $requirement`: What's
  part of the constitution, and what changing the constitution needs. Every mandate is part
  of the constitution too. So are the declarations for `(anything else)`, and these two
  declarations. Everything that any of those call is part of the constitution as well. So
  changing something that those use counts as changing the constitution.
- `authorize with $requirement`: Ask for the mandates that a rule's code holds, like
  `authorize with (a majority)`. This declaration goes at the top level of a rule. The
  rule's ballot has to earn the requirement. The rule holds the mandates in the requirement
  that the ballot earned, and keeps those mandates for good, even as people come and go.
- `$event can only happen in $actions`: Make an event that only some actions' code can
  make happen, like `($player's karma became $karma) can only happen in (roll the dice)`.
  Local actions inside that code can make the event happen too. No vote can make the event
  happen anywhere else. This is how data that only some code may change is kept. The event
  can't happen at the top level of a rule as the rule is enacted. The event can't happen in
  what's done after another event either. Changing where the event can happen counts as
  changing the event. The change also counts as changing each action that's named, before
  and after.
- `authorization $auth includes $included`: Say that a rule that asks for one mandate holds
  another mandate too, if the rule's ballot earned both, like `authorization (a
  supermajority) includes (a majority)`. Changing this declaration only needs what
  `(anything else)` needs. The declaration can't give a rule a mandate that the rule's
  ballot didn't earn.

Enacting a ballot (see `(ballot for $code)`) needs three things. The enactment needs what
the ballot's code does as the code runs. The enactment needs what changing each thing the
code changes needs. The enactment also needs what `(anything else)` needs, unless the code
only calls actions that need something. Declaring what an action needs counts as changing
that action. The requirements are the ones from before the code ran. The kernel checks the
requirements against what the ballot's approvals earned. If the ballot didn't earn them,
the enactment fails and does nothing. Code that's enacted without a ballot earns nothing.

Outside an enactment, an action that needs something is checked against the mandates of
the rule whose code calls the action. The starting rules hold no mandates. An action that a
rule defines, and that needs something, is checked as the action is called, like the
kernel's own functions. The kernel wraps each function that a rule defines, to keep track
of which rule's code is running. Lua's stack can't tell which rule's code is running, since
a tail call like `(return (censor ...))` leaves out the caller.

Changing what the code of a rule with mandates calls needs every mandate that the rule
holds. That includes what those calls call, and so on. So nobody can make a rule's code do
more by changing what that code uses.
