# What's left to do

These were left out of the work that added transactions, checkpoints, and timers,
or found along the way.

- **Old journal rows are never pruned,** so a timer that runs every minute grows
  the database by about 1,440 rows a day. Pruning would limit how far back reverts
  can reach, which is acceptable, but nothing does it yet.
- **Nothing limits how many events timers fire per minute,** beyond 1,000 timers
  in one alarm entry.
- **A revert reads the whole history** to work out which entries are in effect.
- **Tables with default values can't be kept in the game's data,** because Nomsu's
  `with default` puts a function in the table's metatable.
- **The check that a rule works the same after a restart costs about as much as
  starting the game,** about 25 ms with 53 rules, on every enactment and trial.
  Caching compiled rules by a hash of their source would make it cheaper if games
  grow to hundreds of rules.
- **Nomsu sometimes compiles the same rule to different bytecode** in two fresh
  sandboxes, which is why checkpoints compare where definitions came from rather
  than their code. The cause isn't known.

Improvements that are worth doing on their own:

- Trials of proposals could run in a transaction instead of a forked copy of the
  server.
- Each player's sandbox could get its own Lua state, with a memory budget.
- The kernel could check that a proposal leaves the actions it needs in place,
  and its host functions could be collected into one documented interface.
- If a game's record of events grows too large for memory, the events table can
  gain indexed columns for the event's name and the people involved, so queries
  can run there.
