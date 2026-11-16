# The game runs on a fork of Lua, which is the submodule at vendor/lua (see PLAN.md
# and vendor/lua/CHANGES-FROM-LUA.md). Get it with: git submodule update --init
LUA ?= vendor/lua/lua
LUAC ?= luac
LUACHECK ?= luacheck
ESLINT ?= node_modules/.bin/eslint
HOST ?= 127.0.0.1
PORT ?= 8080
AUTH_PORT ?= 8081
TUNNEL ?= nomic
# The domain that the tunnel serves the game at, like example.com
DOMAIN ?= nomic.party
# IDs of the people who can revert the game, like "rc:1234 rc:5678" (see README.md)
ADMINS ?=
ADMIN_FLAGS := $(foreach id,$(ADMINS),--admin $(id))

# Needs the rocks lua-cjson, luaposix, lsqlite3, and http. Install http's dependencies yourself and
# then http with --deps-mode=none: it lists bit32, which doesn't exist for 5.5
# and which it doesn't use there.
# Find rocks installed with `luarocks --lua-version=5.5 install --local`
export LUA_PATH := $(shell luarocks --lua-version=5.5 path --lr-path);;
export LUA_CPATH := $(shell luarocks --lua-version=5.5 path --lr-cpath);;

LUA_SOURCES := server.lua auth.lua $(wildcard lib/*.lua) $(wildcard tests/*.lua)
TESTS := $(wildcard tests/test_*.lua)

.PHONY: run live check test clean lua

# Build the fork of Lua
lua:
	@test -f vendor/lua/makefile || { echo "vendor/lua is empty. Run: git submodule update --init" >&2; exit 1; }
	@$(MAKE) -s -C vendor/lua lua

# Run the server in a bubblewrap sandbox (see sandbox.sh), where anyone can play as a guest
run: lua
	./sandbox.sh $(HOST) $(PORT) --guests $(ADMIN_FLAGS)

# Run the server, and the login helper (see auth.lua), which needs secrets.env, and serve
# them at $(DOMAIN) through the Cloudflare Tunnel $(TUNNEL), which sends logins to the helper
live: lua
	@test -n "$(DOMAIN)" || { echo "Set DOMAIN, like: make live DOMAIN=example.com" >&2; exit 1; }
	@test -f secrets.env || { echo "Logging in needs secrets.env (see auth.lua)" >&2; exit 1; }
	ingress=$$(mktemp); \
	trap 'kill $$auth $$tunnel 2>/dev/null; rm -f "$$ingress"' EXIT; \
	printf '%s\n' 'ingress:' \
	    '  - path: ^/(login$$|auth/)' \
	    '    service: http://$(HOST):$(AUTH_PORT)' \
	    '  - service: http://$(HOST):$(PORT)' > "$$ingress"; \
	$(LUA) auth.lua --host $(HOST) --port $(AUTH_PORT) --public-url https://$(DOMAIN) & auth=$$!; \
	cloudflared tunnel --config "$$ingress" run $(TUNNEL) & tunnel=$$!; \
	./sandbox.sh $(HOST) $(PORT) $(ADMIN_FLAGS)

# Compile every file to bytecode (and discard it) to catch syntax errors, then lint them
# with luacheck (see .luacheckrc), and the page's scripts with ESLint (see eslint.config.js).
# Install luacheck for Lua 5.4, since it doesn't run on 5.5:
# luarocks --lua-version=5.4 install --local luacheck
# and ESLint with: npm install
check:
	@for f in $(LUA_SOURCES); do $(LUAC) -p "$$f" || exit 1; done
	@echo "syntax: ok"
	@out=$$($(LUACHECK) -q --no-color $(LUA_SOURCES)) || { echo "$$out"; exit 1; }
	@$(ESLINT) static/js eslint.config.js
	@echo "lint: ok"

test: check lua
	@for t in $(TESTS); do $(LUA) "$$t" || exit 1; done

clean:
	rm -f state/game.db state/game.db-wal state/game.db-shm
