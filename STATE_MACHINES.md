# State machines

Where the app keeps state that changes over time, what it may be in, and how it moves
between states. Keep this up to date when you change any of these: each machine names
the code it describes.

The server is one process running one cqueues loop. Coroutines switch only where code
yields (socket reads and writes, `condition:wait`). **Game code never yields**: `Game:submit`,
`Game:set_profile`, `Game:revert` and everything they call (sandboxes, the history file, queueing messages) run
start to finish without another coroutine running. So the only concurrency is between
the coroutines of the connections (S1, S2), not inside the game (G1 to G4).

## Invariants

These are what the machines below exist to keep true.

| # | Invariant | Kept by |
|---|---|---|
| I1 | The game's sandbox is in the state you get by restoring the newest checkpoint (see lib/checkpoint.lua) and replaying the effective entries of `game.history` after it, or by replaying all of them in a new sandbox, which is the same (a revert entry `{revert_to=N}` stands for the entries up to N, then the profile entries after N; see `Game:revert`). A checkpoint isn't used if a revert after it went back to before it. | G1: every request that the sandbox handles is added to the history. One that the rules fail to handle does nothing (it's undone, in a transaction), is marked `failed`, and is skipped by replays. Replays use the tries that were recorded (G3), and limits that don't depend on time (G2). Checkpoints are checked against the game as they're made, in the tests and with `--check-checkpoints` (`Game:checkpoint`). |
| I2 | The database's journal holds `game.history`: an entry is added to the history and saved in one transaction, so if saving it fails, it never happened. | H1, `Game:commit` |
| I3 | Every person in `by_id` has a connection that is reading, and is listed once in `user_order`. | S1 |
| I4 | A client shows each announcement once. | C2 |
| I5 | Everyone whose code runs has come to the game first: the history has a profile entry for them before their first request, so the rules know their profile, and they're one of the `viewers`. | `play` (server.lua) calls `Game:set_profile` before reading any messages |
| I6 | A player's sandbox never sees or changes the game: it has none of the game's state or actions, and can't define actions, only use Nomsu and the actions that `(when $player says ...)` rules define, which send requests. | `Sandbox.for_player` |
| I7 | Panels can't change the game: they're worked out in a transaction that's always rolled back, so only what they return lasts. They aren't part of handling an entry, and replaying the history doesn't work them out. The server works them out for the people who are connected, when the game has changed, at most every half second. | `Sandbox:view`, `Game:show_panels`, `show_panels_when_due` (server.lua) |
| I8 | The rules show everything in force: code is one of the rules if and only if enacting it worked. Code that fails while it's enacted has done nothing (it's undone, in a transaction), and what led to the enactment still happened. Enacting code also fails if running all the rules again, from the start, wouldn't define the same things (so a restart from a checkpoint gives the same game), which trials check too. | `Sandbox:enact`, `checkpoint.restart_problem`, lib/trial.lua |
| I9 | What the rules do doesn't depend on where a table's keys are in memory: a loop over a table visits positive whole numbers in order and then the other keys in the order they were added, which is the same every time the history is replayed. | The fork of Lua (vendor/lua/CHANGES-FROM-LUA.md) |
| I10 | The rules can't tell the time except from the history: `(now)` is the time of the entry that's being handled (in seconds since 1970, from the entry's whole milliseconds), so a replay gives them the same times. An entry is never earlier than the one before it, whatever the system's clock does. | `Game:now` (lib/nomic.lua), `Sandbox:handle` |
| I11 | Everything that's defined (actions, what players can say, what's done after events, and panels) comes from a rule, as it's enacted, or from a starting rule. So running the rules again defines it all again. Code that a request or a panel runs can't define anything: an action it defines is local to it, and the kernel's functions for the rest fail. A definition also can't capture a local variable that holds data (like a loop's variable), which would have another value after a restart. | `Sandbox:may_define`, `Sandbox:check_new_actions`, and Nomsu, which only defines actions in its globals at the top level of the code it runs |
| I12 | After each request, the game's data ($game, and the other variables that rules made at their top level) can be saved: it holds only strings, numbers, booleans, plain tables (which can be shared and have cycles) and people. A request that leaves anything else, like a function or a table with a default value (which has a function in its metatable), is undone. Panels can't break this, since they can't change the game (I7). | `Sandbox:check_state`, `store.check_state` |
| I13 | The record of each time an event happened is a row of the database's `events` table, and nowhere else: its arguments as they were then, one to a column, with its sequence number, its entry's number, and its time. Later changes to the arguments don't change it, and rules only get copies of it, so they can't change the past. The row is added as the event happens, in a savepoint that joins the sandbox's transaction (`EventLog:transaction`), so if what made it fails, it's rolled back with it, and an entry is saved with its events (H1). Rules only see the events up to the sandbox's `event_count`, and none while its rules run as it's made, so a checkpoint's rules run the same way when it's restored. Replaying entries (after a checkpoint, or a revert) forgets the events after the checkpoint first, and records them again. | `FIRE` (lib/sandbox.lua), lib/events.lua, `Game:commit`, `Game:rebuild` |
| I14 | Timers go off in the history: an alarm entry, at the time it's added, does every timer that's due by then, in order of when each was due, with (now) as each one's own due time. A request first lets the timers that are due go off, so the history is in order of time. A timer is part of the game's data (it's checked, and kept in checkpoints), and goes off again at most once a minute. | `Sandbox:run_timers`, `Game:run_due`, `run_timers_when_due` (server.lua) |

## G1: Handling a request (`Game:answer`, lib/nomic.lua)

One pass of this machine for each request: from `Game:submit` for table talk (which replies
with the problem), and for each request that a submission sends (up to
`MAX_REQUESTS`), while the player's code waits for the answer. It runs outside the
player's limits (`Limits.run_unlimited`), so the game's sandbox gets its own, and how much
of the player's budget is left can't change what the game does (I1).

| From | Event | To |
|---|---|---|
| start | request doesn't serialize, or is over `MAX_REQUEST` | **refused**: reply with an error. Nothing changes. |
| start | request is plain data | **running** in the game's sandbox, with effects that collect messages for each recipient, collect what's printed (for the server's log), and call `Game:trial` (lib/trial.lua) for tries |
| running | the rules finish | **handled**: the sandbox may have changed |
| running | the rules fail (error or limit) | **undone**: the transaction that they ran in is rolled back, so the sandbox is as it was before the request, and so is everything the effects collected, except what was printed and whether a try's code compiled (`effects.failed`). The entry is marked `failed`. Panels aren't worked out again. Goes on from **noted**, with nothing to tell anyone. |
| handled | `Game:note` | **noted**: in `history`, `recent` and `joined` |
| noted | `record` (H1), the last thing in the transaction that the entry is done in (`Game:commit`) | **recorded** |
| noted | `record` fails | **lost**: the transaction is rolled back, so the game is as it was before the request, and the person is told that it couldn't be saved |
| recorded | | tell each recipient what was sent to them, log what was printed, send the rules if there are more of them, and say that panels are due (`Game:changed`, I7) |
| | the rules failed | **failed**: returns the problem. In a submission, the action that sent the request raises it, which stops the player's code unless it catches it. |
| | the answer (what `(handle $event)` returned, as a plain copy) is over `MAX_ANSWER` | **failed**: returns that problem |
| | otherwise | **answered**: returns the answer, which the action returns to the player's code |

Between **handled** and **recorded** nothing may raise an error, or I1 breaks: the sandbox
has changed, but the history doesn't say why.

## G2: A sandbox (`Sandbox`, lib/sandbox.lua)

Fields that change: `effects`, `tries` and `tried` (what this run's tries found, which
`Sandbox:atomically` keeps when it undoes something), `rules`, `nomsu.limits` (each run's
own copy of `limits`, which `Sandbox:atomically` lowers by the work that it undoes),
`RUNTIME_ENV.event` and `now` (set only while it handles an event), `handled_tries`,
`panels`, `viewers`, `views`, and `viewing` (set only while a panel is worked out, when
`enact` fails). Enacting code, and each thing done after an event, does all it does or
nothing (`Sandbox:atomically`).

| Kind | Made by | Limits | Effects |
|---|---|---|---|
| game | `Game.new`, once | `REPLAYED_LIMITS` (instructions and memory, no time limit) | live (G1), or `replaying(entry)` at startup |
| the game, trying | `Game:trial`, for each try: the game's sandbox as it is partway through the entry that tries, in a transaction that's always rolled back | `LIVE_LIMITS` (adds a 1 second limit) | `SILENT` |
| player's | `Sandbox.for_player`, for each submission (and to list the actions players can use) | `LIVE_LIMITS` | the player's: what it prints, and the requests it sends, which the game handles (G1) before the action returns |

| From | Event | To |
|---|---|---|
| new | `Sandbox.new`: kernel (lib/player_kernel.nom and lib/kernel.nom), `seal()`, the starting rules (rules/) | **ready** |
| ready | `run(code, effects)` | **running** with those effects and `tries = 0` |
| running | `enact` | running, with one more rule (I8); if the code failed, `enact` raises its error |
| running | `try enacting`, while `tries <= MAX_TRIES` | running: calls `effects.try` |
| running | `try enacting`, after `MAX_TRIES` | the run fails |
| running | finishes or fails | **ready**. `effects` still points to the last run's effects, which nothing calls between runs. |

A try runs with `SILENT`, whose `try` raises an error, so trying something in a try can't recurse. While
panels are worked out (in any kind of sandbox but a player's), the effects are `VIEWING`:
messages and prints go nowhere, and trying or enacting anything fails.

## G3: Tries (`Game:trial` and lib/trial.lua, recorded in `entry.recorded`)

| Where | What `try enacting` gives |
|---|---|
| the game, live | `Game:trial(code)`: runs the code in the game's sandbox, outside the limits of the running code, in a transaction that's always rolled back, and gets the problem out by raising it as an error, which was made in the transaction, so it survives (as `Sandbox:view` does). A failure in the kernel while trying gives "Trying that didn't work." The result (or `false`) is appended to `entry.recorded` |
| the game, replaying | the next result from `entry.recorded` (`false` gives nil) |
| a try | an error |
| a player's sandbox | nothing: it has no `try enacting` |

The live and replayed runs see the same results in the same order, as long as the rules
make the same tries. They do if I1 holds before the entry. The copy sees what the entry
has done so far (like a variable the handler set before it tried), which a replay can't
reproduce, and doesn't need to, since it uses the recorded results. Nothing the copy does
reaches the game: it's another process.

## G4: Recent announcements (`game.recent`)

A list of `{seq, time, to, text, from, private}`, at most `MAX_RECENT`, oldest first. `to` is the player the message was sent to (nil for games saved when everything went to everyone), and a client that connects gets only its own. `from` is the player who said it, for chat, or nil for a message from the game (older games have only those), and `private` is true for chat that was just for some people (see `(psst $people $message)`). `time` is when its entry happened, in milliseconds since 1970 (see I10). `seq` is the position of the
entry in `game.history`, so it goes up by at least 1 each time, and is the same after a
restart (it's rebuilt by replaying). The same seq comes with the live announcement.

## G5: What each player sees (`Game:panels`, `Game.shown`)

A player's view is a list of `{name, parts}` (empty parts: the panel is hidden) or
`{name, error}`, which `Sandbox:view` works out (I7). Each panel's result is checked like
an answer (serializable, at most `MAX_PANEL`). `Game.shown` is what each player was last
sent, serialized, and `Game.shown_at` is how many times the game had changed by then
(`Game.changes`). `Game:show_panels` works out views only for players who are online and
whose `shown_at` is behind, and sends a view only if it differs from what was shown.
Both start empty, so after a restart a player who connects gets `Game:panels` straight
away.
## H1: The database (`Storage`, lib/storage.lua)

One SQLite file, in write-ahead-log mode, with a `journal` table: a row for each entry
of `game.history`, with its sequence number (its position in the history), its time,
and the entry as plain data (`store.serialize`). Its `events` table is the record of
events (I13), which the game writes as events happen, in the same transaction as their
entry (see `Game:commit`).

| From | Event | To |
|---|---|---|
| (start) | `Storage.open`, the rows are numbered 1 to N with none missing | **open**, with the N entries |
| (start) | a row is missing, or one doesn't load | error: the server doesn't start (don't silently lose history) |
| open | `append` succeeds | open, with one more row in `journal`, in the transaction that has a row in `events` for each event of the entry |
| open | `append` fails (like when the disk is full) | open, without any of the rows. The error goes on, and the entry never happened (G1). |

A crash of the machine can lose the last few rows (a commit doesn't wait for the disk),
but never part of one.

## S1: A connection (`on_stream` and `play`, server.lua)

| From | Event | To |
|---|---|---|
| request | not a GET | 405 |
| request | `/`, or an html, css, or js file in static/ | the page, or that file |
| request | anything else but `/ws` | 404 |
| request | `/ws`, but not an upgrade | 400 |
| request | `/ws` from another site's page (its `Origin` isn't this host) | 403 |
| request | `/ws` upgrade | **accepted** |
| accepted | no valid session cookie (or, with `--guests`, an invalid name), or it's a guest's ID that someone online has | sends `rejected`, closes with 1008: **closed** |
| accepted | otherwise (no yield between the check and the next step) | **playing**: in `by_id` and `user_order` (replacing the person's old connection, if there is one, which keeps their place in `user_order`, and which is sent `replaced` and closed: S2); a writer (S2) starts; `Game:set_profile` (protected like submissions, I5); queues `welcome` (with the history's length as `seq`), `rules`, `actions` and `panels`, then `users` to everyone, then the recent announcements that were to them or everyone |
| playing | a message of at most `max_message` bytes, JSON `{code}` | `Game:submit` (protected). Replies go only to the player, and `uncompiled` if their code couldn't be compiled. Then queues `done` for them: playing |
| playing | `{revert, reason}` from an admin | `Game:revert` (protected), or an `error` reply: playing |
| playing | `{ping=true}`, or anything else | ignored: playing |
| playing | nothing for `idle_timeout` seconds (the page sends `{ping=true}` every 25 seconds) | logs that they went quiet: **leaving** |
| playing | a message that's too long (stopped by `limit_messages` at the first frame that makes it too long, or after it's read, if a frame with a 16-bit length did), the client closes, or the socket fails (S2 shuts it down) | **leaving**: out of `by_id` and `user_order`, `conn.closed`, wakes the writer, closes the WebSocket (this yields) |
| leaving | | **closed**: sends `users` to everyone |

The name is free again once **leaving** starts, so the same player can reconnect while
the old WebSocket is still closing.

## S2: A connection's writer (`write_messages`, server.lua)

| From | Event | To |
|---|---|---|
| waiting | a message is queued | **sending** (yields; drops the connection after `send_timeout`) |
| sending | sent | waiting, or sending the next one |
| sending | failed or timed out | shuts down the socket if it's open, which ends S1's read: **done** |
| any | more than `max_queued` bytes are queued (`queue_text` empties the queue and sets `conn.behind`) | shuts down the socket, likewise: **done** |
| waiting | `conn.closed` and nothing is queued | **done** |
| waiting | `conn.replaced` and nothing is queued | shuts down the socket, which ends S1's read (which only takes the person out of `by_id` and `user_order` if they haven't connected again): **done** |

## C3: Panels in the browser (`showPanels`, static/js/panels.js)

Panels are the Game tab of the sidebar (including How to play, which the starting rules show as a
panel), beside the Rules tab (actions and rules); which tab shows is remembered, and a link to a rule switches to Rules. Each `panels` message
replaces all the panels. Hidden panels (no parts) aren't shown. Each panel can be closed, which is remembered by its name. A button
with `run` sends its code like the Run button (`run`); one with `fill` puts it in the
editor. Buttons are disabled while offline.

## C1: The browser's connection (static/js/main.js)

| From | Event | To |
|---|---|---|
| logged out | submit the login form | **connecting**: drops any older socket's `onclose` handler and closes it |
| connecting | `welcome` | **online**: saves the name, hides the login, enables Run |
| connecting | `rejected` | shows why; the server closes the socket |
| connecting | closed | **logged out**: "Couldn't connect" unless a rejection is showing |
| online | every 25 seconds | sends `{ping=true}`, so that the server knows it's still there (S1) |
| online | `replaced` (they connected somewhere else) | online, until it's closed |
| online | closed | **logged out**: "Disconnected. Reconnect?", or if it was replaced, "Connected somewhere else. Reconnect here?" |

The code input's history (Ctrl+Up/Down) is separate: `historyPos` is between 0 and
`history.length`; at `history.length` the input shows the unsent draft.

## C2: Announcements in the browser

Announcements are messages from the game (`announce`) or chat (`chat`, with `from`), and
messages in a row from the same sender, within 5 minutes, with nothing else between them,
share one header. Code that you ran comes back as `input`, which opens a cell: one line
with its first line, which opens to show all of it; "running…" shows until it's done.
`result` and `error` replies go under the open cell, or on their own if none is open, like
a problem with table talk. `done` (or a new
cell, or a note about the connection) closes it. Announcements that the code caused come after its
cell, as they do for everyone else.


`lastSeq` is the seq of the last announcement shown. An announcement with a seq at or
below it is skipped, since it's already in the log. A `welcome` whose seq (the history's
length) is less than `lastSeq` means the server started a new game, so it resets to 0.

---

## Known risks, not fixed

Found by reading the code above, and confirmed by running it unless it says otherwise.
Problems that were fixed are in the git history.

- **The memory limit depends on the garbage collector.** `nomsu_limits` measures memory as
  `collectgarbage("count")` minus the count when the run started. Garbage left over from
  before (from an earlier entry, say) is in the starting count, and if it's collected during the run,
  the run can use that much more. So the same handler could pass live and fail on replay,
  breaking I1. Not reached in practice: `memory = 256 * 1024` is in KB (256 MB), far more
  than a run can use under its instruction limit; tried retaining 80,000 entries with
  garbage left around, and live and replay agreed. If the limit is lowered, run a full
  `collectgarbage()` before each run of the game's sandbox, or count memory another way.
- **The time that the game takes to answer counts against the player's time limit.**
  Handling a request doesn't count against the player's instructions or memory (G1), but
  `nomsu_limits` times a run from when it started, so a submission that sends many slow
  requests can run out of its second partway through. This only affects the player's
  code, not the game's history: each request that was handled is in it.
- **A silently dead guest keeps their name for a while.** If a guest's network drops
  without closing (a laptop sleeping), their connection stays **playing** until it has sent
  nothing for `idle_timeout` (90 seconds). Meanwhile they get "already connected". (People
  who logged in replace their old connection.)
- **Closing and writing at the same time.** When S1 starts **leaving**, `ws:close()` can
  write a close frame while S2 is partway through writing a message on the same socket.
  Not confirmed whether cqueues can interleave the two frames. The result would be a
  broken close on a connection that is closing anyway.
- **A new game is only noticed if it has fewer entries.** If the server is started with a
  new history that has already grown past a client's `lastSeq` by the time it reconnects,
  that client skips announcements it hasn't seen.
- **The text of a table lists its keys in Lua's order.** Text like `"\$t"` comes from
  Nomsu's own `as_text`, which uses Lua's `pairs`, not the sandbox's (I9), so its order
  can differ between replays. A rule that keeps that text in the game's state, or compares
  it, could break I1. Fixing it means swapping out Lua's global `pairs` while the game's
  sandbox runs.
- **Slow work stops everything.** Game code never yields, so each try holds up every
  connection while its code runs (for up to a second, by `LIVE_LIMITS`) and while the
  rules run again to check that it works the same after a restart, and a revert
  replays the history from the newest checkpoint before it before anyone else is served.
- **Usernames aren't unique.** People who log in with the Recurse Center get their full
  name, so two people can have the same one. Then `(player named ...)` gives the first of
  them, and a name like @"alice" in table talk isn't anyone.
