# Authority

The rules say what each change to the game needs. Every change to the game is an event,
and each event has checks that the rules write (see KERNEL.md). rules/05-authority.nom
defines approval and protection with plain predicates. The kernel knows nothing about
votes or approval, so players can change all of it.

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

`(the dry run of $prop)` runs the proposal's code and undoes it (see
`(the effects of enacting the proposal $prop)` in KERNEL.md). The proposal's own lacks
count as met, so the dry run takes the path that the real run takes once the proposal
has the votes. The report lists the proposal's lacks and the events that its code made
happen. The proposal's announcement, its menu and the reply to `check proposal:` show the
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
- the listener that decides proposals after each vote,
- the listener that requires a majority for every proposal, and
- the definition event, whose checks decide what each change needs.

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
In code that a listener runs, the kernel asks `(the "listener" $key is protected)` about
each listener on its stack. If any answer isn't true, a lack for a proposal is an error,
and the listener's caller swallows the error. So a majority can't add a requirement to a
proposal that doesn't call the majority's code.

## Hiding messages

`($message was hidden $why)` and `($message was shown again)` need majority approval.
`($message is hidden)` is true from the first event until the second. The rules'
`(what $player sees of $message)` shows the reason in place of a hidden message.

## Messages

A message is the event ($sender sent $content to $audience in $thread). Its checks need
the sender's own `say` or `psst` request with the same content, so no rule can speak for a
player. A message from the game has no sender, and any rule can send one.

## Known gaps

- During a player's `psst` request, the request's handler can send the same content to
  another audience. The message's checks compare the content, but not the audience.
- Any rule can schedule a timer. Cancelling a timer needs a proposal's approval, and
  cancelling a timer whose action is protected needs a supermajority.
- A majority can add a `deny` or a proposal's lack to the checks of an unprotected event,
  like a change in points. The denial or the lack applies to every proposal that makes
  the event happen. A proposal that only changes definitions isn't affected.
- `(enact the proposal $prop)` can be called by any rule. A proposal whose code needs no
  approval, like one that only gives points, can be enacted that way without a vote.
- `(call the action $stub with $args)` is invisible to the call graph.
