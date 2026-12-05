# Invariants

The code and the tests cite these invariants by name. Code that breaks one is a bug.

Game code never yields, so the only concurrency is between the connections' coroutines.

- **replay**: Replaying the effective entries of `game.history` in a new sandbox gives the
  same data as the live game. A revert `{revert_to=N}` forgets the data after entry N and
  replays from there. The tests replay every game that they make (see tests/harness.lua).
- **redaction**: Replaying a redacted journal gives the rebuilt data. The redaction command
  replaces text in the journal, the events, `texts` and the direct messages, and the entry
  numbers, sequence numbers and ordinals stay the same (see lib/redaction.lua). No table
  and no file of the database keeps the removed text afterward.
- **atomic-entries**: The game adds an entry to the history and saves it in one
  transaction. If saving fails, the entry never happened.
- **connections**: Every person in `by_id` has a connection that is reading, and appears
  once in `user_order`.
- **player-sandbox**: A player's sandbox never sees or changes the game. It can only use
  Nomsu and the request-sending actions that `(when $player says ...)` rules define.
- **rolled-back-views**: Panels and menus can't change the game. The sandbox works them
  out in a transaction that it always rolls back.
- **view-reads**: What a panel, a menu or a title shows depends only on the rules, the
  viewer and the events. Each read of the events by stub goes through
  `EventLog:note_read`, with the argument that the query needs to equal a value, if any.
  So the sandbox works out a view again only after a new rule, a revert, or a new event
  of a kind that the view read, with the argument's value if the read had one. A view can't read the current time
  (see the time invariant), so a view never has to be worked out again only because time
  passed.
- **definitions-are-rules**: Each definition is a rule, and each rule is a definition
  event. Code that fails as it's enacted has done nothing, including its definition
  events.
- **sealed-dms**: Nothing about a direct message enters the history, the events table or a
  sandbox. That includes the message's text and time, the fact that two people talk,
  blocks, and a report's evidence. The kernel asks the rules about direct messages only
  in a transaction that's always rolled back, and the question names only people and
  reports. A replay and a revert leave direct messages as they are. Only the server's own
  tables hold them, and the drafting helper never reads them. A report is the one thing
  that the game learns: the reporter chooses to tell the game that they reported the
  sender (see kernel-events). The kernel shows a message's text only to the two people
  and to the people whom the rules allow to read a report's evidence.
- **read-contexts**: Every query of the events reads the public events and the private
  events of one reader, or only the public events (see `EventLog.reader` and
  `Kernel:in_scope`). A view reads its viewer's private events. A request's handler reads
  only public events, and its private events happen in the requester's scope. A private
  event's checks and listeners, and a delivery's hook, read and write only one person's
  scope, and they can't make a public event happen. A public event's checks and
  listeners, timers and the kernel's own code read only public events. So no public event
  depends on a private event. Private events have their own numbers, so public handles
  have no gaps that private events made.
- **table-order**: A loop over a table visits the positive whole number keys in order, and
  then the other keys in the order they were added.
- **time**: Rules can only tell the time from the history. An event's time is the time of
  the entry that was being handled, or a timer's due time while the timer runs (see the
  timers invariant). `(the current time)` is the time that an event would have now. An
  entry is never earlier than the entry before it.
- **definition-events**: Everything that's defined comes from a definition event, as a
  proposal is enacted or as the starting rules run. Code that a request or a panel runs
  can't define anything. A definition can't capture a local variable that holds data.
- **no-rule-variables**: Rules keep no data in variables. The game's data is events (see
  the events-table invariant), and a rule that leaves data in a variable isn't enacted. An
  event's arguments hold only strings, numbers, booleans, plain tables and people.
- **events-table**: The `events` table has one row for each time an event happened. The
  row is the only record of the event, and rules only get copies of it. `kernel_fire` adds
  the row in a savepoint of the sandbox's transaction, so a rollback removes it. Rules see
  only the events up to the sandbox's `event_count`, and see none while the rules run
  again.
- **timers**: Timers go off in the history. An alarm entry runs each due timer once, in
  order of due time, and records ($timer went off at $time). While a timer runs, its
  events have its due time. A timer goes off at most once.
- **proposals**: A proposal is an event, `($author proposed $code in $post)`, and its code is
  sealed. Nobody can propose or vote in someone else's name. The kernel enacts only
  proposals, and only once.
- **requests**: The game handles a request only while it's the one being handled, and only
  as from the person who sent it. Rules can't reach the handlers.
- **definition-record**: The kernel records `($definer defined the $kind $name as $code)`
  before each statement that defines something. A statement defines one thing, and only
  what its syntax shows.
- **event-checks**: The kernel runs an event's checks before every time the event happens,
  except while the rules run again. A failed check stops the event.
- **dry-run**: A proposal's dry run runs its code with the proposal being enacted, and
  then rolls everything back. The proposal's own lacks count as met. A lack for another
  subject fails the dry run. In a listener's code, a lack for a proposal counts only if
  every running listener is protected.
- **kernel-events**: Only the kernel records (proposal $prop was enacted) and its other
  own events. The kernel also records the report event ($reporter reported $sender with
  evidence $number), which the rules define. Only the reporter's own report of a message
  that the sender sent them makes the event happen. `(the proposal being enacted)` is set only while the kernel enacts, tries or
  dry-runs a proposal.
