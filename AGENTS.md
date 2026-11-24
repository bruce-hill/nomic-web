# Notes for agents

Nomic Web is a game of Nomic where the rules are Nomsu code that players can change. A Lua
server (`server.lua`) runs the game in a sandbox (`lib/sandbox.lua`), and a web page
(`static/`) shows it.

## Where things are

- `README.md`: how to run the game, and the rules for writing rules.
- `KERNEL.md`: everything that the kernel gives the rules.
- `STATE_MACHINES.md`: the invariants (I1 to I21) and the state machines that keep them.
- `AUTHORITY.md`: proposals, votes, mandates, and what each change to the game needs.
- `rules/*.nom`: the starting rules. Each top-level statement is a rule, numbered in order
  across the files. A file's number only orders the files.
- `lib/kernel.nom`, `lib/sandbox.lua`: the kernel. `lib/nomic.lua`: the game.
- `lib/stdlib.lua`: general-purpose actions for text, lists and time that the rules can use.
- `draft.lua`, `lib/drafting.lua`: the helper for AI-assisted drafts of proposals. The
  helper runs outside the game and only reads the game's database.
- `tests/test_*.lua`: the tests. `tests/test_kernel.lua` tests the kernel with the small
  starting rules in `tests/rules/`, so a change to `rules/*.nom` can't break it.
  `tests/test_nomic.lua` tests the game's own starting rules. `tests/harness.lua` has the
  helpers that both use. When a test ends, the harness replays each game that the test
  made and checks that the replay has the same data (I1).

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

- Replaying the history has to give the same game (I1). The rules can't read a clock, so
  `(now)` is the entry's time. Instruction counts have to be the same in a replay, so the
  kernel's own work runs in `Limits.run_unlimited`.
- Rules can't keep data in variables. The game's data is in events (I12). Events are never
  pruned or compacted, since rules can query all of the history.
- Everything that's defined comes from a rule as the rule is enacted (I11).
- A rule's mandates are fixed when the rule is enacted (I18).

## Design principles

- Nobody holds power outside the rules. The `--admin` revert exists only for testing. New
  powers are kernel capabilities that the rules decide how to use.
- Moderation is a core feature. Simplify moderation if you like, but never remove it.
- In `rules/*.nom`, prefer small functions that players can redefine one at a time. Don't
  inline helpers, and don't define several aliases for one action.
- Library code doesn't keep functions that only tests use. Test helpers go in the test file.

## Nomsu pitfalls

- Nomsu gives `(foo $x)` and `(foo)` the same Lua name, and a variable `$foo` too. Don't
  name an action with one word that could be a noun. Clickable actions are capitalized,
  like `(Proposal $id)`.
- A stub leaves out arguments at the end: `(vote yes on $prop)` has the stub "vote yes on".
- `"$(...)"` in text can't contain parentheses. Use a local variable instead.
- The formatter reflows text that's continued with `..`. To keep a line break in a
  message, split the message into variables.

## Prose

Comments, docs, commit messages and messages that people see all follow these rules.

- Write short, direct sentences in normal word order. Put one idea in each sentence.
- Don't chain clauses with "which", "where", ", as {…}" or ", or …". Give a data format
  its own sentence: "The message format is {id, text, from}."
- Use "it", "its" and "it's" only when exactly one noun could be meant. Otherwise, name
  the noun: "the proposal's author", not "its author". When only one noun could be meant,
  keep the pronoun. Don't repeat a noun in one sentence: "The check is slow, but it finds
  bad checkpoints", not "The check is slow, but the check finds bad checkpoints".
- Don't start a sentence with a pronoun that points back at the last sentence, like
  "those are" or "they're". Name the thing, or combine the sentences.
- Prefer a plain noun to a "what" clause: "a thread's topic", not "what a thread is about".
- Name the actor when it matters who does something, and name the specific action.
- Prefer precise terms: "in chronological order", "non-private", "non-nil only for".
- Use at most one "(see …)" in a sentence.
- Don't describe code that no longer exists, or explain why the code avoids an obviously
  bad approach. Do say what other code relies on.
- Messages that people see are complete sentences that end with a period. Errors don't use
  exclamation marks, and they say what to do next when there's something to do.
- Wrap comments at about 90 columns. Lua lines are at most 120 characters.

Here's an example of good prose:

> The most recent messages that a person can read in chronological order (max: `limit`).
> People can read general chat messages sent to the person, non-private messages in
> threads, and private messages sent to the person. The message format is {id, seq, time,
> text, from, private, parts, thread}. `private` is true or nil. `parts` is non-nil only
> for messages with views.
