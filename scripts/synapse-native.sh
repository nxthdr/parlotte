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
#
# Env:
#   SYNAPSE_PORT   listen port (default 8008)
#   SYNAPSE_DIR    state dir   (default target/synapse-native)
#   PYTHON         interpreter for the venv (default python3; Synapse needs <=3.13)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT="${SYNAPSE_PORT:-8008}"
DIR="${SYNAPSE_DIR:-$ROOT/target/synapse-native}"
PYTHON="${PYTHON:-python3}"
VENV="$DIR/venv"
CONFIG="$DIR/homeserver.yaml"
EXTRA="$ROOT/tests/integration/synapse/extra-config.yaml"
# Same Synapse version as the Docker setup — docker-compose.yml is the single
# source of truth (Renovate bumps it there).
VERSION="$(grep -oE 'element-hq/synapse:v[0-9.]+' "$ROOT/tests/integration/docker-compose.yml" | head -1 | sed 's/.*:v//')"

log() { echo "[synapse-native] $*"; }

start() {
    mkdir -p "$DIR"
    if [[ ! -x "$VENV/bin/python" ]]; then
        log "creating venv with $PYTHON..."
        "$PYTHON" -m venv "$VENV"
        "$VENV/bin/pip" install --quiet --upgrade pip
    fi
    # Reinstall when the pinned version moved (Renovate bump, stale CI cache).
    installed="$("$VENV/bin/python" -c 'import synapse; print(synapse.__version__)' 2>/dev/null || true)"
    if [[ "$installed" != "$VERSION" ]]; then
        log "installing matrix-synapse==$VERSION (had: ${installed:-none})..."
        "$VENV/bin/pip" install --quiet "matrix-synapse==$VERSION"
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
    if [[ -f "$DIR/homeserver.pid" ]]; then
        kill "$(cat "$DIR/homeserver.pid")" 2>/dev/null || true
        rm -f "$DIR/homeserver.pid"
        log "stopped"
    fi
}

case "${1:-}" in
    start) start ;;
    stop) stop ;;
    *) echo "usage: $0 start|stop" >&2; exit 2 ;;
esac
