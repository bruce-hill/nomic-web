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
`state/game.db`, and the server replays it when it starts. To start a fresh game,
stop the server and run `make clean`, which deletes it.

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
