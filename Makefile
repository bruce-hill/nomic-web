# The game runs on a fork of Lua. The fork is the submodule at vendor/lua (see
# vendor/lua/CHANGES-FROM-LUA.md). Get the fork with: git submodule update --init
LUA ?= vendor/lua/lua
LUAC ?= luac
LUACHECK ?= luacheck
ESLINT ?= node_modules/.bin/eslint
HOST ?= 127.0.0.1
PORT ?= 8080
AUTH_PORT ?= 8081
DRAFT_PORT ?= 8082
TUNNEL ?= nomic
# The domain that the tunnel serves the game at, like example.com
DOMAIN ?= nomic.party
# IDs of the people who can revert the game, like "rc:1234 rc:5678" (see README.md)
ADMINS ?=
ADMIN_FLAGS := $(foreach id,$(ADMINS),--admin $(id))

# The game needs the rocks lua-cjson, luaposix, lsqlite3 and http. Install http's
# dependencies yourself, and then install http with --deps-mode=none. The http rock lists
# bit32 as a dependency, but bit32 doesn't exist for Lua 5.5, and http doesn't use bit32
# on Lua 5.5.
# These settings find rocks installed with `luarocks --lua-version=5.5 install --local`.
export LUA_PATH := $(shell luarocks --lua-version=5.5 path --lr-path);;
export LUA_CPATH := $(shell luarocks --lua-version=5.5 path --lr-cpath);;

LUA_SOURCES := bin/server.lua bin/auth.lua bin/draft.lua bin/redact.lua bin/spoof.lua $(wildcard lib/*.lua) $(wildcard lib/*/*.lua) $(wildcard tests/*.lua) $(wildcard tools/*.lua)
TESTS := $(wildcard tests/test_*.lua)

.PHONY: run live spoof check fmt claude-hooks test clean lua

# Build the fork of Lua
lua:
	@test -f vendor/lua/makefile || { echo "vendor/lua is empty. Run: git submodule update --init" >&2; exit 1; }
	@$(MAKE) -s -C vendor/lua lua

# Whether secrets.env has the settings of the language model for AI-assisted drafts
DRAFTS := $(shell for name in LLM_API_KEY LLM_URL LLM_MODEL; do \
    grep -qs "^[[:space:]]*\(export[[:space:]]\+\)\?$$name[[:space:]]*=" secrets.env || exit 1; done && echo yes)

# Run the server in a bubblewrap sandbox (see bin/sandbox.sh). Anyone can play as a guest. If
# secrets.env has the LLM_ settings, the drafting helper runs too, in its own sandbox (see
# bin/draft.sh). The page reaches the helper at the helper's own port. The page can be at
# localhost or at 127.0.0.1.
run: lua
	$(if $(DRAFTS),trap 'kill $$draft 2>/dev/null' EXIT; \
	./bin/draft.sh $(HOST) $(DRAFT_PORT) --guests --page-origin http://$(HOST):$(PORT) \
	    $(if $(filter 127.0.0.1,$(HOST)),--page-origin http://localhost:$(PORT)) & draft=$$!;) \
	./bin/sandbox.sh $(HOST) $(PORT) --guests $(if $(DRAFTS),--draft-url http://$(HOST):$(DRAFT_PORT)/draft) $(ADMIN_FLAGS)

# Run the server and the login helper (see bin/auth.lua). The login helper needs secrets.env.
# The Cloudflare Tunnel $(TUNNEL) serves the server and the login helper at $(DOMAIN), and
# the tunnel sends logins to the login helper. If secrets.env has the LLM_ settings, the
# drafting helper runs too (see bin/draft.sh), and the tunnel sends /draft to it.
live: lua
	@test -n "$(DOMAIN)" || { echo "Set DOMAIN, like: make live DOMAIN=example.com" >&2; exit 1; }
	@test -f secrets.env || { echo "Logging in needs secrets.env (see bin/auth.lua)" >&2; exit 1; }
	ingress=$$(mktemp); \
	trap 'kill $$auth $$draft $$tunnel 2>/dev/null; rm -f "$$ingress"' EXIT; \
	printf '%s\n' 'ingress:' \
	    '  - path: ^/(login$$|auth/)' \
	    '    service: http://$(HOST):$(AUTH_PORT)' \
	    '  - path: ^/draft$$' \
	    '    service: http://$(HOST):$(DRAFT_PORT)' \
	    '  - service: http://$(HOST):$(PORT)' > "$$ingress"; \
	$(LUA) bin/auth.lua --host $(HOST) --port $(AUTH_PORT) --public-url https://$(DOMAIN) & auth=$$!; \
	$(if $(DRAFTS),./bin/draft.sh $(HOST) $(DRAFT_PORT) & draft=$$!;) \
	cloudflared tunnel --config "$$ingress" run $(TUNNEL) & tunnel=$$!; \
	./bin/sandbox.sh $(HOST) $(PORT) $(if $(DRAFTS),--draft-url /draft) $(ADMIN_FLAGS)

# Fill a new game's database with fake gameplay: 20 proposals (enacted, rejected and open)
# and 10 posts with only discussion (see bin/spoof.lua). Stop the server first. The command
# refuses to add to a game that has entries, so run `make clean` first to start over.
spoof: lua
	$(LUA) bin/spoof.lua

# Compile every Lua file to bytecode and discard the bytecode, to catch syntax errors.
# Then lint the Lua files with luacheck (see .luacheckrc), and lint the page's scripts with
# ESLint (see eslint.config.js). luacheck doesn't run on Lua 5.5, so install luacheck for
# Lua 5.4 with:
# luarocks --lua-version=5.4 install --local luacheck
# Install ESLint with: npm install
check:
	@for f in $(LUA_SOURCES); do $(LUAC) -p "$$f" || exit 1; done
	@echo "syntax: ok"
	@out=$$($(LUACHECK) -q --no-color $(LUA_SOURCES)) || { echo "$$out"; exit 1; }
	@$(ESLINT) static/js eslint.config.js
	@echo "lint: ok"

# Rewrap the comments that changed since the last commit to 90 columns (see
# tools/wrap_comments.lua). A Claude Code hook does the same after each edit (see
# claude-hooks).
fmt: lua
	@$(LUA) tools/wrap_comments.lua

# Add the hooks in tools/claude_settings.json to Claude Code's settings for this project
# in .claude/settings.json. Git ignores .claude/settings.json. The settings keep their
# other hooks, and running this again adds nothing new.
claude-hooks:
	@mkdir -p .claude
	@test -f .claude/settings.json || echo '{}' > .claude/settings.json
	@jq --slurpfile new tools/claude_settings.json \
	    'reduce ($$new[0].hooks | to_entries[]) as $$e (.; .hooks[$$e.key] += $$e.value | .hooks[$$e.key] |= unique)' \
	    .claude/settings.json > .claude/settings.json.new
	@mv .claude/settings.json.new .claude/settings.json
	@echo "Added the hooks to .claude/settings.json."

test: check lua
	@for t in $(TESTS); do $(LUA) "$$t" || exit 1; done
	@node --test tests/js/

clean:
	rm -f state/game.db state/game.db-wal state/game.db-shm
