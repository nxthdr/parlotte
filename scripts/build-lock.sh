#!/usr/bin/env bash
#
# Run a command while holding the machine-wide Parlotte build lock, so builds
# from several checkouts queue up instead of exhausting RAM together.
#
#   ./scripts/build-lock.sh cargo test -p parlotte-core
#
# The kernel holds the lock (flock) for as long as the command or any of its
# children is alive, so a crashed or killed build never leaves a stale one.
# Nested use is fine: only the outermost call takes the lock.
#
# Env:
#   PARLOTTE_BUILD_LOCK   lock file (default ~/Library/Caches/parlotte/build.lock)

set -euo pipefail

[[ $# -gt 0 ]] || { echo "usage: $0 <command> [args...]" >&2; exit 2; }

# No lockf outside macOS/FreeBSD: Linux CI builds one checkout at a time.
if [[ -n "${PARLOTTE_BUILD_LOCK_HELD:-}" ]] || ! command -v lockf >/dev/null; then
    exec "$@"
fi

LOCK="${PARLOTTE_BUILD_LOCK:-$HOME/Library/Caches/parlotte/build.lock}"
mkdir -p "$(dirname "$LOCK")"

exec 9>>"$LOCK"
if ! lockf -s -t 0 9; then
    echo "[build-lock] waiting for: $(cat "$LOCK.holder" 2>/dev/null || echo "another build")" >&2
    lockf -s 9
fi
echo "pid $$ in $PWD since $(date +%H:%M:%S): $*" > "$LOCK.holder"

export PARLOTTE_BUILD_LOCK_HELD=1
exec "$@"
