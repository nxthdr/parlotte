#!/usr/bin/env bash
#
# Create alice and bob users on the local Synapse test homeserver.
#
# Useful for manual multi-instance testing with `swift run Parlotte --profile alice`
# and `swift run Parlotte --profile bob` in two windows.
#
# Usage:
#   ./scripts/create-test-users.sh            # Register alice + bob (idempotent if absent)
#   ./scripts/create-test-users.sh --reset    # Wipe Synapse data first, then register
#
# Starts Synapse if it isn't running (scripts/synapse.sh). SYNAPSE_PORT picks another port.
#
# Credentials (printed at the end):
#   alice / password123
#   bob   / password123
#   Homeserver: http://localhost:8008 (or SYNAPSE_PORT)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

HOMESERVER="http://localhost:${SYNAPSE_PORT:-8008}"
PASSWORD="password123"
USERS=(alice bob)

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log()  { echo -e "${GREEN}[parlotte]${NC} $*"; }
warn() { echo -e "${YELLOW}[parlotte]${NC} $*"; }
err()  { echo -e "${RED}[parlotte]${NC} $*" >&2; }

RESET=0
for arg in "$@"; do
    case "$arg" in
        --reset) RESET=1 ;;
        -h|--help)
            sed -n '3,16p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            err "Unknown argument: $arg"
            exit 1
            ;;
    esac
done

if [ "$RESET" = "1" ]; then
    log "Wiping Synapse data..."
    "$PROJECT_ROOT/scripts/synapse.sh" down
fi
"$PROJECT_ROOT/scripts/synapse.sh" up

register() {
    local username="$1"
    local body
    # No -f: we want the response body on non-2xx so we can distinguish
    # "already exists" (M_USER_IN_USE, 400) from real failures.
    body=$(curl -sS -X POST "$HOMESERVER/_matrix/client/v3/register" \
        -H 'Content-Type: application/json' \
        -d "{\"username\":\"$username\",\"password\":\"$PASSWORD\",\"auth\":{\"type\":\"m.login.dummy\"}}")
    if echo "$body" | grep -q '"access_token"'; then
        log "  registered $username"
    elif echo "$body" | grep -q 'M_USER_IN_USE'; then
        warn "  $username already exists — skipping. Pass --reset to re-create."
    else
        err "  failed to register $username: $body"
        return 1
    fi
}

log "Registering users..."
for user in "${USERS[@]}"; do
    register "$user"
done

echo
log "Done. Credentials:"
for user in "${USERS[@]}"; do
    echo "  $user / $PASSWORD  (@$user:parlotte.test)"
done
echo "  Homeserver: $HOMESERVER"
