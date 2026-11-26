# Plan: guarded events

This plan replaces the game's authority system. In the new design, every change to the
game is an event, each event has checks that the rules write, and approval is a plain
predicate in the rules. The kernel learns nothing about votes, approval or a
constitution.

The plan has five parts: 1a, 1b, 2, 3 and 4. Do them in order. After each part, run the
tests that the part lists, update the docs that the part lists, and then stop and report
to the user. Don't start the next part until the user says so.

## Before you start

- Read AGENTS.md, and follow its prose rules in every comment, doc, message and commit.
  `make claude-hooks` rewraps comments after each edit. Format each `.nom` file that you
  edit with `nomsu -t format -i <file>`. Don't format lib/kernel.nom, because the
  formatter reflows its long messages.
- Run tests with `make test`, or one file with `vendor/lua/lua tests/test_kernel.lua <name>`
  after setting `LUA_PATH` and `LUA_CPATH` from `luarocks --lua-version=5.5 path`.
- **Check field names before you add one to `Sandbox`.** lib/sandbox.lua already uses
  many short names, like `checks`, `checked`, `tries`, `tried`, `checking`, `enactment`,
  `handling` and `version`. Reusing one silently breaks the kernel. Grep for
  `self.<name>` first.
- The rules' prose and actions follow AGENTS.md's Nomsu pitfalls. Name actions so that
  their words say what they work on.

### The state of the tree

The working tree is uncommitted, and `make test` fails. It has these changes since the
last commit:

- The starting rules are reorganized into rules/01-talking.nom to rules/08-topics.nom.
- The kernel has `before $caller calls $action do $check` and `stop doing $check before
  $caller calls $action` (lib/kernel.nom, `kernel_before`, `Sandbox:guard`, the `guards`
  and `guarding` fields). `declare` and the registry are gone.
- `(the sender of the code $code)` is gone. rules/03-proposals.nom has
  `(create a proposal with $code from $author)`.
- rules/05-authority.nom uses `before $caller calls …` for its checks.
- tests/test_nomic.lua was partly rewritten for that design. tests/test_authority.lua and
  tests/authority-rules/ test an older design.

Parts 1a and 1b replace all of the authority code. Don't try to make the current tests
pass first. Part 1a only touches the kernel and the kernel's tests. So at the end of part
1a, every test file except tests/test_nomic.lua passes, and that is the baseline for part
1b.

## Progress

Every part is done, apart from part 3's compiled cache. These changes to the design came up while building them:

- Every proposal needs at least a majority. A protected listener on
  `(proposal $prop was enacted)` requires majority approval, since a proposal whose code
  makes only unchecked events happen would otherwise pass on its author's vote.
- The rules can't make the kernel's own events happen, as well as not defining them.
- `check proposal:` makes a proposal and undoes it with the kernel's
  `(what $action would return if it ran)`, so its reply can show the dry run.
  The proposal event's checks accept a `check proposal:` request too.
- The pattern in a query, like `(the last time ($p won the game))`, isn't a call in the
  call graph. Otherwise everything that queries an event would reach the event's checks.
- A dry run and a trial start with an empty stack of listeners.
- An event keeps a message as its reference, like "(Message 12)".
- The kernel works out the pending timers with a query of the events, in place of a heap
  in memory. So a rollback or a revert needs no work to put the timers back.
- `($timer went off at $time)` keeps the alarm entry's time in milliseconds.
- Cancelling a timer does nothing while the rules run again, like scheduling.
- A restart runs the code of every definition event in order, not only the latest
  definition of each kind and name. So each body sees the macros of its time. A removal
  removes its definition directly.
- A new game runs its starting rules once, records their definition events, and then
  makes its sandbox from the events. So each definition compiles with its rule's number.
- The rules page keeps its data format. A rule's versions are the earlier rules with the
  same kind and name, and an enactment is the rules that one proposal defined.
- A message's content can also be a person, since table talk that's only a person's
  reference comes to the rules as the person. The kernel checks a message's arguments
  before the event's checks run.
- The `psst` check compares the content but not the audience. Private messages don't
  start with their recipients' names any more.
- Messages for "everyone" reach people who join later, and only messages for "everyone"
  start or list a thread. A view posted to the rules' `(everyone)` list is for those
  people only, so the starting rules post views to "everyone".
- Notices from the kernel, like a listener's failure and a revert's announcement, aren't
  messages. They go to their people as they happen and aren't kept.
- The game joins no messages any more. Each message is its own event.
- The compiled cache isn't built yet. It only makes restarts faster, and keeping compiled
  Lua would also have to keep what compiling does, like making calls clickable.

## Decisions

The user made these decisions:

1. **New games only.** The server refuses a database from before this plan, with the
   message "This database is from an older version of Nomic Web. Start a new game with a
   new database." There is no migration.
2. **A listener's name is the kernel's key,** like `1 voted 2 on: decide <- 3`. The key
   ignores variable names (see `macros.listener_key` in lib/kernel_macros.lua).
3. **The kernel defines the events that only it records.** These are
   `(proposal $prop was enacted)`, `($timer went off at $time)` and
   `($person set their profile to $profile)`. The rules define the other events that the
   kernel reads, with their checks: the proposal event, the definition event, the timer
   events, the hiding events and the chat event. The rules also define
   `(the $kind $name is protected)`, which the kernel calls (see decision 5). The kernel
   refuses a definition of one of those stubs with a different number of arguments.
4. **Two tiers of approval.** Protected definitions need a supermajority, and everything
   else needs a majority.
5. **Only a protected listener can say that a proposal lacks something.** A proposal's
   code chooses the actions and events that it calls, and their checks can say that the
   proposal lacks something. A listener runs because of an event, so the proposal
   doesn't choose it. A lack whose subject is a proposal is an error in code that an
   unprotected listener runs, even through a protected helper. So a majority can't add a
   requirement to a proposal that doesn't call the majority's code. Other failures in
   listeners are reported and swallowed, as today.
6. **Reverts take the chat with them.** Chat messages are events, so a revert forgets
   them.

These decisions were made while writing the plan. Ask the user before changing one:

7. **The dry run is uncounted.** A proposal's dry run runs outside the limits of the code
   that asks for it, with fixed limits, like `Sandbox:effects_of` today. A check in a real
   run is rules code, so it counts against the running code's limits.
8. **Trying a proposal stays separate from its dry run.** `(try enacting the proposal
   $prop)` makes the slow checks, like undefined actions and the restart check, and the
   history records its result for replays, like `(try enacting $code)` today. The dry run
   only runs the code. That keeps a dry run cheap enough to run after every vote.
9. **Hiding becomes events in part 1b.** The kernel's `censor` and `uncensor` go away. The
   kernel writes the chat's marks when it records a hiding event. Part 4 moves the
   storage.
10. **Code that isn't in a definition has no rule.** In a proposal's one-time code,
    `(because $reason)` gives `{.text, .proposal}` with the proposal being enacted, and
    `(this rule)` fails with "Only code in a definition has a rule."
11. **Every part bumps the data format.** Each part refuses databases from the part
    before, with the message in decision 1.

## The design

This section is the reference for all five parts. Each part says which pieces it builds.

### Events with checks

```nomsu
($moderator censored $message) is an event with checks:
    unless ($moderator is a moderator): $moderator lacks "moderator powers"
    unless ($moderator is saying (censor $message)):
        $moderator lacks "a request to censor this message"

($player waved at $someone) is an event with checks: do nothing
```

- Every event that the rules define has checks. `($x) is an event` without checks is a
  compile error: "An event needs checks, like `with checks: do nothing`."
- The checks are a block whose variables are the event's own variables. The kernel runs
  them each time the event would happen, before it records the event. The checks run as
  the rule that defines the event, in the place of the event's stub. So the calls that
  checks make are checked too.
- Checks don't run while the rules run again (`setting_up`).
- Defining the event again replaces its checks and keeps its history.
- The event's checks are part of the event's definition. So the call graph counts the
  calls in the checks as the event's calls (see "Protection").

A check stops an event in one of two ways.

| In a check | Meaning | In a real run | In the dry run of proposal P |
|---|---|---|---|
| `$subject lacks $reason` | The subject doesn't have a permission yet. | The event doesn't happen. | If the subject is P, the kernel records the reason and returns. Otherwise the dry run fails. |
| `deny $reason`, or any error | The event is never valid as it stands. | The event doesn't happen. | The dry run fails. |

- A lack whose subject is a proposal counts only if every listener that is running is
  protected (decision 5). The kernel keeps a stack of the keys of the listeners that are
  running. A listener's action, a helper that the action calls, and the checks of an
  event that the action makes happen all run with the listener on the stack. For each
  key on the stack, the kernel calls the rules' `(the "listener" $key is protected)`. If a
  result isn't true, or a call fails, the lack is an error: "Only a protected listener
  can say that a proposal lacks something." The listener's caller reports and swallows
  the error, like any other failure in a listener.
- With no listener running, any code can say that a proposal lacks something. That
  includes the proposal's own one-time code, the actions that the code calls, and the
  checks of the events that the code makes happen.
- A `lacks` is a denial, so the server logs only its reason (see `errors.is_denial`).
- Its message is "You lack $reason." when the subject is the person whose request the game
  is handling, and "$subject lacks $reason." otherwise.
- The reason is a noun phrase that people read. Nothing compares it.
- In the dry run of P, P's own lacks are assumed to be met, so the dry run takes the path
  that the real run will take once P is approved. The report lists P's lacks in order,
  without duplicates.

### What a check can read

- **The data.** Any code over the event's variables and the log.
- **The request.** `(the person who is saying $pattern)` is the person who sent the
  request that the game is handling, if the request matches the pattern, and nil
  otherwise. `($person is saying $pattern)` is a macro for
  `($person == (the person who is saying $pattern))`. The pattern's stub has to equal the
  request's type. `(?)` matches any argument. Any other argument has to equal the
  request's argument, and a code argument, like `$code` in `(propose: $code)`, is
  compared as text. Both are false or nil in a listener's action, in a timer, and while a
  proposal is being enacted, even though a request is being handled then.
- **The proposal.** `(the proposal being enacted)` is the proposal whose code is running,
  or nil. It is set for the whole run of the code, including the actions that the code
  calls and the listeners that its events fire. It is also set in the proposal's dry run.
  A timer that the proposal schedules, and a handler or listener that it defines, run
  later without it.

### Approval in the rules

```nomsu
# More yes votes than no votes, even if everyone who hasn't voted votes no
($prop has majority approval) means:
    $votes = (the votes on $prop if the undecided vote "no")
    return ((length of $votes.yes) > (length of $votes.no))

# More yes votes than no votes, if everyone who hasn't voted votes yes
($prop can still get majority approval) means:
    $votes = (the votes on $prop if the undecided vote "yes")
    return ((length of $votes.yes) > (length of $votes.no))

# Only a proposal that is being enacted passes this check, once it has majority approval
(require majority approval) means:
    $prop = (the proposal being enacted)
    unless $prop: deny "Only a proposal with majority approval can do this."
    if ($prop has majority approval): return
    unless ($prop can still get majority approval):
        deny "$prop can't get majority approval any more."

    $prop lacks "majority approval"
```

A supermajority is the same three functions with `(2 * (length of $votes.no))`.

### Proposals

```nomsu
($author proposed $code) is an event called (Proposal $n) with checks:
    unless ($author is saying (propose: $code)):
        $author lacks "a request to propose this code"

when $person says (propose: $code):
    check that $person can propose $code
    $prop = ($person proposed $code)
    $problem = (try enacting the proposal $prop)
    if $problem: deny "Your proposal has a problem: $problem"
    $person voted "yes" on $prop
    schedule (decide $prop at its deadline) in (how long proposals stay open)

(the dry run of $prop) means (the effects of enacting the proposal $prop)

($prop has passed) means:
    $report = (the dry run of $prop)
    return ((not $report.problem) and ($report.lacks is empty))

($prop has failed) means (
    ((the dry run of $prop).problem != (nil)) or (voting on $prop has ended)
)

(what $prop lacks) means ((the dry run of $prop).lacks or {})

(proposal $prop was rejected) is an event with checks:
    unless ($prop is open): deny "$prop has been decided."
    unless ($prop has failed): deny "$prop hasn't failed."

($prop is open) means (
    ($prop is a proposal) and
    ..((the last time (proposal $prop was enacted)) == (nil)) and
    ..((the last time (proposal $prop was rejected)) == (nil))
)

(decide $prop) means:
    unless ($prop is open): return
    if ($prop has passed):
        try: enact the proposal $prop
        ..if it fails with $problem:
            announce "⚠️ $prop passed, but it couldn't be enacted: $problem"
            ..as the outcome of $prop

            proposal $prop was rejected

        return

    if ($prop has failed): proposal $prop was rejected
```

- `(enact the proposal $prop)` reads the author and the code from the proposal's
  occurrence, runs the code with the proposal being enacted, and then records
  `(proposal $prop was enacted)`. Anything can call it. The kernel refuses a proposal
  that it has already enacted, with "$prop has already been enacted."
- `(the effects of enacting the proposal $prop)` runs the code as a dry run and undoes
  it. The report format is {.lacks, .events} or {.problem}. `.lacks` lists P's reasons.
  `.events` lists the events that the dry run recorded, in order, as {.handle, .text}.
  `.text` is the event written as code with its arguments, like
  `(Person "carol") became a moderator`. The kernel keeps the report while the game's
  state key stays the same, like `Sandbox:effects_of` today.
- `(try enacting the proposal $prop)` returns the problem with enacting the proposal now,
  or nil. It makes the checks that trial.lua makes today. The history records its result
  for replays.
- An enactment that fails leaves the proposal open. Its dry run then has the same
  problem, so `($prop has failed)` lets the rejection happen.
- No other code can be enacted. `(enact $code)`, `(enact $code by $author for $prop)`,
  `(try enacting $code)`, `(check the enactment)`, `(the enactment being checked)` and
  `(the effects of enacting $code)` go away.
- The proposal's announcement shows `(what $prop lacks)` and the `.events` of its dry
  run. Voters approve everything that a proposal causes, so a write that a majority
  planted in a helper shows up there.

### Votes

```nomsu
($person voted $vote on $prop) is an event with checks:
    check that $person can vote on $prop
    unless ($person is asking to vote $vote on $prop):
        $person lacks "a request to cast this vote"

($person is asking to vote $vote on $prop) means:
    when $vote is:
        "yes":
            return (
                ($person is saying (vote yes on $prop)) or
                ..($person is proposing $prop)
            )

        "no": return ($person is saying (vote no on $prop))
        else: return (no)

($person is proposing $prop) means (
    ($person == (the author of $prop)) and
    ..($person is saying (propose: (the code of $prop)))
)

when $person says (vote yes on $prop): $person voted "yes" on $prop
when $person says (vote no on $prop): $person voted "no" on $prop
```

`(check that $person can vote on $prop)` keeps its denials from rules/04-voting.nom.

### Handles and queries

- Every occurrence of an event has a handle. An event named with
  `is an event called (Name $n)` numbers its own occurrences from 1, like
  `(Proposal 7)`. Any other event's handle is `(Event $n)`, where `$n` is the event's
  sequence number among all events.
- Making an event happen returns its handle.
- A handle is a reference (see lib/references.lua). It grants nothing. Its fields are
  trustworthy because the checks ran when the event happened.
- The page shows a named event's handle as a pill, with the title that the rules define
  with `title of`. `(Proposal $id) is clickable` goes away from lib/kernel.nom.

The queries use the patterns that the queries already use. `?$var` captures an argument,
`(?)` matches any argument, and any other value has to equal the argument.

| Query | Result |
|---|---|
| `(the last time $pattern)` | The handle of the last occurrence that matches, or nil. As a statement, it also sets the captured variables. |
| `(the last time $pattern since $other)` | The same, counting only occurrences after the last occurrence of `$other`. `$other` can be a list of events. If `$other` never happened, every occurrence counts. |
| `for $handle in times $pattern: …` | Runs the body for each match in chronological order, with the handle and the captures. `… newest first: …` reverses the order. The kernel pages the rows. |
| `($reference is the time $pattern)` | Whether the reference is an occurrence that matches. As a statement, it also sets the captured variables. |
| `(the time of $handle)` | When the occurrence happened, in seconds since 1970. |
| `(the number of times $pattern)` | As today, with its `since` form. |

`for each time` goes away. `for $handle in times` is one macro with the stub
"for 1 in times", so it can bind the captures in its body.

State predicates define an action from a pair of events:

```nomsu
($message is hidden) is true from ($message was hidden (?)) until ($message was shown again)

($person is a moderator) is true from ($person became a moderator)
..until {($person resigned as a moderator), ($person was removed as a moderator)}
```

- The macro defines the action as
  `((the last time $start since $end) != (nil))`.
- Only the predicate's variables are bound. Any other variable in the patterns is a
  compile error, since it would mean "must equal", which is almost never intended.

### Definitions

The kernel records an event before a top-level statement adds, changes or removes a
definition:

```nomsu
($definer defined the $kind $name as $code) is an event with checks:
    if (the $kind $name is protected): require supermajority approval
    ..else: require majority approval
```

- `$definer` is the proposal being enacted, or nil for the starting rules. The kernel
  fills it in.
- `$kind` and `$name` come from the statement's syntax (see `keys_of` in
  lib/rule_analysis.lua). The kinds and names are:

| Statement | `$kind` | `$name` |
|---|---|---|
| `(foo $x baz) means …`, `compiles to`, `parses as`, and state predicates | "action" | The stub, like "foo 1 baz" |
| `… is an event with checks: …` | "event" | The stub |
| `when $p says (…): …` | "handler" | The request type's stub |
| `after (…) do (…)` | "listener" | The kernel's key, like "1 voted 2 on: decide <- 3" |
| `panel $name for $viewer: …` | "panel" | The panel's name |
| `menu $name on (…) for $viewer: …` | "menu" | The clickable stub and the name, like "Message: Reply" |
| `title of (…): …` | "title" | The clickable stub |
| `(…) is clickable` | "clickable" | The stub |

- A removal, like `remove panel "Scoreboard"`, records the event with nil code.
- `$code` is the statement's code with the comment before it.
- A statement that defines several things at once is an error: "A statement can define
  only one thing."
- Only the kernel records the event. The rules define it with checks, per decision 3.
- The kernel records the event, then runs the statement, then checks that the statement
  changed only what the event said. A difference is an error: "This statement defined
  something that its syntax didn't show."
- The starting rules have no definer, and the kernel records their events without
  running checks.

### Protection

```nomsu
# A definition is protected if a protected definition reaches it
(the $kind $name is protected) means (
    (everything that (the protected definitions) calls) has "$kind $name"
)

# The ways into the game's decisions: the requests that propose and vote, the listener
# that decides proposals, and the event that changes definitions
(the protected definitions) means [
    "handler propose:", "handler vote yes on", "handler vote no on"
    "listener 1 voted 2 on: decide <- 3", "event 1 defined the 2 3 as 4"
]
```

- The roots are entry points, not only the actions that decide. A handler is the code
  that turns a person's request into events. If a majority could redefine the vote
  handlers or `(check that $person can propose $code)`, the majority could stop votes or
  proposals, and nothing could undo the change. The handlers reach the vote event,
  `(check that $person can propose $code)`, `(try enacting the proposal $prop)` and
  `(decide $prop at its deadline)`. The listener reaches `(decide $prop)`,
  `($prop has passed)` and `($prop has failed)`.
- `(everything that $definitions calls)` changes from `(everything that $stubs calls)`
  (see `Sandbox:reach`). The call graph's keys are "$kind $name", like
  "action decide 1" and "handler vote yes on". The kinds and names are the ones in
  "Definitions". A call to a stub reaches the action or the event that defines the stub
  now. The result includes the roots.
- Three changes go into the call graph (see `analysis.calls_by_definition`):
  - The keys have kinds, as above.
  - An event's checks are the event's calls. Add the new event statements to `DEFINERS`.
  - A call to a helper that the same definition defines locally isn't a call to the
    global. `analysis.definitions` already finds local definitions.
- Protecting the definition event protects its checks, so it protects
  `(the $kind $name is protected)`, the list, `(require supermajority approval)` and the
  approval predicates. Changing them needs the old checks.

### Hiding messages (parts 1b to 3)

```nomsu
($message was hidden $why) is an event with checks:
    unless ($message is a message): deny "Only a message can be hidden."
    require majority approval

($message was shown again) is an event with checks:
    unless ($message is a message): deny "Only a message can be shown again."
    require majority approval

($message is hidden) is true from ($message was hidden (?)) until ($message was shown again)
```

The kernel reads these two events by their stubs, per decision 3. When it records one,
it writes the chat's marks as `censor` and `uncensor` do today. A proposal hides a
message with `(Message 12) was hidden (because "spam")`.

## Part 1a: events with checks

This part changes only the kernel and the kernel's tests. The starting rules in rules/
stop working, and part 1b rewrites them.

### Remove

- `before $caller calls …`, `stop doing … before …`, `kernel_before`,
  `kernel_stop_doing_before`, `Sandbox:guard`'s current body, and the `guards` and
  `guarding` fields. Keep `fire`'s call to `Sandbox:guard`, and give the function its
  new job: running an event's checks. Remove the call from the wrappers of actions (see
  `Sandbox:attributed` and the kernel's wrappers in `Sandbox.new`), since only events
  have checks.
- `for each time`, after its uses in the kernel and the tests are rewritten. Part 1b
  rewrites the uses in rules/.
- tests/test_authority.lua and tests/authority-rules/.

### Build

1. **Events with checks.** Add the `is an event with checks` and
   `is an event called (Name $n) with checks` macros in lib/kernel.nom. Make
   `kernel_event` keep the checks function. Make `fire` run the checks before it records
   the event, as the event's rule, with the call's arguments. Make a plain
   `is an event` a compile error in rules' code. Give lib/kernel.nom a way to define the
   kernel's own events without checks.
2. **Kernel-shaped events.** Keep a table of the stubs from decision 3 with their number
   of arguments. Refuse a rules definition of one of them with another number of
   arguments.
3. **`lacks`.** Add `($subject lacks $reason)` as a kernel action. In this part, a lack is
   a denial with the messages in "Events with checks". Part 1b adds the behavior in dry
   runs and the listener stack.
4. **`is saying`.** Add `(the person who is saying $pattern)` as a macro that compiles
   the pattern like `macros.match_query`, and `($person is saying $pattern)` as a macro
   over it. The kernel keeps a depth of listener actions and of timers, so the macros can
   return nil in those places. Part 1b adds the nil during an enactment.
5. **Handles.** Add an `ordinal` column to the events table, with an index on
   `(stub, ordinal)`. A named event's ordinal counts its own occurrences, and any other
   event's ordinal is its sequence number. `fire` returns the handle. Add the kinds to
   lib/references.lua. Make named events clickable on the page, with their titles.
6. **Queries.** Change `(the last time …)` to return a handle, and add its `since` form,
   `for $handle in times …`, `($reference is the time …)` and `(the time of $handle)`.
   Rewrite every `for each time` in the kernel and the tests.
7. **State predicates.** Add the `is true from … until …` macro, with the compile error
   for stray variables.
8. **Old databases.** Refuse them, per decisions 1 and 11. Bump `FORMAT` in
   lib/code_version.lua.

### Tests

Rewrite tests/rules/01-basics.nom so that its events have checks. In tests/test_kernel.lua,
test each kernel piece of this part on its own, including:

- An event's checks run, and a denial stops the event and rolls back the request.
- `lacks` gives "You lack …" to the person whose request the game is handling, and
  "$subject lacks …" otherwise.
- `is saying` matches by stub and arguments, compares code as text, and is nil in a
  listener and in a timer.
- Handles: numbering for named and other events, `is the time`, the queries, and
  `since` with a list. A revert reuses numbers.
- State predicates, including repeats and the stray-variable error.
- The kernel refuses a kernel-shaped event with another number of arguments.
- An old database is refused with the message in decision 1.

At the end of this part, run every test file except tests/test_nomic.lua on its own.
Each one has to pass. `make test` still fails at tests/test_nomic.lua.

### Docs

Update KERNEL.md for every kernel action that this part adds or removes. Write the
invariants of checks and handles in STATE_MACHINES.md, in place of the ones that this part
makes wrong.

## Part 1b: proposals and protection

### Remove

- The kernel actions listed under "Proposals" that go away, and `censor` and `uncensor`.
- `(Proposal $id) is clickable` in lib/kernel.nom.
- The report's `.calls` and `.statements`, if nothing uses them after this part.
  `Sandbox:statements` goes with `.statements`.

### Build

1. **The proposal being enacted.** Add `(the proposal being enacted)`. Set it in
   `(enact the proposal $prop)` and in the dry run, and clear it after. Make
   `is saying` return nil while it is set.
2. **Proposals.** Add `(enact the proposal $prop)`,
   `(the effects of enacting the proposal $prop)` and
   `(try enacting the proposal $prop)`. Build them from `Sandbox:enact`,
   `Sandbox:effects_of` and trial.lua. Add the kernel's `(proposal $prop was enacted)`.
3. **Lacks in dry runs.** Give `lacks` the dry-run behavior in "Events with checks".
   Keep the stack of the keys of the running listeners, and make the kernel ask the rules
   about each key before it records a proposal's lack.
4. **Definition events.** Record `($definer defined the $kind $name as $code)` for each
   statement that defines something, as described in "Definitions", in live enactments
   and when `Sandbox.start` makes a new game. Don't record them while the rules run
   again. In this part, the event has no name, so its handle is `(Event $n)`, and the
   rules keep today's numbering. Part 3 names it `(Rule $n)`.
5. **The call graph.** Make the three changes in "Protection", and change
   `(everything that $definitions calls)` to take and return keys with kinds.
6. **Hiding events.** Make the kernel write the chat's marks when it records a hiding
   event.
7. **Reasons.** Make `(because $reason)` and `(this rule)` follow decision 10.
8. **Old databases.** Bump `FORMAT` in lib/code_version.lua again, per decision 11.

### Starting rules

Rewrite the starting rules to the design: approval and protection in
rules/05-authority.nom, proposals in rules/03-proposals.nom, and votes and deciding in
rules/04-voting.nom. Give every event checks. The events that any code can make happen,
like a change in points, use `with checks: do nothing`. `($player won the game)` checks
that the player has more than the winning points and that the game isn't over. Rewrite
every `for each time`. Show `(what $prop lacks)` and the dry run's events in the
proposal's announcement, in the "Proposal" menu, and in the reply to `check proposal:`.
Update the reason links in rules/02-points.nom for decision 10.

### Tests

In tests/test_kernel.lua, test each kernel piece of this part on its own, including:

- A lack for the dry run's proposal is recorded and passes in the dry run. A lack for
  another subject fails the dry run.
- In a listener that isn't protected, a lack for a proposal is an error, even through a
  protected helper, and the listener's caller swallows the error. The same lack in a
  protected listener, or in the checks of an event that the proposal's code makes
  happen, is recorded. tests/rules/ defines `(the $kind $name is protected)` for these
  tests.
- `is saying` is nil during an enactment.
- `(the proposal being enacted)` is set in helpers and listeners during an enactment and
  a dry run, and nil in a timer that the proposal scheduled.
- Definition events: kinds and names from the table, removals, one definition per
  statement, and the error when a statement defines something that its syntax didn't
  show.
- The call graph counts an event's checks, skips local helpers, and keeps a handler apart
  from an action with the same stub.

In tests/test_nomic.lua, rewrite the authority tests as games:

- A majority passes ordinary code, and changing a protected action needs a
  supermajority.
- Rewriting the vote counter, which the protected definitions reach, needs a
  supermajority. Without that, a later proposal would pass on its author's vote.
- Redefining a vote handler, the proposal handler or
  `(check that $person can propose $code)` needs a supermajority. Without that, a
  majority could stop votes or proposals for good.
- A proposal's own code, a new handler and a listener can't record a vote for someone
  else, close a proposal or make a proposal in someone else's name.
- A write that a majority planted in a helper appears in the dry run's events of a later
  proposal that calls the helper.
- A majority can't add a requirement for proposals. A listener that a majority adds,
  which says every proposal lacks "Bob's blessing", doesn't block a later proposal. That
  includes the supermajority proposal that removes the listener. A listener that a
  majority adds and that calls `(require supermajority approval)` doesn't raise the bar
  for proposals either.
- A proposal that can't get majority approval any more is rejected before its deadline.
- An enactment that fails leaves the proposal open, and the next decision rejects it.
- Hiding a message by proposal, and showing it again.

At the end of this part, `make test` passes.

### Docs

Rewrite AUTHORITY.md for this design. Update KERNEL.md for every kernel action that this
part adds or removes. Rewrite I16 to I21 in STATE_MACHINES.md as invariants of checks,
handles, definition events and dry runs. Update README.md's rules for writing rules,
AGENTS.md's file list, and the drafting prompt in lib/drafting.lua.

### Known gaps after part 1b

Say these in AUTHORITY.md, since parts 2 and 4 close them: any rule can post a message
as a player, and any rule can schedule or cancel timers. A majority can cancel the
timers that decide proposals at their deadlines. Part 2 makes that cancellation need a
supermajority.

## Part 2: timers and profiles

### Timers

```nomsu
# $interval is nil for a timer that goes off once
($action with $arguments was scheduled for $due every $interval) is an event
..called (Timer $n) with checks: do nothing

($timer was cancelled) is an event with checks:
    $timer is the time (?$action with (?) was scheduled for (?) every (?))
    if (the "action" $action is protected): require supermajority approval
    ..else: require majority approval

$timer = (schedule (decide $prop at its deadline) in (24 hours))
cancel $timer
```

- `schedule` makes the scheduling event happen and returns the handle. `$action` is the
  action's stub, and `$arguments` is the list of the action's arguments as data, worked
  out when the timer is scheduled. `$due` and `$interval` are milliseconds.
- `cancel $timer` makes `($timer was cancelled)` happen. The kernel refuses a timer that
  isn't pending, with "$timer isn't pending." `($timer is pending)` asks first.
  `cancel scheduled $action` goes away. A rules helper can cancel every timer for an
  action with `for $timer in times …`.
- The kernel records `($timer went off at $time)` each time an alarm entry runs the
  timer. A timer runs as the server, with no proposal and no request. It runs the latest
  definition of its action.
- A repeating timer's next due time is the first time on its schedule after its last
  run. If it missed some times, it runs once, as today.
- The kernel keeps the pending timers in a heap in memory, ordered by due time and then
  by the scheduling event's sequence number, with a set of their handles beside it. It
  builds the heap from the events when it makes a sandbox, and updates it as timers are
  scheduled, go off and are cancelled. The Lua fork rolls the heap back with the events
  (see vendor/lua/CHANGES-FROM-LUA.md). `Game:rebuild` makes a new heap after a revert.
- Remove lib/timer_log.lua and its tables. Keep `Game:next_due` and the server's alarm
  loop working from the heap.

### Profiles

```nomsu
# The kernel records this event when it handles a profile entry
($person set their profile to $profile) is an event

($person's profile) means:
    the last time ($person set their profile to ?$profile)
    return $profile
```

- The kernel defines this event. It still checks a profile's shape first, as
  `Game:set_profile` does.
- `(everyone)` is the people with a profile event, in the order that they came.
- A revert replays the profile entries that it undoes (see `effective` in lib/nomic.lua),
  so the replay records the profile events again.
- Remove lib/profile_log.lua and its table.

### Tests and docs

Port the timer and profile tests in tests/test_kernel.lua and tests/test_nomic.lua, and
add tests for handles, cancelling, `is pending`, the heap after a rollback and after a
revert, and repeating timers that missed runs. Update KERNEL.md, STATE_MACHINES.md
(I12, I14) and lib/storage.lua's list of tables.

## Part 3: restarts from definition events

- Name the definition event `called (Rule $n)`. Each definition is a rule, and each
  version of a rule has its own number. `(this rule)` gives the handle of the definition
  that contains the code. The kernel assigns the number while it compiles the statement.
- A restart compiles the latest definition of each kind and name from the definition
  events, in sequence order, instead of running the enactments again. Remove
  `setting_up`, the restart check (`Sandbox:check_restart` and
  `Sandbox:restart_problem`), and the problems that they report.
- Remove lib/enactment_log.lua and the enactments table. Remove the rule numbering and
  bookkeeping in `Sandbox:plan` and `Sandbox:run_rule`: `rules`, `owners`, versions and
  `rule_numbers`.
- A statement that runs once isn't a rule. The Rules page shows definitions, with their
  history as the definition events of the same kind and name. Update the Rules page in
  static/ and `Game:rules`, `Game:rule_list`, `Game:rule_info` and `Game:rule_links`.
- Last in this part, add the compiled cache:

```sql
CREATE TABLE IF NOT EXISTS compiled (
    sequence INTEGER PRIMARY KEY,  -- the definition event's sequence number
    version TEXT NOT NULL,         -- the code version that compiled it
    lua TEXT NOT NULL              -- the hash of the Lua in `texts`
)
```

  The kernel writes a row with each definition event, in the same transaction. A revert
  deletes the rows of the events that it forgets. If every latest definition's version
  matches the server's code version, a restart loads the stored Lua. Otherwise it
  compiles every definition in sequence order, so each body sees the macros of its time,
  and replaces the cache.

Port the tests that check restarts and replays, and add tests that a restart gives the
same definitions, that a code version change recompiles, and that a revert forgets
definitions. Update KERNEL.md ("Rules are statements"), STATE_MACHINES.md (I8, I11) and
lib/storage.lua.

## Part 4: messages as events

```nomsu
($sender sent $content to $audience in $thread) is an event called (Message $n) with checks:
    if ($sender == (nil)): return
    unless ($sender is posting $content to $audience):
        $sender lacks "a request to send this message"

($sender is posting $content to $audience) means (
    any of:
        ($audience == "everyone") and ($sender is saying (say $content))
        $sender is saying (psst $audience $content)
)

when $person says (say $message):
    $person sent $message to "everyone" in (the thread of the request)

(announce $message) means: (nil) sent $message to "everyone" in (nil)

(what $player sees of $message) means:
    $message is the time (?$sender sent ?$content to ?$audience in (?))
    unless ($player can read a message from $sender to $audience):
        return (nil)

    if ($message is hidden): return (the notice for the hidden $message)
    return $content
```

- `$sender` is a person or nil. `$content` is text or a view. `$audience` is "everyone"
  or a list of people. `$thread` is a reference with a title, or nil.
- `post $message to $people` and its thread form go away. `(the thread of the request)`
  is the thread that the player is typing in. `reply $title to the request: …` stays.
- The page's chat comes from the chat events. The kernel pages through them and calls
  `(what $player sees of $message)` for each message in a viewer's window. It works out
  each window again after each entry, like panels. If the function fails, the kernel
  shows each message to its audience and logs the failure.
- The hiding events stay, and the kernel stops writing marks. Remove lib/chat.lua's
  tables, including `reverts`, since a revert forgets the chat events.
- Remove `last_message` from entries and rules, and the cost of reading a message (I15).
- Port the chat, thread and censoring tests, and add tests that a rule can't post as a
  player and that a revert forgets messages. Update KERNEL.md, STATE_MACHINES.md (I15
  and the chat's state machines), README.md and lib/storage.lua.

## Open questions for later

These don't block any part. Raise them with the user when they come up.

- A proposal that adds a way to do something protected, like a coin-flip handler for
  votes, has to add its new rules to the protected list itself.
- `(call the action $stub with $args)` is invisible to the call graph, so it needs checks
  of its own.
- The reach is generous. `(announce $message)` needs a supermajority to change, since
  `(decide $prop)` calls it.
- A problem rejects a proposal at once, even if the problem is temporary.
- A majority can still add a `deny` or a proposal's lack to the checks of an unprotected
  event, like a change in points. The denial or the lack applies to every proposal that
  makes the event happen. A proposal that only changes definitions makes only the
  definition event happen, so a majority can't block a protected change this way.
- A check should only read, but nothing stops a check from making another event happen,
  except that event's own checks.
