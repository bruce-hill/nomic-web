# Plan: a Lua fork, checkpoints, and time

This plan changes how failures are undone, how the game is saved, and how rules reason
about time. Rollbacks come from a fork of Lua that keeps an undo log. Saving comes from
checkpoints and a short journal, which are stored in a SQLite database.

## Goals

1. The server should start quickly, even for a long-running game. Replaying the whole
   history at startup is not acceptable.
2. Rules should be able to schedule recurring work as often as once per minute.
3. A proposal that fails partway through being enacted should have no effect.
4. An admin should be able to roll the whole game back to an earlier state when a rule
   breaks it. This can be slow, because it is rare.
5. A game may have dozens of players and thousands of game actions.
6. Questions about past events should be fast to answer, such as "when did Alice last
   vote yes?" or "which proposals were rejected?"
7. Common changes to game state should stay simple to write, such as
   `$game.president = $bob` or `$game.swords.$alice = {.damage = 15}`.

## The design in brief

The game stays in memory as ordinary Lua tables, and rules keep changing it with
ordinary assignments.

**Rollbacks** come from the Lua fork. While a transaction is open, the VM records the
old value of everything that is written. Rolling back replays that record backwards.
Every entry runs in a transaction, and so does every enactment inside an entry. The
cost of a transaction follows the number of writes, not the size of the game.

**Saving** uses one SQLite database with three tables. The journal table holds every
entry. The events table holds every event that has happened, each as a frozen record.
The checkpoints table holds saved copies of the game. A checkpoint holds every rule's
source, the game's data, the schedule, and the random generator's state. At startup,
the server loads the newest checkpoint and replays only the journal entries after it.
It restores a checkpoint by building a new sandbox, running each rule's source again to
bring back its functions, and then loading the saved data over whatever that produced.

SQLite is only a storage layer. Every value in it is text that Lua serialized, and
SQLite never looks inside one. The rules' queries run in memory, in Lua.

The fork solves rollback, and it does not solve saving. Functions still cannot be
written to disk, which is why a checkpoint runs the rules' source again.

## The Lua fork

### What it adds

The main addition is an **undo log**. While a transaction is open, every write to a
table records the table, the key, and the old value before anything changes. Writes to
captured variables and changes of metatable are recorded too. A nested transaction is a
remembered position in the log. Committing discards the log, and rolling back replays
it backwards to a position. Lua code reaches this through one global function,
`transaction(f, ...)`. It calls `f` inside a transaction and returns what `f` returns.
It commits if `f` returns. If `f` raises an error, it rolls back and lets the error
go on, so callers catch it with `pcall(transaction, f)`.

Nothing has to list where the game's state lives, because every write in the Lua state
is logged wherever it lands. That covers `$game`, rule variables, listeners, Nomsu's
compile-time rules, and the random generator, whose state is held in captured
variables. The only things that leave a transaction that is rolled back are the
error value and the tables that were made inside it. The server's debug log gets out
that way.

The fork also removes two sources of results that differ between runs. It gives
`table.sort` a fixed pivot instead of one chosen from the clock. It leaves memory addresses out of the text of tables and functions, including
the `%p` format. In their place, `tostring` prints a table's contents up to a size
limit, and it is safe to call on a table that contains itself.

A later step makes tables iterate in insertion order. That change is larger, and it is
described in step 16.

### How the fork is developed

The fork is its own repository, `lua-for-nomic`, cloned from the official mirror at
`github.com/lua/lua`. Its changes will be a small stack of commits on the branch
`nomic-5.5.1`, which starts at the `v5.5.1` release tag. When a new Lua
release comes out, a new branch will be made by rebasing onto the new tag, and the old
branch will be kept. The difference between a tag and its branch then always shows
exactly what the fork changes.

Nearly all the new code will live in new files, such as `ltransaction.c` and `ltransaction.h`. The
changes to Lua's own files will be one-line hooks at each place a write happens, so
rebases rarely conflict. The branch has no compile-time flags. It always behaves as the
fork, and Lua's own tests are edited where the fork differs on purpose. Benchmarks
compare against a build of the `v5.5.1` tag.

Two test suites will run in CI. Lua's own tests must pass. A
heap-comparison test will run random programs in a transaction, roll back, and check
that the whole heap matches how it started.

nomic-web will include the fork as a git submodule at `vendor/lua`, and its `Makefile`
will build it. The C API does not change, so the existing rocks should work when they
are built against the fork's headers. Lua's version number will stay the same. The
kernel will check for the `transaction` function and fail clearly on a stock Lua.

## Measurements

These were measured on the development machine with the current game, which has 13
rules, 42 history entries, 4 viewers, and 4 panels.

| What | Time |
|---|---|
| Building a sandbox with the 13 starting rules | 60 ms |
| Replaying one history entry | a little under 1 ms |
| Working out every viewer's panels in place | 1.35 ms |
| Forking a child process that does nothing | 0.40 ms |
| Forking, working out the panels in the child, and sending them back | 5.36 ms |

A test also showed that Nomsu compiles a rule's top-level variable to a global in the
rules' shared environment, not to a local that actions capture. The test used one rule
with one variable, so step 12 should confirm it more widely.

## What rule authors need to know

A rule's top-level variables and `$game` are saved, as long as they hold data. Data
means text, numbers, booleans, people, and tables of those. If an entry stores an
action inside that data, the entry fails with a clear message, and its transaction
undoes it.

Rules define actions, listeners, panels, and timer bodies when they are enacted. Code
that handles a request cannot define new ones. It can schedule a timer body that a rule
has already defined, and it can change data that a listener checks.

Past events are frozen. A query returns each proposal as it was when the event
happened, and later changes to the proposal do not alter that record. Anything that
needs to be recognized over time, such as a proposal, should carry a number.

Panels cannot change the game. Whatever a panel changes is undone as soon as it has
been worked out.

## Summary

Line counts are rough guesses at code added or changed, not counting comments or
documentation. Steps 1, 2, and 16 are C in the fork, and the rest are in this project.

| # | Change | Main files | Code | Tests | Depends on |
|---|---|---|---|---|---|
| 1 | A prototype of the fork adds the undo log and the `transaction` function, with a heap-comparison test and a benchmark. | fork: `ltransaction.c`, hooks in the VM, API, and collector | 400–600 | 200 | Nothing |
| 2 | The fork uses a fixed sort pivot, leaves addresses out of text, and makes `tostring` print a table's contents up to a size limit. | fork: `lauxlib.c`, `ltablib.c`, `lstrlib.c`, `lobject.c` | 100 | 80 | Nothing |
| 3 | nomic-web builds the fork from a submodule and refuses to run without the `transaction` function. | `Makefile`, `sandbox.sh`, `server.lua` | 40 | 10 | 1 |
| 4 | `Game.new` takes a clock that is finer than one second, entry times never go backwards, and the rules can read the entry's time as `(now)`. | `nomic.lua`, `sandbox.lua`, `kernel.nom` | 50 | 50 | Nothing |
| 5 | Every entry and every enactment runs in a transaction. | `sandbox.lua`, `nomic.lua` | 100 | 120 | 3 |
| 6 | Code that handles a request cannot define actions, listeners, panels, or timer bodies. | `sandbox.lua` | 30 | 40 | 5 |
| 7 | A second serializer handles shared tables, cycles, and people, for saving game state. | `store.lua` | 120 | 100 | Nothing |
| 8 | The history moves from a file into a SQLite database, and an entry that cannot be saved is rolled back. | new `lib/storage.lua`, `nomic.lua`, `server.lua`, `README.md`; removes `history.lua` | 150 | 120 | 5 |
| 9 | Events are stored as frozen records with their times, indexed in memory, and saved in the database with their entry. | `sandbox.lua`, `kernel.nom`, `storage.lua`, new `lib/events.lua` | 180 | 130 | 4, 5, 7, 8 |
| 10 | A rule stops a player from proposing again within ten minutes of their last proposal. | `rules/05-proposals.nom` | 10 | 30 | 9 |
| 11 | Panels are worked out inside a transaction that is always rolled back, only for online players, and only when the game has changed. | `sandbox.lua`, `nomic.lua`, `server.lua` | 90 | 70 | 5 |
| 12 | The server writes checkpoints, starts from the newest one, replays only the journal entries after it, and can test a checkpoint against the live game. | `nomic.lua`, `sandbox.lua`, `storage.lua`, `server.lua`, new `lib/checkpoint.lua` | 350 | 220 | 5, 6, 7, 8, 9, 11 |
| 13 | When a rule is enacted, a forked copy checks that restoring a checkpoint brings back the same definitions. | `sandbox.lua`, `trial.lua` | 80 | 60 | 12 |
| 14 | A revert loads the nearest earlier checkpoint and replays the journal up to the chosen entry, without deleting anything. | `nomic.lua`, `storage.lua`, `server.lua` | 130 | 120 | 12 |
| 15 | Rules can define timer bodies, and any code can schedule them as often as once per minute. | `kernel.nom`, `sandbox.lua`, `nomic.lua`, `server.lua` | 220 | 160 | 4, 5, 11, 12 |
| 16 | Tables in the fork iterate in an order that depends only on their history, and `ordered_pairs` is retired. The fork's part is done. | fork: `ltable.c`, `lobject.h`, `ltransaction.c`; `sandbox.lua` | 150–250 | 200 | 1, 12 |

Step 1 comes first because steps 5, 6, 11, and 13 rest on it. If the prototype fails,
the fallback is for the kernel to copy the contents of every table that holds game
state before each entry and put them back on failure. That fallback costs more for
each entry, and it needs a hand-kept list of where state lives.

## Details

### 1. A prototype of the fork

The prototype adds the undo log and the `transaction` function. Its
purpose is to answer two questions before anything else is built. The first is whether
every write path can be hooked. The heap-comparison test answers that mechanically.
The second is what the log costs. A benchmark will compare stock Lua, the fork with no
transaction open, and the fork with one open.

The garbage collector is the hardest part. The collector must treat the log's contents
as live, and the writes made during a rollback must respect the collector's barriers.
Entries in weak tables cannot be rolled back exactly.

### 2. Cheap determinism in the fork

The fork will define the sort pivot as a constant, so that elements a comparison
treats as equal end up in the same order on every run. It will print functions as
their type name without an address.

The hash seed stays random, as in stock Lua. Hash values reach a program only through
the order in which `pairs` visits keys. Rule code already iterates through
`ordered_pairs`, and after step 16 the order follows insertion and not the hash. A
constant seed would also let a player prepare strings that all collide in Lua's string
table and slow the server down.

Without addresses, a table's text would say nothing about which table it is, so
`tostring` will print a table's contents instead. The idea comes from Tomo, whose
values print in full and show a short marker in place of a value that
contains itself. Nomsu's lists and dicts already print their contents, so rule code
will see little change.

The printer follows three rules that keep it cheap.

- **It stops at a size limit.** `tostring` will stop after a few hundred bytes and end
  the text with an ellipsis. Error messages and debugging code call `tostring` on
  whatever they hold, and that can be the whole of `$game`. The limit also matters
  for safety, because the sandbox limits untrusted code by counting instructions, and
  that count does not advance inside a C function.
- **It prints each table once.** A marker such as `@1` replaces any table that has
  already been printed, not only a table that contains itself. The number counts
  tables in the order their text begins. Otherwise a table that is referred
  to from two places would print twice, and a structure built by doubling would
  produce text that grows exponentially.
- **A table's own `__tostring` still wins.** The printer is only the default for
  tables that do not define one.

`tostring(v, limit)` prints with a limit that the caller chooses, for the cases that
need the full text. Once step 16 is done, the printed text will be the same on
every run.

### 3. Building on the fork

This step is done. The `Makefile` builds `vendor/lua` and runs everything with its
`lua`. The sandbox script runs that binary inside the sandbox, where the project
directory is already visible. The server stops at startup with a clear message if the
`transaction` function is missing. The rocks are not rebuilt: the fork keeps the
layout that C libraries see, so rocks built for stock Lua 5.5 load as they are.

### 4. Time from the history

This step is done. Every entry records its time as a whole number of milliseconds
since 1970. `Game.new` accepts a `clock` option, so tests can control time, and the
default clock reads the system's. When `Game` creates an entry, `Game:now` gives it the
larger of the clock's time and the previous entry's time, because the system clock can
jump backwards. `Sandbox:handle` holds the entry's time while it handles the entry,
and `kernel.nom` defines `(now)` to return it. The rules never read the clock, so
replaying the journal gives the same times.

Whole milliseconds were chosen over a fraction of a second so that arithmetic on
times, like finding when a timer is next due, is exact.

### 5. Transactions

This step is done. `Sandbox:handle` runs the rules through `transaction`, which the fork
provides, so a request that the rules fail to handle does nothing. `Sandbox:enact` does
the same in a nested call, so a failed enactment is undone while the rest of its entry
stands. The vote that approved a broken proposal still counts, and the voter is told
that the proposal could not be enacted.

Some things turned out differently from what this section first said.

- **A failed entry is marked and skipped.** It is still added to the history, with
  `failed = true`, and a replay skips it. A failed entry did nothing, so there is
  nothing to replay. This also settles what to do with the results of its tries, which
  the rollback discards: they are never needed again.
- **Messages from a failed entry are not delivered.** The effects collect them in Lua
  tables, so the rollback discards them with everything else. What the code printed,
  and whether a try's code compiled, get out through a function that the effects
  provide, `failed`, which is called before the rollback.
- **Panels are not worked out again after a failed entry,** because nothing changed.
- **Undone work still counts against the limits.** A rollback also undoes Nomsu's count
  of instructions, which lives in a table that the kernel cannot reach. So the kernel
  reads how much budget remains just before the rollback and just after it, and lowers
  the run's limit by the difference. Each run gets its own copy of the limits for this.
- **What a failed transaction's tries found is kept.** A replay asks for the results of
  tries in order, so the kernel carries them across the rollback.
- **The check that the game's data can be serialized is not done here.** `store.lua`
  refuses shared tables and cycles until step 7, so the check belongs with that step.
- **What is done after an event is atomic too.** A listener that fails has done nothing.
  The starting rule that enacts an approved proposal was split in two, so that clearing
  the pending proposal is one listener and enacting it is another. Otherwise a failed
  enactment would also have brought the proposal back.

`transaction` does not catch errors, so the error that Nomsu raises when code passes a
limit goes through it. The kernel's own `pcall` around an enactment or a listener does
catch that error, and raises it again after the rollback. Nomsu's `try` does not catch
it, so rule code cannot carry on past it.

Writes to SQLite will join a transaction through a to-be-closed variable in its body,
whose `__close` commits or rolls back a savepoint. If the commit fails, the error
leaves the body and the Lua state rolls back too.

The fork refuses to resume a coroutine inside a transaction that the coroutine was
made outside of, because a rollback cannot undo a coroutine's progress. Nomsu makes a
new coroutine for each run, so this does not affect it. A rule that keeps a coroutine
from one entry to the next will get an error when it resumes the coroutine.

Invariants I1 and I8 and machine G1 in `STATE_MACHINES.md` are updated.

### 6. Definitions only during enactment

This step is done. A checkpoint brings functions back by running the rules' source
again, so everything that is defined has to come from a rule as it is enacted. The
kernel's functions for what players can say, what is done after an event, and panels
now fail unless a rule is being enacted, with a message that suggests keeping the
information in a table instead. A request that tries is undone by step 5, and a panel
that tries shows the error.

The open question about actions that Nomsu code defines has a simple answer. Nomsu only
writes an action to its globals at the top level of the code that it runs. Inside a
function, such as the body of a request handler or a panel, an action is a local. Only
rules run at the top level, so no check is needed for them. The game's sandbox has no
way to run code at the top level other than `enact`.

### 7. A serializer for game state

This step is done. `store.lua` rejects shared tables and cycles, which is right for
requests and journal entries. Game state needs more, because rules naturally store one
table in two places. `store.serialize_state` and `store.deserialize_state` give each
table a number and write each later use of it as a reference, so sharing and cycles
survive a round trip. People are written as their IDs and read back as the same person
objects.

The text is Lua source that makes every table first and then sets their keys, each
table's in the order the game visits them. So a restored table visits its keys in the
same order as the original, and the same state always gives the same text. Neither
function recurses, so a deeply nested state does not overflow anything. A state of
80,000 values is saved and loaded in well under a second.

Something that cannot be saved, such as a function or a table with a metatable, raises
an error that names where it is, like `value.points[rc:1][1] is a function`.

The check that step 5 deferred is here too. After each request, inside its
transaction, the kernel checks that `$game` and the other variables that rules made at
their top level can still be saved, and undoes the request if they cannot. The check
uses the same walk as saving without writing any text. It takes about 1 ms for 5,000
values and 12 ms for 50,000. Panels can still leave something that cannot be saved,
until step 11 stops them from changing the game.

A table with a default value, made by Nomsu's `with default`, has a function in its
metatable, so it cannot be kept in the game's data. A rule has to write
`($t.$k or 0)` instead.

### 8. Storage in SQLite

This step is done. `lib/storage.lua` keeps the game in one SQLite database,
`state/game.db`, through the `lsqlite3` rock. It has one table so far, the journal, with
a row for each entry: its sequence number, its time, and the entry as text from
`store.lua`. The database is in write-ahead-log mode, and a commit does not wait for the
disk. A crash of the machine could lose the last few entries, but it cannot leave part
of one.

`Game:commit` does what an entry does, adds it to the history, and saves its row, all in
one transaction, with the save last. If the save fails, for example because the disk is
full, the transaction rolls back, the entry never happened, and the person is told. No
savepoint is needed, because the save is one statement, it is the last thing done, and
committing the outermost Lua transaction cannot fail. Messages are sent only after the
transaction commits.

`history.lua` and its handling of partial writes are gone, along with the fix for
people's IDs in games saved before IDs were fixed. A failed request is still saved,
marked `failed`, so the journal says everything that was asked. The server's
`--history FILE` option is now `--database FILE`. The current game is not imported, and
until step 12 the server still replays the whole journal at startup.

### 9. The event log

This step is done. When an event fires, the kernel stores a record of it with a frozen
copy of its arguments, its sequence number, its entry's number, and the entry's time.
Listeners still receive the live arguments. The record is visible to the rules at once,
so a rule can ask about an event that fired earlier in the same entry. If the entry
rolls back, the undo log removes the record along with everything else. An event whose
arguments include something that cannot be saved, such as a function, is an error.

When an entry commits, its events are written to the events table in the same SQLite
transaction as its journal row, so the two never disagree. Each row holds the entry's
number, the event's number within the entry, its sequence number, its time, its stub,
and its arguments as text from `store.serialize_state`.

The existing `(times ...)` and `(for each time ...)` forms read from the records. Rules
get copies of a record's arguments, so they cannot change the past. The new form
`(when $event last happened)`, with an optional `when $condition`, gives the time of the
last matching event, or nil. Step 10 needs it.

Some of the plan is not done yet, and the parts that are not are deliberate.

- **The events table is written but not read.** The server still replays the whole
  journal at startup, which rebuilds the records. Step 12 will load them from the
  table instead.
- **There is no index by person.** Queries scan an event's records from the newest,
  which is fast at the game's scale. An index can be added when a query needs it.
- **A record's table arguments are copies, so they are never the same table as a live
  one.** A rule that compared a past argument with a live table by identity now has to
  compare their contents instead. One test did this.

### 10. Limiting how often players propose

This step is done. `check that $person can propose` calls
`check that $person has waited to propose`, which fails with how many minutes are left
if the player's last proposal was less than `(minutes between proposals)` before
`(now)`. The wait is ten minutes, and each part is its own small action, so a proposal
can change the wait or the check easily. A proposal with a problem does not count,
because it fails before the `($person proposed $proposal)` event. The how-to-play guide
says so too.

The tests now use a clock that moves on an hour for each entry, unless a test chooses
the time, since most tests propose many times in a row.

### 11. Panels that cannot change the game

This step is done. `Sandbox:view` works out panels for some people inside one call to
`transaction` that always ends by raising its results as an error, so nothing a panel
does can last. The tables a panel returns were made inside the transaction, so they
survive the rollback. A panel reads `(now)` as the time it is worked out.

Panels are no longer part of handling an entry, so a replay does not work them out at
all. After an entry, the game calls `panels_due`, and the server works panels out for
the people who are connected, at most twice per second, in a coroutine of its own. A
burst of entries is worked out once. The game skips a person whose panels were already
worked out since the last change, and someone who connects is worked out at once.

A test that checked that a panel which changes the game changes it the same way in
replays passed without checking anything, since `$SEEN.(@carol)` printed `nil`. It now
checks that a panel cannot change the game.

### 12. Checkpoints

This step is done. `lib/checkpoint.lua` makes a checkpoint of the game's sandbox as two
texts. The rules are every rule's code, as it was run, and as people see it, including
the starting rules, so editing `rules/*.nom` does not alter a running game. The state is
the game's data, the people's profiles, the record of every event, the count of
events, the random generator's six numbers, and the entry and time it was made after.
Each checkpoint is a row in the checkpoints table, with a version that is a hash of the
kernel, the Nomsu version, and the Lua version. A checkpoint of another version is not
used.

Restoring one makes a sandbox by running its rules again, which defines everything
again, and then puts the state back over whatever running the rules did. The random
generator is put back by setting the upvalues of its `state` function, so Nomsu needs
no change.

The game makes a checkpoint after every entry that enacts a rule, which is kept for
good, after every 50 entries otherwise, after a revert, and when the server is stopped
with SIGINT or SIGTERM. Only the newest three that are not kept for good are kept. At
startup the server loads the newest checkpoint and replays the effective entries after
it. A normal restart replays nothing. A checkpoint is not used if a revert after it went
back to before it, or if it does not load. Then the game replays everything, as before.

The self-check restores each checkpoint as it is made and compares the restored sandbox
with the live one. It compares the text of a checkpoint of each, which covers all of
the state, and where the code of every definition came from. The tests always use it,
with a checkpoint every five entries, and `--check-checkpoints` turns it on in the
server. It found one real problem straight away: the starting rule `09-winning.nom`
defined the "Game Over" panel in a listener, only when someone won, so a restored game
never had it. The panel is now defined at the top of the rule and shows only once the
game is over.

Some of the plan turned out differently.

- **The record of events is loaded from the events table,** as the plan said, not
  kept in the checkpoint. A restore reads the events that are in effect up to the
  checkpoint's entry. (An earlier version kept the whole record in every checkpoint,
  which made checkpoints grow with the game's age.)
- **The self-check restores in the same process, not in a forked copy.** A restored
  sandbox is separate from the live one, so nothing is shared. It is slow, which is why
  it is off by default in the server.
- **Definitions are compared by where their code came from, not by its compiled
  code.** Nomsu sometimes compiles the same rule to different bytecode in two fresh
  sandboxes.
- **The server still keeps the whole history in memory.** Reverts and the recent
  messages read it. Step 14 changes how reverts work, which is the time to change this.

With 1,100 entries, starting by replaying everything takes 0.22 s, and starting from a
checkpoint takes 0.09 s, most of which is running the 53 rules again. A checkpoint of
that game is 128 KB.

### 13. Checking that a rule survives a restart

This step is done. Running a rule's source again must define the same things that it
defined when it was enacted. A rule that chooses a definition based on the game's
state might not, and neither might one that fails without the game's data. When a rule
is enacted, `checkpoint.restart_problem` makes a copy of the game by running all its
rules again, from the start, and compares what the copy defines with what the game
defines, in the same way as the self-check of step 12. If they differ, or a rule fails
in the copy, the enactment fails, and its transaction undoes it. A trial runs the same
check, so a proposal like that is refused with a message that says what would differ,
before anyone votes on it.

The check runs in the same process, outside the limits of the running code, and not in
a forked copy. It is not done while a copy is being made, which would repeat it
forever.

It costs about as much as starting the game from a checkpoint. In a game with 53 rules,
an approval that enacts a rule takes about 25 ms. What each check found is recorded with
its entry, as tries are, so a replay uses the record and does not check again. Before
that, replaying 344 entries with 40 enactments took 2.9 s, and with it, 0.11 s.

### 14. Rolling back

This step is done. A revert records itself as an entry of its own, loads the newest
checkpoint at or before the chosen entry, replays the journal from there, and writes a
new checkpoint, which is kept for good. When the revert's entry is saved, the events of
the entries it undoes are marked as out of effect, in the same database transaction.
Everyone is told about the revert, and people who came to the game since then stay
known to it, as before.

Nothing is deleted. Marked rows stay in the database, and a later revert to a point
inside them puts them back in effect. A revert can therefore still be undone, as the
README promises.

Two parts are different from the plan.

- **The new checkpoint is written after the revert's entry is saved, not in the same
  database transaction.** If the server stops between the two, the next start uses an
  older checkpoint and replays from there, which gives the same game.
- **The server still keeps the whole history in memory,** which step 12 left for this
  step. Reverts work out which entries are in effect from it, and the recent messages
  come from it. At the game's scale of a few thousand entries, it is a few megabytes, so
  I left it.

The checkpoints that are not kept for good are thinned to the newest three, so a revert
to a point long ago usually starts from the newest kept checkpoint before it, which is
one made after a rule was enacted.

### 15. Scheduling

This step is done, with one change of design. A timer's body is an ordinary action,
which a rule defines like any other, so timers need no definitions of their own, and
invariant I11 covers them already. Any code can schedule an action:

```nomsu
schedule (close the vote $proposal) in (10 minutes)
schedule (tick) every (5 minutes)
cancel scheduled (tick)
```

The arguments are worked out when the action is scheduled and kept as data, so they
are checked like the game's data and saved in checkpoints. A recurring timer goes off at
most once a minute, and scheduling an action that is not defined is an error. `($n seconds)`,
`($n minutes)`, `($n hours)`, and `($n days)` give lengths of time in milliseconds.

`Game:next_due` reports the earliest due time, and a coroutine in `server.lua` waits for
it, waking early whenever the game changes. When a timer is due, `Game:run_due` adds an
alarm entry to the journal. While handling it, the sandbox does every timer that is due,
in order of when each was due and then of when it was scheduled, with `(now)` returning
each one's own due time. Each timer does all it does or nothing, like a listener, and
one that fails is logged while the others still run. Before handling any request or
profile change, `Game` first lets the timers that are due go off, which keeps the
journal in time order.

A timer that is a little behind catches up, going off once for each time it was due.
One that is more than ten minutes behind, such as after the server was down, goes off
once and is then due its interval after the current time. At most 1,000 timers go off
in one alarm entry.

Some of the plan is not done.

- **There is no limit on how many events timers fire per minute.** The limit on
  timers per alarm entry bounds it loosely.
- **Old journal rows are not pruned.** A timer that runs every minute adds 1,440 rows a
  day. Pruning would limit how far back reverts can reach, which is an accepted limit,
  but nothing does it yet.

### 16. Ordered tables

This step is done in the fork, ahead of the steps before it, because `tostring` needed
it to give the same text in every run. `vendor/lua/CHANGES-FROM-LUA.md` describes it.

Lua's iteration order depends on a table's size and on the history of its keys, and
keys that are tables are placed by memory address. The project works around this with
`ordered_pairs`, which sorts the keys on every loop and cannot order keys that are
tables.

In the fork, a table's keys are visited in this order.

1. Keys that are positive integers come first, in ascending order.
2. Every other key follows, in the order the keys were added.

The first design let the array part iterate first and put all other keys in insertion
order. That order depended on which integer keys were in the array part, and Lua moves
keys between the two parts at moments that depend on memory addresses. Sorting the
positive integers removes that dependence.

- **A key that is removed and added again goes to the end.** The order then depends
  only on what a checkpoint records. A checkpoint writes keys in iteration order, and
  restoring inserts them in that order, so a restored table iterates like the live
  one.
- **A rollback puts a key back exactly where it was.** The undo log records the key
  that came before each key it saves, so this needs no extra storage for the table.

Each hash entry links to the entries before and after it, and grows from 24 bytes to
32. Lookups and the collector's code are unchanged.

The length of a table had the same problem as the order. For a list with a hole, `#t`
depended on the table's layout, and it differed between runs. In the fork, `#t` is how
many of the keys 1, 2, 3, and so on have values before the first one that has none,
which is what `ipairs` counts.

In nomic-web, `ordered_pairs` is removed, and `STATE_MACHINES.md` says that the fork
keeps invariant I9. Rules that loop over a table now see its keys in the order they
were added, where they used to see them sorted.

## Status and open questions

All sixteen steps are done, and each step's section above says what was built and where
it differs from the plan. `vendor/lua/CHANGES-FROM-LUA.md` describes the fork.

These are the parts that were left out, and the questions that are still open.

- **The server keeps the whole history in memory.** Reverts and the recent messages read
  it. At a few thousand entries this is a few megabytes.
- **Old journal rows are never pruned,** so a timer that runs every minute grows the
  database by about 1,440 rows a day.
- **Nothing limits how many events timers fire per minute,** beyond 1,000 timers per
  alarm entry.
- **Tables with default values can't be kept in the game's data,** because Nomsu's
  `with default` puts a function in the table's metatable.
- **The check of step 13 costs about as much as starting the game,** about 25 ms with
  53 rules, on every enactment and trial. Replays use its recorded result. Caching
  compiled rules by a hash of their source would make it cheaper if games grow to
  hundreds of rules.
- **Nomsu sometimes compiles the same rule to different bytecode** in two fresh
  sandboxes, which is why checkpoints compare where definitions came from rather than
  their code. The cause is not known.

## Ideas that were set aside

Requiring immutable values and banning captured variables would have made rules harder
to write. Keeping the game's state in SQLite, or running the rules' queries there,
would mean mapping Lua values onto rows and columns. Keeping live references in the
event log would let a later change rewrite what a past event says. Saving the whole Lua
state, as the Eris library does, would tie saved games to one build of Lua. Working out
panels in a forked child costs about four times as much as working them out in place.
Tomo's table layout, which keeps entries in an array in insertion order and stores only
indexes in the hash buckets, would give the same ordering as linked entries with faster
iteration. It would also rewrite most of `ltable.c` and add a step to every field read,
so it is worth revisiting only if iteration speed or memory becomes a problem.

Some improvements are still worth doing separately. Trials of proposals could run in a
transaction and stop forking the server. Each player's sandbox could get its own Lua
state with a memory budget. The kernel could check that a proposal leaves the actions
it needs in place, and its host functions could be collected into one documented
interface. If a game's event log ever grows too large for memory, the events table can
gain indexed columns for the event's name and the people involved.
