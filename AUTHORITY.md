# Authority

The rules say what each change to the game needs. Every change to the game is an event,
and each event has checks that the rules write (see KERNEL.md). rules/12-approval.nom
defines approval, and rules/14-protection.nom defines protection, with plain predicates.
The kernel knows nothing about votes or approval, so players can change all of it.

## Summary

- A proposal's code runs with the proposal being enacted. An event's checks can ask for
  `(the proposal being enacted)` and look at its votes.
- `(require majority approval)` and `(require supermajority approval)` pass only for a
  proposal that is being enacted and has the votes. A proposal that could still get the
  votes lacks them, like `$prop lacks "majority approval"`. A proposal that can't get the
  votes any more fails.
- The kernel records `($definer defined the $kind $name as $code)` before each statement
  that adds, changes or removes a definition. The event's checks need a supermajority for
  a protected definition and a majority for anything else.
- Every proposal needs at least a majority. A protected listener on
  `(proposal $prop was enacted)` says that a proposal without majority approval lacks it,
  and every dry run records that event. A listener's denial doesn't stop the event, so
  `($prop has failed)` checks whether the proposal can still get majority approval.
- A proposal passes once its dry run has no problem and lacks nothing. It fails once its
  dry run has a problem, once it can't get majority approval any more, or once voting on
  it ends. A proposal whose enactment fails is rejected.
- Only a person's own request makes a proposal in the person's name or casts the person's
  vote. The checks ask `($person is saying $pattern)`.

## Approval

A proposal has majority approval when it has more yes votes than no votes, even if
everyone who hasn't voted votes no. A proposal has supermajority approval when its yes
votes are more than twice its no votes, counted the same way. The "can still get" forms
count the people who haven't voted as yes votes. Once voting ends, only the votes count.

## The dry run

A proposal's dry run runs the proposal's code and undoes it (see
`(the effects of enacting $code as $proposal)` in KERNEL.md). The proposal's own lacks
count as met, so the dry run takes the path that the real run takes once the proposal
has the votes. The report lists the proposal's lacks and the events that its code made
happen. The proposal's menu and the reply to `check proposal:` show the
report. Voters approve everything that a proposal causes, including the work of the
helpers that its code calls.

The dry run is a forecast. The real run happens later, and code can branch on the votes or
the time. Votes and other changes to the game also change the dry run, so the game runs it
again after each vote.

## Protection

`(the $kind $name is protected)` is true for each definition that a protected definition
reaches in the call graph (see `(everything that $definitions calls)` in KERNEL.md). The
protected definitions are the ways into the game's decisions:

- the action that handles every request, `(handle $event)`,
- the requests that propose, check proposals and vote,
- the listeners that decide proposals after each vote and when voting ends,
- the listener that requires a majority for every proposal,
- the definition event, whose checks decide what each change needs, and
- the protection hook, which tells the kernel which action says what's protected.

So the vote counter, `(check that $person can propose $code)`, `(decide $prop)`, the
approval predicates and the protection predicate itself are protected. Changing them
needs a supermajority, and the definition event's old checks decide that. An event's
checks are the event's calls. A query names an event without calling it, so a query
doesn't reach the event's checks. An action and an event with the same name are one
definition. So redefining a protected action as an event needs a supermajority too.

## Lacks

Only a protected listener can say that a proposal lacks something. A proposal's code
chooses the actions and events that it calls, and their checks can say that the proposal
lacks something. A listener runs because of an event, so the proposal doesn't choose it.
In code that a listener runs, the kernel asks the protection hook (`(the "listener" $key is
protected)`) about each listener on its stack. If any answer isn't true, a lack for a proposal is an error,
and the listener's caller swallows the error. So a majority can't add a requirement to a
proposal that doesn't call the majority's code.

## Moderators, and hiding messages and posts

`($person gained moderator powers)` needs majority approval. `($person lost moderator
powers)` needs majority approval too, unless the moderator asks to give up their own powers.
The first person in the game becomes a moderator without approval, so someone can act on
abuse. A moderator's action is a request, and the action's checks confirm that the
moderator is making it, so a proposal can't act in a moderator's name.

`($target was hidden by $moderator)` and `($target was shown again)` need moderator
powers and the moderator's request. The target is a message or a post. `($target is hidden)` is true
from the first event until the second. The rules' `(what $player sees of $message)` shows the reason in
place of a hidden message. A hidden post leaves the feeds, and the post's title doesn't
show the post's topic.

## Bans, flags and appeals

`($person was banned by $moderator because $reason)` and `($person was unbanned by
$moderator)` need moderator powers and the moderator's request. A moderator can't ban
another moderator. A banned person sees the reason, and can't post, propose, vote, react or
send messages. The vote counts skip banned people.

A person flags a message or a post for the moderators with `($person flagged $target saying
$note)`, called (Flag $n). A person can make 5 flags an hour. A moderator closes a flag with
a decision that the reporter sees.

A person appeals a hide of their own message or post, or their own ban, with `($person
appealed $action saying $note)`, called (Appeal $n). A moderator other than the one who
acted grants or rejects the appeal. Granting the appeal shows the target again or unbans
the person. Every player can read the moderators' actions in the moderation log.

## Direct messages

The rules decide who may message whom (see `($sender may message $recipient)` in
KERNEL.md). A person blocks and unblocks other people with no approval, and a block stops
messages in both directions. The kernel keeps blocks, and the rules never see them.
`($person was banned from direct messages by $moderator)` and
`($person was unbanned from direct messages)` need moderator powers and the moderator's
request. A banned person can't message anyone.

A report of a direct message is an event that only the kernel records. The rules decide
who can read a report's evidence with `($person can read the evidence of $report)`. Under
the starting rules, the reporter and the reviewers can read it. The reviewers are the
moderators other than the reporter and the sender when the report is made.
