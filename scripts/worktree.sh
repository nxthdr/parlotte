#!/usr/bin/env bash
#
# Get a git worktree ready to build and test, sharing the main checkout's
# compiled dependencies. Safe to run again at any time.
#
#   ./scripts/worktree.sh                      # prepare the checkout you're in
#   ./scripts/worktree.sh <name> [base]        # create .claude/worktrees/<name>
#                                              # (branch <name> off base, default HEAD), prepare it
#   ./scripts/worktree.sh <path>               # prepare an existing worktree
#   ./scripts/worktree.sh ... --no-build       # clone caches only
#
# The cargo cache is an APFS clone: it takes seconds and no disk space until
# files change. Parlotte's own crates and the Swift packages are always built
# here (their caches depend on file times and absolute paths).
#
# Env:
#   PARLOTTE_CACHE_FROM   checkout to clone the cargo cache from (default: main)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MAIN="$(dirname "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)")"
FROM="${PARLOTTE_CACHE_FROM:-$MAIN}"

log() { echo "[worktree] $*"; }
die() { echo "[worktree] $*" >&2; exit 1; }

build=1
args=()
for arg in "$@"; do
    case "$arg" in
        --no-build) build=0 ;;
        -h|--help) sed -n '3,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) die "unknown option: $arg" ;;
        *) args+=("$arg") ;;
    esac
done

if [[ ${#args[@]} -eq 0 ]]; then
    dir="$ROOT"
elif [[ -d "${args[0]}" ]]; then
    dir="$(git -C "${args[0]}" rev-parse --show-toplevel)"
else
    name="${args[0]}"
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || die "no such worktree: $name"
    dir="$MAIN/.claude/worktrees/$name"
    if [[ ! -d "$dir" ]]; then
        if git -C "$ROOT" show-ref --verify --quiet "refs/heads/$name"; then
            git -C "$ROOT" worktree add "$dir" "$name"
        else
            git -C "$ROOT" worktree add "$dir" -b "$name" "${args[1]:-HEAD}"
        fi
    fi
fi
[[ -f "$dir/Cargo.toml" && -d "$dir/apple" ]] || die "$dir is not a Parlotte checkout"

if [[ "$dir" != "$FROM" && ! -d "$dir/target/debug/build" ]]; then
    if [[ -d "$FROM/target/debug/build" ]]; then
        log "cloning compiled dependencies from $FROM..."
        # Built aside and renamed, so an interrupted clone isn't mistaken for a
        # finished one. Only build/<crate>/<hash>/ units: older cargo versions
        # left other layouts behind that nothing reads any more.
        tmp="$dir/target/clone.$$"
        trap 'rm -rf "$tmp"' EXIT
        mkdir -p "$tmp/build"
        find "$FROM/target/debug/build" -mindepth 1 -maxdepth 1 -type d \
            ! -name 'parlotte-*' ! -name '*-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]' \
            -exec cp -cRp {} "$tmp/build/" \;
        if [[ -d "$dir/target/debug" ]]; then
            mv "$tmp/build" "$dir/target/debug/build"
        else
            mv "$tmp" "$dir/target/debug"
        fi
    else
        log "no cache in $FROM/target/debug: the first build compiles everything"
    fi
fi

if [[ "$build" == 1 ]]; then
    # Debug: the cache is a debug one, and it's what CI builds.
    (cd "$dir" && ./scripts/build-apple.sh debug)
fi
log "ready: $dir"
