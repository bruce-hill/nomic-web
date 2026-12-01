#!/bin/sh
# Run the server inside a bubblewrap sandbox, for when it's exposed to the internet.
#
# Usage: ./bin/sandbox.sh [HOST [PORT [SERVER OPTIONS...]]]   (default 127.0.0.1 8080)
#
# systemd-socket-activate opens the listening socket outside the sandbox.
# systemd-socket-activate hands the socket to the server as file descriptor 3, so the
# sandbox can have no network at all. The server can accept connections, but it can't
# open connections of its own. Inside the sandbox, the server sees a read-only
# system, a read-only copy of this project, and Lua libraries. The only place that the
# server can write is the state/ directory. The server runs on the fork of Lua in
# vendor/lua. `make lua` builds the fork.
#
# The login helper's secrets are in secrets.env, and the server can't see that file. The
# server sees only the SESSION_KEY from secrets.env. The server checks people's session
# cookies with SESSION_KEY (see bin/auth.lua).
set -eu

HOST=${1:-127.0.0.1}
PORT=${2:-8080}
if [ $# -ge 2 ]; then shift 2; else set --; fi
DIR=$(cd "$(dirname "$0")/.." && pwd)
ROCKS=$HOME/.luarocks
mkdir -p "$DIR/state"
if [ ! -x "$DIR/vendor/lua/lua" ]; then
    echo "vendor/lua/lua isn't built. Run: make lua" >&2
    exit 1
fi

# The session key goes in a separate file that only this user can read
KEY_FILE=${XDG_RUNTIME_DIR:-$DIR/state}/nomic-session.env
HIDE_SECRETS=
if [ -f "$DIR/secrets.env" ]; then
    HIDE_SECRETS="--ro-bind /dev/null /nomic/secrets.env"
    if grep -q '^[[:space:]]*\(export[[:space:]]\+\)\?SESSION_KEY[[:space:]]*=' "$DIR/secrets.env"; then
        (umask 077 && grep '^[[:space:]]*\(export[[:space:]]\+\)\?SESSION_KEY[[:space:]]*=' "$DIR/secrets.env" > "$KEY_FILE")
        set -- --session-key /run/session.env "$@"
    fi
fi

case $HOST in
    *:*) ADDR="[$HOST]:$PORT" ;;
    *) ADDR="$HOST:$PORT" ;;
esac

echo "serving http://$ADDR/ from a sandbox" >&2
exec systemd-socket-activate --now --listen="$ADDR" \
    bwrap \
    --unshare-all \
    --die-with-parent \
    --new-session \
    --cap-drop ALL \
    --hostname nomic \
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
    --ro-bind "$ROCKS/share/lua/5.5" /rocks/share/lua/5.5 \
    --ro-bind "$ROCKS/lib/lua/5.5" /rocks/lib/lua/5.5 \
    --ro-bind "$DIR" /nomic \
    $HIDE_SECRETS \
    --bind "$DIR/state" /nomic/state \
    --proc /proc \
    --dev /dev \
    --tmpfs /tmp \
    --dir /run \
    --ro-bind-try "$KEY_FILE" /run/session.env \
    --chdir /nomic \
    /nomic/vendor/lua/lua /nomic/bin/server.lua --listen-fd 3 "$@"
