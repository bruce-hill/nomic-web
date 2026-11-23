# Design: proposals, votes and electorates

This document describes how proposals are made, voted on and enacted. It replaces ballots
with proposals that the kernel tracks. The design is implemented. KERNEL.md and
AUTHORITY.md describe the result.

## Goals

- There's one concept. A proposal is some sealed code that people vote on. The kernel
  tracks proposals. There are no referendums and no drafts.
- Every input to a vote is passed as an argument or recorded in an event. No code works out
  the current proposal or the electorate from context. The one exception is a mandate's
  name in a requirement, like `(majority approval)`. In a requirement, a mandate's name
  checks the mandates being checked.
- The kernel is small. It seals code, decides whether code's requirements are met, and
  enacts code once. The rules own votes, electorates, threads and deadlines.
- Each electorate is fixed when its proposal is made. Players who come and go during a vote
  don't change the vote.
- Several proposals can be open at once. Each player can have one open proposal at a
  time. That limit is one rule check, so a later change can replace it.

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
- The kernel learns who voted yes by calling the rule action `(the yes voters on $prop)`.
  The kernel calls `(handle $event)` in the same way. Both actions are part of the
  constitution.

### Mandates

A mandate is a name for a test of a proposal's yes voters. The test is an ordinary action.
The test takes the yes voters and the proposal:

```nomsu
($voters are a majority on $prop) means: ...
(majority approval) is when ($voters are a majority on $prop)
```

- The kernel calls the test by its stub, so a new definition of the test takes effect.
  Each mandate is part of the constitution, and so is everything that the mandate calls.
  So the mandate's test is part of the constitution too.
- A test takes exactly two arguments. The kernel checks this when the mandate is declared.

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
| `($prop has electorate $people)` | `(record the electorate for $prop)` | The people who can vote on a proposal |
| `($person voted $vote on $prop)` | `(vote yes on $prop)`, `(vote no on $prop)`, `(attach the author's approval to $prop)` | A vote. `$vote` is "yes" or "no". |
| `($person made proposal $prop)` | anywhere | Announcements, and the list of open proposals |
| `(proposal $prop is discussed in thread $thread)` | anywhere | A proposal's thread, and the limit of one open proposal for each player |
| `(proposal $prop has problem $problem)` | anywhere | Whether an open proposal still works after an enactment |
| `(proposal $prop was approved)` | anywhere | An outcome |
| `(proposal $prop was rejected)` | anywhere | An outcome |
| `(proposal $old was replaced by proposal $new)` | anywhere | A revision. It isn't a rejection. |
| `(proposal $prop was enacted)` | anywhere | Commentary and rewards |

Only the electorate and the votes affect authority. Those two events are guarded with `can
only happen in`. The other events only decide when the rules check a proposal. The kernel
checks the proposal again before it enacts the proposal.

## The rules

### The electorate (rule 7)

```nomsu
(record the electorate for $prop) means:
    if (the last time ($prop has electorate (?))):
        fail "The electorate for $prop is already recorded."

    unless ((now) == (the time $prop was made)):
        fail "The electorate for a proposal is recorded when the proposal is made."

    $prop has electorate (the electorate for a new proposal by (the author of $prop))

(the electorate for a new proposal by $author) means:
    ...the active players and the author, if they can vote

(the electorate for $prop) means:
    the last time ($prop has electorate ?$people)
    return ($people or {})
```

- Any code can call `(record the electorate for $prop)`, but no caller can choose the
  electorate or when it's recorded. The helper works out the electorate from the policy, and
  only while the proposal is being made. It records the electorate only once.
- `($person can vote)` applies when the electorate is recorded. After that, the electorate
  never changes.
- A proposal without a recorded electorate has an empty electorate, so it can't earn
  majority approval.

### Proposing (rule 5)

```nomsu
when $person says (propose: $code):
    check that $person can propose $code
    $problem = (try enacting $code)
    if $problem: fail "Your proposal has a problem: $problem"
    $prop = (a new proposal of $code)
    record the electorate for $prop
    unless ($prop would pass if {$person} voted yes):
        check that $person can make an open proposal
        check that the electorate could pass $prop
        $title = (the title of $prop)
        proposal $prop is discussed in thread (new thread "Discussion for $title" about $prop)
        schedule (time out $prop) in (how long proposals stay open)

    $person made proposal $prop
    attach the author's approval to $prop
```

- The author's approval comes last. The steps after an event run right away, and the vote's
  step decides the proposal. The proposal has to exist by then.
- A proposal that the author's approval passes has no thread and no deadline. It doesn't
  count as the author's open proposal.

### The author's approval (rule 6)

```nomsu
(attach the author's approval to $prop) means:
    $author = (the author of $prop)
    if ($author == (nil)): fail "$prop has no author."
    if ($author's vote on $prop): fail "The author has already voted on $prop."
    $author voted "yes" on $prop
```

Any code can call this action, but it can only cast the author's one yes vote. The kernel
sets the author only from the author's own request.

### Voting (rule 6)

```nomsu
when $person says (vote yes on $prop):
    check that $person can vote on $prop
    $person voted "yes" on $prop

when $person says (vote no on $prop):
    check that $person can vote on $prop
    $person voted "no" on $prop

after ($person voted $vote on $prop) do "decide": check the outcome of $prop

(the yes voters on $prop) means ...the people in the electorate who voted "yes"
```

- A person can vote on a proposal if the proposal is open, the person is in the electorate
  for the proposal, and the person hasn't voted on the proposal yet. Each person votes once.
- The buttons say "Vote yes" and "Vote no".
- `approve` and `reject` without an argument aren't places where a vote can happen. They
  tell the player what to say instead.

### Deciding (rule 7)

```nomsu
(check the outcome of $prop) means:
    unless ($prop is open): return
    if ($prop would pass):
        proposal $prop was approved
    ..else:
        unless ($prop would pass if (the undecided voters on $prop) voted yes):
            proposal $prop was rejected

after (proposal $prop was approved) do "enact":
    try: enact $prop
    ..if it fails with $problem:
        announce "⚠️ $prop was approved, but it couldn't be enacted: $problem"
        proposal $prop was rejected
        return

    proposal $prop was enacted

after (proposal $prop was rejected) do "close":
    if ($prop is open): close $prop

after (proposal $prop was replaced by proposal $new) do "close":
    if ($prop is open): close $prop

after (proposal $prop was enacted) do "check the open proposals":
    for $other in (the open proposals): check the outcome of $other

(time out $prop) means:
    if ($prop is open):
        announce "⌛ Voting on $prop ran out of time."
        proposal $prop was rejected
```

- The undecided voters are the people in the electorate who haven't voted.
- `(the open proposals)` is the proposals that people made and that the kernel hasn't
  closed. Each player has at most one open proposal with a thread.
- Enacting, rejecting or replacing a proposal closes the proposal.
- Each proposal has its own timer. A timer does nothing for a closed proposal, so deciding a
  proposal doesn't cancel the proposal's timer.

### Revising (rule 5)

A revision is a new proposal in the old proposal's thread.

```nomsu
when $person says (revise $old: $code):
    check that $person can revise $old
    $problem = (try enacting $code)
    if $problem: fail "Your revision has a problem: $problem"
    $new = (a new proposal of $code)
    record the electorate for $new
    $thread = (the thread of $old)
    proposal $new is discussed in thread $thread
    proposal $old was replaced by proposal $new
    schedule (time out $new) in (how long proposals stay open)
    $person made proposal $new
    attach the author's approval to $new
```

- Only the old proposal's author can revise it, and only while it's open.
- A revision gets a new electorate. Players who came or went since the old proposal can
  change the new vote.
- A revision gets a fresh deadline, like any new proposal. The old proposal's timer does
  nothing, because the old proposal is closed.
- The limit of one open proposal for each player doesn't apply to a revision, since the
  revision closes the old proposal.
- Votes on the old proposal don't carry over. They belong to the old proposal.
- The thread keeps the title of the first proposal in the thread.

### Authority (rule 14)

```nomsu
($person can vote) means (yes)
(fewest approvals) means 2

($voters are a majority on $prop) means:
    ...more than half of the electorate for $prop, and at least (fewest approvals)

($voters are a supermajority on $prop) means:
    ...two thirds of the electorate for $prop, and at least (fewest approvals)

(majority approval) is when ($voters are a majority on $prop)
(supermajority approval) is when ($voters are a supermajority on $prop)
authorization (supermajority approval) includes (majority approval)
(anything else) needs (majority approval)
changing (anything else) needs (majority approval)
changing (the constitution) needs (supermajority approval)

the constitution has {
    $person can vote, fewest approvals, $person is a moderator, handle $event
    the yes voters on $prop, the electorate for $prop, record the electorate for $prop
    attach the author's approval to $prop, vote yes on $prop, vote no on $prop
}
```

### Moderators (rule 15)

```nomsu
($voters include a moderator on $prop) means: ...
(moderator approval) is when ($voters include a moderator on $prop)
```

A moderator votes only on proposals whose electorate includes the moderator. Someone who
becomes a moderator during a vote can act alone instead of voting.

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
| A rule picks a proposal's electorate | `(record the electorate for $prop)` works out the electorate from the policy, once, while the proposal is being made. The policy is part of the constitution. |
| A rule waits for players to leave before it records an electorate | The electorate is recorded only at the time the proposal was made. |
| A rule changes a pending proposal's electorate | The electorate is recorded only once, and only the helper can record it. |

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
proposal has its own electorate, votes, timer, thread and open state. A vote decides only
the vote's proposal.

### Limits

- Each player can have one open proposal with a thread. A proposal is open from `(a new
  proposal of $code)` until the kernel closes the proposal. That limit is the only limit
  on how often a player proposes.
- Bare `approve` and `reject` list the open proposals and say how to vote on the first one.
- The open proposals panel (rule 10) shows a table of the open proposals. Players vote from
  each proposal's menu.

### Enacting changes the rules under open proposals

- The kernel keeps the result of trying each proposal's code. Each enactment throws away
  every kept result, because the rules that the code ran against have changed. The next
  check tries the code again.
- `(enact $prop)` checks the proposal again with the current rules. Rule 7 approves a
  proposal only right after `($prop would pass)`, so the check fails only if the code
  causes an error. In that case, rule 7 catches the error, announces the problem and
  rejects the proposal (see "Deciding").
- `($prop would pass)` always uses the current rules. A proposal that would pass before
  another enactment might not pass after the enactment, and the reverse is also true. So
  rule 7 checks every open proposal after each enactment.
- Rule 5 tries each open proposal's code again after each enactment, before rule 7 checks
  the outcomes. The event `(proposal $prop has problem $problem)` records each change in
  the result. Rule 5 posts each problem in the proposal's thread. Rule 6 refuses votes on a
  proposal with a problem, and rule 7 doesn't decide it. The author can revise the
  proposal, or a later enactment can fix the problem.
- A run can use `try enacting` twice. Each enactment of a proposal in the run allows one
  more try for each proposal that's still open. So the tries after each enactment fit in
  the run that enacts, even when one enactment leads to others.

### Accepted behavior

- Two proposals can change the same action. If both pass, the proposal that's enacted later
  replaces the earlier change. A rule can warn voters when two open proposals change the
  same action, but the kernel doesn't prevent it.
- A proposal keeps the electorate from the time the proposal was made. Changes to `($person
  can vote)` by another proposal don't change an open proposal's electorate.

## Decisions

- The kernel numbers proposals. Players can't redefine the numbering.
- `($person can vote)` applies when an electorate is recorded, and electorates never change.
- Electorates can be a little stale, even for moderation.
- A revision gets a new electorate and a fresh deadline.
- A deadline is kept only in a timer.

## Known costs

- The kernel depends on the rule action `(the yes voters on $prop)`. A bad definition that
  passes would stop every proposal from passing, including a fix. The constitution's bar
  makes this unlikely.
- Each revision uses a new proposal number. Links to the old proposal show a replaced
  proposal.
- An author can keep a proposal open by revising it before the deadline. Each revision
  loses the old proposal's votes, so stalling costs the author votes.
- The rules decide when to check, reject and close proposals. Those rules aren't in the
  constitution, so a majority can change them. A majority could block a proposal that
  needs a supermajority, like by recording a problem for the proposal. But no change to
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
- Rule 5 proposes and revises. Rule 6 votes. Rule 7 records electorates and decides
  proposals. Rule 8 rewards proposals with more than one yes voter. Rule 10's panel shows
  "Vote yes" and "Vote no". Rule 11's guide explains voting. Rules 14 and 15 use the new
  mandates.
- KERNEL.md, AUTHORITY.md, STATE_MACHINES.md (I16 and the authority invariants) and
  README.md describe the new design.
- The tests cover each row of "Why votes can't be forged". They also check that a revision
  gets a fresh deadline and a new electorate, that a replaced proposal isn't counted as
  rejected, that proposals are decided independently, that a timer does nothing for a closed
  proposal, and that changing a mandate's test needs supermajority approval. Other tests
  check that an approved proposal that fails the final check is rejected, and that an
  enactment throws away the kept trial results.
- Old games won't replay. Run `make clean` before starting the server.

## Implementation notes

- The kernel wraps the starting rules' actions, like the actions of rules that are enacted
  later. Before, only enacted rules' actions were wrapped. So `can only happen in` didn't
  recognize a starting rule's helper, like `(record the electorate for $prop)`.
- In a new game, nobody is active yet. So the first proposal's electorate is only its
  author, and `(check that the electorate could pass $prop)` refuses the proposal. Players
  become active by talking first.
- A revision has to pass `(check that the electorate could pass $prop)` too. Otherwise a
  revision with a smaller electorate would replace the old proposal and then be rejected
  right away.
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
