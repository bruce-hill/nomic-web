# Plan: game-defined pages, private events and redaction

The game may grow into an online social network. A network needs a design that keeps the
kernel small, lets players rewrite what they see, protects private data, and removes
illegal content. This plan describes that design and the phases that build it. The legal
items are an engineering checklist and not legal advice. A lawyer should confirm them
before launch.

The kernel gives capabilities, and the rules decide everything that people see. Every kind
of data is an event, and some events are private. A player can prove a private event to
another player. The operator can scrub text from the whole record. Nobody holds power
outside the rules, except the operator's power to redact and the operator's limits on
size and storage.

Each phase ships on its own, and `make test` passes after each phase. Commit each phase on
main. Existing games don't have to keep working. The order puts the cheap and urgent
phases first, then a go/no-go test of the costs, and then the large changes.

## The design

### Principles

- No Lua file names a rule's action or event. The kernel's source code knows only the
  events that the kernel records itself: definitions, enactments, profiles and timers.
  Rules give the kernel names through registrations, like a listener, a handler, a timer
  or a panel. The kernel stores those names as data.
- The rules define messages, threads, reactions, hiding, notifications, direct messages,
  blocks and mutes. They are ordinary events, and the kernel has no concept of them.
- Accounts and authentication stay in the kernel. A viewer has to exist before any page
  can render.

### The kernel's contract with the rules

These are the places where the Lua code names a rule's event or action today. Each one
has a replacement.

- **Proposals.** The kernel reads a proposal's author and code from the rules' proposal
  event. Instead, the rules pass the code and a handle to the kernel, as in `(enact
  $code as $proposal)` and `(try enacting $code as $proposal)`. The kernel records its
  own enactment event with the handle. The kernel never reads the rules' proposal event.
- **Definitions.** The kernel defines the event `($definer defined the $kind $name as
  $code)`, called (Rule $n). The kernel has to record the starting rules' definitions
  before any rule runs. The rules register checks for the event, and the checks decide
  what each change needs.
- **Protection.** The rules register the predicate that says whether a definition is
  protected. The kernel doesn't look up an action by its name.
- **Timers.** The kernel defines the event that cancels a timer, like the events that
  schedule a timer and that say a timer went off. The rules register the checks.
- **Table talk.** The kernel doesn't know the request `(say $message)`. A composer is a
  rule-defined widget that sends a request that the rules chose.
- **Messages, reactions, hiding, notifications, direct messages and evidence.** Phases 6,
  7 and 8 remove all of these from the kernel.

The rules register the checks of a kernel event by defining the event again with checks,
like `(($timer was cancelled) is an event with checks: ...)`. The event keeps the kernel's
name. Phase 4 chose this syntax, since the call graph and the protection list already
understand it. A hook, like the list of protected definitions, is a statement of its own, like
`protect the definitions listed by (the protected definitions)`, with the key "hook: protection".

### Pages

- A page is `render(history, viewer, view)`. The `view` is an address, like `(Post 7)`,
  `(Person "alice")` or "Top". The kernel binds `viewer`, so a rule can't render for
  someone else.
- The rules define each page with a registered function that returns a tree of widgets.
  Larger components, like a message or a composer, are small rule functions that players
  can redefine.
- The widget vocabulary is generic. It has stacks, text with clickable references,
  buttons, text inputs, tabs, details, paged lists, timestamps and presence pips. The
  vocabulary has no HTML and no images. Text is always text.
- Phase 5 designed the vocabulary against the hardest rule-defined page: a long thread
  with a composer.
- The page subscribes to the views that it shows. The kernel notes what each view reads.
  A read records the event's stub and the arguments that the query fixes, so a new
  message in one thread doesn't work out the views of other threads again. After each
  entry, the kernel works out again only the views whose reads changed. A query that
  scans, like the posts of everyone that a person follows, fixes no argument. A view with
  such a query depends on the whole stub, and so does a public feed.
- The page matches widgets by key, so scroll position, drafts and focus survive. A paged
  list sends "append" and "prepend" instead of the whole list.
- A rule can rank a public feed once. Each viewer's page then filters the ranking, like
  omitting posts from muted players, without working the ranking out again.
- Rendering doesn't depend on time or presence. A timestamp widget holds a time, and the
  page formats it and keeps it up to date. A presence widget holds a player, and the page
  shows whether the player is online. The server sends presence only for the players in
  the viewer's rendered widgets, so a rule decides who can see whose status.
- A handler's reply, like the answer to `propose:` or `vote yes on`, is a view that the
  page shows in the terminal. Requests aren't pages.
- A rule owns the buttons, so a label can lie about what the button does. The page shows
  the request that a button will send, and the rules viewer is never rule-defined. A
  dialog on every click would make the pages unpleasant. Phase 5 decided that the page
  shows the request on hover, as the button's title. The page already did this.

### Private events

- A private event has a scope, which is the one player who can read it. It is in the same
  log as the public events, with an indexed scope column. A public event has no scope.
- A private message is one copy for each person. When Bob sends Alice a message, the
  request writes Bob's copy in Bob's scope, and it delivers the message to Alice. Each copy
  has one owner, and only the owner can attest the copy. A query for one player is a
  range scan on the scope column, however many conversations the player has.
- Rendering for a player reads the public events and the private events in the player's
  scope. The checks of a private event read the public events and the events in the
  author's scope. A listener on a private event reads the event's arguments, and it writes
  only events in the event's scope.
- A delivery is how an event reaches another player's scope. `(deliver $event to $player)`
  records a delivery event, and the kernel runs the rules' delivery handler in the
  recipient's scope. The handler reads the public events, the recipient's scope and the
  delivered event's arguments. It writes only events in the recipient's scope. The handler
  is the game's shared rule code, and the recipient doesn't write it.
  - The rules decide what the handler records. It can record the event, record it with a
    flag, or drop it. The starting rules record every message and leave blocks to the
    page. A dropped message can't be attested later.
  - A delivery runs after the request. The sender's reply never depends on the outcome, so
    a block or a full scope can't show in the reply. A failed handler is silent.
  - The kernel caps the deliveries of each request and of each sender, so a send to a large
    group can't multiply without limit. A delivered event counts against the sender's byte
    quota.
  - Deliveries are events, so a replay runs the same handlers in the same order.
- Other options, in case copies fail the cost tests or group scopes arrive:
  - One shared event with a list of readers. A list column can't be indexed by member, so
    reads need a membership table and a join. Writes cost one event.
  - One shared event with the id of an immutable reader set. Reads of one conversation
    are indexed, but "everything private for me" needs a membership join. Writes cost one
    event, so this is the route for large groups.
- Nothing else reads a private event. The checks of a public event, timers and the
  kernel's own code read public events only. So no public event depends on a private
  event.
- The storage layer enforces this. Every query of `EventLog` takes the list of players
  whose private events it may read, and it has no default. An empty list means public
  events only. A test runs each query with a private event in the log, and it checks that
  a public query never returns the event.
- A block is a private event of the blocker. When Bob sends Alice a message, Alice's page
  omits the message, and Bob can't tell. Rules never drop a message because of a block.
- Private events have their own numbering if they need one. A public handle never has a
  gap that private events caused.
- Tools that read the database directly, like the drafting helper, select only the rows
  without a scope.

### Attestations

- `(an attestation of $event)` gives plain data, {.body, .signature}, for any event that a
  view's viewer can read, public or private. Only a view can attest, so a request's
  handler never reads a private event. A view puts the attestation in a button's code. The
  body is {.stub, .args, .attested_by, .time}, with the event's time and no event number.
  The signature is an HMAC of the body, with a key that comes from the game's `secret`
  fact.
- `(attested event of $attestation)` checks the signature. It returns the body's fields
  and the event as code. It fails if the signature is wrong. Any code can check an
  attestation. Rule code can't use an attested event without checking it.
- An attestation is data, so it can be an argument of any request or event. A player
  divulges a private event by sending the attestation, like in a report to the
  moderators. An attestation that someone pastes into a public post reveals only the text
  that the person who attested it could have pasted anyway.
- Redaction scrubs text inside an attestation like inside any table, and it adds
  `.redacted = (yes)`. The signature then fails, and `(attested event of ...)` says that
  the text was removed.
- The HMAC is for the game. The operator and anything that can read the database can forge
  a proof, and the documents say so.

### Redaction

- Redaction is a command on the server's host. It isn't a game role, and no rule can call
  it.
- The command finds text three ways. It takes an entry number and a field, so the
  operator never has to see the content. It takes the hash of a whole text value, and it
  replaces every identical value. It also takes an exact string. The replacement is a
  placeholder, like `[removed]`.
- Stage 1 removes the text at once, and it needs no replay. The command replaces the text
  in every journal entry, as data and not as serialized text, in the events, in `texts`
  and in the direct messages. It then runs `secure_delete`, a truncating checkpoint of
  the write-ahead log and `VACUUM`, so the bytes leave the file.
- Stage 2 repairs the derived data. The command forgets the events, purges `texts`, and
  replays the redacted journal. The entry numbers, the sequence numbers and the ordinals
  stay the same, so handles don't shift. The command compares the shape of the events
  before and after, and it lists the differences.
- If a definition fails to load after stage 1, the illegal text is already gone. The
  rules viewer shows the problem, and the operator can run stage 2 again with the whole
  statement replaced by a comment. A placeholder is visible, so players can see that
  something was removed.
- A blocklist holds the hashes of removed values. The kernel refuses a new text argument
  with a hash on the list. This stops only an identical re-post, but it is cheap.
- The operator's log is outside the event log, in a file that only the operator can read.
  It records the time, the entry numbers and a hash of the removed text. It doesn't keep
  the text. Players and game code can't read it.
- Preserving and reporting evidence is a legal procedure. The command can export the
  evidence to a path that the operator chooses before it removes the text.
- Backups need the same scrub, or a short retention.
- The operator also sets a daily byte quota for each account. The kernel enforces it, so a
  mistake in a rule can't fill the database. Redaction doesn't free the rows, since the
  events are never pruned.

### The fixed shell

- Some of the page isn't defined by the rules: login, the rules viewer, the list of
  actions that players can say, and a terminal. The terminal sends requests, like
  `propose:` and `vote yes on`, and shows their replies.
- The proposal editor is part of the shell too. It holds the code editor with its
  highlighting and completions, the drafts that the browser keeps, and the button that
  asks the drafting helper for code. The game knows nothing about the helper, so the
  editor can't be a rule-defined view. The parts that matter to the rules are already the
  rules': the editor checks code with the rules' `check proposal:` and shows the rules'
  reply as the dry-run report, and it publishes with the rules' `start a post …
  proposing:` request.
- A dry run also renders the main views for a sample viewer, and it reports the failure
  if rendering fails.

### The cost budget

- A new message should work out the open threads again in under 50 milliseconds for each
  viewer, and it shouldn't touch views that didn't read the thread. Phase 3 sets the
  final numbers from measurements.
- Replaying the history has a budget too. Everything is an event, and every code version
  change replays the whole history, so the replay time grows with the history. Phase 3
  measures it, and it decides whether the game needs a checkpoint of the derived data.

## Status

- Phase 1 is done. Later simplifications removed the separate appeal events (a person
  appeals by flagging the hide or the ban), notification mutes, the separate ban from
  direct messages, and proposing in an existing post.
- Phase 2 is done. The quota counts the bytes of each person's requests.
- Phase 3 is done, with the results in its section. The budget for each viewer holds, but
  the starting rules fail at 100 players.
- Phase 4 is done, except for table talk. A composer needs the widgets of phase 5, so
  phase 6 removes the table-talk request.
- Phase 5 is done: the keyed reconciler with its Node tests, panels and menus that
  keep their unchanged widgets, the render check in the dry run, the decision about a
  button's request, and the widgets for text inputs, tabs, stacks, paged lists and
  presence. Menus already are the subscribed views. The notifications are a panel that
  the rules define, and the kernel's notification code, the bell and its dialog are gone.
  A paged list pages on the page, not on the server, and presence uses the list of who's
  online that the server already sends. The proposal editor stays in the shell (see "The
  fixed shell"), so there's no code input.
- Phase 8 is done: `(an attestation of $event)`, `(attested event of $attestation)`, the
  redaction of blobs, and reports of direct messages as private events of the moderators
  with attestations. The kernel's evidence code is gone. Decision: only a view attests.
  The reporter's menu on a message puts the attestation in the report's code, so the
  report's handler reads the message only from the attestation that the request sends.
- Phase 6 is done. A post's page is the post's rule-defined menu, which ends with the
  thread's messages and a box to reply. The kernel and the game no longer read messages,
  reactions or hiding, and table talk, (the thread of the request), messages that are
  views and the list of threads are gone. The terminal only runs code.
- Phase 7 is done. Private events are in the events table with a scope column, and every
  query reads the public events and its reader's private events. Each person's private
  events have their own numbers, like (Private "guest:alice" 3). Deliveries run the
  rules' hook in the recipient's scope after the request. The kernel doesn't record an
  event for a delivery, since a replay runs the same request and the same deliveries
  again. Direct messages, blocks, read markers and reports are the rules' private events,
  and the kernel's tables of direct messages are gone. A person's page has the direct
  messages with the person. Decision: a person's removal of their own copy of a message
  would only affect that copy, and the other copies stay, like email. The rules don't
  have a removal yet.

## Phases

### Phase 1: moderation rules

This phase changes only the starting rules, on the current design. A reply in phase 8
replaces the reports.

- A proposal with majority approval makes a person a moderator. A new game has no
  moderator until a proposal makes one.
- A moderator can ban a person from the game and unban them, with a reason that the
  person sees. A moderator can't ban another moderator.
- The checks for posting, proposing, voting and reacting deny a banned person. The rules
  that count players for approval still count banned people. Otherwise one moderator could
  pass any proposal by banning the voters.
- A person can report any post or message, and can make at most 5 reports an hour.
  Moderators see a queue of open reports and close each with a decision.
- A person can appeal a hide or a ban. A moderator other than the one who acted decides
  the appeal.
- Every moderator action is an event, and every player can read the list of actions.

### Phase 2: redaction

This phase is independent of the rest, and it removes a legal exposure. Phases 7 and 8
extend the command for the scope column and the attestations.

- Write the command with both stages, the three ways to find text, the blocklist and the
  operator's log.
- Turn on `secure_delete` for the database.
- Add the daily byte quota for each account.
- Test that redacting an entry, a rule's code and a long text leaves the same handles and
  removes the text from every table and from the file.
- Test that a failed stage 2 leaves no text and reports the problem.
- Add a new invariant to `INVARIANTS.md`: replaying a redacted journal gives the rebuilt
  data.

### Phase 3: the cost tests

This phase decides whether to go on. It builds throwaway code and changes no design.

- Write a rule that renders a thread of 200 messages with reactions and hiding for 100
  viewers. Measure the instructions and the time for one new message.
- Write a rule that renders a public feed for 100 viewers, with a ranking that the rule
  works out once and a filter for each viewer. A feed reads every post, so each new post
  works it out again. Measure one new post. This is the likelier failure.
- Add argument-level reads to the event log, and measure the difference.
- Measure the write cost of private copies at 2 readers, and the cost of a query for
  everything private to one player with 2,000 conversations. If the numbers fail the
  budget, use one of the other options in "Private events".
- Measure the time to replay 100,000 and 1,000,000 entries.
- Write the numbers in this plan. If the budget fails, change the design before phase 5.
  The options are a checkpoint of the derived data, shared public renders, and a smaller
  widget tree.

Results, measured on 2026-12-04 with throwaway scripts on one core:

- A panel that renders a thread of 200 messages, with reactions and hiding, costs 22
  milliseconds for each of 100 viewers after one new message. This is inside the budget.
- The "New" feed of 200 posts costs 22 milliseconds for each of 100 viewers after one new
  post. That is 2.2 seconds of the server's time for each post. The feed reads every post,
  so it runs again for every viewer. A ranking that the rule works out once would remove
  most of this cost.
- The starting rules failed at 100 players. Each message ran the reply notifications,
  which asked several queries about every player, and the message went over the
  instructions limit. The reply notifications now read the thread's messages and the
  proposal's votes instead, and 100 players work. Ranking the Top feed of 200 posts went
  over the limit too. The Top feed now sorts the 25 newest posts by their 👍 minus their
  👎, with no timer and no stored ranking.
- Argument-level reads are built. A query that needs an argument to equal a value notes
  that argument, so a new message in one thread doesn't work out the views of other
  threads. A query of a handle's event notes nothing, since the event never changes.
- Private copies in one log with an indexed scope column are cheap. Writing a message as
  2 copies costs 8 microseconds. With 1,000,000 events, the newest 50 private events of a
  player with 2,000 conversations cost 0.03 milliseconds. A query for one conversation
  costs 0.02 milliseconds with an index on the stub, the first argument and the scope, but
  31 milliseconds without it. So every argument index needs the scope too.
- Replay costs 0.33 milliseconds an entry at 2,000 entries and 0.45 at 10,000 entries.
  Extrapolated, 100,000 entries take about a minute, and 1,000,000 entries take 10 to 20
  minutes. A checkpoint of the derived data isn't needed yet, but it is before 1,000,000
  entries.
- Live entries got slower as the history grew: 6 milliseconds an entry over the first
  2,000 entries, and 22 over the first 10,000. Three things grew: the game worked out
  every thread's title after each entry, every post's title read every post, and the
  check for due timers scanned every event before the first alarm. After the fixes, an
  entry takes 5 milliseconds at 2,000 entries and 8.5 at 8,000. Listing the threads still
  grows with the posts.

### Phase 4: the kernel's contract

This phase changes the kernel and the starting rules, and it keeps the page as it is.

- Replace each item in "The kernel's contract with the rules", except the last one. The
  kernel defines the definition event and the timer's cancel event. The rules register the
  checks and the protection predicate.
- Enact and try proposals by `(enact $code as $proposal)`.
- Delete the stub constants from `lib/kernel`, and add a test that no file in `lib/` has
  a string that is a rule's stub.
- Update `KERNEL.md`, `AUTHORITY.md` and `rules/14-protection.nom`.

### Phase 5: the page protocol and the fixed shell

- Define the widget vocabulary against a long thread with a composer.
- Define the protocol for subscribing to views and for the updates. Check each tree's
  size.
- Write the reconciler in `static/js/lib`, which Node can load. Add a Node test runner to
  `make test`, and test the reconciler with fixtures of trees.
- Write the generic page renderer, with keys and paged lists.
- Build the fixed shell with the terminal.
- Move the notifications into rules as the first view. Delete `Kernel:notifications` and
  its page code. Keep the proposal editor in the shell.
- Add the render check to the dry run.
- Decide when the page shows a button's request, and build that display.

### Phase 6: messages, threads, reactions and hiding as rules

- Define threads and posts as rule-defined views with paged lists.
- Delete `reading.lua`'s message, reaction and hiding code, the `chat_shown` bookkeeping,
  and the SQL for threads. Move the message checks into the rules.
- Delete the table-talk request from `Game:submit`.
- Test each view for sample viewers in Lua, and compare the trees to saved fixtures.

### Phase 7: private events

- Add `(deliver $event to $player)` and the delivery handler's registration. Add the
  caps on deliveries, and count a delivered event against the sender's quota. Test that a
  sender's reply is the same when the handler drops the message.
- Decide what a person's removal of their own copy means for the other copies.
- Add the scope column and its index, with the owner in each `EventLog` query. Give
  private events their own numbering.
- Add the read contexts for rendering, checks and listeners. Test that no public event
  depends on a private event.
- Move direct messages, blocks and read markers into events. Delete
  `storage/direct_messages.lua` and its tables.
- Extend the redaction command for the scope column.
- Add `INVARIANTS.md` entries for the read contexts.
- Make the drafting helper select only the rows without a scope.

### Phase 8: attestations and reports

- Add `(an attestation of $event)` and `(attested event of $attestation)`.
- A report is a private message to the moderators that holds an attestation. It replaces
  the reports of phase 1.
- Extend the redaction command for the blobs.
- Delete `dm_reports` and the kernel's evidence code.

### Phase 9: documents and the login terms

- The login helper asks for acceptance of the terms of service and a minimum age of 13.
  Use a higher age where the law requires it.
- The terms of service and the content policy forbid harassment, illegal content and
  doxxing. The page links to both.
- The page shows a contact address for users and for authorities.
- The operator registers a designated agent for copyright notices. The documents describe
  the takedown and counter-notice process.
- The documents describe the operator's procedure for child sexual abuse material. The
  operator preserves the evidence and reports it to NCMEC (18 U.S.C. § 2258A) before the
  text is removed.
- The documents describe the privacy policy, and they say that the proofs of attestations
  rely on the operator.
- Update `README.md`, `KERNEL.md`, `AUTHORITY.md` and `INVARIANTS.md` in every phase.

## Launch gates

- Don't open the game beyond a closed group until phases 1, 2 and 9 are done.
- Don't open it to people in places with erasure and export laws until account deletion
  and data export exist. They are deferred, and the decision in phase 7 shapes them.

## Deferred

- Account deletion and data export. The redaction command is the only removal for now.
- Group scopes. Copies cost one write for each reader, so a large group would need
  immutable reader sets. A new member would get a new set, so the new member can't read
  old history and a replay gives the same result.
- Read markers add an event each time. Reduce them when they are a performance problem.
- Image widgets. They are a phishing, tracking and content risk.
- Signed exports that other people can check off the platform.
- The `--admin` rollback exists only for testing. Remove it when the tests no longer need
  it.
