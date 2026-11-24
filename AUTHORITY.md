# Authority

The rules say what mandate each change to the game needs. For example, changing the
constitution needs supermajority approval, a moderator can censor a message without a
vote, and any other rule change needs majority approval. The rules set these requirements,
so players can change them. The rules enforce them too, with primitives that the kernel
gives them: declarations, guards on actions, and a check that the kernel calls before each
enactment (see KERNEL.md). Rule 10 declares the requirements, rule 12 checks enactments and
rule 13 says what proposals need. Those actions are part of the constitution.

KERNEL.md lists the syntax, and STATE_MACHINES.md has the invariants of the authority
system (I16 to I21). This document explains how the pieces fit together, and why.

## Summary

- A **proposal** is some sealed code that people vote on. Rule 3 keeps each proposal in an
  event.
- Each proposal has an **electorate**, which is fixed when the proposal is made. Only the
  vote handlers can record a vote, and only the electorate's helper can record an
  electorate.
- A proposal's yes voters earn **mandates**, like *majority approval* or *supermajority
  approval*. The rules define each mandate's test.
- The rules say what each action **needs**, and what **changing** each action needs.
  `(anything else)` covers everything that no other requirement covers.
- A proposal passes once its yes voters earn everything that the proposal's code needs.
  The proposal's announcement lists those requirements.
- A rule's code holds only the mandates that the rule asked for with `authorize with`.
  The rule keeps those mandates for good, even as players come and go.
- Rule 10's guard checks a guarded action against the mandates of the rule whose code
  calls it. The guard checks whenever the code runs, not just as the rule is enacted.
- Data that only some code may change is kept in an event that can only happen in that
  code. No vote can make the event happen anywhere else.

## Proposals and votes

A proposal is some code that people vote on. A proposal is a reference, like "(Proposal
7)". Rule 3 keeps each proposal in an event, `($author proposed $code as $prop)`, and only
`(a new proposal of $code)` can make that event happen. Events never change, so the code
that's enacted is the code that people voted on. The author is the person who sent the
request that's being handled, but only if the request has the proposal's code as code,
like `(propose: $code)` (see `(the sender of the code $code)` in KERNEL.md). So no rule
can make someone the author of code that they never sent.

Rule 12 checks that enacted code is its proposal's code, with the proposal's author. Each
proposal becomes a rule at most once: rule 12 records the event
`(proposal $prop became rule $rule)`, and refuses a proposal that already has it.

The rules keep the votes and the electorates in events. Those events are guarded with
`can only happen in` (see rules 10 and 14):

```
($prop has electorate $people) can only happen in (record the electorate for $prop)
($person voted $vote on $prop) can only happen in {
    vote yes on $prop, vote no on $prop, attach the author's approval to $prop
}
```

- `(vote yes on $prop)` and `(vote no on $prop)` are what players say. Only a player's
  request can run them, so a vote is always for the person who sent the request. Rule
  code that calls `(vote yes on $prop)` only sends a request, and the game ignores it.
- `(attach the author's approval to $prop)` can only cast the author's one yes vote. Any
  code can call it, but the kernel sets the author only from the author's own request.
- `(record the electorate for $prop)` works out the electorate from the policy, once,
  while the proposal is being made. No caller can choose the electorate or when it's
  recorded.

The kernel learns who voted yes by calling the rules' action `(the "yes" voters on $prop)`.
All of these actions are part of the constitution. So changing them, or anything that
they call, needs the constitution's bar.

A proposal is open until it's decided. A proposal is decided when it becomes a rule, is
rejected, times out, can't be enacted, or is rescinded by its author. The action that
decides a proposal makes the decision's event happen and then closes the proposal, like
`(proposal $prop timed out)` and then `(voting on $prop closed)`. Rule 14 limits these
events to the actions that decide proposals, and each of those actions checks the
proposal first. For example, `(time out $prop)` does nothing before the proposal's time
is up. Any rule can run any action through a listener, so the actions can't trust their
callers. Enacting a proposal closes it, so its votes only count once.

The kernel's `(handle $event)` only handles the request that's being handled. So a rule
can't make up a request, like one from someone else, to vote.

## Mandates

A mandate is a name for a test of a proposal's yes voters:

```
($voters are a supermajority on $prop) means:
    $two_thirds = (ceiling ((2 / 3) * (length of (the electorate for $prop))))
    return (at least $two_thirds of $voters on $prop)

mandate "supermajority approval" is earned when
..(action: $voters are a supermajority on $prop)
```

The test is an ordinary action with two arguments. Rule 12 calls the test with a
proposal's yes voters and the proposal. Requirements name mandates by their names.

Defining a new mandate only needs what `(anything else)` needs. A new mandate gives
nothing until some requirement accepts it. Changing an existing mandate, or its test,
always counts as changing the constitution.

## Requirements

```
calling (action: censor $message $why) needs {"moderator approval", "majority approval"}
changing (actions: censor $message $why, uncensor $message) needs {"supermajority approval"}
calling "anything else" needs {"majority approval"}
changing "anything else" needs {"majority approval"}
```

A requirement is a list of mandates. Holding any one of them meets the requirement, and
an empty list is met by anyone. `calling $action needs $mandates` is checked as the action
is called. `changing $actions needs $mandates` is checked as the actions are defined
again. Declaring either kind of
requirement for an action counts as changing that action. So lowering a requirement
needs what changing the action already needs.

A proposal needs what `(anything else)` needs, unless each statement in the proposal has a
requirement of its own. A definition's requirement is the requirement for changing what
the definition defines. A call has a requirement of its own if the call is to an action
that needs something, with arguments that are written out. `censor (Message 123) (because
"spam")` is an example. Nothing can be hidden in written-out arguments, so such a call only
needs what the called action needs. This exception lets a moderator's censorship pass
without a vote. Changing a definition that isn't an action, like a panel, a menu or what's
done after an event, needs what changing `(anything else)` needs.

A requirement on an ordinary action is only a gate. Suppose calling `(foo)` needs
supermajority approval, and `foo` only does what any code can do. Then a majority can copy the
body of `foo` into a new action. Requirements protect power that comes from the kernel's
own actions, like `(censor $message $why)`, or from events that can only happen in some actions.

## The constitution

```
changing "the constitution" needs {"supermajority approval"}
the constitution has (
    actions:
        $person can vote, fewest approvals, $person is a moderator, handle $event
        the $vote voters on $prop, the electorate for $prop, record the electorate for $prop
        attach the author's approval to $prop, vote yes on $prop, vote no on $prop
        check the enactment, check the guarded call of $stub by $rule in $place $enacting
        ...
)
```

The requirement for changing the constitution is called "the constitution's bar". These
are the parts of the constitution:

- what `the constitution has` lists;
- every mandate and its test;
- the two declarations for `(anything else)`;
- the two declarations above;
- everything that any of those call, and what those call, and so on.

So changing something that the constitution depends on counts as changing the
constitution. For example, `(record the electorate for $prop)` calls `(active players)`.
Changing `(how long players stay active)` needs supermajority approval. Rule 12 finds
these dependencies with the kernel's call graph. So the list only needs to name the actions
that players think of as the constitution.

## Rules that hold mandates

A rule asks for the mandates that its code holds:

```
propose:
    authorize with {"majority approval"}
    when $p says (baz): foo
```

The proposal has to earn the requirement in `authorize with`. The rule holds the mandates
in the requirement that the proposal earned, and keeps them for good. A rule that two of
three players authorized with supermajority approval still holds supermajority approval
after fifty more players join. Each mandate that a rule holds is an event, `($rule holds
mandate $mandate)`, which only `(check the enactment)` can make happen. So the rules don't
recompute the mandates when the rules run again.

A rule's code holds only the mandates that the rule asked for. Rule 12 doesn't keep the
mandates that the proposal needed in order to be enacted. So a unanimous vote on a
harmless rule doesn't give it powers that nobody discussed. Rule 10 also says which
mandates include which:

```
mandate "supermajority approval" includes mandate "majority approval"
```

A rule that asks for supermajority approval holds majority approval too, if its proposal
earned both.

### Which rule's code is running

A guarded action is checked against the mandates of the rule whose code calls it. The
kernel wraps each function that a rule defines. While the function runs, the wrapper keeps
the rule's number on a stack. The kernel also keeps the rule's number there while the
rule's own code is enacted. Lua's stack can't tell which rule's code is running, since a
tail call like `(return (censor ...))` leaves out the caller.

The kernel's own functions check what they need. `(censor $message $why)` checks what
censoring needs, and `(kernel fire $stub $...)` checks what an event needs. So calling `(kernel fire $stub $...)`
directly doesn't skip the checks. An action that a rule defines, and that needs something, is checked by the
action's wrapper.

The starting rules hold no mandates. The starting rules declare the requirements, and
the code that uses guarded actions comes from proposals.

### Protecting what a rule's code uses

Suppose a rule that holds a supermajority says `if ($p is trusted): foo`. If a majority
could redefine `($p is trusted) means (yes)`, the rule's code would do more than the
supermajority agreed to. So changing anything that the code of a rule with mandates
calls, directly or not, needs every mandate that the rule holds.

Replacing the rule's own entry point, like `baz` above, only needs what changing `baz`
needs. The new `baz` belongs to the new rule, which only holds what it asked for. So
removing a power is cheap, and adding one isn't.

## How a proposal goes

1. **Making the proposal.** Proposing makes a proposal of the code. The kernel sets the
   proposal's author, and rule 5 records the proposal's electorate.
2. **Trying the code.** `try enacting` runs the code and undoes its changes. The trial
   finds problems, like code that wouldn't work the same after a restart. The trial also
   notes the code's requirements. The code's requirements are the requirements of the
   guarded actions that the code calls, the requirement for changing each thing that the
   code changes, and the requirement of `(anything else)`.
3. **Passing immediately.** If the author's vote would already earn what the code needs,
   the proposal passes as soon as the author proposes it. That proposal has no thread. A
   moderator's censorship works this way.
4. **The announcement.** Otherwise, the proposal gets a thread. If the electorate
   couldn't pass the proposal, proposing fails, and the author hears why. A player can
   have several open proposals. The announcement says what the proposal needs, like
   "Changing `winning points` needs `majority approval`." The announcement also warns
   about mandates. One warning is for a definition that calls something that the rule
   wouldn't hold the mandate for. Another is for mandates that the code asks for but
   doesn't use.
5. **The author's vote.** The author's yes vote comes last, after the proposal's events.
   Each vote can decide the proposal right away.
6. **Voting.** The proposal passes once its yes voters earn what the proposal needs. The
   proposal is rejected once it couldn't pass, even if everyone in the electorate who
   hasn't voted voted yes. Voting closes after a week.
7. **Enactment.** Enacting the proposal checks every requirement again, since the game may
   have changed since the trial. If the proposal didn't earn the requirements, or the code
   fails, the enactment does nothing, and rule 5 rejects the proposal. Each enactment
   changes the rules, so rule 5 checks the outcome of every open proposal afterward.

Rule 13 finds the requirements for enacting some code from the kernel's report of what the
code does (see `(the effects of enacting $code)` in KERNEL.md). The kernel makes the report
by running the code and undoing its changes. The code runs with limits that don't depend
on time, so replays get the same answer. The kernel keeps the report while the game stays
the same. The trial, the check
for passing immediately and the check of the electorate share one run of the code. The
proposal's events change the game, so the author's vote and the announcement share a
second run.

If the code fails now, rule 13 can't find the code's requirements. Then the code needs
what `(anything else)` needs. The proposal is still voted on, and enacting it reports the
failure.

A requirement is checked as it was before the code ran. So a proposal can't lower a
requirement and then rely on the lower one. Code that's enacted without a proposal earns
no mandates, so it can't do anything that needs a mandate.

## Protected data

Some data should only change in one way, whatever anyone votes for. For example, karma
might only change when a player rolls the dice. Rules keep data like that in an event
that can only happen in some actions:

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

`(kernel fire $stub $...)` checks that the code making the event happen is in one of the named actions, or in
a local action inside one of them. This isn't a mandate, so no vote can make the event
happen anywhere else. A proposal that says `(Person "guest:alice")'s karma became 1000` is
refused, even if everyone votes yes on it. Code that runs after another event can't make
the event happen either.

Players can still change how karma changes. Declaring the event again, or changing where
the event can happen, counts as changing each action that's named, before and after.
Redefining `(roll the dice)` counts as changing `(roll the dice)` too. A changed rule only
takes effect when someone uses it later. Enacting a proposal can change how data changes,
but can't change the data itself.

The actions that make the event happen should be actions that players say. Only a player's
request can run an action that players say. In the game's sandbox, calling `(roll the
dice)` only sends a request, which the game ignores. Suppose an ordinary action, like
`(adjust $player's karma by $n)`, could make the event happen. Then a proposal could
schedule a call of that action, and the timer would make the event happen. So helpers
should be local actions inside what players say.

Reading the data is fast. The events table has an index on each event's stub with each
argument position, so `(the last time ...)` is an indexed lookup. The event says what the
value *became*, not how much it changed, so the latest value takes one lookup. Reading
everyone's karma, like for a scoreboard, takes one query per player.

### All of the game's data is in events

Rules can't keep data in variables. The starting rules keep points, the winner,
proposals, votes, and who's a moderator in events. Events that nothing protects work like
ordinary data, and any majority can make them happen. Events that can only happen in some
actions are protected data. Events also give the data a history, and other rules can
react to changes with `after`.

The events table is never pruned. Rules can query any part of the history. For example,
`(the open proposals)` looks at every proposal ever made. Each event's stub is kept once,
as a number in a table of its own, which keeps the record small.

An event has at most 8 arguments, and each piece of text in an event is at most 1024
bytes. Structured data, like a game board, is awkward to keep in events.

## The starting rules

Rule 10 defines authority:

- `($person can vote)` is yes for everyone. A rule can change who can vote, like only
  citizens.
- `(at least $needed of $voters on $prop)` counts the voters in the proposal's electorate.
  The count it needs is never less than `(fewest approvals)`, which is 2. So nobody can
  pass a proposal alone.
- *Majority approval* is more than half of the electorate. *Supermajority approval* is two
  thirds of the electorate, and a rule that asks for supermajority approval holds majority
  approval too.
- `(anything else)` needs majority approval, and so does changing `(anything else)`.
- Changing the constitution needs supermajority approval.

Rule 11 makes moderators. Who's a moderator comes from events. Making someone a moderator
needs supermajority approval, and stopping someone from being a moderator needs majority
approval. *Moderator approval* is enough to censor or uncensor a message. A moderator only
counts on a proposal whose electorate includes the moderator. Someone who becomes a
moderator during a vote can act alone instead.

Rules 3 to 6 make proposals and decide them:

- **Rule 3** makes proposals. A proposal that passes immediately has no thread.
- **Rule 4** keeps votes as the event `($person voted $vote on $prop)`. Each person votes
  once on each proposal. The buttons say `vote yes on (Proposal $n)` and `vote no on
  (Proposal $n)`.
- **Rule 5** records electorates and decides proposals. The electorate for a proposal is
  the active players and the author, if they can vote. A proposal passes once `($prop
  would pass)`. A proposal can still pass if `($prop would pass if $undecided voted yes)`.
  Each proposal has a timer that rejects it after a week.
- **Rule 6** gives points only for a proposal with more than one yes voter. So a moderator
  can't earn points by censoring.

## Scenarios

These scenarios look for ways to get powers without a mandate. The scenarios also check
how easy it is to write rules, and to see what each rule can do. Each scenario ends with
one of these verdicts: **works**, **blocked**, **allowed by design**, or **open**, for
problems that the game doesn't handle yet.

### 1. A moderator removes spam

alice is a moderator, and proposes `censor (Message 123) (because "spam")`. The proposal
only calls a guarded action with written-out arguments. So the proposal only needs
*moderator approval*, which alice's own vote earns. The proposal passes
immediately, with no thread, even while other proposals are open.

bob isn't a moderator, and proposes the same thing. bob's proposal passes as soon as a
moderator in the proposal's electorate votes yes on it. Until then, bob's proposal is
open like any other, and bob can't make another proposal.

**Works.** The convenience case costs one line of typing.

### 2. A rogue moderator

alice starts censoring the people who criticize her. Each censorship is a proposal, so
everyone sees the censorship and its reason. Any other moderator can uncensor a message. A
majority can remove alice with `(Person "guest:alice") stopped being a moderator`.

**Allowed by design.** Moderators have exactly the power that the rules give them.
Removing a moderator needs less than appointing one, so a rogue moderator is cheap to deal
with.

### 3. Fake accounts

carol makes twenty guest accounts and votes with all of them. Under the starting rules,
everyone can vote, so the fake accounts count.

**Open.** Authority is only as strong as the electorate. The live server logs people in
with the Recurse Center, but guests can pick any name. A community that allows guests
should change `($person can vote)`, which needs a supermajority.

### 4. Old votes counted again

Proposal 10 gets four yes votes, which isn't supermajority approval, so it's rejected.
Later, several players stop playing. A rule enacts the same code again.

**Blocked.** Votes belong to a proposal. Rejecting proposal 10 closed it, and a closed
proposal can't be enacted. Enacting the code without a proposal earns no mandates. Each
electorate is also fixed when its proposal is made, so players who leave don't shrink it.

### 5. Calling the kernel's function directly

Suppose the event `($person became trusted)` needs `(everyone's approval)`. dave proposes
`when $p says (trust $q): kernel fire "1 became trusted" $q`. The proposal makes the
event happen without writing the event as a call.

**Blocked.** The kernel calls the event's guard before `(kernel fire $stub $...)` records
the event, and the guard checks what the event needs against the mandates of the rule
whose code calls it. The kernel guards `(censor $message $why)` the same way. dave
can't replace `(kernel fire $stub $...)` either, since rules can't redefine the kernel's
internals (see KERNEL.md).

### 6. Passing a power along through a new rule

A majority passes `when $p says (zap $m): censor (Message $m) (because "zapped")`.

**Works, as the rules say.** Without `authorize`, the rule holds nothing, so `zap` fails.
The announcement warns about the failure before anyone votes. With `authorize with
(majority approval)`, the rule holds majority approval, which censoring accepts. Then
`zap` works, since a majority decided that everyone can censor.

### 7. A Trojan horse

erin proposes a long rule with `authorize with {"supermajority approval"}`, for a feature
that needs supermajority approval. Deep inside the rule is `when $p says (tidy $m): censor
(Message $m) (because "tidy")`, which lets anyone censor anything.

**Allowed by design.** A supermajority approved the code. The announcement shows the code,
but it doesn't yet list each guarded call that a rule with mandates makes (see below).

### 8. Changing what a rule with mandates calls

Rule 20 holds a supermajority, and says `when $p says (baz): if ($p is trusted): foo`.
Rule 21 defines `($p is trusted)`, and a majority enacted Rule 21. A majority then
proposes `($p is trusted) means (yes)`.

**Blocked.** Changing what Rule 20's code calls needs every mandate that Rule 20 holds, so
the proposal needs a supermajority.

### 9. Changing data that a rule with mandates reads

Rule 20 holds a supermajority, and says `if (the last time ($p became trusted)): foo`.
Nothing protects `($p became trusted)`, so any rule that a majority passes can make that
event happen.

**Open.** A rule with mandates should keep the data its authority depends on in events
that can only happen where the rules say. Rule 20 could say `($person became trusted) can
only happen in (vouch for $person)`. The game doesn't yet warn when code with mandates
reads events that nothing protects.

### 10. Only citizens vote

Players decide that only citizens should vote:

```
propose:
    ($person became a citizen) is an event
    calling (action: $person became a citizen) needs {"supermajority approval"}
    ($person is a citizen) means ((the last time ($person became a citizen)) != (nil))
    ($person can vote) means ($person is a citizen)
    (Person "rc:1234") became a citizen
    (Person "rc:5678") became a citizen
    (Person "rc:9012") became a citizen
```

Changing `($person can vote)` changes the constitution, so the proposal needs a
supermajority. Making the citizens needs a supermajority too. After the proposal passes,
each new proposal's electorate has only the active citizens. The proposals that are open
keep their electorates, and the rules enacted earlier keep their mandates.

**Works.** Every electorate comes from `(record the electorate for $prop)`, which uses
`($person can vote)`. So one change to who can vote changes every later vote together.

### 11. Packing the citizens

Suppose that making a citizen only needed a majority of citizens. Then a majority could
make their friends citizens until they had a supermajority, and then change the
constitution.

**Allowed by design, so be careful.** This is court packing, and the game can't tell it
apart from growth. Whatever decides the electorate should need the constitution's bar, as
in scenario 10. Making a citizen is an event, not a definition, so the requirement on the
event is what protects it.

### 12. Locking the game

Three proposals could stop any more proposals from passing:

- the citizens proposal from scenario 10, without the lines that make citizens, which
  leaves nobody who can vote;
- `(fewest approvals) means 1000`;
- `(check the outcome of $prop) means: do nothing`.

**Open.** All three change the constitution, so they need a supermajority. A
supermajority could still pass one by mistake. Admins can revert the game, but
reverting is only meant for testing.

### 13. Founders entrench themselves

On day one, two of the three players enact a rule with `authorize with {"supermajority
approval"}`.
The rule lets those two players appoint moderators. Fifty players join, and the rule still
holds a supermajority.

**Allowed by design.** A rule keeps its mandates. Taking the power away is cheap, since
replacing the rule only needs what changing its definitions needs.

### 14. A new mandate that nobody protected

A majority defines `(quorum approval)`. A supermajority then changes `(close a thread)` to
need `(quorum approval)`. Later, a majority proposes a new test for `(quorum approval)`
that always says yes.

**Blocked.** Changing an existing mandate or its test always needs the constitution's bar.

### 15. Writing a rule that needs a power

frank proposes `when $p says (baz): foo`, and doesn't know that `foo` needs a
supermajority. The announcement warns: "(baz) calls (foo), which needs (supermajority
approval). This rule wouldn't hold that, so the call would fail. To let it, add `authorize
with {"supermajority approval"}`." frank amends the proposal, and the new proposal needs
supermajority approval.

**Works.** If frank's rule is enacted anyway, the error from calling `foo` names the rule,
its mandates, and the requirement.

### 16. A rule that asks for more than it uses

A proposal says `authorize with {"supermajority approval"}`, but its code calls nothing that
needs a mandate. The rule would gain no power. But everything the rule's code calls would
need a supermajority to change.

**Works.** The announcement warns: "It asks for (supermajority approval), but calls
nothing that needs it."

### 17. A no-op proposal

`propose: do nothing` isn't a call of a guarded action, so the proposal needs what
`(anything else)` needs, which is majority approval. The rule holds no mandates.

**Works.** Code that the game can't account for needs majority approval.

### 18. Everyone wants alice to have more karma

Every player votes yes on a proposal that says `(Person "guest:alice")'s karma became
1000`.

**Blocked.** Trying the proposal fails, since the event can only happen in `(roll the
dice)`. A proposal can redefine `(roll the dice)` so that rolling a 6 sets karma to 1000.
The new definition only helps once alice rolls a 6, and it changes the dice for everyone.

## What isn't built yet

- **Showing powers.** Rule menus could show each rule's mandates, and what its code can do
  with them. Action menus could show each action's requirement, and the requirement for
  changing it.
- **Disclosing guarded calls.** An announcement could list each guarded call that a rule
  with mandates makes, and who can trigger the call (scenario 7).
- **Warning about unprotected data.** An announcement could warn when code with mandates,
  or a mandate's definition, reads events that nothing protects (scenario 9).
- **Refusing locks.** The dry run could refuse a proposal that would leave the current
  players unable to change the constitution (scenario 12).

## Open questions

- **Nothing is permanent.** A supermajority can change anything, including the
  constitution's bar. Should some things need everyone?
- **Should replacing a rule need the rule's mandates?** Replacing a rule that holds a
  supermajority only needs what changing the rule's definitions needs, which is usually a
  majority. Replacing a rule this way is safe, since the replacement only holds the
  mandates that it asks for. But a majority can then undo the work of a supermajority.
- **How should players name definitions that aren't actions?** Code that runs after an
  event, request handlers, panels and menus can all be replaced. Some of these definitions
  are real powers, like `after (proposal $prop was approved) do (enact the approved
  proposal $prop)`. The action that a listener does is an ordinary action, so players can
  give the action a requirement of its own. But adding or removing a listener, a panel or
  a menu needs what changing `(anything else)` needs.
- **How fine should `authorize` be?** `authorize` gives every definition in the rule the
  mandates. `authorize (baz) with (supermajority approval)` would give only `baz` the
  mandate, so that helpers in the same rule don't get it.
