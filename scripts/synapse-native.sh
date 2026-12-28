#!/usr/bin/env bash
#
# Run a local Synapse WITHOUT Docker — for CI on macOS runners (which have no
# Docker) so the end-to-end suite can run there. Same test overrides as the
# Docker setup (tests/integration/synapse/extra-config.yaml): open
# registration, no rate limits, searchable user directory.
#
# Usage:
#   ./scripts/synapse-native.sh start     # install (first run), start, wait for /health
#   ./scripts/synapse-native.sh stop
#   ./scripts/synapse-native.sh wipe      # stop, then delete accounts, rooms and media
#
# `scripts/synapse.sh up` is the usual entry point: it reuses a running server.
#
# Env:
#   SYNAPSE_PORT   listen port (default 8008)
#   SYNAPSE_DIR    state dir   (default target/synapse-native in the main checkout,
#                  with -<port> appended for other ports)
#   PYTHON         interpreter for the venv (default: first of python3.13, python3.12,
#                  python3; Synapse needs <=3.13)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT="${SYNAPSE_PORT:-8008}"
# Linked worktrees share the main checkout's install and data: the server is
# machine-wide, and must outlive a deleted worktree.
MAIN="$(dirname "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || echo "$ROOT/.git")")"
if [[ "$PORT" == 8008 ]]; then DEFAULT_DIR="$MAIN/target/synapse-native"; else DEFAULT_DIR="$MAIN/target/synapse-native-$PORT"; fi
DIR="${SYNAPSE_DIR:-$DEFAULT_DIR}"
PYTHON="${PYTHON:-$(command -v python3.13 || command -v python3.12 || echo python3)}"
PIDFILE="$DIR/homeserver.pid"
VENV="$DIR/venv"
CONFIG="$DIR/homeserver.yaml"
EXTRA="$ROOT/tests/integration/synapse/extra-config.yaml"
# Same Synapse version as the Docker setup — docker-compose.yml is the single
# source of truth (Renovate bumps it there).
VERSION="$(grep -oE 'element-hq/synapse:v[0-9.]+' "$ROOT/tests/integration/docker-compose.yml" | head -1 | sed 's/.*:v//')"

log() { echo "[synapse-native] $*"; }

# The pid file survives a reboot, so check the process really is Synapse.
running() {
    [[ -f "$PIDFILE" && "$(ps -p "$(cat "$PIDFILE")" -o command= 2>/dev/null)" == *synapse.app.homeserver* ]]
}

start() {
    if running; then log "already running (pid $(cat "$PIDFILE"))"; return; fi
    # Otherwise the health check below would mistake that server for ours.
    if curl -s -o /dev/null --max-time 5 "http://127.0.0.1:$PORT/"; then
        log "port $PORT is already in use"; exit 1
    fi
    mkdir -p "$DIR"
    if [[ ! -x "$VENV/bin/python" ]]; then
        log "creating venv with $PYTHON..."
        "$PYTHON" -m venv "$VENV"
        "$VENV/bin/pip" install --quiet --upgrade pip
    fi
    # Reinstall when the pinned version moved (Renovate bump, stale CI cache).
    # Not synapse.__version__: that appends the git commit of the current directory.
    installed="$("$VENV/bin/python" -c 'from importlib.metadata import version; print(version("matrix-synapse"))' 2>/dev/null || true)"
    # bs4: for the link previews.
    if [[ "$installed" != "$VERSION" ]] || ! "$VENV/bin/python" -c 'import bs4' 2>/dev/null; then
        log "installing matrix-synapse==$VERSION (had: ${installed:-none})..."
        "$VENV/bin/pip" install --quiet "matrix-synapse[url-preview]==$VERSION"
    fi

    if [[ ! -f "$CONFIG" ]]; then
        log "generating config (server name parlotte.test)..."
        (cd "$DIR" && "$VENV/bin/python" -m synapse.app.homeserver \
            --server-name parlotte.test --config-path "$CONFIG" \
            --data-directory "$DIR" --generate-config --report-stats=no >/dev/null)
    fi
    # The generated config has a single plain-HTTP listener; point it at $PORT.
    sed -i.bak -E "s/^([[:space:]]*port: )[0-9]+$/\1$PORT/" "$CONFIG"

    log "starting on 127.0.0.1:$PORT..."
    (cd "$DIR" && "$VENV/bin/python" -m synapse.app.homeserver \
        --config-path "$CONFIG" --config-path "$EXTRA" --daemonize)

    for _ in $(seq 1 60); do
        if curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then
            log "ready at http://localhost:$PORT"
            return
        fi
        sleep 1
    done
    log "Synapse didn't become healthy; log tail:"
    tail -50 "$DIR/homeserver.log" 2>/dev/null || true
    exit 1
}

stop() {
    if running; then
        local pid; pid="$(cat "$PIDFILE")"
        kill "$pid"
        for _ in $(seq 1 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
        rm -f "$PIDFILE"
        log "stopped"
    fi
}

wipe() {
    stop
    # A server we can't stop may still be using these files.
    if curl -s -o /dev/null --max-time 5 "http://127.0.0.1:$PORT/"; then
        log "something still answers on port $PORT; not deleting $DIR data"; exit 1
    fi
    rm -rf "$DIR"/homeserver.db* "$DIR/media_store"
}

case "${1:-}" in
    start) start ;;
    stop) stop ;;
    wipe) wipe ;;
    *) echo "usage: $0 start|stop|wipe" >&2; exit 2 ;;
esac
