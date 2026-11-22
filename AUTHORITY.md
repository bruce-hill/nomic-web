# Authority

This is a design for something that isn't built yet. It lets the rules say what
mandate each change to the game needs. For example, changing the constitution needs
a supermajority of the players, a moderator can censor a message without a vote, and any
other rule change needs a majority. The rules say all of this, so players can change
it, and nothing about it is built into the kernel except how it's enforced.

## Summary

- A proposal earns **mandates**, like *a majority* or *a supermajority*, from the people
  who approved it. The rules define each mandate.
- The rules say what each action **needs**, like `(censor $message $why) needs
  ((a moderator's approval) or (a majority))`, and what **changing** an action
  needs. Anything that no requirement covers needs `(anything else)`.
- Before the vote, a dry run of the proposal finds what it needs, and the
  announcement says so. The vote goes on until the approvals earn it.
- A rule's code holds only the mandates that the rule asked for with `authorize
  with`, and it holds them for good. A rule that two of three players authorized
  with *a supermajority* still holds *a supermajority* after fifty more join.
- Code can only do what the rule it's written in holds mandates for. That applies to
  the rule's own code later, like what a player says, not just while it's enacted.
- Data that only some code may change is kept in events, like `($player's karma
  became $karma)`, which the rules say can only happen in certain actions. No
  number of approvals can make one happen anywhere else.

## Concepts

### Ballots and approvals

The game keeps the record of approvals, not the rules, so no rule can forge one. A
**ballot** is opened for some code, and it's a reference, like "(Ballot 7)", whose
menu shows its code. A ballot is used once: enacting it closes it, and so does
rejecting or revising the proposal. Approvals from a ballot that's closed can't be
counted again later.

Rule code never says whose approval to record, or on which ballot. If it could, a
majority could redefine how votes are tallied, so that clicking Approve on one
proposal also approved a ballot that nobody saw. So approvals come from two places,
and only the kernel records them:

- **`approve (Ballot 7)`** is a request that the kernel handles itself, and the rules
  can't redefine it. It records the approval of the person who sent it, on the ballot
  that it names. Then it makes `($person approved $ballot)` happen, which the rules
  use to tally votes. The voting rules' Approve buttons send it.
- **A ballot opened for code that the request carries** is approved by the person who
  sent the request. That's how a proposal starts with its author's approval. The code
  has to be exactly the text of an argument that's code, which is a block, like
  `$code` in `(propose: $code)` (see `when $person says`). Writing code in a block is
  what proposing is, so it can't be done by accident in other requests.

### Mandates

A mandate is defined with the approvals it takes:

```
# A supermajority is two thirds of the electorate
(a supermajority) is earned when:
    $needed = (ceiling ((2 / 3) * (length of (the electorate))))
    if ($needed < (fewest approvals)): $needed = (fewest approvals)
    return ((length of (the votes that count)) >= $needed)
```

Inside a mandate's definition, `(the approvers)` and `(the author)` are the ballot's
approvers and the proposal's author. `(the approvers)` works in anything that a
mandate's definition calls, like `(the votes that count)`, for as long as the mandate is
being worked out. A mandate is worked out as a proposal is voted on and enacted, with
the game as it is then. If the rule asked for it with `authorize`, the rule keeps it,
and it's never worked out again, not even when the game restarts from a checkpoint.
Everywhere else, `(a supermajority)` means "the rule being checked holds *a supermajority*",
which is what requirements are written with.

Changing what a mandate means always needs what changing the constitution needs (see
below). Defining a new mandate only needs `(anything else)`, because a new mandate
doesn't satisfy any requirement until a requirement is changed to accept it.

### Requirements

```
(censor $message $why) needs ((a moderator's approval) or (a majority))
changing {(censor $message $why), (uncensor $message)} needs (a supermajority)
(anything else) needs (a majority)
changing (anything else) needs (a majority)
```

A requirement is checked when the action is called, and `changing` is checked when a
proposal replaces the action's definition. Declaring either kind of requirement for an
action counts as changing that action, so lowering a requirement needs whatever
changing the action already needs.

The two declarations for `(anything else)` are the defaults, and they're part of the
constitution (see below). Otherwise, a majority could declare `(anything else) needs
(nothing)`, because `changing (anything else) needs (a majority)` would allow it, and
then any proposal would pass with its author's approval.

A proposal needs `(anything else)` unless every statement in it is a call to an
action that has a requirement, with fixed arguments, like `censor (Message 123)
(because "spam")`. Nothing can be slipped into fixed arguments, so this check can be
trusted. A proposal like that needs only what those actions need.

### Authorize

A proposal asks for a mandate that it wants its code to hold later:

```
propose:
    authorize with (a supermajority)
    when $p says (baz): foo
```

`authorize with` is a top-level declaration, which is read without running the code.
It's one of the proposal's needs, so the vote goes on until a supermajority approves. After
that, the rule holds *a supermajority*, and `baz` can call `foo`.

**A rule's code holds only what it asked for.** What a proposal needs to be enacted,
like *a majority* to define `baz`, is checked against what its ballot earns. It isn't
kept. Its code holds only the mandates it asked for with `authorize`. So the citizens
amendment in scenario 10 needs a supermajority, but its code can't do what needs a supermajority
later. A unanimous vote on a harmless rule doesn't give it powers that nobody
discussed. Only rules that asked for powers protect what their code calls (see I19),
so the helpers that most rules use stay easy to change. A rule can ask for some mandates
together, like `authorize with ((a moderator's approval) or (a majority))`, and it
holds those that its ballot earned.

The game finds calls to actions with requirements in a proposal's code (see
`analysis.with_calls_gathered`). When it finds one that the proposal's mandates won't
cover, the announcement suggests the `authorize` line to add. It's only a
suggestion: if the game misses a call, the runtime check still stops it.

**Including mandates.** A rule that asks for *a supermajority* might call something that
needs *a majority*. Approvals that earn a supermajority earn a majority too, but the rule would
only hold what it asked for. So rule 14 says which mandates include which:

```
authorization (a supermajority) includes (a majority)
```

A rule that asks for *a supermajority* holds *a majority* too, if its ballot earned it.
Each mandate it holds this way is worked out and kept with the rest, so a change to
what includes what later doesn't change the mandates of rules already enacted. Including
a mandate can't give a rule anything that its ballot didn't earn, so changing an
`authorization ... includes ...` declaration only needs `(anything else)`.

A requirement on an ordinary action is only a gate. If `(foo) needs (a supermajority)`, but
`foo` only does what any code can do, a majority can copy its body into `foo2`.
Requirements protect power that comes from a primitive, like `CENSOR`, or from an
event that can only happen in some actions. A requirement on an ordinary action
works when that action is the only way to reach one of those.

#### An example: flagging messages

frank wants three flags from players to censor a message. The first draft has no
`authorize`:

```
propose:
    # Players can flag a message, and once three players have, it's censored
    ($person flagged $id) is an event

    when $person says (flag $ref):
        $message = (Message $ref)
        $id = $message.id
        if (the last time ($person flagged $id)): fail "You've already flagged $ref."
        $person flagged $id
        if ((the number of times ((?) flagged $id)) >= 3):
            censor $message (because "three players flagged it")

    menu "Flag" on (Message $message) for $viewer:
        button "Flag": flag $message
```

The dry run finds the call to `censor` in `(flag $ref)`. The announcement says:

> 📢 frank proposed (Proposal 31): …
> Needs *a majority*, to define (flag $ref).
> ⚠️ (flag $ref) calls (censor $message $why), which needs *a moderator's approval*
> or *a majority*. This rule wouldn't hold either one, so that call would fail. To
> let it censor, add `authorize with (a majority)`.
> ⚠️ (flag $ref) decides whether to censor from `($person flagged $id)`, which any
> rule can make happen.

frank revises it, which restarts the vote:

```
revise (Proposal 31):
    authorize with (a majority)

    # Players can flag a message, and once three players have, it's censored
    ($person flagged $id) is an event
    ($person flagged $id) can only happen in (flag $ref)

    when $person says (flag $ref):
        # ...as before
```

> ✏️ frank revised (Proposal 31). Voting is restarting on the proposal.
> Needs *a majority*, to define (flag $ref), and to hold *a majority*.
> Holds *a majority*: (flag $ref), which anyone can say, can do (censor $message
> $why).

Without the `can only happen in` line, a majority could pass a rule that makes
`flagged` happen three times, and Rule 21 would censor whatever that rule picked.

It passes, and becomes Rule 21. The rules page shows "Rule 21 · holds *a majority*",
and its menu lists what it can do: censor messages, from `(flag $ref)`. When three
players flag (Message 88), the third flag calls `CENSOR` from code written in Rule 21.
Censoring accepts *a majority*, so the message shows "three players flagged it (Rule
21)". A year later, with 60 players, that still works.

Then a supermajority passes `(censor $message $why) needs (a moderator's approval)`. That
proposal's announcement warns that "Rule 21 holds *a majority*, so (flag $ref) will no
longer be able to censor". After it passes, a third flag fails with "(Rule 21) can't
do (censor $message $why): it holds *a majority*, and that needs *a moderator's
approval*."

What attackers can try:

- **Fake flags.** A proposal or rule that makes `(Person "guest:x") flagged 88`
  happen is refused, whatever the vote, because it can only happen in `(flag $ref)`.
- **Changing what Rule 21 calls.** If Rule 21 called a helper, like `(flags to
  censor)`, changing it would need *a majority*, because Rule 21's code calls it. If
  Rule 21 had asked for *a supermajority*, it would need a supermajority.
- **Replacing `(flag $ref)` so one flag censors.** A majority can do that, but the new
  rule only holds what it asks for. It has to say `authorize with (a majority)` too,
  and its announcement says so.

### The constitution

The constitution is what decides how authority works. The kernel knows it by name:

```
changing (the constitution) needs (a supermajority)
the constitution has {
    (the electorate), (fewest approvals), (required approvals)
    ($person is a moderator), (handle $event)
}
```

"The constitution's bar" means what `changing (the constitution)` needs. The
constitution is:

- what `the constitution has` lists, and everything those call;
- the definition of every mandate, and everything those call;
- the two declarations for `(anything else)`;
- the two declarations above.

Changing any of these needs what changing the constitution needs. For example, `(the
electorate)` calls `(active players)`, so changing `(how long players stay active)`
needs a supermajority too. The game works this out from the calls in the code, so the
list only has to name what players think of as the constitution. The declarations
above are part of the constitution, so lowering its bar, or taking something off its
list, needs what changing the constitution already needs.

### Protected data

Some data should only change in one way, whatever anyone votes for. For example,
karma might only change when a player rolls the dice. Data like that is kept in an
event, which says where it can happen:

```
# Karma: only rolling the dice changes it
($player's karma became $karma) is an event
($player's karma became $karma) can only happen in (roll the dice)

($player's karma) means:
    the last time ($player's karma became ?$karma)
    return ($karma or 0)

when $player says (roll the dice):
    $roll = (random from 1 to 6)
    when $roll is:
        1: $player's karma became (($player's karma) - 1)
        6: $player's karma became (($player's karma) + 1)
    announce "🎲 $player rolled a $roll."
```

`FIRE` checks that the code firing the event is written in one of the actions the
declaration names, or in a local action inside one. This isn't a mandate, so no number
of approvals can make the event happen anywhere else. A proposal that says `(Person
"guest:alice")'s karma became 1000` is refused, even if everyone approves it. What
happens after the event can't fire it either, unless it's written in one of those
actions too.

Players can still change how karma changes. Declaring the event again, or changing
where it can happen, counts as changing each action that the old and the new
declarations name. Redefining `(roll the dice)` counts as changing it too. The
changed rule only works when someone uses it later: enactment can change how data
changes, but it can't change the data.

The actions that can fire the event should be things players say. A player's
request is the only way to reach them, because in the game's sandbox, calling `(roll
the dice)` only sends a request, which the game ignores. If an ordinary action, like
`(adjust $player's karma by $n)`, could fire the event, a proposal could do
`schedule (adjust (Person "guest:alice")'s karma by 1000) in (1 minute)`, and the
timer would fire the event from inside that action. Helpers should be local actions
inside what players say.

That depends on how requests reach what players say. Now, rule code can call `(handle
$event)` with an event that it made up, like one from alice that says `roll the dice`,
and the kernel's `handle` would run the handler as if alice had said it. So `handle`
has to refuse any event but the request being handled, with the person who sent it, and
the handlers themselves must stay out of the rules' reach. A rule can still redefine
`(handle $event)`, but without the handlers it can only stop requests from being
handled, so it's part of the constitution.

Reading the data is fast. The events table has an index on each event's name together
with each argument position (see `lib/events.lua`). So `(the last time ($player's karma
became ?$karma))` is an indexed lookup, newest first, and it doesn't read the whole
history. That's why the event says what the value *became* and not how much it
changed: the latest value is then one lookup, without adding up history. Reading
everyone's karma, like for a scoreboard, takes one query per player. If that gets
slow, the kernel can keep the latest value for each event and argument.

Events also give the data's history for free, and other rules can react to changes
with `after`. The limits are the ones that events have: at most 8 arguments, text up
to 1024 bytes, and one row in the database for each change.

### Data in events in place of $game

All of the game's data should be in events, and `$game` should go. Events that nothing
protects take its place. Most of what's in `$game` now is a copy of what events
already record:

- `$game.points` copies `($player's points went from $old to $new because $why)`.
- `$game.winner` copies `($player won the game)`.
- `(the proposal with ID $id)` already reads a proposal from its events. `$game.proposal` only
  adds which proposal is pending, and its votes.

With one place for data, there's one way to protect it: the same events, with `can
only happen in`. Checkpoints get simpler, because a checkpoint would be the rules and
the events, and the game's data wouldn't have to be restored after the rules run
again. The checks on what data can be saved (I12) would mostly go away, and everything
would have a history. It doesn't stop code with mandates from reading data that a majority
can change, though. A majority can make an event that nothing protects happen, just
as it can change `$game` now (see scenario 9).

What has to change:

- **Votes have to name their proposal.** `($player voted $vote)` didn't, so it's now
  `($player voted $vote on draft $draft of proposal $id)`. A vote on an earlier draft
  doesn't count for a later one. The pending proposal is the one
  that's been submitted and hasn't been approved or rejected yet. It isn't always the
  last one submitted, because a proposal that passes at once can be submitted while
  another is pending.
- **Events are never removed.** Rules can query any part of the history. For example,
  `(next proposal ID)` counts every proposal ever submitted, so removing old events,
  or keeping only the newest of each kind, would change what the rules work out.
  Storing each stub once (below) keeps the record small.
- **Reads have to cost the same every time.** Queries run outside Lua. If a cache
  makes reading cheaper, a read still has to count as the same number of
  instructions, whether or not it was cached, or a replay could run out of
  instructions where the original didn't. That's what `MESSAGE_COST` does for reading
  messages.
- **Some reads become a query per player.** `(vote counts)` asks for each player's
  vote, which becomes one query per player on every vote. That's fine for small games,
  and a kernel cache of the latest value for each event name and its arguments would
  make it cheap.
- **Each event's stub should be stored once.** Each row of the events table keeps its
  stub as text, like "1's points went from 2 to 3 because 4", and so does each of the
  nine indexes on it (see `lib/events.lua`). So every event repeats its stub about ten
  times, which likely takes more room than its arguments do. With all of the game's
  data in events, that cost grows with everything the game does. Each stub should get
  an integer in a table of its own, `stubs (id INTEGER PRIMARY KEY, stub TEXT UNIQUE)`,
  and `events.stub` should hold that integer. The `stub` column only ever holds a stub,
  so an integer there can't be mistaken for anything else. A stub gets its integer the
  first time its event happens, in the same savepoint as the event, so if the event is
  rolled back, so is the stub's integer. Queries look the integer up once, and the rest
  of them stays as it is. An event that has never happened has no integer, so a query
  for it finds nothing, without querying the events table.
- **Structured data is awkward.** An event has at most 8 arguments, and its text is at
  most 1024 bytes each. None of the starting rules need more, but a rule for something
  like a board or an inventory would.

This is done: the starting rules keep their data in events, and a rule that leaves data
in a variable isn't enacted. Threads are kept by the kernel, out of the rules' reach,
and checkpoints save them. What references are titled, like proposals, is worked out
from definitions (see `title of $call` in KERNEL.md), and isn't kept.

## How a proposal goes

1. **Dry run.** `try enacting` runs the code and undoes it, as it does now. It also
   finds the requirements that the code meets: its guarded calls, the definitions it
   replaces, `authorize`, and `(anything else)` unless every statement is a
   guarded call. It also finds guarded calls in the code that the dry run didn't
   reach (see Authorize).
2. **Announcement.** The announcement says what the proposal needs and why, like
   "Needs *a supermajority*, to change (the electorate). Needs *a majority*, to define
   (baz)." It also warns when a proposal asks for a mandate that its code doesn't use,
   like "Asks for *a supermajority*, but calls nothing that needs it." A rule that
   holds more than it uses gains no power, but everything its code calls becomes
   harder to change (see I19).
3. **Voting.** The proposal passes once its ballot's approvals would earn what it
   needs. It's rejected once even the approval of every undecided player couldn't
   earn it. A proposal that its author's approval is enough for passes as it's
   proposed, doesn't wait for the pending proposal, and has no thread.
4. **Enactment.** The game works out the mandates again from the ballot and checks
   every requirement again, because the game may have changed since the dry run. If
   a requirement isn't met, the enactment is undone, and that's announced.
5. **For good.** The rule keeps the mandates it asked for with `authorize`, and those
   they include that its ballot earned. Its code is checked against them whenever it
   calls a guarded action.

## What's checked, and where

| What | Checked against | Where |
|---|---|---|
| A call of a guarded action | The mandates of the rule that the calling code is written in | In the kernel primitive (`CENSOR`, `FIRE`), or a wrapper the kernel puts on a guarded action that a rule defines |
| Replacing a definition | The enacting proposal's mandates, against `changing` | `Sandbox:enact`, from the diff in `check_new_actions` |
| Replacing a definition that code with mandates calls | The mandates of every rule whose code calls it, directly or through other definitions | `Sandbox:enact`, from the gathered calls |
| Declaring a requirement | What changing the action needs | `Sandbox:enact` |
| Firing an event that can only happen in some actions | Whether the firing code is written in one of them | `FIRE` |
| Declaring where an event can happen | What changing each action named, before and after, needs | `Sandbox:enact` |
| Enacting a ballot | Its mandates, against all of the above | `Sandbox:enact` |
| Approving a ballot | Whether the request is `approve` for that ballot, or carries the ballot's code as a block | The kernel's handling of requests |

The rule that calling code is written in is found by walking the stack with
`debug.getinfo` and matching each frame's source to a rule, the way `RULE_OF` does
as code is compiled. The kernel's own frames are skipped. **The starting rules hold no
mandates.** They declare the requirements, and the code that uses guarded actions comes
from proposals. If the starting rules held every mandate, everything they call would have
to be protected as strongly as the constitution.

**The checks have to be in the primitives.** Rules can call the kernel's functions
in capitals, like `CENSOR` and `FIRE`, and `enact` is the same function in rules
and the kernel. A check only on `(censor $message $why)` would be skipped by
calling `CENSOR` directly. So `CENSOR` checks the requirement for censoring,
`FIRE` checks the requirement for the event that it fires, and `enact` works out
mandates from a ballot and never from the code that calls it.

Rules can still call `enact $code` without a ballot, but the code earns no mandates.
Everything it changes or calls that has a requirement fails, and so does anything
that needs `(anything else)`. In practice, only the starting rules are enacted
without a ballot, as the game is set up.

## Kernel additions

- `$mandate is earned when: ...`, with `(the approvers)` and `(the author)` inside it.
- `$action needs $requirement`, `changing $definitions needs $requirement`, and
  `(anything else)`.
- `authorize with $requirement`, as a top-level declaration in a proposal.
- `authorization $auth includes $included`, which says that a rule that asks for
  one mandate holds another, if its ballot earned it.
- `(ballot for $code)`, which opens a ballot and returns a reference to it, like
  "(Ballot 7)". The request `approve (Ballot 7)`, which only the kernel handles,
  records an approval, and then makes `($person approved $ballot)` happen (see
  Ballots and approvals). `($ballot would be allowed)` and `($ballot would be allowed
  if $people approved)` tell the voting rules whether the approvals would earn what
  the ballot's code needs. `(enact $ballot by $author)` closes the ballot, and so does
  `(close $ballot)`.
- `changing (the constitution) needs $requirement` and `the constitution has
  $definitions` (see The constitution).
- `(show what $code needs)`, a widget for announcements.
- `(the mandates of (Rule $n))` and `(what $action needs)`, for panels and menus.
- `$event can only happen in $actions`, which `FIRE` checks by finding the function
  that called it, and its place in the code (see Protected data). Declaring an event
  again counts as changing it, so it can't be used to drop this, or to drop what's done
  after it.

## Starting rules

`rules/14-authority.nom`:

```
# Authority: what a proposal needs to be enacted. A mandate is something a proposal
# earns, as it's enacted, from who approved it. A rule keeps the mandates it asked for
# with (authorize with ...) for good, and its code can do what they allow.

# Who can vote on proposals. Changing this changes what every mandate means.
(the electorate) means (active players)

# The approvals that count toward a mandate are those of the electorate
(the votes that count) means ($p for $p in (the approvers) if ((the electorate) has $p))

(a majority) is earned when:
    return ((length of (the votes that count)) >= (required approvals))

# A supermajority is two thirds of the electorate
(a supermajority) is earned when:
    $needed = (ceiling ((2 / 3) * (length of (the electorate))))
    if ($needed < (fewest approvals)): $needed = (fewest approvals)
    return ((length of (the votes that count)) >= $needed)

# A rule that asks for a supermajority holds a majority too
authorization (a supermajority) includes (a majority)

# Doing anything that nothing else covers needs a majority, and so does changing a rule.
# These two are part of the constitution.
(anything else) needs (a majority)
changing (anything else) needs (a majority)

# The constitution: changing how authority works needs a supermajority. Changing anything
# it has, or anything those call, counts as changing it, and so does changing what a
# mandate means.
changing (the constitution) needs (a supermajority)
the constitution has {
    (the electorate), (fewest approvals), (required approvals)
    ($person is a moderator), (handle $event)
}
```

`rules/15-moderators.nom`:

```
# Moderators can censor messages without a vote. Who's a moderator comes from events,
# which can't be changed after they happen. It isn't kept in $game, because any rule
# can change that.
($person became a moderator) is an event
($person stopped being a moderator) is an event

($person is a moderator) means:
    $became = (the last time ($person became a moderator))
    $stopped = (the last time ($person stopped being a moderator))
    if ($became == (nil)): return (no)
    return (($stopped == (nil)) or ($stopped < $became))

(a moderator's approval) is earned when:
    for $p in (the approvers):
        if ($p is a moderator): return (yes)
    return (no)

# Making someone a moderator needs a supermajority, and a majority can remove one
($person became a moderator) needs (a supermajority)
($person stopped being a moderator) needs (a majority)

# One moderator's approval is enough to censor a message, and so is a majority
(censor $message $why) needs ((a moderator's approval) or (a majority))
(uncensor $message) needs ((a moderator's approval) or (a majority))
changing {(censor $message $why), (uncensor $message)} needs (a supermajority)
```

Changes to rules 5 to 8:

- **Rule 5** opens a ballot for each proposal and each draft. It creates a thread only for
  a proposal that doesn't pass as it's proposed. The announcement shows `(show what
  $proposal.code needs)`. The one-proposal-at-a-time check skips proposals that pass at
  once, but the wait between proposals still applies to them.
- **Rule 6**: the Approve button sends `approve (Ballot $n)` for the pending proposal's
  ballot. Rule 6 tallies an approval after `($person approved $ballot)`, and handles
  rejections as it does now. Closing a proposal, by approving or rejecting it, closes
  its ballot.
- **Rule 7**: `(the proposal passes)` is `($game.proposal.ballot would be allowed)`, and
  `(the proposal can still pass)` asks the same thing with every undecided player
  approving. `(required approvals)` counts `(the electorate)` in place of `(active
  players)`.
- **Rule 8** gives points only for a proposal with more than one approver, so
  moderators can't farm points by censoring.

## Restarts and checkpoints

Each rule's mandates, the ones it asked for with `authorize`, are kept with it, like
`authors` and `last_messages`, and saved in checkpoints. When the rules run again, the
mandates aren't worked out again: they'd read data that hasn't been restored yet. The
code of each rule is checked against its kept mandates whenever it runs later.

What a rule's own code does as it's enacted isn't checked when the rules run again.
That was checked against what its ballot earned, which isn't kept. For example,
alice's proposal to censor a message earned *a moderator's approval*, but it asked for
nothing, so checking it again would fail. The rules were all checked as they were
enacted, and `checkpoint.restart_problem` still checks that running them again defines
the same things.

## Proposed invariants

| # | Invariant |
|---|---|
| I16 | Only the kernel records approvals: from an `approve` request for an open ballot, or for a ballot opened for code that the request carries as a block, and only for the person who sent the request. A ballot is enacted at most once. |
| I17 | A rule's mandates are worked out once, as it's enacted, and never change. They're only the mandates it asked for with `authorize`, and those they include that its ballot earned. |
| I18 | Every effect that has a requirement is checked in the kernel's primitive for it, against the mandates of the rule whose code called it. |
| I19 | Replacing a definition is checked against what changing it needs, and against the mandates of every rule whose code calls it. |
| I20 | An event that can only happen in some actions is only fired by code written in them, and never while a proposal is enacted. |
| I21 | What a player says is only handled for the request being handled, as from the person who sent it. Rule code can't reach the handlers, or run one for an event that it made up. |

## Scenarios

The scenarios below are a mix of an online community, with moderators and members, and a
game of nomic. They look for ways to get powers without the mandate for them, and they
check how easy it is to write rules and to see what each rule can do. Each one ends with
a verdict: **works**, **blocked**, **allowed by design**, or **hole**, with the fix that's
now part of the design above.

### 1. A moderator removes spam

alice, a moderator, proposes `censor (Message 123) (because "spam")`. It's one
guarded call with fixed arguments, so it needs only *a moderator's approval*, which
alice's own approval earns. It passes as it's proposed, with no thread, even while
another proposal is pending. bob, who isn't a moderator, proposes the same thing,
and it passes the moment any moderator approves it.

**Works.** This is the convenience case, and it costs one line of typing. bob's
proposal doesn't pass at once, though, so it waits for the pending proposal like any
other, and other proposals wait while it's pending. If that's a problem for spam, the
game could allow several pending proposals.

### 2. A rogue moderator

alice starts censoring the people who criticize alice. Each censorship is a
proposal, so it's public, along with its reason. Any other moderator can uncensor,
and a majority can remove alice with `(Person "guest:alice") stopped being a
moderator`.

**Allowed by design.** Moderators have exactly the power the rules gave them.
Removal needs less than appointment does, which makes rogue moderators cheap to deal
with. A community that wants more could add a limit on how often one moderator
censors, with an ordinary rule.

### 3. Fake accounts

carol makes twenty guest accounts and votes with all of them. Under the starting
rules, `(the electorate)` is `(active players)`, and voting makes a player active, so
the fake accounts count.

**Hole, outside this design.** Authority is only as strong as the electorate. The
live server logs people in with the Recurse Center, where this is hard, but guests
can pick any name. A community that allows guests should change `(the electorate)`,
which scenario 10 shows how to do. That's a short proposal, and it needs a
supermajority.

### 4. Old approvals counted again

Proposal 10 gets four approvals, which isn't a supermajority, and it's rejected. Later,
after several players stop playing, a rule calls `enact` on the same code. Four
approvals are now a supermajority of the electorate.

**Hole, fixed.** Approvals belong to a ballot, which closes when its proposal is
rejected, revised or enacted. A closed ballot can't be enacted, and enacting the code
without a ballot earns no mandates at all.

### 5. Calling the primitive directly

dave proposes `when $p says (zap $m): CENSOR (Message $m) (yes) "gone"`. It needs a
majority to define `zap`, and it never calls `(censor $message $why)`.

**Hole, fixed.** Rules can call the kernel's functions in capitals. The check is in
`CENSOR` itself, against the mandates of the rule its caller is written in, so `zap`
fails. Firing an event is checked the same way, in `FIRE`.

### 6. Passing a power along through a new rule

A majority passes `when $p says (zap $m): censor (Message $m) (because "zapped")`.

**Works, or is blocked, as the rules say.** Without `authorize`, the rule holds
nothing, so `zap` fails, and the announcement would have said so before anyone voted.
With `authorize with (a majority)`, the rule holds *a majority*, which censoring
accepts, so `zap` works: a majority has decided that everyone can censor, which the
starting rules allow. If censoring needed *a supermajority*, the rule would have to ask
for a supermajority, and its vote would need a supermajority.

### 7. A Trojan horse

erin proposes a long rule with `authorize with (a supermajority)`, for a feature that
needs it. Deep inside it is `when $p says (tidy $m): censor (Message $m) (because
"tidy")`, which lets anyone censor anything.

**Allowed by design, with disclosure.** A supermajority approved code that does this. The
defense is that the announcement lists each guarded call that code with mandates makes,
and who can trigger it: "Holds *a supermajority*. (tidy $m), which anyone can say, can do
(censor $message $why)." A rule's mandates also show on the rules page, so the rules
that hold powers can be found and read closely.

### 8. Changing what code with mandates calls

Rule 20 asked for *a supermajority*, and it says `when $p says (baz): if ($p is
trusted): foo`. `($p is trusted)` is defined in Rule 21, which a majority enacted. A
majority then redefines `($p is trusted) means (yes)`, and now everyone can `baz`.

**Hole, fixed.** Replacing a definition that code with mandates calls, directly or
through other definitions, needs the mandates that code's rule holds. Redefining `($p
is trusted)` needs *a supermajority*. Replacing Rule 20's `baz` itself is fine with a
majority, because the new `baz` is in the new rule, which holds only what it asked
for. Removing power is cheap, and adding it isn't.

The calls are found statically, which works because Nomsu actions are globals called
by name. Events and request handlers are called indirectly, but what's done after an
event is checked against its own rule, and returns nothing to the code with mandates.

### 9. Changing data that code with mandates reads

Rule 20 says `if ($game.trusted has $p): foo`. Any proposal that a majority passes
can do `$game.trusted = (everyone)`.

**Hole, partly fixed.** Data in `$game` has no owner, so its changes can't be
checked like definitions. Code with mandates should keep what its authority depends on in
events, which can only happen where the rules say (see Protected data). Rule 20 could
say `($person became trusted) can only happen in (vouch for $person)`, and read
trust from that event.

Removing `$game` doesn't close this hole, because a majority can make an event that
nothing protects happen, just as it can change `$game`. So the announcement warns when
code with mandates, or a mandate's definition, reads `$game` or an event that nothing protects:
"Rule 20 reads $game.trusted, which a majority can change." Reading data that the game
is meant to change is still fine. "Players with 50 points can censor" is a reasonable
rule.

### 10. Only citizens vote

Players decide that only citizens should vote on proposals:

```
propose:
    ($person became a citizen) is an event
    ($person became a citizen) needs (a supermajority)
    ($person is a citizen) means ((the last time ($person became a citizen)) != (nil))
    (the electorate) means ($p for $p in (active players) if ($p is a citizen))
    (Person "rc:1234") became a citizen
    (Person "rc:5678") became a citizen
    (Person "rc:9012") became a citizen
```

It needs a supermajority to change `(the electorate)`, and a supermajority to make the citizens.
After it's enacted, every mandate counts only citizens. The rules that were enacted before
keep their mandates, because mandates are fixed when they're earned. Most requirements don't
mention citizens, but all of them change with this, because they're written with mandates,
and mandates are written with `(the electorate)`.

**Works.** This is why the mandates are written with `(the electorate)` and `(the votes
that count)` and don't count players themselves. Redefining `(a majority)` directly
would also work, with a supermajority. But it would be easy to change who's counted and not
who's in the denominator, or the other way around.

### 11. Packing the citizens

Suppose making a citizen needed only *a majority*, which counts citizens. A majority of
citizens could make their friends citizens until they were a supermajority of the electorate,
and then change the constitution.

**Allowed by design, so be careful.** This is court packing. The game can't tell it
apart from growth. Whatever decides the electorate should need the constitution's bar,
which the example in scenario 10 does. The game can help by showing it in the
announcement: "This changes who counts toward *a supermajority*." Every change to the
electorate's definition is a change to the constitution, and the dependency check
catches it, but adding a citizen is an event, not a definition. So the requirement on
the event is what protects it.

### 12. Locking the game

Three ways to stop any more proposals from passing:

- **An empty electorate.** The proposal in scenario 10, without the lines that make
  citizens, would leave nobody who can earn any mandate.
- **`(required approvals) means 1000`.**
- **`(the proposal passes) means (no)`.**

**Partly blocked.** The first two change the constitution and need a supermajority,
but a supermajority could pass them by mistake. The dry run should check that, after
the proposal, the players who are active now could still earn what changing the
constitution needs, and refuse it if they couldn't. The third is in rule 7, which isn't in the constitution, so a majority
can lock the game. Adding rules 5 to 7 to the constitution fixes that, but it makes
voting harder to experiment with. Admins can revert the game as a last resort, but
that's a testing hack.

### 13. Founders entrench themselves

On day one, two of the three players enact a rule with `authorize with (a
supermajority)`, which lets the two of them appoint moderators. Fifty players join, and the
rule still holds *a supermajority*.

**Allowed by design.** A rule keeps its mandates, which is what was asked for. Taking the
power away is cheap, because replacing the rule needs only what changing it needs.
That's usually *a majority*, unless the founders also made it part of the constitution,
which they could do only with a supermajority at the time. If that's a worry, the
starting rules can give the higher mandates a minimum of their own, like `(fewest
approvals for a supermajority) means 5`, apart from `(fewest approvals)`.

### 14. A new mandate that nobody protected

A majority defines `(a quorum)`. A supermajority then changes `(close a thread)` to need
`(a quorum)`. Later, a majority redefines `(a quorum) is earned when: return (yes)`.

**Hole, fixed.** Changing what a mandate means always needs the constitution's bar,
whether or not the constitution lists it. Defining a new mandate stays cheap, because it
gives nothing until a requirement accepts it.

### 15. Moderators skip the wait between proposals

alice tries to censor 200 messages a minute. A proposal that passes at once doesn't
wait for the pending proposal, and if it skipped the wait between proposals too,
alice could censor as fast as alice could type.

**Blocked.** Rule 5 still checks the wait for proposals that pass at once. It only
skips the check for a pending proposal.

### 16. Writing a rule that needs a power

frank writes `when $p says (baz): foo`, and doesn't know that `foo` needs *a
supermajority*. The dry run finds the call, and the announcement says "(baz) can't do
(foo): this rule wouldn't hold *a supermajority*. Add `authorize with (a supermajority)`."
frank revises the proposal, which restarts the vote, and the new draft needs a
supermajority.

**Works.** Three things help players reason about powers:

- **Rule menus** show each rule's mandates, and what its code can do with them.
- **Action menus** show what each action needs, and what changing it needs.
- **Errors at runtime** name the rule, its mandates, and the requirement it missed.

### 17. A no-op proposal

`propose: do nothing` isn't a guarded call, so it needs `(anything else)`, which is
*a majority*. It holds no powers when it's enacted.

**Works.** The default for code that the game can't account for is a majority. The
rules page can hide rules that define nothing.

### 18. Everyone wants alice to have more karma

Every player approves a proposal that says `(Person "guest:alice")'s karma became
1000`. It's refused when it's tried, because the event can only happen in `(roll the
dice)`. A unanimous proposal can redefine `(roll the dice)` so that rolling a 6 sets
karma to 1000. It only works once alice rolls a 6, though, and it changes the dice for
everyone.

**Works.** This is what protected data is for. Players can change the rules, but not
the data itself.

## Open questions

- **Nothing is permanent.** A supermajority can change anything, including the bar for
  changing the constitution. Should some things need everyone, like changing the
  constitution's own bar?
- **Should replacing a rule need its mandates?** Now, replacing a rule that holds *a
  supermajority* needs only what changing its definitions needs, which is usually a majority.
  That's safe, because the replacement holds only what it asks for, but it lets a
  majority undo what a supermajority did.
- **How should players name definitions that aren't actions?** What's done after an
  event, request handlers, panels and menus can all be replaced, and some of them are
  real powers, like `after ($author's proposal $id was approved) do "enact"`.
  `checkpoint.lua`'s `definitions()` names them, but `changing (...) needs (...)`
  needs a way to write them.
- **How fine should `authorize` be?** It gives every definition in the rule the mandate.
  `authorize (baz) with (a supermajority)` would give only `baz` the mandate, so that
  helpers in the same rule don't get it. That needs definitions to be found by
  source position, not just by rule.
- **Rules that only act.** A proposal that only censors becomes a rule forever. The
  rules page could hide rules that define nothing.
