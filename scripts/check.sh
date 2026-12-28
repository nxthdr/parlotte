#!/usr/bin/env bash
#
# Run every check and print one line per step. Exits 1 if anything failed.
#
#   ./scripts/check.sh                 # fmt clippy rust bindings build swift e2e
#   ./scripts/check.sh fmt clippy      # only these steps
#   ./scripts/check.sh integration     # Rust core against Synapse (not in the default set)
#
# Logs: target/check/<step>.log. Each step takes the machine-wide build lock,
# so checks running in several worktrees take turns.
#
# Env:
#   CARGO_BUILD_JOBS   parallel compile jobs, for cargo and swift
#   SYNAPSE_PORT       use another local homeserver (see synapse.sh)

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOGS="$ROOT/target/check"
LOCK="$ROOT/scripts/build-lock.sh"
SWIFT_JOBS=(${CARGO_BUILD_JOBS:+-j "$CARGO_BUILD_JOBS"})
export PARLOTTE_HOMESERVER="${PARLOTTE_HOMESERVER:-http://localhost:${SYNAPSE_PORT:-8008}}"
cd "$ROOT" || exit 1
mkdir -p "$LOGS"

step_fmt()      { cargo fmt --all --check; }
step_clippy()   { "$LOCK" cargo clippy -p parlotte-core -p parlotte-ffi -p parlotte-integration --all-targets -- -D warnings; }
step_rust()     { "$LOCK" cargo test -p parlotte-core -p parlotte-ffi; }
step_bindings() { ./scripts/build-apple.sh debug; }
step_build()    { cd apple/Parlotte && "$LOCK" swift build ${SWIFT_JOBS[@]+"${SWIFT_JOBS[@]}"}; }
# Not the login keychain: a run that dies leaves its test token there, and macOS
# asks for the password in the next one, which waits for it.
step_swift()    { cd apple/Parlotte && PARLOTTE_INSECURE_TEST_SECRETS=1 "$LOCK" .build/debug/TestRunner; }
# Under the lock too: scenarios have timeouts that a parallel build would trip.
step_e2e()      { ./scripts/synapse.sh up && cd apple/Parlotte && "$LOCK" .build/debug/E2ERunner; }
step_integration() { ./scripts/run-integration-tests.sh --test-threads=1; }

# Steps that can't mean anything once an earlier one failed.
needs() {
    case "$1" in
        build) echo "bindings" ;;
        swift|e2e) echo "bindings build" ;;
    esac
}

# "12 passed" from cargo's or Swift Testing's summary lines.
counts() {
    awk '/^test result:/ { for (i = 2; i <= NF; i++) { if ($i ~ /^passed/) p += $(i-1); if ($i ~ /^failed/) f += $(i-1) } }
         /Test run with [0-9]+ test/ { sub(/.*Test run with /, ""); print; exit }
         END { if (p + f) printf "%d passed, %d failed\n", p, f }' "$1"
}

steps=("$@")
[[ ${#steps[@]} -gt 0 ]] || steps=(fmt clippy rust bindings build swift e2e)
for s in "${steps[@]}"; do
    declare -F "step_$s" >/dev/null || { echo "unknown step: $s" >&2; sed -n '3,8p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
done

failed=" "
for s in "${steps[@]}"; do
    log="$LOGS/$s.log"
    blocked=""
    for n in $(needs "$s"); do [[ "$failed" == *" $n "* ]] && blocked="$n"; done
    if [[ -n "$blocked" ]]; then
        printf 'SKIP  %-12s needs %s\n' "$s" "$blocked"
        failed+="$s "
        continue
    fi
    start=$SECONDS
    ("step_$s") > "$log" 2>&1; rc=$?
    took="$((SECONDS - start))s"
    if [[ $rc -eq 0 ]]; then
        printf 'ok    %-12s %5s  %s\n' "$s" "$took" "$(counts "$log")"
    else
        printf 'FAIL  %-12s %5s  %s\n' "$s" "$took" "$log"
        lines="$(grep -E '^error|error:|FAILED|panicked at|✘|^Diff in' "$log" | head -10)"
        [[ -n "$lines" ]] || lines="$(tail -10 "$log")"
        sed 's/^/        /' <<<"$lines"
        failed+="$s "
    fi
done

if [[ "$failed" == " " ]]; then
    echo "all passed (logs: $LOGS)"
else
    echo "failed:$failed(logs: $LOGS)"
    exit 1
fi
