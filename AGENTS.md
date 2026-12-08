# Notes for agents

Nomic Web is a game of Nomic where the rules are Nomsu code that players can change. A Lua
server (`bin/server.lua`) runs the game's kernel (`lib/kernel/`), and a web page (`static/`)
shows it. The rules run in the kernel's sandbox (`lib/sandbox/`).

## Where things are

- `README.md`: how to run the game, and the rules for writing rules.
- `KERNEL.md`: everything that the kernel gives the rules.
- `INVARIANTS.md`: the invariants that the code and the tests cite.
- `AUTHORITY.md`: approval, protection, and what each change to the game needs.
- `rules/*.nom`: the starting rules. Each definition is a rule, numbered in order across
  the files by its definition event. `rules/ORDER` lists the files in the order that they run.
- `lib/kernel/`: the kernel, which keeps the rules, their definitions and the events, and
  handles each entry of the history. `init.lua` is the `Kernel`. `kernel.nom` has the
  kernel's macros, and `actions.lua` has everything that the rules' code can call. Other
  files add methods to the `Kernel` by the part of the game that they're about. `enactment.lua`
  enacts proposals, `attestations.lua` makes and checks attestations, `reading.lua` reads the titles from the title events, `views.lua` works out panels,
  feeds and menus, and `analysis.lua` has the call graph.
  `player_sandbox.lua` builds the sandbox for people's code from the kernel's state.
- `lib/sandbox/`: the sandbox that the kernel and people's code run in. The sandbox has the
  limits, the transactions and their rollbacks, the effects, and the copies of values that go
  in and out. Nothing in the folder depends on the kernel.
- `lib/storage/`: the game's SQLite database. `init.lua` keeps the journal of entries, and
  `events.lua` keeps the public and private events. `argument_codec.lua` says how an
  event's argument is kept. `sqlite_queries.lua` is the base class of the two. Nothing in
  the folder depends on the kernel.
- `lib/nomic/`: the game. `init.lua` keeps the kernel and the history of entries. The other
  files add the methods for titles, panels, menus and the rules page. Replies
  and direct messages are the rules' events and views (see `rules/post-pages.nom` and
  `rules/direct-messages.nom`).
- `static/js/`: the page's scripts. `main.js` joins the game and starts each part of the
  page. Each part handles the server's messages about that part with `on` (see
  `events.js`). The scripts don't import each other in a cycle. A part that needs to act
  on a part above it sends an event instead, like "edit code". Each part changes only its own elements, and it enables its own buttons when the
  page goes online (see `online` in `connection.js`). `static/js/lib/` has the code that doesn't touch the page, like the
  parsers, the highlighter and the keyed reconciler (`reconcile.js`). `tests/js/` tests it
  with Node. Code in `lib/` only imports other code in `lib/`. Node can
  load it without a browser.
- `static/css/*.css`: the core stylesheets, which lay out the page. `static/themes/*.css`:
  the themes. A theme sets the colors and fonts that the core reads, and it can restyle
  anything else. The theme link in `static/index.html` lists the themes, and people pick
  one in the settings (`static/js/settings.js`).
- `bin/redact.lua`, `lib/redaction.lua`: the operator's command that removes text from the
  whole record.
- `bin/draft.lua`, `lib/drafting.lua`: the helper for AI-assisted drafts of proposals. The
  helper runs outside the game and only reads the game's database.
- `tests/test_*.lua`: the tests. `tests/test_kernel.lua` tests the kernel with the small
  starting rules in `tests/rules/`, so a change to `rules/*.nom` can't break it.
  `tests/test_starting_rules.lua` plays a game with the game's own starting rules, with
  clicks chosen at random, and checks that nothing fails. `tests/harness.lua` has the
  helpers that both use. When a test ends, the harness replays each game that the test
  made and checks that the replay has the same data (the replay invariant).

## Commands

- `make test` checks syntax, lints, and runs every test. Run it before committing.
- `vendor/lua/lua tests/test_kernel.lua <name>` runs the tests whose names contain `<name>`.
  Set `LUA_PATH` and `LUA_CPATH` from `luarocks --lua-version=5.5 path` first.
- `nomsu -t format -i <file>.nom` formats a rule file. Format `.nom` files after editing.
- `make fmt` rewraps the comments that changed since the last commit to 90 columns.
  `make claude-hooks` adds a Claude Code hook that rewraps comments in each Lua, Nomsu or
  JavaScript file after an edit. With the hook, don't wrap comments by hand.
- Lua rocks are in `~/.luarocks`, and Nomsu is in `/usr/local/share/nomsu/8.0.0/`. Don't
  search the whole filesystem for them.
- Never read or commit `secrets.env` or `state/`.

## Invariants that are easy to break

- Replaying the history has to give the same game (the replay invariant). The rules can't
  read a clock. They only get times from the history: an event has its entry's time, and
  `(the current time)` is the time of the entry that the game is handling. Instruction
  counts have to be the same in a replay, so the kernel's own work runs in
  `Limits.run_unlimited`.
- Rules can't keep data in variables. The game's data is in events (the no-rule-variables
  invariant). Events are never pruned or compacted, since rules can query all of the
  history.
- Everything that's defined comes from a rule as the rule is enacted (the
  definition-events invariant).

## Design principles

- Nobody holds power outside the rules. The `--admin` revert exists only for testing. New
  powers are kernel capabilities that the rules decide how to use.
- Moderation is a core feature. Simplify moderation if you like, but never remove it.
- In `rules/*.nom`, prefer small functions that players can redefine one at a time. Don't
  inline helpers, and don't define several aliases for one action.
- Library code doesn't keep functions that only tests use. Test helpers go in the test file.

## Tests

The starting rules change often, so the tests check guarantees, not the game's current
details.

- A test checks a behavior that other code, a rule's author or a player relies on.
- `tests/test_kernel.lua` checks the guarantees in `KERNEL.md` and `INVARIANTS.md`. Each
  test names the guarantee that it checks.
- The tests of the starting rules only check that the rules compile, that a short game runs
  without errors, and that the game's views render. They don't check what a rule decides.
- A test doesn't check that a removed behavior stays removed. When a behavior changes,
  change or delete the tests of the old behavior instead of adding a test against it.
- A change to what players see shouldn't break a test. So a test of the starting rules
  doesn't check the contents of messages, panels, menus, feeds or titles. The test only
  checks that the views render without errors. A kernel test can check a view's contents
  only when the test's own rules define the view.
- Keep each test short and about one guarantee. Prefer the small rules in `tests/rules/`,
  since a game with the real starting rules is slow to make.

## Nomsu pitfalls

- Nomsu gives `(foo $x)` and `(foo)` the same Lua name, and a variable `$foo` too. Don't
  name an action with one word that could be a noun. Clickable actions are capitalized,
  like `(Proposal $id)`.
- A stub leaves out arguments at the end: `(vote yes on $prop)` has the stub "vote yes on".
- `"$(...)"` in text can't contain parentheses. Use a local variable instead.
- The formatter reflows text that's continued with `..`. To keep a line break in a
  message, split the message into variables.

## Prose

Comments, docs, commit messages and messages that people see follow the prose rules in the
global instructions. Wrap comments at about 90 columns. Lua lines are at most 120
characters.
