#!/bin/sh
# Run the drafting helper (see bin/draft.lua) inside a bubblewrap sandbox.
#
# Usage: ./bin/draft.sh [HOST [PORT [HELPER OPTIONS...]]]   (default 127.0.0.1 8082)
#
# The helper needs the network to reach the language model, so the sandbox shares the
# network. Inside the sandbox, the helper sees a read-only system, a read-only copy of this
# project, and Lua libraries. The game's state/ directory is read-only too, so the helper
# can read the rules from the database but can't change the game. The helper can't see
# secrets.env. The helper sees only the LLM_ settings and SESSION_KEY from secrets.env.
set -eu

HOST=${1:-127.0.0.1}
PORT=${2:-8082}
if [ $# -ge 2 ]; then shift 2; else set --; fi
DIR=$(cd "$(dirname "$0")/.." && pwd)
ROCKS=$HOME/.luarocks
if [ ! -x "$DIR/vendor/lua/lua" ]; then
    echo "vendor/lua/lua isn't built. Run: make lua" >&2
    exit 1
fi
if [ ! -f "$DIR/secrets.env" ]; then
    echo "The drafting helper needs LLM_API_KEY, LLM_URL and LLM_MODEL in secrets.env" >&2
    exit 1
fi

# The helper's secrets reach the sandbox through file descriptor 3, so they're never
# written to a file. A file in state/ would be readable by the game server.
SECRETS=$(grep '^[[:space:]]*\(export[[:space:]]\+\)\?\(LLM_[A-Z_]*\|SESSION_KEY\)[[:space:]]*=' \
    "$DIR/secrets.env" || true)

exec bwrap \
    --unshare-all \
    --share-net \
    --die-with-parent \
    --new-session \
    --cap-drop ALL \
    --hostname nomic-draft \
    --clearenv \
    --setenv PATH /usr/bin \
    --setenv LUA_PATH "/rocks/share/lua/5.5/?.lua;/rocks/share/lua/5.5/?/init.lua;;" \
    --setenv LUA_CPATH "/rocks/lib/lua/5.5/?.so;;" \
    --ro-bind /usr /usr \
    --symlink usr/bin /bin \
    --symlink usr/bin /sbin \
    --symlink usr/lib /lib \
    --symlink usr/lib /lib64 \
    --ro-bind-try /etc/localtime /etc/localtime \
    --ro-bind-try /etc/resolv.conf /etc/resolv.conf \
    --ro-bind-try /etc/hosts /etc/hosts \
    --ro-bind-try /etc/nsswitch.conf /etc/nsswitch.conf \
    --ro-bind-try /etc/ssl /etc/ssl \
    --ro-bind-try /etc/ca-certificates /etc/ca-certificates \
    --ro-bind "$ROCKS/share/lua/5.5" /rocks/share/lua/5.5 \
    --ro-bind "$ROCKS/lib/lua/5.5" /rocks/lib/lua/5.5 \
    --ro-bind "$DIR" /nomic \
    --ro-bind /dev/null /nomic/secrets.env \
    --proc /proc \
    --dev /dev \
    --tmpfs /tmp \
    --dir /run \
    --perms 0400 --ro-bind-data 3 /run/draft.env \
    --chdir /nomic \
    /nomic/vendor/lua/lua /nomic/bin/draft.lua --host "$HOST" --port "$PORT" --secrets /run/draft.env "$@" \
    3<<EOF
$SECRETS
EOF
