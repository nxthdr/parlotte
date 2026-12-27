#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SYNAPSE="$PROJECT_ROOT/scripts/synapse.sh"

# Colors for output
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

log() { echo -e "${GREEN}[parlotte]${NC} $*"; }
warn() { echo -e "${YELLOW}[parlotte]${NC} $*"; }

cleanup() {
    if [ "${KEEP_RUNNING:-}" != "1" ]; then
        log "Stopping Synapse..."
        FORCE=1 "$SYNAPSE" down || true
    else
        warn "KEEP_RUNNING=1 — leaving Synapse running."
    fi
}

# The tests must talk to the server managed here.
export PARLOTTE_HOMESERVER="http://localhost:${SYNAPSE_PORT:-8008}"

# Only tear down a server this run started: another checkout may be using it.
if "$SYNAPSE" status >/dev/null; then
    log "Using the Synapse that is already running."
else
    trap cleanup EXIT
    "$SYNAPSE" up
fi

# Run integration tests
log "Running integration tests..."
cd "$PROJECT_ROOT"
"$SCRIPT_DIR/build-lock.sh" cargo test -p parlotte-integration -- "$@"

log "All integration tests passed!"
