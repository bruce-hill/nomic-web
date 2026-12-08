# Nomic Web

Nomic Web is a Lua web server for playing the game of Nomic with the [Nomsu programming
language](https://nomsu.bruce-hill.com). The project is in an early, experimental stage of
development.

## Requirements

- A fork of Lua 5.5. The fork is the git submodule at `vendor/lua`. Get it with `git
  submodule update --init`. `make` builds the fork when it's needed, and `make lua` builds
  it directly. The fork adds transactions and makes results the same on every run (see
  `vendor/lua/CHANGES-FROM-LUA.md`). The server doesn't start on stock Lua.
- [Nomsu](https://nomsu.bruce-hill.com) 8.0.0, installed in `/usr/local/share/nomsu`.
- The rocks `lua-cjson`, `luaposix`, `lsqlite3` and `http`, installed with `luarocks
  --lua-version=5.5 install --local`. Install the dependencies of `http` yourself, and
  then install it with `--deps-mode=none`. The `http` rock lists `bit32` as a dependency,
  but `bit32` doesn't exist for Lua 5.5, and `http` doesn't use it on Lua 5.5.
- To check the code with `make check`: luacheck and ESLint. `make test` runs `make check`
  too. Install luacheck with `luarocks --lua-version=5.4 install --local luacheck`, since
  luacheck doesn't run on Lua 5.5. Install ESLint with `npm install`.
- To run the server in the sandbox: `bwrap` (bubblewrap) and `systemd-socket-activate`.
- To serve the game publicly: `cloudflared`, with a Cloudflare Tunnel.

## Running

    make run          # http://127.0.0.1:8080/, where anyone can play as a guest
    make test         # check syntax, lint, and run the tests
    make spoof        # fill a new game with fake proposals and discussions (see bin/spoof.lua)

`make run` runs the server in a bubblewrap sandbox (see `bin/sandbox.sh`). The sandbox gives
the server no network access of its own, and the server can only write to `state/`. Set
`HOST` and `PORT` to serve the game at another address, like `make run PORT=9000`.

To serve the game publicly, with logins through people's Recurse Center accounts, run:

    make live DOMAIN=example.com

`make live` needs a `secrets.env` file with three values. `RC_CLIENT_ID` and
`RC_CLIENT_SECRET` come from an OAuth app on the Recurse Center's settings page. The OAuth
app's redirect URI is `https://example.com/auth/callback`. `SESSION_KEY` is any long
random text. `make live` runs the login helper (`bin/auth.lua`), the server, and a Cloudflare
Tunnel. `TUNNEL` names the tunnel, and the default name is `nomic`. The tunnel sends
logins to the login helper and all other requests to the server.

### AI-assisted drafts

Players can ask a language model to write a proposal's code from the proposal's
description. The proposal editor's "Draft the code with AI" button sends the request. The
drafting helper (`bin/draft.lua`) sends the description, the documentation on writing rules,
and the game's rules in force to an API that's compatible with OpenAI's chat completions.
The editor shows the model's answer as the answer streams in. Then the editor puts the code
in place and checks it with `check proposal:`. A failed check has a "Fix with AI" button
that asks for fixed code. The game knows nothing about the helper, and no rule can call a
language model.

To turn drafts on, add three values to `secrets.env`. `LLM_API_KEY` is the API's key.
`LLM_URL` is the API's base URL, like `https://example.com/v1`. `LLM_MODEL` is the model's
name. Then `make run` and `make live` also run the helper. The helper runs in its own
bubblewrap sandbox (see `bin/draft.sh`). The sandbox has the network, but the sandbox can only
read the game's database. The helper sees only the `LLM_` values and `SESSION_KEY` from
`secrets.env`. Each player can ask for 10 drafts an hour and 40 drafts a day. All players
together can ask for 400 drafts a day. `bin/draft.lua` lists the flags that change these
limits.

## The game's history

The server saves the game in a SQLite database, `state/game.db`. After the server's code
changes, the server replays the whole history once. To start a fresh game, stop the server
and run `make clean`, which deletes the database.

## Removing illegal content

The operator removes text from the whole record with `bin/redact.lua`, with the server
stopped. No rule can call it. The command picks a whole text value by its entry and field,
like `--entry 12 --field request.args.1`, every whole value with a SHA-256 hash
(`--hash`), or an exact string inside any value (`--text`). The text becomes a placeholder,
like `[removed]`. Stage 1 replaces the text in the journal, the public and private events
and the attestations in them, and takes the old bytes out of the file. Stage 2 replays the
redacted journal and lists the events whose shape changed. An attestation whose text was
removed fails its check, so a report of a removed message is gone after stage 2, and stage
2 lists the report's events. `--export FILE` writes the removed values to a file first,
for evidence that the law requires. The operator's log (`state/redactions.log`)
keeps the time, the entries and the hash of the removed text, but not the text. The game
refuses a new request with a removed value. Backups need the same scrub, or a short
retention.

The server limits the bytes of requests that each person can send in a day, with
`--daily-bytes` (default: 1 MB).

## Direct messages

Players send each other direct messages from each other's pages. A direct message is a
private event: the sender and the recipient each keep a copy that only they can read (see
`KERNEL.md` and `rules/27-direct-messages.nom`). No other player's code reads them. A
person can block another person, and then the blocker's page leaves out the other person's
messages. A person who was sent a message can report it to the moderators with an
attestation of the message. The server's operator can read all direct messages in the
database.

## Writing rules

Rules are Nomsu code. Each top-level statement that defines something is a rule, with a
number of its own. A proposal that defines the same thing again makes a new rule, and the
older rule is an earlier version of it. A statement that only does something runs once
and isn't a rule.
`KERNEL.md` says how statements become rules. The game's state is in the game's events.
An event says what happened, like `$player's points went from 10 to 13 "for a bonus" via (Rule 6)`.
Rules query events with `(the last time ...)`. For example, a player's points are what they last went to. When the
server restarts, it runs every rule in the database again, and the rest of the game's data
is already in the database. Several of the points below keep the game the same
after a restart. `INVARIANTS.md` has the invariants behind these points, and
`KERNEL.md` lists everything that the kernel gives the rules.

- **Rules can't keep data in variables.** The game doesn't enact a rule that leaves data
  in a variable, like `$scores = {}`. To remember a value, make an event happen, like
  `$player's score became 5`, and query the event with `(the last time ...)`. The
  arguments of events and of scheduled actions can hold text, numbers, booleans, people,
  and tables of those values, but not functions. A table made with `with default` has a
  function in its metatable, so the game can't keep it. Write `($t.$k or 0)` instead.
- **Don't name an action with one word that could be a noun.** Nomsu gives an action like
  `(proposal $id)` the same Lua name as the variable `$proposal`. Where the variable is
  defined, it hides the action. Use a phrase, like `(the title of $prop)`, or a verb,
  like `(announce $message)`. For the same reason, clickable actions are
  capitalized, like `(Proposal $id)`.
- **Every change is an event.** Define an event with
  `($player waved at $someone) is an event with checks: ...`. The kernel runs the checks
  before each time the event happens, and a check stops the event with `(deny $reason)` or
  `($subject lacks $reason)`. An event that any code can make happen is defined without
  checks, like `($player waved at $someone) is an event`.
- **Proposals need approval.** A proposal is some code that the rules seal, and players
  vote on the proposal for a day. The proposal's code runs with
  `(the proposal being enacted)`, and the checks of its events ask for approval, like
  `(require majority approval)`. The kernel records a definition event before each
  statement that defines something, so every change to a definition needs approval.
  Changing a protected definition, like the vote counter, needs a supermajority. A
  proposal's dry run shows what it still needs and what it would do. rules/12-approval.nom
  and rules/14-protection.nom define all of this, and `AUTHORITY.md` explains the design.
- **A statement defines one thing, in its syntax.** A statement can't define several
  things, and it can't define something inside an `if` or a loop.
- **Only rules define things.** A rule defines actions, the actions that players can say,
  the code that runs after events, and panels, as the game enacts it. Code that handles a
  request can't define any of these. An action that request-handling code defines with
  `means` is local to that code.
- **A rule has to define the same things when it runs again.** A rule might define an
  action only while the game has some data, or fail without the game's data. The game
  refuses such a rule when someone proposes it, and the error says what would differ.
- **A definition can't capture a local variable that holds data.** For example, a
  definition inside a loop can't use the loop's variable. After a restart, the variable
  would have another value. Keep the value in an event instead.
- **Every call is in the code.** The rules decide who can do what with the call graph
  (see `KERNEL.md`), so code can't call an action or a function without writing the call.
  Code can't get an action as a value with `(the action: ...)`, call methods with
  `(with $value: ...)`, use metatables, or loop over iterators. Code can only `(call ...)`
  a function that it writes in place, like `(call (func $x: return ($x + 1)) 2)`.
- **A failure does nothing.** The game undoes a request that fails. The game also undoes a
  rule that fails as it's enacted, and code that runs after an event and fails. The rest
  of the entry still happens.
- **Deny what people can't do.** A rule that refuses a request calls `(deny $reason)`,
  like (deny "You've already voted."). Use `(fail $msg)` only for things that shouldn't
  happen. The server's log shows the code around a failure, but only the reason for a
  denial.
- **The past is frozen, and rules query the past with patterns.**
  `(the last time $event)`, `(the number of times $event)`, `for $handle in times $event:
  ...` and `for $handle in times $event newest first: ...` look back at the times an event
  happened. A handle refers to one time, like "(Event 12)".
  In a pattern, `(?)` matches any argument, and `?$x` captures an argument in `$x`. Every
  other argument has to be equal to the event's argument. For example,
  `(the last time ($person made proposal ?$prop))` is the last time that `$person` made a
  proposal, and the query puts the proposal in `$prop`. Captured
  arguments are copies of the event's arguments at the time of the event. So a table in
  the arguments is never the same table as a live table. Patterns can only match text,
  numbers, booleans, people and nil, so give each value that rules will query an argument
  of its own. An event has at most 6 arguments, and each argument is at most 64 KB, as
  text or as a table.
- **Panels, menus, pages, feeds and replies are views.** A view is code that shows widgets in
  order. The widgets include `show "text"`, `show heading "..."`, `show code $code`,
  `show header "Player" "Points"`, `show row $p ($p's points)`,
  `button "Vote yes": vote yes on (Proposal $id)`,
  `text input "Report" placeholder "Why?": report $post saying (the typed text)` and
  `disabled button "Vote yes" because "You voted."` (see `KERNEL.md`). Consecutive rows
  form a table. An action that a view calls can show widgets too, so views can share
  widgets. Rules define views with `panel "Scoreboard" for $viewer: ...` and
  `menu "Vote" on (Proposal $n) for $viewer: ...`. A post's page shows the post's menu and
  then the sections that `page "Replies" on (Post $id) for $viewer: ...` defines, like
  the post's replies (see `rules/32-post-pages.nom`). A popup of the menu doesn't show the
  page's sections.
- **Buttons only run actions that players can say.** A button's code is calls of actions
  that players can say, with the arguments written out as the page shows them, like `vote
  yes on (Proposal 15)`. The page shows this code when someone hovers over the
  button. Clicking the button runs the code as if the player typed it. Messages are text,
  so people's chat can't have buttons.
- **Panels, menus and pages can't change the game.** The game works out a panel, a menu
  or a page, and then undoes every change that its code made. The game only works out
  panels for people who are online.
- **References are code.** Text mentions a clickable thing, like a person or a reply, as
  a call with literal arguments. Examples are `(Person "rc:1234")`, `(Reply 42)` and
  `(Proposal 15)`. A reference means the same in a reply as in code. The page shows
  references as pills. Clicking a pill opens a menu that rules define with `menu "Vote" on
  (Proposal $n) for $viewer: ...`. In people's code, a clickable call returns its text, so
  a request has the text. A reply's reference is the handle of the reply's event, so
  rules read a reply with `($ref is the time ((?) sent ?$content in (?)))`. Rules
  read other references with `(Person $ref)` or `($ref as a reference to "Proposal")`. Clickable actions are capitalized, like types, so
  they don't clash with variables. For example, Nomsu would give the variable `$message`
  the same Lua name as an action named `(message $ref)`.
- **Time comes from the history.** There's no clock. Each event has the time of the entry
  that the game was handling, and `(the time of $handle)` is an event's time in seconds
  since 1970. `(the current time)` is the time of the entry that the game is handling. So
  replaying the history gives the same times. Panels and other views can't read the
  current time.
  `(Timestamp $seconds)` is a time as text. The page shows a timestamp like "3 hours ago"
  anywhere that it shows text, like in `"Proposed $(Timestamp $when)"`. The
  stdlib's `(how long $seconds is)` is a length of time as text (see KERNEL.md).
- **Rules can link to rules.** `(Rule 6)` shows as a link to rule 6. `(this rule)` is the
  rule of the statement that contains the code. `(this proposal)` is the proposal of a
  proposal's one-time code. For example, `give $author 3 points "for $prop" (this rule)`
  links the announcement of the points to the rule that gave them.
- **Rules can schedule actions.** Examples are
  `schedule (close the vote $p) in (10 minutes)` and `cancel (Timer 3)`. `schedule`
  returns the timer's handle, like (Timer 3). The game keeps a scheduled action's
  arguments as data. A timer goes off once. To do an action again and again, the action
  schedules itself again. The stdlib's `($n seconds)`, `($n minutes)`, `($n hours)` and
  `($n days)` are lengths of time in seconds.
- **Tables are visited in a fixed order.** A loop over a table visits the positive whole
  number keys first, in order, and then the other keys in the order they were added. `#t`
  counts the keys 1, 2, 3 and so on that have values, up to the first key without a
  value.

## Admins

If someone enacts a rule that breaks the game, the rules may not be able to fix it. An
example is a rule that makes every proposal fail. An admin can put the game back as it was
before the rule. To do that, the admin hovers over a message in the log and clicks
**Revert**. The game goes back to the state just before that message, for everyone. The
page asks the admin for a reason, and the game tells everyone the reason. The revert
undoes everything that the rules did after that message, including people joining. The
game still knows the people who came to the game after that message. The history keeps
every entry, so reverting to just before a revert undoes the revert. Reverting is only
meant for testing.

The `ADMINS` variable gives the admins' IDs:

    make live DOMAIN=example.com ADMINS="rc:1234 rc:5678"

A person who logged in through the Recurse Center has the ID `rc:` followed by their
Recurse Center user ID. The user ID is the number in the URL of their directory page, like
`https://www.recurse.com/directory/1234-their-name`. Clicking a person's name in the game
opens that directory page. The server's log also shows each person's ID when they connect,
like `rc:1234 connected`.

Guests have IDs like `guest:alice`. Anyone can play as a guest with any name, so only make
a guest an admin for testing.
