# Nomic Web

This is a Lua webserver for playing the game of Nomic using the [Nomsu
programming language](https://nomsu.bruce-hill.com). It is currently
in the early/experimental stage of development.

## Requirements

- A fork of Lua 5.5, which is the git submodule at `vendor/lua`. Get it with
  `git submodule update --init`, and `make` builds it when it's needed (or `make lua`).
  It adds transactions and makes results the same on every run
  (see `vendor/lua/CHANGES-FROM-LUA.md`). The server doesn't start on stock Lua.
- [Nomsu](https://nomsu.bruce-hill.com) 8.0.0 installed in `/usr/local/share/nomsu`
- The rocks `lua-cjson`, `luaposix`, `lsqlite3` and `http`, installed with
  `luarocks --lua-version=5.5 install --local`. Install `http`'s dependencies
  yourself, then `http` with `--deps-mode=none`: it lists `bit32`, which doesn't
  exist for 5.5 and which it doesn't use there.
- To check the code (`make check`, which `make test` runs): luacheck, installed with
  `luarocks --lua-version=5.4 install --local luacheck`, since it doesn't run on Lua 5.5,
  and ESLint, installed with `npm install`
- To run in the sandbox: `bwrap` (bubblewrap) and `systemd-socket-activate`
- To serve it publicly: `cloudflared`, with a Cloudflare Tunnel

## Running

    make run          # http://127.0.0.1:8080/, where anyone can play as a guest
    make test         # check syntax, lint, and run the tests

`make run` runs the server in a bubblewrap sandbox (see `sandbox.sh`) with no
network access of its own, and the only place it can write is `state/`. Set
`HOST` and `PORT` to serve somewhere else, like `make run PORT=9000`.

To serve the game publicly, where people log in with their Recurse Center
account:

    make live DOMAIN=example.com

This needs a `secrets.env` with `RC_CLIENT_ID` and `RC_CLIENT_SECRET` (from an
OAuth app on the Recurse Center's settings page, whose redirect URI is
`https://example.com/auth/callback`) and `SESSION_KEY` (any long random text).
It runs the login helper (`auth.lua`), the server, and a Cloudflare Tunnel
(named by `TUNNEL`, `nomic` by default) that sends logins to the helper and
everything else to the server.

## The game's history

Everything that happens in the game is saved in a SQLite database,
`state/game.db`: every entry of its history, every event, the chat, and
checkpoints of the game. When the game is put back as it was, the chat keeps
what was said since, and the page folds it away as a timeline that was undone. The server starts from the newest checkpoint and replays only what
happened after it. It makes a checkpoint after a rule is enacted, every 50
entries, after a revert, and when it's stopped with SIGINT or SIGTERM. To start a
fresh game, stop the server and run `make clean`, which deletes the database.

`--check-checkpoints` restores each checkpoint as it's made and compares it with
the game, which is slow, but finds a checkpoint that wouldn't give the same game.
The tests always do this.

## Writing rules

Rules are Nomsu code. The game's state is in its events: what happened, like
`$player's points went from 10 to 13 because $why`, which rules ask about with
`(the last time ...)`. Someone's points are what they last went to, and the pending
proposal is the last one submitted that hasn't been approved or rejected. A few
things keep the game the same when the server restarts from a checkpoint, which runs
every rule again and then puts the game's data back.
`STATE_MACHINES.md` has the invariants that these come from, and `KERNEL.md` lists
everything that the kernel gives the rules.

- **Rules can't keep data in variables.** A rule that leaves data in a variable,
  like `$scores = {}`, isn't enacted. To remember something, make an event happen,
  like `$player's score became 5`, and ask about it with `(the last time ...)`.
  Events, and what timers are scheduled with, can hold text, numbers, booleans,
  people, and tables of those, but not functions. A table made with `with default`
  has a function in its metatable, so it can't be kept: write `($t.$k or 0)` instead.
- **Don't name an action with one word that could be a noun.** Nomsu gives an action
  that's one word and its arguments, like `(proposal $id)`, the same Lua name as a
  variable of that word, like `$proposal`, which hides the action wherever the
  variable is. Use a phrase, like `(the proposal with ID $id)`, or a verb, like
  `(announce $message)`. What's clickable is capitalized for the same reason, like
  `(Proposal $id)`.
- **Changes need a mandate.** A proposal's code is on a ballot, which players approve of,
  and it's enacted once the approvals earn what it needs, like a majority to change a
  rule, or a supermajority to change the constitution (see rules 14 and 15). A rule's code
  can only do what needs a mandate if the rule asked for it, with `authorize with (a
  majority)`. `KERNEL.md` says how, and `AUTHORITY.md` says why.
- **Only rules define things.** Actions, what players can say, what's done after
  an event, and panels are defined by a rule as it's enacted. Code that handles a
  request can't define them, and an action it defines with `means` is local to it.
- **A rule has to define the same things when it runs again.** A rule that
  defines something only while the game has some data, or that fails without the
  game's data, is refused when it's proposed, with what would differ.
- **A definition can't capture a local variable that holds data,** like the
  variable of a loop that it's defined in, since it would have another value after
  a restart. Keep the value in an event instead.
- **What fails does nothing.** A request that fails is undone, and so is a rule
  that fails as it's enacted, or something that's done after an event and fails.
  The rest of what happened still did.
- **The past is frozen, and asked about with patterns.** `(the last time $event)`,
  `(the number of times $event)` and `for each time $event: ...` (or `for each
  time $event newest first: ...`) look back at the times an event happened. In the
  pattern, `(?)` matches anything, `?$x` captures an argument in `$x`, and anything
  else has to be equal: `(the last time ($person submitted proposal (?) with ID ?$id))`
  is when `$person` last proposed something, and puts its ID in `$id`. The arguments
  are copies of what they were when it happened, so a table in them is never the
  same table as a live one. Only text, numbers, yes or no, people and nil can be
  matched, so keep what's worth asking about in arguments of their own. An event has
  at most 8 arguments, and text in them is at most 1024 bytes.
- **Panels, menus and the game's messages are views.** A view is code that shows
  widgets, in order: `show "text"`, `show heading "..."`, `show code $code`,
  `show header "Player" "Points"` and `show row $p ($p's points)` (rows in a row
  are a table), and `button "Approve": vote "approve" on (Proposal $id)`,
  `button "Reply" fills "$message "`, or `disabled button "Approve" because "You voted."`.
  An action that a view calls can show widgets
  too, so views can share them. They're defined with `panel "Scoreboard" for $viewer:
  ...`, `menu "Vote" on (Proposal $n) for $viewer: ...` and `post to (everyone): ...`.
- **Buttons only do what players can say.** What a button runs is calls of what
  players can say, with their arguments written out as they're shown, like
  `vote "approve" on (Proposal 15)`, which the page shows when it's hovered, and
  clicking it runs that as if the player typed it. Only the game's messages can have
  widgets, so people's chat can't have buttons.
- **Panels and menus can't change the game.** Whatever a panel or a menu changes is
  undone once it's worked out, and panels are only worked out for people who are
  online. A message that's a view is worked out once, as it's posted.
- **References are code.** A person, a message or anything else that the rules make
  clickable is mentioned in text as a call with literal arguments, like
  `(Person "rc:1234")`, `(Message 42)` or `(Proposal 15)`, which means the same in
  table talk as in code. The page shows them as pills, which open menus that rules
  define with `menu "Vote" on (Proposal $n) for $viewer: ...`. In
  people's code, a clickable call is its text, so a request has the text, which
  rules read with `(Message $ref)`, `(Person $ref)` or
  `($ref as a reference to "Proposal")`. Clickable actions are capitalized, like
  types, so they don't clash with variables like `$message`, which Nomsu would give the
  same Lua name as an action named `(message $ref)`.
- **Time comes from the history.** `(now)` is the time of what the game is
  handling, in seconds since 1970, so replaying the history gives the same times.
  `(Timestamp $seconds)` is a time as text that the page shows like "3 hours ago",
  anywhere text is shown, like `"Proposed $(Timestamp $when)"`.
  `(how long $seconds is)` is a length of time as text.
- **Rules can link to rules.** `(Rule 8)` shows as a link to rule 8, and `(this rule)`
  is the rule that it's written in. `(because $reason)` is a reason with the rule it's
  in, like in `give $author 3 points (because "a successful proposal")`, which links
  what's announced to the rule that gave them.
- **Rules can schedule actions,** like `schedule (close the vote $p) in (10 minutes)`
  or `schedule (tick) every (1 hour)`, and `cancel scheduled (tick)`. The
  arguments are kept as data, and a recurring timer goes off at most once a minute.
  `($n seconds)`, `($n minutes)`, `($n hours)` and `($n days)` are lengths of time,
  in seconds.
- **Tables are visited in a fixed order:** positive whole numbers first, in order,
  and then the other keys in the order they were added. `#t` is how many of the
  keys 1, 2, 3, and so on have values before the first one that doesn't.

## Admins

If someone enacts a rule that breaks the game, like one that makes every
proposal fail, the rules may not be able to fix it. An admin can put the game
back as it was before: hover over a message in the log and click **Revert**,
which puts the game back as it was just before that message, for everyone. It
asks for a reason, which everyone is told. People who came to the game since then
are still known to it, but everything the rules did since then is undone
(including people joining). Nothing is deleted from the history, so a revert can
be undone by reverting to just before it.

Admins are given by their IDs:

    make live DOMAIN=example.com ADMINS="rc:1234 rc:5678"

Someone who logged in with the Recurse Center has the ID `rc:` followed by their
Recurse Center user ID, which is the number in their directory page's URL
(`https://www.recurse.com/directory/1234-their-name`). Clicking someone's name in
the game goes there. The server's log also shows each person's ID when they
connect, like `rc:1234 connected`.

Guests have IDs like `guest:alice`, but anyone can play as a guest with any name,
so only make a guest an admin for testing.
