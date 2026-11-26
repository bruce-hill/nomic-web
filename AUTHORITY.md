# Authority

The rules say what each change to the game needs. rules/05-authority.nom defines the
authority system with the kernel's declarations, guards and `(check the enactment)` (see
KERNEL.md). The rules set every requirement, so players can change them.

## Summary

- A **mandate** is a name, like *majority approval* or *recording votes*.
- A proposal's votes **earn** some mandates. `(the mandates that $votes earn)` decides
  which ones, like *majority approval* and *supermajority approval*.
- Rules **grant** mandates to actions, like
  `grant {"recording votes"} to (action: vote yes on $prop)`. A granted mandate doesn't
  have to be one that votes earn.
- An action can **need** mandates, like
  `calling (action: censor $message $why) needs {"majority approval"}`. Holding any one of
  the mandates is enough.
- An action's code can call an action that needs a mandate only if the calling action
  holds the mandate. A proposal's own code can call the action only if the proposal's
  votes earn the mandate.
- The **constitution** is every action with a grant, and everything that those actions
  use. Changing the constitution needs supermajority approval. So does every grant and
  every requirement.
- Any other code needs majority approval, which is `(the default requirement)`.

## Mandates

`(the mandates that $votes earn)` returns the set of mandates that some votes earn. The
votes format is {.yes, .no}, and each field is a list of people. More yes votes or fewer no
votes must never lose a mandate. Otherwise, a proposal could pass early and still fail at
its deadline.

To let votes earn another mandate, redefine `(the mandates that $votes earn)` with one more
line, like
`if ($votes include a yes from a moderator): $earned."moderator approval" = (yes)`.

A mandate that no vote earns is a power that only grants give. *Running proposals* is one.
No proposal's own code can call an action that needs only such mandates.

## Requirements and grants

`calling $actions needs $mandates` declares a requirement and a guard for each action. The
kernel calls the guard, `(check the call of $stub by $rule in $place $enacting)`, before
each call of the action. `$place` is the action whose code makes the call. The guard lets
the call through if `$place` holds one of the mandates.

`grant $mandates to $actions` gives each action some mandates. A new grant for an action
replaces the action's old grant. The grant applies to anything that the action's own code
calls. It doesn't pass to the actions that it calls. A listener's action runs in its own
place. So a listener can't use the mandates of the action that made the event happen.

## What a proposal needs

`(the needs of enactment report $report)` works out what some code needs from the kernel's
report of a trial run. A need is satisfied by any one of its mandates.

- The code needs `(the default requirement)`, unless each statement is a call with its
  arguments written out and a requirement of its own. So a proposal like
  `censor (Message 42) (because "spam")` needs only what censoring needs.
- Each call of an action with a requirement at the code's top level needs the
  requirement.
- Changing a part of the constitution needs
  `(the requirement for changing the constitution)`.
- Declaring a grant or a requirement needs the same, even with a plain
  `(declare $kind for $key as $value)`.

A proposal passes once its votes earn every need, even if everyone who hasn't voted votes
no. A proposal fails once its votes couldn't earn every need, even if everyone who hasn't
voted votes yes. At the deadline, only the votes count. The proposal's announcement lists
its needs, and `check proposal:` shows the needs of some code.

`(check the enactment)` checks the needs again before the kernel enacts any code. Code
with a proposal has to be the proposal's own code, with the proposal's author, while the
proposal is open. Code without a proposal earns nothing. So a rule that enacts code
without a vote can't change anything that needs a mandate.

## The constitution

The starting rules grant *running proposals* to the actions that decide how proposals
pass: `(check the enactment)`, the guard, `(a new proposal of $code)`, the vote handlers,
`(decide $prop)`, `(decide $prop at its deadline)`, and the two declarations. Making a
proposal, recording a vote, deciding a proposal, and enacting a proposal's code need
*running proposals*. So no other action can vote for someone or enact a proposal early,
and no proposal's own code can either.

These actions and everything that they use are the constitution. Examples are
`(how long proposals stay open)`, `(the mandates that $votes earn)` and
`(the default requirement)`. Changing any of them needs supermajority approval. Each new
grant adds to the constitution.

## Recipes

**Only the vote handlers record votes.** Require a new mandate for the vote event, and
grant it to the vote handlers and to `(a new proposal of $code)`. The last one records the
author's vote, and it still needs *running proposals* to make the proposal.

```nomsu
calling (action: $person voted $vote on $prop) needs {"recording votes"}
grant {"recording votes"} to (actions: vote yes on $prop, vote no on $prop)
grant {"running proposals", "recording votes"} to (action: a new proposal of $code)
```

**Moderators.** Let a moderator's yes vote earn *moderator approval*. Require it, or
majority approval, for `censor` and `uncensor`. A moderator's proposal to censor a message
then passes as it's proposed.

**Protected data.** Keep the data in an event, and require a mandate that no vote earns,
like `calling (action: $player's karma became $karma) needs {"changing karma"}`. Grant the
mandate to the actions that may change the data, like `(roll a $n)`.

**Only citizens vote.** Change which people `(the votes on $prop if the undecided vote
$vote)` counts. That action is part of the constitution, so the change needs supermajority
approval.

## Known gaps

The rules don't protect everything, and players can fix the gaps with proposals.

- Listeners, panels and menus need only the default requirement. So a majority can stop
  the game from deciding a proposal after each vote. The proposal is still decided at its
  deadline.
- The call graph can't see calls by stub, like `(call the action $stub with $args)`. A
  granted action that calls an action by stub doesn't make that action part of the
  constitution.
- Every part of the constitution needs the same mandates to change. A grant of a weak
  mandate, like majority approval, still makes the granted action need supermajority
  approval to change.

tests/authority-rules/ has an earlier, larger design. That design kept a rule's mandates
in events and had separate declarations for changes, the constitution and the places where
events can happen. tests/test_authority.lua uses it to test more of the kernel.
