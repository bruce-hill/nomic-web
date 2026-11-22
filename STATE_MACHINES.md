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
| I6 | A player's sandbox never sees or changes the game: it has none of the game's state or actions, and can't define actions, only use Nomsu and the actions that `(when $player says ...)` rules define, which send requests. | `PlayerSandbox.new` (lib/player_sandbox.lua) |
| I7 | Panels and menus can't change the game: they're worked out in a transaction that's always rolled back, so only what they return lasts. They aren't part of handling an entry, and replaying the history doesn't work them out. The server works panels out for the people who are connected, when the game has changed, at most every half second, and a menu when someone opens it, and again with their panels while it's open. | `Sandbox:view`, `Sandbox:menu`, `Game:show_panels`, `show_panels_when_due` (server.lua) |
| I8 | The rules show everything in force: code is one of the rules if and only if enacting it worked. Code that fails while it's enacted has done nothing (it's undone, in a transaction), and what led to the enactment still happened. Enacting code also fails if running all the rules again, from the start, wouldn't define the same things (so a restart from a checkpoint gives the same game), which trials check too. | `Sandbox:enact`, `checkpoint.restart_problem`, lib/trial.lua |
| I9 | What the rules do doesn't depend on where a table's keys are in memory: a loop over a table visits positive whole numbers in order and then the other keys in the order they were added, which is the same every time the history is replayed. | The fork of Lua (vendor/lua/CHANGES-FROM-LUA.md) |
| I10 | The rules can't tell the time except from the history: `(now)` is the time of the entry that's being handled (in seconds since 1970, from the entry's whole milliseconds), so a replay gives them the same times. An entry is never earlier than the one before it, whatever the system's clock does. | `Game:now` (lib/nomic.lua), `Sandbox:handle` |
| I11 | Everything that's defined (actions, what players can say, what's done after events, panels, and menus) comes from a rule, as it's enacted, or from a starting rule. So running the rules again defines it all again. Code that a request or a panel runs can't define anything: an action it defines is local to it, and the kernel's functions for the rest fail. A definition also can't capture a local variable that holds data (like a loop's variable), which would have another value after a restart. | `Sandbox:may_define`, `Sandbox:check_new_actions`, and Nomsu, which only defines actions in its globals at the top level of the code it runs |
| I12 | The rules keep no data in variables: the game's data is its events (I13), its timers, and what the kernel keeps for it (its people and threads), which checkpoints save. A rule that leaves data in a variable isn't enacted, and isn't tried (see lib/trial.lua). After each request, what timers were scheduled with can be saved: it holds only strings, numbers, booleans, plain tables (which can be shared and have cycles) and people. A request that leaves anything else, like a function or a table with a default value (which has a function in its metatable), is undone. Panels can't break this, since they can't change the game (I7). | `Sandbox:check_variables`, `Sandbox:check_state`, `store.check_state` |
| I13 | The record of each time an event happened is a row of the database's `events` table, and nowhere else: its arguments as they were then, one to a column, with its sequence number and its time. Later changes to the arguments don't change it, and rules only get copies of it, so they can't change the past. The row is added as the event happens, in a savepoint that joins the sandbox's transaction (`EventLog:transaction`), so if what made it fails, it's rolled back with it, and an entry is saved with its events (H1). Rules only see the events up to the sandbox's `event_count`, and none while its rules run as it's made, so a checkpoint's rules run the same way when it's restored. Replaying entries (after a checkpoint, or a revert) forgets the events after the checkpoint first, and records them again. | `FIRE` (lib/sandbox.lua), lib/events.lua, `Game:commit`, `Game:rebuild` |
| I14 | Timers go off in the history: an alarm entry, at the time it's added, does every timer that's due by then, in order of when each was due, with (now) as each one's own due time. A request first lets the timers that are due go off, so the history is in order of time. A timer is part of the game's data (it's checked, and kept in checkpoints), and goes off again at most once a minute. | `Sandbox:run_timers`, `Game:run_due`, `run_timers_when_due` (server.lua) |
| I15 | The rules read the same messages every time the history is replayed (they read a message by its number, or by its reference's text, like "(Message 42)", which is all that a request can have of one): an entry keeps the number of the chat's last message when it was handled (`last_message`), and the rules can only read messages up to it, which never change. A rule keeps the `last_message` of when it was enacted (`last_messages`), which it reads up to when the rules run again, as when a checkpoint is restored. Reading one counts as the same number of instructions whether or not it was read before (`MESSAGE_COST`). They can't read what was done to messages (whether one is censored), which only the page shows (G4). | `Sandbox:message`, `Sandbox:handle`, `Sandbox.new`, `Game:answer`, `Game:run_due` |
| I16 | Only the kernel records approvals of ballots (see `(ballot for $code)` in KERNEL.md), and only for the person who sent the request being handled: when a request to approve of an open ballot is handled, or when a ballot is opened for code that the request has as an argument that's code. A ballot is enacted at most once: enacting it closes it. | `APPROVE`, `OPEN_BALLOT` and `enact` (lib/sandbox.lua) |
| I17 | What a player says is only handled for the request that's being handled, as from the person who sent it: the kernel's `handle` refuses any other event, and the rules can't reach the handlers. | `handle` (lib/sandbox.lua) |
| I18 | A rule's mandates are worked out once, as it's enacted: the ones it asked for (see `authorize with` in KERNEL.md) that its ballot earned, and what those include. They never change, and checkpoints keep them with the rules. | `Sandbox:enact`, checkpoint.lua |
| I19 | Everything that needs something is checked as it's done, in the kernel's own function for it (`CENSOR`, `FIRE`) or in the wrapper of a rule's action, against the mandates that the rule whose code is running holds, or, as a ballot's code is enacted, against what the ballot earned. Which rule's code is running is kept on a stack, by wrappers of what rules define, since Lua's stack loses the caller of a tail call. | `Sandbox:check_call`, `Sandbox:attributed` |
| I20 | Enacting code needs what changing each thing it changes needs, as it was before the code ran: what the constitution needs, for what's part of it, which includes everything that it, and the mandates, use; and the mandates of each rule whose code uses it. | `Sandbox:start_enactment`, `Sandbox:note_changes` |
| I21 | An event that can only happen in some actions only happens in their code, never at the top level of a rule as it's enacted. | `FIRE`, `ONLY_IN` |

## G1: Handling a request (`Game:answer`, lib/nomic.lua)

One pass of this machine for each request: from `Game:submit` for table talk (which replies
with the problem), and for each request that a submission sends (up to
`MAX_REQUESTS`), while the player's code waits for the answer. It runs outside the
player's limits (`Limits.run_unlimited`), so the game's sandbox gets its own, and how much
of the player's budget is left can't change what the game does (I1).

| From | Event | To |
|---|---|---|
| start | request doesn't serialize, or is over `MAX_REQUEST` | **refused**: reply with an error. Nothing changes. |
| start | request is plain data | **running** in the game's sandbox, with effects that collect the messages it posts (one message, with its recipients, for each post to many people), collect what's printed (for the server's log), and call `Game:trial` (lib/trial.lua) for tries |
| running | the rules finish | **handled**: the sandbox may have changed |
| running | the rules fail (error or limit) | **undone**: the transaction that they ran in is rolled back, so the sandbox is as it was before the request, and so is everything the effects collected, except what was printed and whether a try's code compiled (`effects.failed`). The entry is marked `failed`. Panels aren't worked out again. Goes on from **noted**, with nothing to tell anyone. |
| handled | `Game:note` | **noted**: in `history`, and its messages are in the chat (G4) |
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
| player's | `PlayerSandbox.new` (lib/player_sandbox.lua), for each submission (and to list the actions players can use) | `LIVE_LIMITS` | the player's: the requests it sends, which the game handles (G1) before the action returns (it can't print) |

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
make the same tries. They do if I1 holds before the entry. A try sees what the entry
has done so far (like a variable the handler set before it tried), which a replay can't
reproduce, and doesn't need to, since it uses the recorded results. Nothing a try does
reaches the game: its transaction is always rolled back.

## G4: The chat (`Chat`, lib/chat.lua)

Every message that the game posts is a row of the database's `messages` table, numbered
in order (its `id`), with the `seq` of the entry that posted it (its position in
`game.history`), that entry's `time` (in milliseconds since 1970, see I10), its sender
(`from`, a player for chat, or nil for a message from the game), whether it's `private`
(see `(psst $people $message)`), and its text. The `recipients` table says who it was
posted to, with a row for each of them, so a message to everyone is kept once.

Messages are written in `Game:note`, in the transaction that saves their entry, so an
entry that isn't saved posted nothing. They aren't part of the entries, aren't made again
by replaying, and stay when the game is put back as it was (`Game:revert`). The `reverts`
table has each revert's seq and the seq it went back to. Going back from the last entry,
a revert skips back to where it went, and the entries it skipped (with any reverts among
them) are on a timeline that was undone, which `Chat:undone` gives as `{after, before}`
spans. Their messages are too, until a later revert puts those entries back. Pages are
sent the spans after the recent messages when they connect, and after each revert. `Game:recent`
is the last `MAX_RECENT` messages that a person was sent, oldest first, which they're
sent when they connect.

The `marks` table has what was done to messages after they were posted: messages that
were censored or uncensored, each with the seq of the entry that did it. They're written in the transaction that saves their entry, like
messages, and a mark from an entry on a timeline that was undone is undone too.
`Chat:marks_of` adds up messages' marks, and `Game:recent` and `Game:marks` put that with
the messages for the page, which leaves out a censored message's text. People are sent `marked` with
what a message shows now when an entry or a revert changes it (`Game.marked`).

## G5: What each player sees (`Game:panels`, `Game.shown`)

A player's view is a list of `{name, parts}` (empty parts: the panel is hidden) or
`{name, error}`, which `Sandbox:view` works out (I7). Parts are the widgets that the panel
showed (`Sandbox:collect`), each checked as it's shown (`widget`), and all of them at most
`MAX_PANEL`. `Game.shown` is what each player was last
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
entry (see `Game:commit`), and so are its `messages` and `recipients` tables, the chat (G4).

| From | Event | To |
|---|---|---|
| (start) | `Storage.open`, the rows are numbered 1 to N with none missing | **open**, with the N entries |
| (start) | a row is missing, or one doesn't load | error: the server doesn't start (don't silently lose history) |
| open | `append` succeeds | open, with one more row in `journal`, in the transaction that has a row in `events` for each event of the entry, and a row in `messages` for each message it posted |
| open | `append` fails (like when the disk is full) | open, without any of the rows. The error goes on, and the entry never happened (G1). |

A crash of the machine can lose the last few rows (a commit doesn't wait for the disk),
but never part of one.

## S1: A connection (`on_stream` and `play`, server.lua)

| From | Event | To |
|---|---|---|
| request | not a GET | 405 |
| request | `/`, or an html, css, js, svg or txt file in static/ (see `access.static_file`) | the page, or that file |
| request | anything else but `/ws` | 404 |
| request | `/ws`, but not an upgrade | 400 |
| request | `/ws` from another site's page (its `Origin` isn't this host) | 403 |
| request | `/ws` upgrade | **accepted** |
| accepted | no valid session cookie (or, with `--guests`, an invalid name), or it's a guest's ID that someone online has | sends `rejected`, closes with 1008: **closed** |
| accepted | otherwise (no yield between the check and the next step) | **playing**: in `by_id` and `user_order` (replacing the person's old connection, if there is one, which keeps their place in `user_order`, and which is sent `replaced` and closed: S2); a writer (S2) starts; `Game:set_profile` (protected like submissions, I5); queues `welcome` (with the number of the chat's last message as `last_message`), `threads` (with the titles), `rules`, `actions` and `panels`, then `users` to everyone, then the last messages that were to them (`Game:recent`), then `undone` |
| playing | a message of at most `max_message` bytes, JSON `{code, thread}` | `Game:submit` (protected), from the thread (a reference, like "(Thread 3)") whose page it was sent from, if it was. Replies go only to the player. Then queues `done` for them: playing |
| playing | `{history = thread}` | queues `history` with the thread and the last messages to them in it (`Game:recent`): playing |
| playing | `{menu, request}` | `Game:open_menu` (protected) for what was clicked, by its reference, and queues `menu` with the same `request` and the sections, or the problem. The game works it out again with the person's panels, and the server queues `menu` again when it changes (`menu_changed`): playing |
| playing | `{closed_menu}` | `Game:close_menu`, if it's the request that opened the menu that's open; closing the connection closes it too: playing |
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

## C1: The browser's connection (static/js/main.js)

| From | Event | To |
|---|---|---|
| (start) | the page loads | **connecting**, with the session cookie, behind the login dialog |
| logged out | submit the login form | **connecting**: drops any older socket's `onclose` handler and closes it |
| connecting | `welcome` | **online**: saves the name, hides the login, enables Send |
| connecting | `rejected` | shows why, and the Recurse Center's login link or a guest's name, whichever the server allows; the server closes the socket |
| connecting | closed | **logged out**: "Couldn't connect" unless a rejection is showing |
| online | every 25 seconds | sends `{ping=true}`, so that the server knows it's still there (S1) |
| online | `replaced` (they connected somewhere else) | online, until it's closed |
| online | closed | **logged out**: "Disconnected. Reconnect?", or if it was replaced, "Connected somewhere else. Reconnect here?" |

The code input's history (Ctrl+Up/Down) is separate: `historyPos` is between 0 and
`history.length`; at `history.length` the input shows the unsent draft.

## C2: Announcements in the browser

Announcements are messages from the game (`announce`) or chat (`chat`, with `from`), and
messages in a row from the same sender, within 5 minutes, with nothing else between them,
share one header. Code that you ran comes back as `input`, which starts a run, but shows
nothing. `error` replies are kept with the run, or shown on their own if there isn't one,
like a problem with table talk. `done` (or new `input`, or a note about the connection)
ends it, and only if it had a problem does it show a row that's just for you, with the
code, its problems and a button that puts the code in the editor again. So the row comes
after the announcements that the code caused, and code that worked only shows in what it
caused.

Each thread (a reference, like "(Thread 3)") has a page, which the address names (like
`#thread-3`), with the menu of what it's about at the top, if it's about something (or its
title, if it isn't), and a feed of its messages below. The server sends the threads
(`threads`, from `Game:threads`, with the titles of references, from `Game:titles`) when
someone connects, and to everyone when one is started or a title changes, before the
messages that mention it. In running text, a reference shows short, with an emoji of its
kind, like "📝 Proposal 7", or "💬 Proposal 7 discussion" for the thread about it, and its
title shows when it's hovered; titles show in full in the list of threads (see
`displayText` and `fullTitle` in refs.js). The list above the log has the general chat and
the threads, the ones where something was said last (or that were started last) first, and
marks the ones with a message after the last one that was seen there (which the page
remembers). The page asks for a thread's messages (`{history = thread}`) the first time
it's shown, and again after connecting, and `history`, which has everything in the thread
that isn't private (and what's private to them), even from before they came to the game,
replaces what its feed had; until then, a message in it only moves it up the list. What's
typed is sent from the thread that's showing, and what you run and notes about the
connection show in its feed. The menu at the top is asked for again when a popup's menu
closes, since the server keeps one menu open for each person.


Each run of messages from entries in an undone span (see G4), with whatever came between
them, is folded into a closed block before the announcement of the revert that undid it.
When new spans come, the blocks are unfolded and folded again, keeping open the ones that
were open, since a revert can put messages back.

`lastMessage` is the id of the last announcement shown (its number in the chat, G4). An
announcement with an id at or below it is already in the log, so it only updates what it
shows there, like whether it's censored (as `marked` does). A `welcome` whose `last_message` is
less than `lastMessage` means the server started a new game, so it resets to 0, and the
log forgets the old game's messages (`forgetMessages`), whose rows stay, but can't be
clicked.

## C3: Panels in the browser (`showPanels`, static/js/panels.js)

Panels are in the sidebar beside the log (including How to play, which the starting rules
show as a panel). The header switches between the chat (the log and the sidebar) and the
Rules page (actions and rules), which is remembered, and a link to a rule shows the Rules
page. On a narrow screen the sidebar covers the log, and the header has a Game button for
it. Each `panels` message replaces all the panels. Hidden panels (no parts) aren't shown.
Each panel can be closed, which is remembered by its name. Panels, menus and the game's
messages show their widgets with `widgetElements` (static/js/widgets.js). A button with
`run` sends its code like the Send button; one with `fill` puts it in the editor. Buttons are disabled while offline. The log shows widgets only for messages
without a sender. Disabled buttons stay disabled when the others are enabled again.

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
- **A new game is only noticed if it has fewer messages.** If the server is started with a
  new game whose chat has already grown past a client's `lastMessage` by the time it reconnects,
  that client skips announcements it hasn't seen.
- **Slow work stops everything.** Game code never yields, so each try holds up every
  connection while its code runs (for up to a second, by `LIVE_LIMITS`) and while the
  rules run again to check that it works the same after a restart, and a revert
  replays the history from the newest checkpoint before it before anyone else is served.
- **Usernames aren't unique.** People who log in with the Recurse Center get their full
  name, so two people can have the same one. Code refers to people by their IDs, like
  `(Person "rc:1234")`, so that only matters to the page's autocomplete after "@", which
  shows them all.
