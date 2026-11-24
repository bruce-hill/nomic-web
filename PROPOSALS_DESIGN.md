# Design: proposals and votes

This document describes how proposals are made, voted on and enacted. It replaced ballots
with proposals that the kernel tracked. The design is implemented, except that rule 3 now
keeps proposals in events in place of the kernel. KERNEL.md and AUTHORITY.md describe the
result.

## Goals

- There's one concept. A proposal is some sealed code that people vote on. The kernel
  tracks proposals. There are no referendums and no drafts.
- Every input to a vote is passed as an argument or recorded in an event. No code works out
  the current proposal from context. The one exception is a mandate's
  name in a requirement, like `(majority approval)`. In a requirement, a mandate's name
  checks the mandates being checked.
- The kernel is small. It seals code, decides whether code's requirements are met, and
  enacts code once. The rules own votes and deadlines.
- Everyone who can vote can vote on any open proposal until the proposal's deadline. Only
  yes and no votes count.
- Several proposals can be open at once, and a player can have several open proposals.

## The kernel

```nomsu
$prop = (a new proposal of $code)       # returns a reference, like (Proposal 3)
($value is a proposal)
(the code of $prop)
(the author of $prop)                   # a person, or nil
(the time $prop was made)
($prop is open)
(close $prop)

($prop would pass)                      # do the yes voters earn what the code needs now?
($prop would pass if $people voted yes) # the same, with some more yes voters
(what $prop needs)                      # the code's requirements, as lines of text
(enact $prop)                           # check again, run the code, close the proposal
(enact $code)                           # run plain code, which earns no mandates
```

- A proposal's row is {id, made_in_entry, made_at, author, code, closed_in_entry} (see
  lib/proposals.lua). Proposals are numbered from 1, and `(Proposal $id)` is clickable. The rules define a proposal's title, menu and panel.
- The kernel seals a proposal's code. Nothing can change the code after the proposal is
  made. So the code that's enacted is the code that people voted on.
- The kernel sets a proposal's author. The author is the person who sent the request that's
  being handled, but only if the request has the proposal's code as a code argument, like
  `propose: $code`. Otherwise, the proposal has no author. So no rule can make someone the
  author of code that they never sent.
- `(enact $prop)` makes the proposal's author the author of the new rule. A closed proposal
  can't be enacted. If the check or the code fails, the kernel undoes the code's changes,
  leaves the proposal open and raises the error, like `(enact $code)`.
- `(close $prop)` closes a proposal without enacting it. A closed proposal takes no votes.
- The kernel learns who voted yes by calling the rule action `(the "yes" voters on $prop)`.
  The kernel calls `(handle $event)` in the same way. Both actions are part of the
  constitution.

### Mandates

A mandate is a name for a test of a proposal's votes. The test is an ordinary action.
The test takes the proposal's votes. The votes format is {yes, no}, and each field is a
list of people:

```nomsu
($votes approve by a majority) means: ...
(majority approval) is when ($votes approve by a majority)
```

- The kernel calls the test by its stub, so a new definition of the test takes effect.
  Each mandate is part of the constitution, and so is everything that the mandate calls.
  So the mandate's test is part of the constitution too.
- A test takes exactly one argument.

### Requirements

Requirements are written as they are now:

```nomsu
(censor $message $why) needs ((moderator approval) or (majority approval))
changing (the constitution) needs (supermajority approval)
authorization (supermajority approval) includes (majority approval)
```

In a requirement, a mandate's name says whether the mandates being checked include it.

### What the kernel no longer has

- Referendums, their approver lists, `APPROVE` and the `approve of` request.
- Approving a referendum because a request has the referendum's code as a code argument.
  The same check now sets a proposal's author.
- `(the approvers)`, `(the author)`, `(the referendum)` and `self.earning`.
- `(enact $code by $author)`.

## Events

Each event's name says what each argument is.

| Event | Where it can happen | Purpose |
|---|---|---|
| `($person voted $vote on $prop)` | `(vote yes on $prop)`, `(vote no on $prop)`, `(attach the author's approval to $prop)` | A vote. `$vote` is "yes" or "no". |
| `($person made proposal $prop)` | anywhere | Announcements, and the list of open proposals |
| `(voting on $prop opened)` | anywhere | Showing the vote on a proposal that didn't pass right away |
| `(proposal $prop was approved)` | anywhere | An outcome |
| `(proposal $prop was rejected)` | anywhere | An outcome |
| `(proposal $prop was enacted)` | anywhere | Commentary and rewards |

Only the votes affect authority. The vote event is guarded with `can only happen in`. The other events only decide when the rules check a proposal. The kernel
checks the proposal again before it enacts the proposal.

## The rules

### Proposing (rule 3)

```nomsu
when $person says (propose: $code):
    check that $person can propose $code
    $prop = (a new proposal of $code)
    $problem = (try enacting $code)
    if $problem: fail "Your proposal has a problem: $problem"
    unless ($prop would pass if {$person} voted yes):
        check that the players could pass $prop
        voting on $prop opened
        schedule (check the outcome of $prop at its deadline) in (how long proposals stay open)

    $person made proposal $prop
    attach the author's approval to $prop
```

- The proposal is made before the trial. Then `($prop would pass)` reuses the trial's
  result, if the game hasn't changed since the trial.
- The author's approval comes last. The steps after an event run right away, and the vote's
  step decides the proposal. The proposal has to exist by then.
- Voting never opens on a proposal that the author's approval passes, and the proposal has
  no deadline.

### The author's approval (rule 4)

```nomsu
(attach the author's approval to $prop) means:
    unless ($prop is open): fail "$prop isn't open."
    $author = (the author of $prop)
    if ($author == (nil)): fail "$prop has no author."
    if ($author's vote on $prop): fail "The author has already voted on $prop."
    $author voted "yes" on $prop
```

Any code can call this action, but it can only cast the author's one yes vote. The kernel
sets the author only from the author's own request.

### Voting (rule 4)

```nomsu
when $person says (vote yes on $prop):
    check that $person can vote on $prop
    $person voted "yes" on $prop

when $person says (vote no on $prop):
    check that $person can vote on $prop
    $person voted "no" on $prop

after ($person voted $vote on $prop) do (check the outcome of $prop)

(the $vote voters on $prop) means ...the people who can vote and voted $vote
```

- A person can vote on a proposal if the proposal is open, the person can vote, the person
  hasn't voted on the proposal yet, and the proposal's deadline hasn't passed. Each person
  votes once.
- The buttons say "👍 Vote yes" and "👎 Vote no".

### Deciding (rule 5)

```nomsu
(check the outcome of $prop) means:
    unless ($prop is open): return
    if ($prop would pass):
        proposal $prop was approved
    ..else:
        unless ($prop would pass if (the people who can still vote on $prop) voted yes):
            proposal $prop was rejected

after (proposal $prop was approved) do (enact the approved proposal $prop)
(enact the approved proposal $prop) means:
    try: enact $prop
    ..if it fails with $problem:
        announce "⚠️ $prop was approved, but it couldn't be enacted: $problem"
        proposal $prop was rejected
        return

    proposal $prop was enacted

after (proposal $prop was rejected) do (close $prop)

after (proposal $prop was enacted) do (check the open proposals)
(check the open proposals) means:
    for $other in (the open proposals): check the outcome of $other

(the people who can still vote on $prop) means:
    ...the people who can vote and haven't voted, until the deadline, and nobody after it
```

- `($prop would pass)` counts everyone who can still vote as a no vote. So a proposal
  passes early only if the remaining votes couldn't stop it. At the deadline, only the yes
  and no votes count.
- `(the open proposals)` is the proposals that people made and that the kernel hasn't
  closed.
- Enacting or rejecting a proposal closes the proposal.
- Each proposal has its own timer, which checks the proposal's outcome at the deadline. If
  a rule makes the deadline later, the timer waits again. A timer does nothing for a closed
  proposal, so deciding a proposal doesn't cancel the proposal's timer.

### Authority (rule 10)

```nomsu
($person can vote) means (yes)
(fewest approvals) means 2

($votes approve by a majority) means:
    ...more yes votes than no votes, and at least (fewest approvals) yes votes

($votes approve by a supermajority) means:
    ...two thirds of the votes, and at least (fewest approvals) yes votes

(majority approval) is when ($votes approve by a majority)
(supermajority approval) is when ($votes approve by a supermajority)
authorization (supermajority approval) includes (majority approval)
(anything else) needs (majority approval)
changing (anything else) needs (majority approval)
changing (the constitution) needs (supermajority approval)

the constitution has {
    $person can vote, fewest approvals, $person is a moderator, handle $event
    the $vote voters on $prop, the people who can still vote on $prop
    attach the author's approval to $prop, vote yes on $prop, vote no on $prop
}
```

### Moderators (rule 11)

```nomsu
($votes include a yes from a moderator) means: ...
(moderator approval) is when ($votes include a yes from a moderator)
```

A moderator's yes vote earns moderator approval at once.

## Why votes can't be forged

| Attack | What blocks it |
|---|---|
| A rule makes a vote event happen for someone | `can only happen in`. Rule code can't run a player's request handler. Calling a handler's action only sends a request, and the game's sandbox ignores sent requests. Helpers, other handlers and steps after events can't make the event happen either. |
| A rule redefines a vote handler, or a helper that a handler calls | The handlers are in the constitution. So the change needs supermajority approval. |
| A rule adds a place where a vote can happen, or declares the vote event again | The vote event is part of the constitution, because the handlers make it happen. So the change needs supermajority approval. |
| A rule makes someone the author of code that they never sent | The kernel sets the author only when the request has the proposal's code as a code argument. |
| A rule attaches the author's approval twice | `(attach the author's approval to $prop)` fails if the author has voted. |
| A rule enacts other code with someone's votes | The kernel seals each proposal's code, and votes belong to one proposal. |
| A rule counts votes twice | `(enact $prop)` closes the proposal. A closed proposal takes no votes and can't be enacted. |
| A rule changes who can vote, or when voting ends | `($person can vote)` and `(the people who can still vote on $prop)` are part of the constitution. So the change needs supermajority approval. |

The first three rows were tested at commit 167f4b1. The test used a 7-player game and a
handler that's listed in the constitution:

| Change | What it needed |
|---|---|
| A different handler makes the vote event happen | It was blocked. |
| A helper that the handler calls makes the vote event happen | It was blocked. |
| A step after another event makes the vote event happen | No vote was recorded. |
| Rule code calls `(vote yes on $thing)` | No vote was recorded. The call only sent a request. |
| Redefine the handler | Supermajority approval |
| Redefine a helper that the handler calls | Supermajority approval |
| Add a place where the vote event can happen | Supermajority approval |
| Declare the vote event again | Supermajority approval |

## Concurrent proposals

The design keys everything by proposal, so several proposals can be open at once. Each
proposal has its own votes, timer and open state. A vote decides only
the vote's proposal.

### Limits

- A proposal is open from `(a new proposal of $code)` until the kernel closes the
  proposal. Nothing limits how often a player proposes.
- The open proposals panel (rule 8) shows a table of the open proposals. Players vote from
  each proposal's menu.

### Enacting changes the rules under open proposals

- The kernel keeps the result of trying each proposal's code. Each enactment throws away
  every kept result, because the rules that the code ran against have changed. The next
  check tries the code again.
- `(enact $prop)` checks the proposal again with the current rules. Rule 5 approves a
  proposal only right after `($prop would pass)`, so the check fails only if the code
  causes an error. In that case, rule 5 catches the error, announces the problem and
  rejects the proposal (see "Deciding").
- `($prop would pass)` always uses the current rules. A proposal that would pass before
  another enactment might not pass after the enactment, and the reverse is also true. So
  rule 5 checks every open proposal after each enactment.
- An enactment can break another open proposal's code. Players can still vote on the
  broken proposal. If the broken proposal is approved, enacting it fails, and rule 5
  rejects it.
- A run can use `try enacting` twice.

### Accepted behavior

- Two proposals can change the same action. If both pass, the proposal that's enacted later
  replaces the earlier change. A rule can warn voters when two open proposals change the
  same action, but the kernel doesn't prevent it.
- A change to `($person can vote)` applies to the votes on the open proposals too.
- Players who join during a vote can vote on the open proposals.

## Decisions

- The kernel numbers proposals. Players can't redefine the numbering.
- `($person can vote)` applies whenever votes are counted.
- A deadline is kept only in a timer.

## Known costs

- The kernel depends on the rule action `(the "yes" voters on $prop)`. A bad definition that
  passes would stop every proposal from passing, including a fix. The constitution's bar
  makes this unlikely.
- The rules decide when to check, reject and close proposals. Those rules aren't in the
  constitution, so a majority can change them. A majority could block a proposal that
  needs a supermajority, like by rejecting the proposal early. But no change to
  those rules can pass a proposal without votes.
- Any request with a code argument can make the sender a proposal's author. A majority
  could enact a handler for a request like `preview: $code` that proposes the code and
  attaches the sender's approval. The forged vote is one yes vote from the code's writer.
- Each vote runs every mandate's test, and each test reads the vote events. The kernel keeps
  the result of trying the code, but it doesn't keep the counts.

## Changes

- The kernel (`lib/kernel.nom`, `lib/sandbox.lua`): proposals replace referendums. Mandates
  become names for tests. `(a new proposal of $code)` sets the author from the request. The
  rule analysis (`lib/rule_analysis.lua`) learns the new form of a mandate. The game's
  database keeps the proposals (see "Implementation notes").
- Rule 3 proposes. Rule 4 votes. Rule 5 decides proposals. Rule 6 rewards proposals with more than one yes voter. Rule 8's panel shows
  "Vote yes" and "Vote no". Rule 9's guide explains voting. Rules 10 and 11 use the new
  mandates.
- KERNEL.md, AUTHORITY.md, STATE_MACHINES.md (I16 and the authority invariants) and
  README.md describe the new design.
- The tests cover each row of "Why votes can't be forged". They also check that proposals
  are decided independently, that a timer does nothing for a closed
  proposal, and that changing a mandate's test needs supermajority approval. Other tests
  check that an approved proposal that fails the final check is rejected, and that an
  enactment throws away the kept trial results.
- Old games won't replay. Run `make clean` before starting the server.

## Implementation notes

- The kernel wraps the starting rules' actions, like the actions of rules that are enacted
  later. Before, only enacted rules' actions were wrapped. So `can only happen in` didn't
  recognize a starting rule's helper, like `(attach the author's approval to $prop)`.
- In a game with one player, `(check that the players could pass $prop)` refuses every
  proposal that needs a vote.
- `(enact $prop)` closes the proposal while its code runs, so the code can't enact the
  proposal again. If enacting fails, the proposal is open again.
- Making a proposal works out the code's needs twice. The proposal's events change the
  game between the first check and the author's vote.
- The game's database keeps the proposals, in a `proposals` table beside the events (see
  lib/proposals.lua). Each row has the numbers of the entries that made and closed the
  proposal, so a revert can forget the proposals that it undoes and reopen the proposals
  that it undoes closing.
- The unfinished referendum attempt is in `git stash`, as "unfinished referendum
  redesign".
