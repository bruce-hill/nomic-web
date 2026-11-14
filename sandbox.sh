#!/bin/sh
# Run the server inside a bubblewrap sandbox, for when it's exposed to the internet.
#
# Usage: ./sandbox.sh [HOST] [PORT]   (default 127.0.0.1 8080)
#
# systemd-socket-activate opens the listening socket outside the sandbox and hands
# it to the server as file descriptor 3, so the sandbox can have no network at all:
# the server can accept connections but can't open any of its own. Inside, it sees
# a read-only system, a read-only copy of this project, and Lua libraries, and the
# only place it can write is the state/ directory.
set -eu

HOST=${1:-127.0.0.1}
PORT=${2:-8080}
DIR=$(cd "$(dirname "$0")" && pwd)
ROCKS=$HOME/.luarocks
mkdir -p "$DIR/state"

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
    --bind "$DIR/state" /nomic/state \
    --proc /proc \
    --dev /dev \
    --tmpfs /tmp \
    --chdir /nomic \
    lua /nomic/server.lua --listen-fd 3
