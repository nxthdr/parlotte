#!/usr/bin/env bash
#
# The local test homeserver, shared by every checkout on this machine.
#
#   ./scripts/synapse.sh up       # reuse the running one, else start it
#   ./scripts/synapse.sh status   # exit 0 when it is up
#   ./scripts/synapse.sh down     # stop it and delete its data
#
# `up` reuses a healthy server only if it is a Parlotte test server (server
# name parlotte.test, open registration) and refuses to touch anything else on
# the port. When it has to start one it uses Docker if available, otherwise
# scripts/synapse-native.sh.
#
# Env:
#   SYNAPSE_PORT      port (default 8008; other ports always run natively)
#   SYNAPSE_BACKEND   force "docker" or "native"
#   FORCE=1           let `down` run from a linked worktree

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT="${SYNAPSE_PORT:-8008}"
URL="http://localhost:$PORT"
COMPOSE=(docker compose -f "$ROOT/tests/integration/docker-compose.yml")
CONTAINER=parlotte-synapse

log() { echo "[synapse] $*"; }
die() { echo "[synapse] $*" >&2; exit 1; }
get() { curl -s --noproxy '*' --max-time 5 "$@"; }

# Prints: up | none (nothing listening) | foreign | silent (port open, no HTTP
# answer: starting up, or not a web server).
probe() {
    local health rc=0
    health="$(get "$URL/health")" || rc=$?
    case "$rc" in
        0) ;;
        7) echo none; return ;;
        *) echo silent; return ;;
    esac
    if [[ "$health" == OK \
        && "$(get "$URL/_matrix/key/v2/server")" == *'"server_name":"parlotte.test"'* \
        && "$(get -X POST -d '{}' "$URL/_matrix/client/v3/register")" == *m.login.dummy* ]]; then
        echo up
    else
        echo foreign
    fi
}

wait_up() {
    local state=none
    for _ in $(seq 1 "$1"); do
        state="$(probe)"
        case "$state" in
            up) return 0 ;;
            foreign) break ;;
        esac
        sleep 1
    done
    return 1
}

refuse() {
    die "port $PORT is used by something that isn't the Parlotte test server; stop it or set SYNAPSE_PORT"
}

backend() {
    if [[ -n "${SYNAPSE_BACKEND:-}" ]]; then echo "$SYNAPSE_BACKEND"
    elif [[ "$PORT" == 8008 ]] && docker info >/dev/null 2>&1; then echo docker
    else echo native
    fi
}

up() {
    # Two checkouts starting it at once: the second waits, then reuses it.
    if command -v lockf >/dev/null; then
        mkdir -p "$HOME/Library/Caches/parlotte"
        exec 9>>"$HOME/Library/Caches/parlotte/synapse-$PORT.lock"
        lockf -s 9
    fi

    case "$(probe)" in
        up) log "using the server already running at $URL"; return ;;
        foreign) refuse ;;
        silent) wait_up 30 && { log "ready at $URL"; return; }; refuse ;;
    esac

    # 9>&-: the server must not inherit (and keep) the start lock.
    if [[ "$(backend)" == docker ]]; then
        log "starting in Docker..."
        "${COMPOSE[@]}" up -d >/dev/null 9>&-
    else
        log "starting natively..."
        "$ROOT/scripts/synapse-native.sh" start 9>&-
    fi
    wait_up 60 && { log "ready at $URL"; return; }
    [[ "$(backend)" == docker ]] && "${COMPOSE[@]}" logs --tail 50 synapse >&2
    die "no healthy Parlotte test server at $URL"
}

down() {
    if [[ "$PORT" == 8008 && "${FORCE:-}" != 1 \
        && "$(git -C "$ROOT" rev-parse --git-dir)" != "$(git -C "$ROOT" rev-parse --git-common-dir)" ]]; then
        die "other checkouts may be using this server; FORCE=1 to delete it from a worktree"
    fi
    if [[ "$PORT" == 8008 ]] && docker inspect "$CONTAINER" >/dev/null 2>&1; then
        "${COMPOSE[@]}" down -v --remove-orphans
    fi
    "$ROOT/scripts/synapse-native.sh" wipe
}

case "${1:-}" in
    up) up ;;
    down) down ;;
    status) state="$(probe)"; echo "$state"; [[ "$state" == up ]] ;;
    *) sed -n '3,18p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
