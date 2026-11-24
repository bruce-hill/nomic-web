# State machines

This document lists the places where the app keeps state that changes over time. For each
place, the document gives the possible states and the transitions between them. Each
machine names the code that it describes. Keep this document up to date when you change
that code.

The server is one process that runs one cqueues loop. Coroutines switch only where code
yields, like at socket reads and writes and at `condition:wait`. **Game code never
yields.** `Game:submit`, `Game:set_profile`, `Game:revert` and everything that they call
run from start to finish without another coroutine running. That code includes the
sandboxes, the database, and the queueing of messages. So the only concurrency is between
the coroutines of the connections (S1, S2), not inside the game (G1 to G4).

## Invariants

The machines below exist to keep these invariants true.

| # | Invariant | Kept by |
|---|---|---|
| I1 | The game's database has the game's data as it is after the effective entries of `game.history` (I12). The database's head is the number of entries that the data includes (see lib/game_info.lua). Starting the game runs the rules in the database and replays the effective entries after the head, which are usually none. Replaying all the entries in a new sandbox gives the same state. A revert entry `{revert_to=N}` stands for the entries up to N, followed by the profile entries after N (see `Game:revert`). A revert forgets the data after entry N, or after an earlier entry if an earlier revert went back further, and replays from there. Data that other code made isn't used, and the game replays the whole history. | G1 adds every request that the sandbox handles to the history. If the rules fail to handle a request, the sandbox rolls back the request's transaction, so the request does nothing. The entry is marked `failed`, and replays skip it. Replays use the recorded results of tries (G3), and limits that don't depend on time (G2). Each entry's random numbers come from the game's secret and the entry's number (`Sandbox:handle`). (try ... if it fails with $msg ...) gives the rules only an error's message, since Nomsu's whole error text differs in a replay (see `Sandbox.new`). The tests compare restarted and replayed games with the live game, and the test harness replays every game that a test makes (see tests/harness.lua). |
| I2 | The database's journal holds `game.history`. The game adds an entry to the history and saves it in one transaction. So if saving the entry fails, it never happened. | H1, `Game:commit` |
| I3 | Every person in `by_id` has a connection that is reading, and appears once in `user_order`. | S1 |
| I4 | A client shows each announcement once. | C2 |
| I5 | Everyone whose code runs has come to the game first. The history has a profile entry for each person before their first request. So the rules know the person's profile, and the person is one of `(everyone)`. | `play` (server.lua) calls `Game:set_profile` before `play` reads any messages. |
| I6 | A player's sandbox never sees or changes the game. The sandbox has none of the game's state or actions, and code in it can't define actions. The code can only use Nomsu and the request-sending actions that `(when $player says ...)` rules define. | `PlayerSandbox.new` (lib/player_sandbox.lua) |
| I7 | Panels and menus can't change the game. The sandbox works out panels and menus in a transaction that it always rolls back, so only the returned values last. Panels and menus aren't part of handling an entry, and replaying the history doesn't work them out. The server works out panels for the connected people when the game has changed, at most every half second. The server works out a menu when someone opens it, and again with that person's panels while it's open. | `Sandbox:view`, `Sandbox:menu`, `Game:show_panels`, `show_panels_when_due` (server.lua) |
| I8 | The rules show everything in force. Each top-level statement of some code is a rule if and only if enacting the code worked. Code that fails while it's enacted has done nothing, because the sandbox rolls back the code's transaction. The entry that led to the enactment still happened. Enacting code also fails if running all the rules again from the start wouldn't define the same things. That check makes a restart give the same game. Trials make the same check. | `Sandbox:enact`, `Sandbox:restart_problem`, lib/trial.lua |
| I9 | The rules' behavior doesn't depend on where a table's keys are in memory. A loop over a table visits the positive whole number keys in order, and then the other keys in the order they were added. So the order is the same every time the history is replayed. | The fork of Lua (vendor/lua/CHANGES-FROM-LUA.md) |
| I10 | The rules can only tell the time from the history. `(now)` is the time of the entry that's being handled, in seconds since 1970. The sandbox computes `(now)` from the entry's whole milliseconds, so a replay gives the rules the same times. An entry is never earlier than the entry before it, whatever the system's clock does. | `Game:now` (lib/nomic.lua), `Sandbox:handle` |
| I11 | Everything that's defined comes from a rule as it's enacted, or from a starting rule. Definitions include actions, the actions that players can say, the code that runs after events, panels, and menus. So running the rules again defines everything again. Code that a request or a panel runs can't define anything. An action that such code defines is local to it, and the kernel's functions for other definitions fail. A definition also can't capture a local variable that holds data, like a loop's variable. After a restart, the variable would have another value. | `Sandbox:may_define`, `Sandbox:check_new_actions`, and Nomsu. Nomsu only defines global actions at the top level of the code that it runs. |
| I12 | The rules keep no data in variables. The game's data consists of events (I13), proposals (I16), enactments, timers, and the people's profiles. The database keeps each event, proposal, enactment, timer and profile with the number of the entry that enacted, scheduled or set it, and the game forgets them like proposals (I16). A revert keeps people's profiles, because the game replays the profile entries that the revert undoes. While the rules run again, the rules see nobody's profile. The database keeps each due time of a timer with the number of the entry that set it, so a revert can put a timer's due time back. The starting files have no entry, so only replaying the whole history forgets them. Then the game runs the starting files in rules/*.nom again. The sandbox works out the rules from the enactments each time that it runs them (see `Sandbox:plan`). The game doesn't enact a rule that leaves data in a variable, and trying it reports the problem (see lib/trial.lua). A timer's arguments can hold only strings, numbers, booleans, plain tables, and people. Plain tables can be shared and can have cycles. Scheduling a timer with any other value fails, like a function or a table with a default value. A table with a default value has a function in its metatable. Panels can't break this invariant, since they can't change the game (I7). | `Sandbox:check_variables`, `timers.schedule`, `store.serialize_args` |
| I13 | The database's `events` table has a row for each time an event happened. The row is the only record of the event. The row has the event's arguments as they were then, one to a column, with the event's sequence number and time. A long argument is kept once in the `texts` table, by the SHA-256 hash of the argument, and the row has the hash. A query matches a long argument by its hash. Later changes to the arguments don't change the row. Rules only get copies of the row, so they can't change the past. `kernel_fire` adds the row as the event happens, in a savepoint that joins the sandbox's transaction (`EventLog:transaction`). So if the code that made the event happen fails, the row is rolled back with the code's other changes. The game saves an entry together with its events (H1). Rules only see the events up to the sandbox's `event_count`. Each row also has the number of its entry. While a new sandbox runs the rules, the rules see no events, so the rules run the same way whenever the game starts. Replaying entries after a revert, or after the code changes, first forgets the events of those entries, and then records the events again. | `kernel_fire` (lib/sandbox.lua), lib/events.lua, `Game:commit`, `Game:rebuild` |
| I14 | Timers go off in the history. An alarm entry runs each timer that's due by the entry's time once, in order of due time. Only the timers that earlier entries scheduled run, so an alarm entry always ends. While a timer runs, `(now)` is the timer's own due time. A recurring timer keeps its schedule: after it runs, it's due at the first of its times after the alarm's time. A request first lets the due timers go off, so the history stays in order of time. The database keeps the timers (see lib/timer_log.lua). A recurring timer goes off at most once every 10 minutes. | `timers.run`, `Game:run_due`, `run_timers_when_due` (server.lua) |
| I15 | The rules read the same messages every time the history is replayed. The rules read a message by its number, or by the text of its reference, like "(Message 42)". A request can only carry a message as that text. Each entry keeps the number of the chat's last message when it was handled (`last_message`). The rules can only read messages up to that number, and those messages never change. Each rule keeps the `last_message` from when it was enacted (`last_messages`). When the rules run again, like when the game starts, each rule reads messages up to its own `last_message`. Reading a message costs the same number of instructions whether or not it was read before (`MESSAGE_COST`). The rules can't read the changes to a message after it was posted, like censorship. Only the page shows those changes (G4). | `Sandbox:message`, `Sandbox:handle`, `Sandbox.new`, `Game:answer`, `Game:run_due` |
| I16 | Each proposal is an event, `($author proposed $code as $prop)`, that only `(a new proposal of $code)` can make happen. Events never change, so a proposal's code is sealed. Deciding a proposal is an event too, and so is closing it. Only the actions that decide proposals can close one, and each of them checks the proposal first (see rules/14-deciding-proposals.nom). A proposal's author is the person who sent the request being handled, and only if the request has the proposal's code as a code argument (see `(the sender of the code $code)` in kernel_md). A vote can only be recorded by the vote handlers and by the action that attaches the author's approval (I21). `(check the enactment)` counts the voters that the rules' `(the $vote voters on $prop)` gives. Only `(enact the proposal $prop)` can enact a proposal, and only while the proposal is open (see rules/14-deciding-proposals.nom). `(check the enactment)` enacts only a proposal's own code, with the proposal's author, and a proposal becomes rules at most once. | `(the sender of the code $code)` and `(enact $code by $author for $prop)` (lib/sandbox.lua), rules/03 to rules/14 |
| I17 | The game only handles a player's request while that request is the one being handled, and only as from the person who sent it. The kernel's `handle` refuses any other event, and the rules can't reach the handlers. | `handle` (lib/sandbox.lua) |
| I18 | `(check the enactment)` works out the mandates of each version of a rule once, as the version is enacted. The version's mandates are the mandates that its code asked for (see `authorize with` in rules/10-authority.nom). The code's proposal has to earn all of them. The mandates of each version are an event, `($rule holds mandates $mandates)`, that only `(check the enactment)` can make happen. So a version's mandates never change. A new version of a rule holds only its own mandates. The kernel calls `(check the enactment)` before it enacts code, and no other code can give the check a report. | `Sandbox:enact`, rules/10-authority.nom and rules/12-checking-proposals.nom |
| I19 | The kernel calls the guard that the rules declared for an action before every call of the action, including the kernel's own actions and `kernel_fire`. The call is in the wrapper of each of the kernel's actions and each of the rules' actions. The guard in rules/10-authority.nom compares the requirement with the mandates of the rule whose code is running. Each top-level statement of enacted code runs as its own rule. The kernel notes each guarded call by code that's being enacted, and `(check the enactment)` compares those calls' requirements with the mandates that the proposal earned. The kernel enacts code only if the code makes the same calls and changes that `(check the enactment)` checked. The wrappers keep a stack of the rules whose code is running, since Lua's stack loses the caller of a tail call. A listener's action runs as the listener's rule (see `fire`). The rules can't use coroutines, since an error or a yield inside a coroutine would leave a rule on the stack, and each entry starts with empty stacks. | `Sandbox:guard`, `Sandbox:attributed`, `Sandbox:run_rule`, `Sandbox:enact`, `fire`, rules/10-authority.nom and rules/12-checking-proposals.nom |
| I20 | Enacting code needs the requirement for changing each thing that the code changes, as it was before the code ran. `(check the enactment)` checks the requirements before the code runs, from the kernel's report of a trial run. Changing a part of the constitution needs the constitution's requirement. The constitution includes everything that it, the mandates and the mandates' tests use, including the actions in rules/10-authority.nom and rules/12-checking-proposals.nom that check authority. Changing anything that a rule's code uses also needs the mandates of that rule. | `Sandbox:finish_enactment`, `Sandbox:enact`, rules/12-checking-proposals.nom |
| I21 | An event that can only happen in some actions only happens in the code of those actions. The event never happens at the top level of a rule as the rule is enacted. rules/10-authority.nom and rules/14-deciding-proposals.nom declare where the event can happen, and the guard in rules/10-authority.nom checks the action whose code is running. The kernel wraps every action that a rule defines, including the starting rules' actions, so it knows which definition's code is running. | `Sandbox:guard`, `Sandbox:wrap_actions`, rules/10-authority.nom and rules/14-deciding-proposals.nom |

## G1: Handling a request (`Game:answer`, lib/nomic.lua)

The game makes one pass of this machine for each request. `Game:submit` handles table
talk with `Game:talk`, which makes a pass and replies with the problem. `Game:submit` also
makes a pass for each request that a submission sends, up to `MAX_REQUESTS`, while the
player's code waits for the answer. A pass runs outside the player's limits
(`Limits.run_unlimited`), so the game's sandbox gets limits of its own. As a result, the
rest of the player's budget can't change the game's behavior (I1).

| From | Event | To |
|---|---|---|
| start | the request doesn't serialize, or it's larger than `MAX_REQUEST` | **refused**: the game replies with an error. Nothing changes. |
| start | the request is plain data | **running** in the game's sandbox. The effects collect the messages that the request posts. A post to many people makes one message with all the recipients. The effects also collect printed text for the server's log, and call `Game:trial` (lib/trial.lua) for tries. |
| running | the rules finish | **handled**: the sandbox may have changed. |
| running | the rules fail, with an error or at a limit | **undone**: the sandbox rolls back the transaction that the rules ran in. So the sandbox is as it was before the request. Everything that the effects collected is rolled back too, except the printed text (`effects.failed`). The entry is marked `failed`. The machine goes on from **noted**, with nothing to tell anyone. |
| handled | `Game:note` | **noted**: the entry is in `history`, and its messages are in the chat (G4). |
| noted | `record` (H1) runs, as the last step of the transaction that the entry is done in (`Game:commit`) | **recorded** |
| noted | `record` fails | **lost**: the transaction is rolled back, so the game is as it was before the request. The game tells the person that it couldn't save the request. |
| recorded | | The server sends the threads and titles if the titles changed. The server tells each recipient about the messages sent to them, and logs the printed text. The server sends the rules if a rule was enacted, and says that panels are due (`Game:changed`, I7). |
| | the rules failed | **failed**: returns the problem. In a submission, the action that sent the request raises the problem as an error. The error stops the player's code unless the code catches it. |
| | the answer is larger than `MAX_ANSWER` | **failed**: returns that problem. The answer is a plain copy of the value that `(handle $event)` returned. |
| | otherwise | **answered**: returns the answer. The action that sent the request returns the answer to the player's code. |

Nothing between **handled** and **recorded** may raise an error, or I1 breaks. An error
there would leave the sandbox changed without a history entry that explains the change.

## G2: A sandbox (`Sandbox`, lib/sandbox.lua)

These fields of a sandbox change: `effects`, `tries`, `tried`, `nomsu.limits`,
`RUNTIME_ENV.event`, `now`, `entry_number`, `handled_tries`, `panels`, `views` and
`viewing`. The rules, proposals, timers and profiles are in the database instead
(I12).
`tries` and `tried` hold the results of this run's tries. `Sandbox:atomically` keeps
`tries` and `tried` when it undoes other changes. `nomsu.limits` is each run's own copy of
`limits`. `Sandbox:atomically` lowers `nomsu.limits` by the work that it undoes.
`RUNTIME_ENV.event` and `now` are set only while the sandbox handles an event. `viewing`
is set only while the sandbox works out a panel, and `enact` fails while `viewing` is set.
Enacting code does everything or nothing (`Sandbox:atomically`). Each body that runs after
an event also does everything or nothing.

| Kind | Made by | Limits | Effects |
|---|---|---|---|
| game | `Game:rebuild`, when the game starts and after each revert | `REPLAYED_LIMITS`: instructions and memory, with no time limit | live (G1), or `replaying(entry)` while `Game:rebuild` replays entries |
| the game, trying | `Game:trial`, for each try. The try uses the game's sandbox in the state partway through the entry that tries. The try runs in a transaction that's always rolled back. | `LIVE_LIMITS`, which adds a limit of 1 second | `SILENT` |
| player's | `PlayerSandbox.new` (lib/player_sandbox.lua), for each submission, and to list the actions that players can use | `LIVE_LIMITS` | The player's effects send requests. The game handles each request (G1) before the action that sent it returns. A player's sandbox can't print. |

| From | Event | To |
|---|---|---|
| new | `Sandbox.new` loads the kernel (lib/kernel.nom), calls `seal()`, and runs the rules that the database keeps. `Sandbox.start` puts the starting rules (rules/) in the database first. | **ready** |
| ready | `run(code, effects)` | **running**, with those effects and `tries = 0` |
| running | `enact` | running, with one more rule (I8). If the code failed, `enact` raises the code's error. |
| running | `try enacting`, while `tries <= MAX_TRIES` | running: calls `effects.try` |
| running | `try enacting`, after `MAX_TRIES` | the run fails |
| running | the run finishes or fails | **ready**. `effects` still points to the last run's effects, and nothing calls them between runs. |

A try runs with `SILENT`. `SILENT.try` raises an error, so a try can't start another try.
While a sandbox works out panels, the effects are `VIEWING`. Any kind of sandbox except a
player's sandbox can work out panels. With `VIEWING`, messages and printed text go nowhere,
and trying or enacting anything fails.

## G3: Tries (`Game:trial` and lib/trial.lua, recorded in `entry.recorded`)

| Where | What `try enacting` gives |
|---|---|
| the game, live | `Game:trial(code)` runs the code in the game's sandbox, outside the limits of the running code, in a transaction that's always rolled back. The trial gets the problem out by raising it as an error. The error was made inside the transaction, so it survives the rollback, as in `Sandbox:view`. A failure in the kernel during the trial gives "Trying that didn't work." The trial appends the result, or `false`, to `entry.recorded`. |
| the game, replaying | the next result from `entry.recorded`. `false` gives nil. |
| a try | an error |
| a player's sandbox | nothing, because a player's sandbox has no `try enacting` |

The live run and the replayed run see the same results in the same order, as long as the
rules make the same tries. The rules make the same tries if I1 holds before the entry. A
try sees the entry's changes so far, like a variable that the handler set before the try.
A replay can't reproduce that state, and doesn't need to, since it uses the recorded
results. No change that a try makes reaches the game, because the try's transaction is
always rolled back.

## G4: The chat (`Chat`, lib/chat.lua)

The chat is in the database's `messages` table, with a row for each message that the game
posts. The rows are numbered in order, and the number is the message's `id`. Each row has
the `seq` and `time` of the entry that posted the message. `seq` is the entry's position
in `game.history`. `time` is in milliseconds since 1970 (see I10). Each row also has the
message's sender (`from`), whether the message is `private`, and the message's text. The
sender is a person's ID for chat, or nil for a message from the game. A message is private
if someone sent it with `(psst $people $message)`. The `recipients` table has a row for
each person that a message was posted to, so the database keeps a message to everyone
once.

`Game:note` writes messages in the transaction that saves their entry. So an entry that
isn't saved posts nothing. Messages aren't part of the entries, and replaying doesn't make
messages again. Messages stay when the game is put back as it was (`Game:revert`). The
`reverts` table has each revert's seq and the seq that the revert went back to. Going back
from the last entry, a revert skips back to the entry that it went back to. The entries
that the revert skipped, including any reverts among them, are on an undone timeline. The
messages of those entries are on the undone timeline too, until a later revert puts the
entries back. `Chat:undone` gives the undone timeline as a list of `{after, before}`
spans. The server sends the spans to a page after the recent messages when it connects,
and again after each revert. `Game:recent` gives the last `MAX_RECENT` messages that a
person can read, oldest first. The messages come from the general chat and from every
thread. The server sends those messages to the person when they connect.

The `marks` table records changes to messages after they were posted. Each mark says that
a message was censored or uncensored, and has the seq of the entry that made the change.
The game writes marks in the transaction that saves their entry, like messages. A mark
from an entry on an undone timeline is undone too. `Chat:marks_of` adds up the marks of
messages. `Game:recent` and `Game:marks` combine the marks with the messages for the page,
and leave out a censored message's text. When an entry or a revert changes what a message
shows, the server sends people a `marked` update with the message's new contents
(`Game.marked`).

## G5: What each player sees (`Game:panels`, `Game.shown`)

A player's view is a list of panels, and `Sandbox:view` works it out (I7). Each panel is
`{name, parts}` or `{name, error}`. Empty parts mean that the panel is hidden. The parts
are the widgets that the panel showed (`Sandbox:collect`). The kernel checks each widget
as the panel shows it (`widget`). All of a panel's widgets together are at most
`MAX_PANEL` bytes. `Game.shown` has the serialized view that each player was last sent.
`Game.shown_at` has the value of `Game.changes` when each player was last shown a view.
`Game.changes` counts the changes to the game. `Game:show_panels` works out views only for
players who are online and whose `shown_at` is behind. `Game:show_panels` sends a view
only if it differs from the last view that the player was shown. `Game.shown` and
`Game.shown_at` start empty, so after a restart, a player who connects gets `Game:panels`
right away.

## H1: The database (`Storage`, lib/storage.lua)

The database is one SQLite file in write-ahead-log mode. The `journal` table has a row for
each entry of `game.history`. Each row has the entry's sequence number and time, and the
entry as plain data (`store.serialize`). The sequence number is the entry's position in
the history. The `events` table is the record of events (I13). The game writes events as
they happen, in the same transaction as their entry (see `Game:commit`). The game writes
the chat's `messages` and `recipients` tables (G4) in that transaction too, along with the
tables of the game's data (I12). The `game_info` table has the game's secret, the version
of the code that made the data, and the head (see lib/game_info.lua).

| From | Event | To |
|---|---|---|
| (start) | `Storage.open` finds rows numbered 1 to N, with none missing | **open**, with the N entries |
| (start) | a row is missing, or a row doesn't load | error: the server doesn't start, so no history is silently lost |
| open | `append` succeeds | open, with one more row in `journal`. The same transaction adds a row in `events` for each event of the entry, and a row in `messages` for each message that the entry posted. |
| open | `append` fails, like when the disk is full | open, without any of the rows. The error propagates, and the entry never happened (G1). |

A crash of the machine can lose the last few rows, because a commit doesn't wait for the
disk. A crash never saves part of an entry.

## S1: A connection (`on_stream` and `play`, server.lua)

| From | Event | To |
|---|---|---|
| request | not a GET | 405 |
| request | `/`, or an html, css, js, svg or txt file in static/ (see `access.static_file`) | the page, or that file |
| request | any path except `/ws` | 404 |
| request | `/ws`, but not an upgrade | 400 |
| request | `/ws` from another site's page, with an `Origin` that isn't this host | 403 |
| request | `/ws` upgrade | **accepted** |
| accepted | One of these: no valid session cookie; with `--guests`, an invalid name; a guest ID that someone online already has. | The server sends `rejected` and closes the connection with code 1008: **closed** |
| accepted | otherwise, with no yield between the check and the next step | **playing**. The person is in `by_id` and `user_order`. If the person had an old connection, the new connection replaces the old one and keeps its place in `user_order`. The server sends `replaced` to the old connection and closes it (S2). A writer (S2) starts. `Game:set_profile` runs, protected like submissions (I5). The server queues `welcome`, with the number of the chat's last message as `last_message`. Next, the server queues `threads` with the titles, and then `rules`, `actions` and `panels`. Then the server sends `users` to everyone. Then the server queues the last messages to the person (`Game:recent`), and then `undone`. |
| playing | a message of at most `max_message` bytes, in the JSON format `{code, thread}` | `Game:submit` runs (protected). `thread` is the reference that the thread is about, for the thread page that the person sent the message from, like "(Proposal 7)", or nil for the general chat. Replies go only to the player. Then the server queues `done` for the player: playing |
| playing | `{menu, request}` | `Game:open_menu` runs (protected) for the reference that the person clicked. The server queues `menu` with the same `request` and the menu's sections, or with the problem. The game works out the menu again with the person's panels. The server queues `menu` again when it changes (`menu_changed`): playing |
| playing | `{closed_menu}` | `Game:close_menu` runs if `closed_menu` is the request that opened the open menu. Closing the connection also closes the menu: playing |
| playing | `{revert, reason}` from an admin | `Game:revert` runs (protected), or the server replies with an `error`: playing |
| playing | `{ping=true}`, or any other message | ignored: playing |
| playing | nothing for `idle_timeout` seconds. The page sends `{ping=true}` every 25 seconds. | The server logs that the person went quiet: **leaving** |
| playing | One of these: a message that's too long; the client closes; the socket fails, and S2 shuts it down. `limit_messages` stops a long message at the first frame that makes the message too long. If a frame with a 16-bit length makes the message too long, the server stops the message after reading it. | **leaving**: the server takes the person out of `by_id` and `user_order`, sets `conn.closed`, wakes the writer, and closes the WebSocket. Closing the WebSocket yields. |
| leaving | | **closed**: the server sends `users` to everyone |

The person's name is free again once **leaving** starts. So the same player can reconnect
while the old WebSocket is still closing.

## S2: A connection's writer (`write_messages`, server.lua)

| From | Event | To |
|---|---|---|
| waiting | a message is queued | **sending**. Sending yields, and the writer drops the connection after `send_timeout`. |
| sending | the message is sent | waiting, or sending the next message |
| sending | sending fails or times out | The writer shuts down the socket if it's open. The shutdown ends S1's read: **done** |
| any | more than `max_queued` bytes are queued. `queue_text` empties the queue and sets `conn.behind`. | The writer shuts down the socket. The shutdown ends S1's read: **done** |
| waiting | `conn.closed`, and nothing is queued | **done** |
| waiting | `conn.replaced`, and nothing is queued | The writer shuts down the socket. The shutdown ends S1's read. S1 only takes the person out of `by_id` and `user_order` if they haven't connected again: **done** |

## C1: The browser's connection (static/js/main.js)

| From | Event | To |
|---|---|---|
| (start) | the page loads | **connecting**, with the session cookie, behind the login dialog |
| logged out | the person submits the login form | **connecting**. The page drops any older socket's `onclose` handler and closes the older socket. |
| connecting | `welcome` | **online**: the page saves the name, hides the login dialog, and enables Send. |
| connecting | `rejected` | The page shows the reason. The page also shows the Recurse Center's login link or a field for a guest name, whichever the server allows. The server closes the socket. |
| connecting | the socket closes | **logged out**: the page shows "Couldn't connect" unless a rejection is showing. |
| online | every 25 seconds | The page sends `{ping=true}`, so that the server knows that the page is still there (S1). |
| online | `replaced`, because the person connected somewhere else | online, until the socket closes |
| online | the socket closes | **logged out**: the page shows "Disconnected. Reconnect?". If the connection was replaced, the page shows "Connected somewhere else. Reconnect here?" instead. |

The code input's history (Ctrl+Up/Down) is separate state. `historyPos` is between 0 and
`history.length`. At `history.length`, the input shows the unsent draft.

## C2: Announcements in the browser

Announcements are messages from the game (`announce`) or chat messages (`chat`, with
`from`). Consecutive messages from the same sender share one header if they're within 5
minutes of each other and nothing else is between them. Code that you ran comes back as
`input`. An `input` starts a run, but shows nothing. The page keeps `error` replies with
the run. If there's no run, like for a problem with table talk, the page shows the error
on its own. `done`, a new `input`, or a note about the connection ends the run. If the run
had a problem, the page then shows a row that's just for you. The row has the code, its
problems, and a button that puts the code in the editor again. So the row comes after the
announcements that the code caused. Code that worked only shows through the announcements
that it caused.

Each thread is about a reference, like "(Proposal 7)". Only a reference with a title has
a thread (`Game:has_thread`). `Game:submit` refuses a post in a thread without a title.
`Game:threads` and `Game:recent` leave out the threads without titles and their
messages. Each thread has a page, and the address names the page, like
`#(Proposal%207)`. A reference's popup menu links to the reference's thread if the
reference has a thread. The server says so in the `discuss` field of the first `menu`
reply. The top of a thread's page shows the reference's menu. A feed of the
thread's messages is below. The server sends the threads (`threads`, from `Game:threads`)
and the titles of references (from `Game:titles`) when someone connects. When a title
changes, the server sends the threads and titles to everyone again, before the messages
that mention the title. A thread starts with its first message, and the page adds a new
thread to its list when the thread's first message comes. In running text, a reference
shows in short form, with an emoji for the reference's kind, like "📝 Proposal 7".
Hovering over a reference shows its title (see `displayText` and `fullTitle` in refs.js).
The list above the log has the general chat and the threads. Each thread shows as its
reference's title. The most recently active threads come first. A thread's latest activity is its last message. The list marks each
thread that has a message newer than the last message that the person saw in the thread.
The page remembers the last message that the person saw in each thread. On connecting,
the person gets the last messages that they can read, from the general chat and from
every thread (`Game:recent`). People can read every non-private message in a thread, and
the private messages to them, even from before they came to the game. The page keeps a
feed for each thread, and the page makes a thread's feed when the thread's first message
comes or when the page shows the thread. The page sends typed code from the thread that's
showing. The thread's feed shows the code that the person runs and notes about the
connection. When a popup's menu closes, the page asks for the menu at the top of the
thread's page again. The page asks again because the server keeps only one open menu for
each person.

The page folds each run of messages from entries in an undone span (see G4) into a closed
block. The block also has any other messages between those messages. The page puts the
block before the announcement of the revert that undid the entries. When new spans
arrive, the page unfolds the blocks and folds the messages again. The page keeps open the
blocks that were open, since a revert can put messages back.

`lastMessage` is the id of the last announcement that the page showed. The id is the
announcement's number in the chat (G4). An announcement with an id at or below
`lastMessage` is already in the log. So the page only updates its row, like whether it's
censored, as `marked` does. If a `welcome` has a `last_message` lower than `lastMessage`,
the server started a new game. The page then resets `lastMessage` to 0, and the log
forgets the old game's messages (`forgetMessages`). The old messages' rows stay in the
log, but nobody can click them.

## C3: Panels in the browser (`showPanels`, static/js/panels.js)

Panels are in the sidebar beside the log. The starting rules show How to play as a panel
too. The header switches between the chat and the Rules page. The chat has the log and the
sidebar, and the Rules page has the actions and the rules. The page remembers which one
was showing. A link to a rule shows the Rules page. On a narrow screen, the sidebar covers
the log, and the header has a Game button for the sidebar. Each `panels` message replaces
all the panels. A hidden panel has no parts, and the page doesn't show it. The person can
close each panel, and the page remembers closed panels by name. Panels, menus and the
game's messages show their widgets with `widgetElements` (static/js/widgets.js). A button
with `run` sends its code like the Send button does. A button with `fill` puts its text in
the editor. Buttons are disabled while the page is offline. The log shows widgets only for
messages without a sender. Disabled buttons stay disabled when the page enables the other
buttons again.

---

## Known risks, not fixed

These risks were found by reading the code above. Each risk was confirmed by running the
code, unless its entry says otherwise. The git history has the problems that were fixed.

- **The memory limit depends on the garbage collector.** `nomsu_limits` measures memory as
  `collectgarbage("count")` minus the count when the run started. The starting count
  includes garbage left over from before, like from an earlier entry. If the collector
  frees that garbage during the run, the run can use that much more memory. So the same
  handler could pass live and fail on replay, which would break I1. This failure doesn't
  happen in practice. `memory = 256 * 1024` is in KB (256 MB), far more than a run can use
  under its instruction limit. A test retained 80,000 entries with leftover garbage, and
  the live and replayed runs agreed. If the limit is lowered, run a full
  `collectgarbage()` before each run of the game's sandbox, or measure memory another way.
- **The game's time to answer counts against the player's time limit.** Handling a request
  doesn't count against the player's instructions or memory (G1). But `nomsu_limits` times
  a run from its start. So a submission that sends many slow requests can run out of its
  one second partway through. This risk only affects the player's code, not the game's
  history. The history has each request that the game handled.
- **A guest whose connection silently died keeps their name for a while.** If a guest's
  network drops without closing the connection, like when a laptop sleeps, the connection
  stays **playing**. The connection stays until it has sent nothing for `idle_timeout` (90
  seconds). Meanwhile, the guest gets "already connected" on reconnecting. People who
  logged in replace their old connection instead.
- **Closing and writing at the same time.** When S1 starts **leaving**, `ws:close()` can
  write a close frame while S2 is partway through writing a message on the same socket.
  Nobody has confirmed whether cqueues can interleave the two frames. An interleaving
  would break the close on a connection that is closing anyway.
- **A client only notices a new game if the new game has fewer messages.** Suppose the
  server starts a new game, and the new game's chat grows past a client's `lastMessage`
  before the client reconnects. Then the client skips the announcements that it hasn't
  seen.
- **Slow work stops everything.** Game code never yields. So each try holds up every
  connection while its code runs, for up to a second by `LIVE_LIMITS`. The try also holds
  up every connection while the rules run again to check that the code works the same
  after a restart. A revert replays the profile entries that it undoes, or more entries
  if an earlier revert went further back. After the code changes, starting the server
  replays the whole history. The server serves nobody else until a replay finishes.
- **Usernames aren't unique.** People who log in through the Recurse Center get their full
  name as their username, so two people can have the same username. Code refers to people
  by their IDs, like `(Person "rc:1234")`. So duplicate usernames only matter to the
  page's autocomplete after "@", which shows every match.
