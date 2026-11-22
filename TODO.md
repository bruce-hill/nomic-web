# What's left to do

These problems are known, and nothing handles them yet.

- **Old history is never pruned.** A timer that runs every minute adds about 1,440 rows a
  day to the journal, and a row a day to `timer_dues`. Pruning would limit how far back
  reverts can reach, and that limit is acceptable. But the game replays the whole history
  when its code changes, so pruning the journal also needs a way to start from the data
  in the database.
- **Nothing limits how many events timers make happen each minute.** Each timer runs at
  most once in an alarm entry, but nothing limits the number of timers.
- **Nothing checks a restart against a full replay while the server runs.** The tests
  compare restarted and replayed games with the live game. A server flag could replay the
  history in a copy of the database and compare the copy with the live game.
- **The code's version leaves out some code that decides the game's data,** like
  rule_analysis.lua and nomic.lua (see code_version.lua). After a change to that code,
  the game doesn't replay its history, so the data might differ from a replay's.
- **Any rule can make the events of a proposal's outcome happen.** A rule that makes
  `(proposal $prop was approved)` or `(proposal $prop was rejected)` happen can reject an
  open proposal. Such a rule can't pass a proposal without votes. Those events could only
  happen in rule 7 (see "Known costs" in PROPOSALS_DESIGN.md).
- **Tables with default values can't be kept in the game's data,** because Nomsu's
  `with default` puts a function in the table's metatable.
- **Nomsu sometimes compiles the same rule to different bytecode** in two fresh sandboxes.
  So the restart check compares the origins of definitions rather than their code. The
  cause isn't known.

Improvements that are worth doing on their own:

- Several proposals could be open at once. Votes, electorates and timers already belong to
  each proposal (see "Concurrent proposals" in PROPOSALS_DESIGN.md).
- A repeating timer that missed some runs runs once. The kernel could tell the timer's
  action how many times the timer was due, so that a rule can catch up, like by giving a
  point for each hour that the server was down.
- Each player's sandbox could get a separate Lua state with a memory budget.
- The kernel could check that a proposal leaves the actions that the kernel relies on in
  place. The kernel's host functions could be collected into one documented interface.
