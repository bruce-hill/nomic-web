# What's left to do

These problems were left out of the work that added transactions, checkpoints, and timers,
or were found during that work.

- **Old journal rows are never pruned.** A timer that runs every minute adds about 1,440
  rows a day to the database. Pruning would limit how far back reverts can reach, and that
  limit is acceptable. But no code prunes the journal yet.
- **Nothing limits how many events timers make happen each minute.** Each timer runs at
  most once in an alarm entry, but nothing limits the number of timers.
- **A revert reads the whole history** to find the entries that are in effect.
- **Tables with default values can't be kept in the game's data,** because Nomsu's
  `with default` puts a function in the table's metatable.
- **Nomsu sometimes compiles the same rule to different bytecode** in two fresh sandboxes.
  So the restart check compares the origins of definitions rather than their code. The cause
  isn't known.

Improvements that are worth doing on their own:

- Each player's sandbox could get a separate Lua state with a memory budget.
- The kernel could check that a proposal leaves the actions that the kernel relies on in
  place. The kernel's host functions could be collected into one documented interface.
