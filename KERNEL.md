# The kernel

The kernel gives the rules abilities that a sandbox doesn't have on its own. The kernel is
lib/kernel/kernel.nom and the actions that lib/kernel/actions.lua gives the rules. The Lua code that the
kernel's macros compile to calls the kernel's own actions, like `(kernel fire $stub $...)`. Rules don't need those actions. People's sandboxes have only
the references, like `(Person $id)`. README.md says how rules use the kernel, and why some
parts of the kernel work the way they do.

## What the rules can use

People are everyone who has come to the game.

- `(print $text)`: Write some text in the server's log. People's code can't print.
  People's code shows things to people with the actions that the rules give it, like
  (say $reply in $post).
- `(Person $id)`: The person with an ID, like "guest:alice", or with the text of a person
  reference, like '(Person "guest:alice")'. Each person is one object, so rules can
  compare people and use people as keys. Rules can read $person.id, $person.username and
  the rest of the person's profile (see Game:set_profile), but can't change them. As text,
  a person is a reference (see references.lua), like '(Person "guest:alice")'. The page
  shows a person reference as the person's name.
- `(everyone)`: Everyone who has come to the game, in the order that they came. A person
  has come to the game once the kernel has recorded ($person set their profile to
  $profile) for them.
- `($value is a person)`: Whether a value is a person.
- Replies, reactions and hiding are events and views that the rules define. The
  kernel knows nothing about them. A post's page has the post's menu and then the page's
  own sections. The rules end the page with the post's replies and a box to reply (see
  rules/post-pages.nom).
- Notifications are events that the rules define, like ($person was notified $text about
  $ref). The kernel knows nothing about them. The rules show them in a panel (see
  rules/notifications.nom).
- Direct messages, blocks, read markers and reports are private events that the rules
  define (see rules/direct-messages.nom and `($event is a private event with checks:
  ...)` below). The kernel knows nothing about them.
- Titles: A reference's title, like the title of (Post 3), is the title in the latest
  time of the rules' title event (see `titles are recorded by $call`). A rule's title comes
  from the kernel. The page shows a reference by its title. A title is data, so a change to
  the rules doesn't change the titles that the events already gave.
- `reply $title to the request: ...`: Send a view (see below) back to the person whose
  request the rules are handling, like (reply "Your proposal" to the request: ...). Only
  that person sees the reply. The page shows the reply with its title in place of the
  person's code. A reply isn't kept by any post's page. Only the rules
  that handle a request can reply, at most 8 times for each request. A reply from code
  that's being tried goes nowhere.
- `($text as a reference to $name)`: The argument of a reference of the named kind. For
  example, ("(Proposal 15)" as a reference to "Proposal") is 15. A reference with more
  than one argument gives a list of the arguments. Text that isn't a reference of that
  kind is an error. Clickable actions are capitalized, like types, so they don't clash
  with variables. For example, Nomsu would give the variable $message the same Lua name
  as an action named (message $id).
- `(enact $code as $proposal)`: Enact some code as a proposal, like (enact (the code of
  $prop) as $prop). The rules pass the code and the proposal's handle. The kernel never
  reads the rules' proposal event. The code runs with the proposal being enacted, and each
  of the code's top-level statements becomes a rule (see "Rules are statements" below).
  Then the kernel records (proposal $prop was enacted). If the code fails, the enactment
  does nothing, and the proposal stays open. A proposal is enacted only once. Code that's
  being enacted or tried can't enact anything, and neither can a panel.
- `(the effects of enacting $code as $proposal)`: The proposal's dry run. The kernel runs
  the code like an enactment, records (proposal $prop was enacted), and then undoes
  everything. The report format is {.lacks, .events}, or {.problem} if the code
  fails. `.lacks` lists the reasons that the proposal lacks, in order, without duplicates.
  The proposal's own lacks count as met, so the dry run takes the path that the real run
  takes once the proposal has them. `.events` lists the events that the dry run recorded,
  in order, as {.handle, .text}. `.text` is the event as code, like
  `(Person "carol") became a mod`. A dry run doesn't count against the limits of the
  code that asks for it, and it has fixed limits of its own. The kernel keeps the report
  while the game stays the same. A dry run can't start while code is being enacted.
- `(try enacting $code as $proposal)`: Run some code like its dry run, and make the slower
  checks too. Return the problem, or nil if there's no problem. The checks find
  calls of actions that nothing defines, and code that wouldn't define the same things
  after a restart. The history records each try's result for replays. A run can try
  twice, and code that's being enacted or tried can't try anything.
- `($event is a private event with checks: ...)`: Define a private event. Only one person
  can read each time of a private event: the person whose request's handler or delivery
  made it happen. A view reads the public events and the viewer's private events. A
  request's handler reads only public events, and its private events happen in the scope
  of the person who sent the request. A private event's checks and listeners read the
  public events and the event's scope, and they can only make private events happen in
  that scope. Everything else, like a public event's checks, a timer or an enactment,
  reads only public events and can't make a private event happen. A private event's
  handle names its scope, like (Private "guest:alice" 3). Each person's private events
  are numbered from 1, so the public handles, like (Event 12), have no gaps.
- `(deliver $event to $person)`: Deliver an event to a person, like a copy of a private
  message. Only a request's handler can deliver, at most 20 events for each request. The
  event's arguments count against the sender's daily bytes. After the request's handler,
  the kernel runs the rules' delivery hook for each delivery, in the recipient's scope,
  with the event's handle and the recipient. The hook reads the delivered event, the
  public events and the recipient's private events, and it decides what happens in the
  recipient's scope, like a copy of the event or nothing. A delivery that fails does
  nothing, and nobody hears about it, so the sender's reply never depends on it. Nobody
  is saying anything while a hook runs, and `(the delivered event)` is the event's
  handle. A replay runs the same deliveries again.
- `receive deliveries with $call`: Register the delivery hook, like (receive deliveries
  with (receive $event for $person)). The action has 2 arguments. The statement is a rule,
  with the key "hook: delivery".
- `(an attestation of $event)`: An attestation of an event, like (an attestation of
  (Private "guest:bob" 3)). It says that the event happened and that the person who
  attested it could read it. Only a panel, a menu, a page or a feed can attest, and its viewer
  attests. A dry run's views can't attest. The event is a handle of an event that the
  viewer can read. An attestation is plain data, {.body, .signature}. The body is {.stub,
  .args, .attested_by, .time}, like this:

  ```
  {
      .stub = "1 messaged 2 saying"
      .args = {(Person "guest:alice"), (Person "guest:bob"), "hi"}
      .attested_by = (Person "guest:bob")
      .time = 1796666054
  }
  ```

  `.time` is the event's time in seconds since 1970. The body has no event number. The
  signature is an HMAC of the body in hex, with a key from the game's secret. The order of
  the body's keys doesn't matter to the signature. The operator's redaction adds
  `.redacted = (yes)` to an attestation whose text it replaced (see README.md). A view
  puts the attestation in a button's code, and the viewer shows the event to other people
  by sending it. So a request's handler only gets an attestation as an argument of the
  request, and it never reads a private event.
- `(attested event of $attestation)`: The event in an attestation, as {.stub, .args,
  .attested_by, .time, .text}. `.text` is the event as code, like '(Person "bob") sent "hi" in
  (Post 3)'. Any code can check an attestation. The action fails if the signature is
  wrong or if the text was removed. The signature is for the game only: the operator, and
  anything that can read the database, can make a signature too.
- `(the proposal being enacted)`: The proposal whose code is running, or nil. It's set for
  the whole run of the code, including the actions that the code calls and the listeners
  that its events fire, and in the proposal's dry run. A timer that the proposal
  schedules runs later without it.
- `(what $action would return if it ran)`: Do an action, and then undo everything that
  the action did. The result is the action's result as plain data, so a person in it is
  the person's reference. Like a failed request, the undone work still counts against the
  limits, and the history keeps the results of its tries.
- `(schedule $action in $delay)`: Do an action once, later, like (schedule (tick) in (1
  hour)). The delay starts at the time of the entry that the game is handling. To do an
  action again and again, the action schedules itself again. The kernel works out the
  action's arguments when it's scheduled, and the arguments have to be data. A scheduled
  action can have at most 4 arguments. Scheduling returns the timer's handle, like
  "(Timer 3)". Rules find timers with `(the last timer for $call)`. The kernel records
  ($timer went off at $time) when a timer runs, with the alarm entry's time in seconds. A
  timer runs the latest definition of its action, with no proposal and no request. While
  a timer runs, the delay starts at the alarm entry's time, not at the timer's due time.
  So after the server was down, an action that schedules itself again runs once, not once
  for each time that it missed.
- `(schedule $action $delay after $start)`: Do an action once, `$delay` seconds after
  `$start`, like (schedule (end the voting on $prop) (1 day) after $prop). `$start` is the
  handle of a time that an event happened, or a time in seconds since 1970. So the timer's
  due time comes from the events, not from the time of the entry that schedules it. A
  timer for a time that has passed goes off with the next alarm. Scheduling makes the same
  event as `(schedule $action in $delay)`.
- `(cancel $timer)`: Cancel a timer, by its handle. Cancelling makes ($timer was cancelled)
  happen, so the rules' checks for that event decide who can cancel. Only a pending timer
  can be cancelled: "(Timer 3) isn't pending." While the rules run again, cancelling does
  nothing.
- `($timer is pending)`: Whether a timer is still scheduled. A timer isn't pending once
  it's cancelled or once it went off.
- `(the last timer for $call)`: The handle of the last timer for a call, like (the last
  timer for (end the voting on ?$prop)), or nil. The call matches a timer's action and
  arguments like a query of the events matches an event: (?) matches any argument, and
  ?$var captures an argument. A timer that went off or was cancelled still counts.
- `(Timestamp $seconds)`: A time, like `(the time of $handle)`, as text. The text is a reference (see
  references.lua). The page shows a timestamp like "3 hours ago", and keeps it up to date.
- `(Rule $number)`: A rule as text. The text is a reference (see references.lua), like
  "(Rule 6)". The page shows a rule reference as a link to the rule.
- `(this rule)`: A reference to the rule that contains the code. The rule is the top-level
  statement that contains the code. The kernel works out the rule as the code is compiled.
  Only code in a definition has a rule, so `(this rule)` is an error in a proposal's
  one-time code: "Only code in a definition has a rule."
- `(this proposal)`: A reference to the proposal that contains the code, like
  "(Proposal 4)". The kernel works out the proposal as the code is compiled. Only a
  proposal's one-time code has a proposal, so `(this proposal)` is an error in a
  definition: "A definition has no proposal. Use (this rule) instead." Unlike `(the
  proposal being enacted)`, `(this proposal)` doesn't depend on the code that's running.
  Rules pass `(this rule)` or `(this proposal)` along as the source of a change, like
  (give $author 3 points "for $prop" (this rule)).
- `(deny $reason)`: Refuse something that someone tried to do, like (deny "You've
  already voted."). A denial fails like `(fail $msg)`, and the person sees the reason. A
  failure from `(fail $msg)` or a bug in the rules goes in the server's log with the code
  around it. A denial goes in the log with only the reason, because a denial is part of
  playing the game. Code that catches a failure with `(try $action if it fails with $msg
  $fallback)` gets only the failure's message as $msg, like "You've already voted.". An
  error from going over a limit can't be caught.
- `when $person says (...action...): ...`: Define (...action...), and let people use it.
  In a person's code, the action sends a request to the game, and returns the body's
  result for that request. In the rules' code, the action does nothing. The body is the
  handler for the request. An argument that's a block, like $code in (when $person says (propose:
  $code): ...), is code. People pass a block or other code, and $code is the code's text.

## The stdlib

The stdlib in lib/kernel/actions.lua has general-purpose actions for text, lists and lengths of time. Nothing in
the stdlib is about the game. The stdlib gives the rules these actions so the rules don't
have to define them. The rules' limits count the stdlib's instructions, and the kernel
doesn't check the stdlib's actions. Nomsu's core library has more actions, like
`(set of $list)`, `(keys in $table)`, `($list sorted)` and `($list is empty)`.

- `($text with whitespace trimmed)`: Text without whitespace at the start or the end.
- `($text indented)`: Text with four spaces at the start of each line.
- `(the first nonblank line of $text)`: The first line that isn't blank, trimmed, or nil.
- `(the number of codepoints in $text)`: The number of Unicode codepoints in some text,
  like 1 for "🐱" and 2 for "👍🏽". Each byte that isn't part of valid UTF-8 counts as one
  codepoint.
- `($text cut short to $most bytes)`: Text cut short after the last word that fits. A
  text with no word that fits is cut between two UTF-8 codepoints. Text that fits isn't
  changed.
- `(the summary of the code $code in $most codepoints)`: A short summary of some Nomsu
  code, like "when $p says (foo)…". The summary is the code's first line that isn't
  blank, without a comment's "#", and with "…" in place of a block. A long summary is cut
  short at a space outside parentheses and quotes. A person counts as "@" and the
  person's name. Rule titles use the same summary.
- `($items joined in a phrase with $conjunction)`: Items as a phrase, like "a, b and c"
  or "a or b".
- `($n seconds)`, `($n minutes)`, `($n hours)`, `($n days)`: Lengths of time in seconds,
  like `(the time of $handle)`. The singular forms, like `($n day)`, are the same.
- `(how long $seconds is)`: A length of time as text, like "2 hours, 3 minutes". The time
  is rounded up to whole seconds.

## Views

Panels, menus, feeds and replies show views. A view is code that adds widgets in
order. These are the widgets:

- `(show $text)`, `(show heading $text)`, `(show code $code)`: Some text, a heading, or
  some Nomsu code. The text can have references, *bold*, and the rest of chat's
  formatting.
- `(show rule $number)`: A rule, by its number. The page shows the code of the rule's
  latest version.
- `(show changes $code)`: Some code, like a proposal, shown as the changes that the code
  would make to the rules if the code were enacted now. Each statement that changes a rule
  shows the rule's old code. Each statement that replaces definitions in other rules shows
  those rules' code. The rest of the code shows as new. The page marks the statements that
  only run once (see "Rules are statements" below).
- `show details $summary: ...`: A collapsed section, like (show details "What it would do":
  show "..."). The view shows the summary, and the section's widgets show when someone
  opens it. A reply's text has only the summary.
- `(show header $cell ...)`, `(show row $cell ...)`: A row of a table, with headings or
  with cells (as text). Consecutive rows form one table, and a header starts a new table.
- `(show bar $label at $count of $total)`: A bar that fills `$count` parts of `$total`,
  like (show bar "Approve" at 2 of 4). Neither number can be negative. The page shows
  the label, the bar, and the count, and the bar is full when `$count` reaches `$total`.
  Consecutive bars form one group. A reply's text has each bar as "label: count of
  total".
- `(show bar $label at $count of $total as $meaning)`: A bar with a meaning, like (show
  bar "Yes" at 2 of 4 as "yes"). The theme colors a bar by its meaning. The default theme
  colors "yes" green and "no" red.
- `button $label: ...`: A button that runs its body as if the person who clicks it typed
  the body. The body is calls of actions that players can say. The kernel works out each
  argument as the view is shown, and writes it as a literal. For example, (vote yes on
  (Proposal $id)) becomes (vote yes on (Proposal 15)). A call of a clickable
  action stays a call. Consecutive buttons form one bar.
- `button $label styled $style: ...`: A button with a style, like (button "Block" styled
  "quiet": block $who). A style is a name of at most 20 lowercase letters, digits and
  hyphens. It starts with a letter. The page adds the class "style-" and the name to the
  button. The default theme styles "danger" in red for buttons that are hard to undo. The
  default theme styles "quiet" as a plain button for buttons that matter less than the
  others nearby. A theme can style any other name.
- `(button $label opens the proposal editor)`, `(button $label opens the proposal editor
  with $draft)`: A button that opens the proposal editor. In the proposal editor, the
  person writes, checks and publishes a proposal. The draft format is {.title, .description, .code}, and each field
  is text or nil. A button with a draft puts the draft in the editor, like a button that
  proposes a revision of a proposal.
- `(disabled button $label)`, `(disabled button $label because $reason)`: A button that
  can't be clicked. The button shows the reason when someone hovers over it.
- `text input $label placeholder $hint: ...`: A text box with a button, like (text input
  "Reply" placeholder "Write a reply": say (the typed text)). The label is the button's
  text, and it can be a symbol like "➤". The placeholder is the hint in the empty box, and
  it's also the box's name for screen readers. The body is like a button's
  body. When the person clicks the button, the page puts the typed text in place of `(the
  typed text)`, as a text literal, and runs the code.
- `text input $label styled $style placeholder $hint: ...`: A text input with a style, like
  (text input "Ban" styled "danger" placeholder "Reason": ban $who because (the typed text)).
  The style is like a button's style. The page adds the class to the input's form and to the
  input's button. The default theme keeps a text input styled "reply" at the bottom of the
  page while the page scrolls, like the box of a chat.
- `show tab $label: ...`: A tab with its own widgets. Consecutive tabs form one bar, and
  the page shows one tab at a time.
- `show stack: ...`: Widgets side by side.
- `show list: ...`: A list whose items are the widgets in its body. The page shows the last
  20 items, with a button that shows earlier ones.
- `show message $message from $sender at $time: ...`: A message, like a reply under
  a post. The page shows the sender's picture and name, and the time. Clicking the time
  opens the message's menu. The sender is nil for a message from the game. The body's
  widgets are the message's content, like its text and its reactions. The page joins
  consecutive messages from one sender.
- `(show link $text to the page of $reference)`: A link to a reference's page, like (show
  link "Alice's messages" to the page of (Person "guest:alice")). The page shows the
  references in the link's text as plain text.
- `(redirect to the page of $reference)`: Make the page go to a reference's page, like
  (redirect to the page of (Post 4)). The redirect works only in a section of a page. The
  popup of a menu ignores the redirect. A redirect to the page that's showing does nothing.
- `(show presence of $person)`: A dot that shows whether a person is online. The page
  keeps the dot up to date, so a view never has to be worked out again only because
  someone came or went.

The page doesn't show a view that adds no widgets. Actions that a view calls can add
widgets, so views can share widgets. Code outside a view can't add widgets.

## What rules define

Rules can redefine the kernel's actions and the stdlib's actions. Rules can't redefine
the kernel's internals, like `(kernel fire $stub $...)`, Nomsu's own actions, like
`(fail $msg)` and `(set of $list)`, or Lua's functions. Compiled macros call some of those
by another name, like `(at $source fail $msg)` for `(fail $msg)`. The call graph only sees
the macro, so a change to one of them would be unseen. Nomsu's `(say)` is gone, since it
writes to the server's output.

- `panel $name for $viewer: ...`: Define a panel. Everyone who has come to the game sees
  the panel. The panel is a view, and the game works it out for each viewer. A new panel
  with an existing panel's name replaces the old one, in its place. The game works out a
  panel again only after a new rule or a new event of a kind that the panel read. The rules
  can't read a clock, so a panel shows a time as a `(Timestamp $time)`. The page keeps the
  timestamp up to date.
- `(remove panel $name)`: Stop showing a panel.
- `feed $name for $viewer: ...`: Define a feed, a list of items for one viewer. The body
  returns a list of at most 200 tables, best first. Each table has a `.post`, a reference
  of a clickable action, like (Post 3). The rules decide the table's other fields. The
  page knows `.author` (a person), `.body` (text), `.reactions` (a list like the list
  of `(the reactions $viewer sees on $target)`), `.proposal` (a reference) and `.status`
  (text, which the page shows beside the proposal), and it ignores other fields. The page
  shows each feed as a tab, in the order that the rules first defined the feeds, and the
  first feed is the default. A new feed with an existing feed's name replaces the old one,
  in its place. The game works out a feed like a panel, so nothing that the feed does
  lasts, and the game works out a feed again only after a new rule or a new event of a
  kind that the feed read. So a feed that reads reaction events runs again on every
  reaction. A feed that reads only post and ranking events doesn't. The page fills in each
  item's reply count from the post's replies.
- `(remove feed $name)`: Stop showing a feed.
- `($call is clickable)`: Make calls of an action clickable, like (Proposal $n). The page
  shows a call of the action with literal arguments, like (Proposal 15), as a pill
  wherever text contains the call. Clicking the pill opens the call's menu. Unless
  something defines the action, a call of the action returns the call's text, like
  "(Proposal 15)". So a request has the text, and the rules look up the text (see
  `($text as a reference to $name)`). People, messages, timestamps, rules and
  the times of events, like (Event 12), are clickable.
- `menu $name on $call for $viewer: ...`: Make a call clickable, and define a section of
  its menu. Like a panel, the section is a view for one person. The section also gets the
  call's arguments. For a person reference, the argument is the person. Each section has a
  name. A new section with the name of an existing section for
  the same action replaces the old one, in its place.
- `(stop showing $name on $call)`: Stop showing a section of a call's menu, like (stop
  showing "Vote" on (Proposal $n)).
- `page $name on $call for $viewer: ...`: Make a call clickable, and define a section of
  its page. The page is the call's own place on the site, like a post with its replies or
  a person with the direct messages. The page shows the call's menu and then the page's
  sections. A popup of the menu doesn't show the page's sections. A page's section is like
  a section of a menu in every other way.
- `(stop showing page $name on $call)`: Stop showing a section of a call's page, like (stop
  showing page "Replies" on (Post $id)).
- `($event is an event with checks: ...)`: Define ($event), like ($player voted $vote),
  with the checks that the kernel runs each time before the event happens. The checks are
  a block whose variables are the event's own variables. A check stops the event by
  failing, like with `(deny $reason)` or `($subject lacks $reason)`. The call graph counts
  the checks' calls as the event's calls. Checks don't run while the rules run again.
  `($event is an event)` and `($event is an event called (Name $n))` define an event
  without checks. Defining the event again replaces its checks, and keeps its listeners
  and the times it happened. An event has at most 6 arguments, and each argument is at
  most 64 KB, as text or as a table (see storage/events.lua). The game keeps a long argument once,
  by its hash, however many events have it.
- Making an event happen returns the handle of the time it happened. A handle is a
  reference, like "(Event 12)". The number is the event's sequence number among all
  events. A handle grants nothing. The handle's event can be trusted, because the checks
  ran when the event happened.
- `($event is an event called (Name $n) with checks: ...)`: Define an event whose times
  have their own numbers, from 1. Each time's handle is the name with its number, like
  "(Proposal 7)". The name is clickable. An event keeps the name that it was first defined with. The definition
  event has to be called (Rule $n), so its handles number the rules. No other event can
  be called (Rule $n), (Person $n), (Timestamp $n), (Event $n) or (Timer $n).
- `(Event $n)`: The handle of the time that an event without a name happened, by the
  event's sequence number, like "(Event 12)".
- The kernel defines its own events. Only the kernel defines (proposal $prop was
  enacted), ($timer went off at $time), ($person set their profile to $profile) and the
  event that schedules a timer, since only the kernel records them. The rules can't make
  those events happen either. The kernel also defines ($definer defined the $kind $name
  as $code), called (Rule $n), and ($timer was cancelled). The rules register the checks
  of these two events by defining them again with checks, like (($timer was cancelled)
  is an event with checks: require majority approval). The event keeps the kernel's name.
- `protect the definitions listed by $call`: Register the hook that lists the protected
  definitions, like (protect the definitions listed by (the protected definitions)). The
  kernel calls the hook's action by its stub. The action has no arguments and gives a list
  of definitions, like {(the definition of action (decide $prop))}. The kernel protects
  the listed definitions and everything that they call. The statement is a rule, with the
  key "hook: protection", and the hook calls its action in the call graph. Without the
  hook, nothing is protected.
- `(the definition of action $call)`, `(the definition of event $call)`, `(the definition
  of the handler for $call)`, `(the definition of the listener doing $call after $event)`,
  `(the definition of the protection hook)`: The key of a definition, like "action:
  decide". A name in these isn't a call in the call graph.
- `(the $kind $name is protected)`: Whether a definition is protected. An action and an
  event with the same name are one definition.
- `titles are recorded by $call`: Register the event that titles things, like (titles are
  recorded by ($thing was titled $title)). The event has 2 arguments: a reference's text
  and the title. A reference's title is the title in the event's latest time with the
  reference, if the title is text of at most 1024 bytes. The game sends the page each
  title that an entry gives. The statement is a rule, with the key "hook: titles". Without
  the hook, only rules have titles, like (Rule 6).
- `($subject lacks $reason)`: Stop an event because a subject, like a person, doesn't
  have something yet, like `$moderator lacks "moderator powers"`. A lack is a denial (see
  `(deny $reason)`). The message is "You lack $reason." for the person whose request the
  game is handling, and "$subject lacks $reason." for anyone else. The reason is a noun
  phrase that people read. In the dry run of a proposal, a lack whose subject is the
  proposal is recorded in the report, and the code goes on. A lack for another subject
  fails the dry run as usual. In code that a listener runs, a lack for a proposal counts
  only if every listener whose action is running is protected. The kernel looks up
  each one's key, like "after ($1 voted $2 on $3): decide $3", among the protected
  definitions. Otherwise the lack is an error: "Only a protected listener can say that a
  proposal lacks something."
- `(the person who is saying $pattern)`, `($person is saying $pattern)`: The person who
  sent the request that the game is handling, if the request matches the pattern, like
  (vote yes on $prop). The result is nil otherwise, and the second action is then false.
  The pattern's stub has to equal the request's type. `(?)` matches any argument. Any
  other argument has to equal the request's argument, and a code argument, like $code in
  (propose: $code), is compared as text. Nobody is saying anything in an action after an
  event, in a timer, or while a proposal is being enacted.
- `(after $event do $action)`, `(after {$event, ...} do $action)`: Do an action after an
  event, or after each event in a list, like (after ($person voted $vote on $prop) do
  (check the outcome of $prop)). Each of the action's arguments has to be one of the
  event's variables. The action can't be a compile rule, like (if ...). To do several
  things after an event, define an action that does them. Rules define the action like
  any other action, so a rule can redefine the action to change what happens. The actions
  run in the order they were first added. If an action fails, the game tells the person
  who sent the request, and the rest of the request still happens.
- An event's listener is the action and the positions of the event's arguments that the
  action gets. So (after ($a bribed $b) do (arrest $a)) and (after ($a bribed $b) do
  (arrest $b)) are two listeners. Doing the same action with the same arguments after the
  same event again changes nothing. The variables' names don't matter.
- Each of the event's arguments in `after` is a different variable. A listener is plain
  data, and the kernel calls the action by its stub when the event happens. To do
  something only for some arguments, the action checks its arguments.
- Nobody is saying anything while the action runs. If the action fails, the action's work
  is undone, and the event still happens.
- `(stop doing $action after $event)`, `(stop doing $action after {$event, ...})`: Stop
  doing an action after an event, or after each event in a list.
- `(the last time $event)`: The handle of the last time that an event happened, or nil
  if the event hasn't happened. The query also sets the captured variables.
- `(the last time $event since $other)`: The same, counting only the times after the last
  time of $other. $other can be a list of events, like {($p resigned), ($p was removed)}.
  If $other never happened, every time counts.
- `for $handle in times $event: ...`, `for $handle in times $event newest first: ...`:
  Run the body for each time an event has happened, with the time's handle and the
  captured variables. The first goes in chronological order, and `newest first` goes in
  reverse chronological order. Both include the event that's happening now, if there is
  one.
- `($reference is the event $event)`: Whether a reference is the handle of a time of the
  event, with arguments that match. The query also sets the captured variables. The
  reference is code that runs, so the call graph counts its calls.
- `($event happened)`, `($event never happened)`: Whether an event has happened, like
  `((proposal $prop was enacted) never happened)`.
- `(the time of $handle)`: When a time happened, in seconds since 1970. An event has the
  time of the entry that the game was handling. While a timer goes off, the events that
  the timer's action makes happen have the timer's due time.
- `(the current time)`: The time that an event would have if it happened now, in seconds
  since 1970. The time comes from the entry that the game is handling, so a replay gives
  the same time. A view can't read the current time, so a view never has to be worked
  out again only because time passed.
- `(the number of times $event)`, `(the number of times $event since $other)`: Count the
  times an event has happened. The second counts only the times since the last time of
  $other, like the since form of `(the last time $event)`.
- The event in a query is a pattern, like ($person made proposal ?$prop). In a pattern,
  (?) matches any argument, and ?$var captures an argument in $var. $var is nil if
  nothing matches. Every other argument, like $person or 0, has to equal the event's
  argument. Captured arguments are copies of the event's arguments, so changing a
  captured argument doesn't change the past.
- `($action is true from $start until $end)`: Define an action that's true from one
  event until another, like `($message is hidden) is true from ($message was hidden by
  (?)) until ($message was shown again)`. The action is
  `((the last time $start since $end) != (nil))`. $end can be a list of events. The
  events can only use the action's variables, and any other variable is a compile error.
- `(handle $event)`: Run the handler for $event.request, with $event.person and the
  request's arguments. Rules can redefine `(handle $event)` to change how every request is
  handled. The kernel's `handle` only handles the request that the game is handling, which
  is $event. The kernel keeps its own copy of the request and the person who sent it. So
  a rule can't make up a request, like one from someone else, even by changing $event.

## Rules are statements

Each definition is a rule. A rule is a definition event, ($definer defined the $kind $name
as $code), called (Rule $n), so the rules are numbered by their events (see "Definition
events" below). A rule's code includes the comment just before the statement, unless a
blank line comes between them. A comment on its own isn't a rule, and neither is a
statement that only does something, like `give (Person "guest:alice") 1 points`. That
statement runs once, as the code is enacted. The starting files in rules/*.nom run in
the order that rules/ORDER lists them, and their definitions are the first rules.

A definition of something that's already defined is a new rule, and the page shows the
older rules as its earlier versions. A removal, like `remove panel "Scoreboard"`, is a
rule that repeals the definition. A rule is in force while it's the latest definition of
its kind and name, unless it's a removal.

The game starts again by running the code of each definition event, in order. So each
definition's code compiles with the macros of its time, and the game defines the same
things after a restart. Code that ran once doesn't run again. A revert forgets the
definition events of the entries that it undoes, so it forgets their rules.

### Definition events

The kernel defines ($definer defined the $kind $name as $code), called (Rule $n), and the
rules register its checks. The kernel records it before each statement that adds, changes
or removes a definition, and only the kernel can make it happen. `$definer` is the
proposal being enacted, or nil for the starting rules. `$code` is the statement's code
with the comment before it, or nil for a removal. The kinds and names come from the
statement's syntax:

| Statement | `$kind` | `$name` |
|---|---|---|
| `(foo $x baz) means …`, `compiles to`, `parses as`, and state predicates | "action" | The stub, like "foo 1 baz" |
| `… is an event with checks: …` | "event" | The stub |
| `when $p says (…): …` | "handler" | The request type's stub |
| `after (…) do (…)`, `stop doing (…) after (…)` | "listener" | The event's pattern and the action's call, like "after ($1 voted $2 on $3): decide $3" |
| `panel $name for $viewer: …`, `remove panel $name` | "panel" | The panel's name |
| `feed $name for $viewer: …`, `remove feed $name` | "feed" | The feed's name |
| `menu $name on (…) for $viewer: …`, `stop showing $name on (…)` | "menu" | The clickable stub and the name, like "Reply: Reply" |
| `page $name on (…) for $viewer: …`, `stop showing page $name on (…)` | "page" | The clickable stub and the name, like "Post: Replies" |
| `(…) is clickable` | "clickable" | The stub |
| `protect the definitions listed by (…)` | "hook" | "protection" |
| `titles are recorded by (…)` | "hook" | "titles" |

- A statement can define only one thing. Variants of one action, like
  `(give $n {points, point})`, are one thing, with an event for each variant.
- The kernel runs the statement after the event, and then checks that the statement
  changed only what its syntax showed. A difference is an error: "This statement defined
  something that its syntax didn't show." So a definition inside a top-level `if` or a
  loop is refused.
- The kernel records the starting rules' events without their checks, when a new game
  starts. It doesn't record the events while the rules run again.

## The call graph

The kernel doesn't decide who can do what. The rules decide, with events' checks and
these primitives. AUTHORITY.md describes how the starting rules use them (see
rules/approval.nom and rules/protection.nom).

- `(the calls in rule $rule)`, `(the calls in code $code)`: The call graph. The first is
  the actions that a rule's own code calls, as a sorted list of stubs. The second is the
  calls of each definition in some code, by the definition's stub, with the code's own
  calls under "".
- The protected definitions are the listed ones and everything that they reach, directly
  or not. A key is like "action: decide" or "handler: vote yes on" (see "Definition
  events"). A call of a stub reaches the action or the event that defines the stub now,
  and a listener calls its action. An event's checks are the event's calls. The pattern
  in a query, like `(the last time ($p voted (?)))`, isn't a call, and a call of a helper
  that a definition defines locally isn't a call of the global action.
- `(the action pattern for $stub)`: An action as people write it, like "censor $message
  $why".
- `(action: $call)`, `(actions: $calls)`: The stub of an action, like "censor" for
  `(action: censor $message $why)`, or a list of stubs, like {"vote yes on", "vote no
  on"} for `(actions: vote yes on $prop, vote no on $prop)`.
