---
name: testing
description: How to test Parlotte — drive the real macOS app end-to-end with scripts/pctl (debug IPC, waits, screenshots), plus the Rust unit/integration and Swift state-management suites. Use whenever verifying a change, reproducing a bug, checking UI, or running tests.
---

# Testing Parlotte

Prefer verifying changes **in the real app** with `scripts/pctl`: it drives the
full stack (SwiftUI → AppState → MatrixClient → FFI → Rust core → Synapse) and
is fast (commands ~10–600 ms, screenshots ~60 ms). Fall back to the unit suites
for logic that has no server-observable effect.

| Need | Tool | Time |
|---|---|---|
| Regression check of all user flows | `make e2e` (14 scenarios, real headless apps) | ~25 s |
| Does feature X work for real users? | `pctl` scenario (two instances + Synapse) | seconds |
| What does it look like? | `pctl shot` → `Read` the PNG | ~60 ms |
| Real clicks / keystrokes through the view layer | `ax-inspect` (visible instance) | ~0.5 s |
| AppState logic (reverts, guards, cleanup) | `make test-swift` | ~1 s (+build) |
| Rust core logic / validation | `make test` | ~2 min cold, fast warm |
| Core against Synapse without the app | `make test-integration` | ~3 min |

## Sandbox note

Builds, Docker, and the app's IPC listener need things the default Claude
sandbox blocks (`~/.cargo`, clang module cache, Docker socket, local port
binding). If commands fail with "Operation not permitted", re-run them outside
the sandbox.

## Setup (once per session)

```bash
make synapse            # local Synapse in Docker + users alice/bob (password123)
scripts/pctl build      # swift build the debug app
# After Rust changes: ./scripts/build-apple.sh first (regenerates bindings, ~7 min cold)
```

## pctl — drive the real app

```bash
scripts/pctl launch alice --fresh       # headless: invisible, no Dock icon, no focus steal
scripts/pctl launch bob --fresh         # --visible to watch / use ax-inspect; --debug for Rust logs
scripts/pctl login alice alice          # password login against localhost:8008
scripts/pctl login bob bob
scripts/pctl ops alice                  # list every command with its args
scripts/pctl stop all                   # always clean up when done
```

`--fresh` wipes the profile (session, tokens, SDK store). Without it the
instance restores its previous session — useful for testing restore itself.
Fresh logins are new devices: encrypted history from before shows as
"Unable to decrypt" unless you `recover` with a recovery key. That's expected.

Need throwaway users? `scripts/pctl register carol` (any name; idempotent).

### Commands — `pctl cmd <profile> <op> key=value ...`

Values are JSON when they parse (`42`, `true`), else strings. Highlights:

```bash
pctl cmd alice create_room name=General            # returns roomId once it's in the list
pctl cmd alice invite room=General user=@bob:parlotte.test
pctl cmd bob join_room room=General                # waits until joined
pctl cmd alice send_message room=General body="hi"
pctl cmd bob react room=General match=hi key=👍     # match= newest message containing text
pctl cmd bob reply match=hi body="hello back"      # or event=$id / index=-1
pctl cmd alice edit match=hi body="hi (edited)"
pctl cmd alice delete index=-1
pctl cmd alice send_file path=/abs/path/image.png
pctl cmd alice create_dm user=@bob:parlotte.test
pctl cmd alice enable_recovery                     # returns recoveryKey
pctl cmd alice set_appearance mode=dark
```

- `room=` (id or name) on any room-scoped op selects that room first.
- Message targets wait up to `timeout=` s (default 5) to exist **and** have a
  server event id (local echoes can't be reacted to/edited).
- If the app surfaces an error (`errorMessage` etc.) the command exits 1 with
  that error — a 0 exit means the UI shows no error.

### Observe — `pctl state` / `pctl wait`

```bash
pctl state bob                                  # full snapshot (large; prefer a path)
pctl state bob messages.-1.body                 # one value
pctl state bob 'rooms.*.displayName'
pctl wait bob messages.-1.body eq "hi" --timeout 15
pctl wait bob 'rooms.*.displayName' contains General
pctl wait alice connectionState eq syncing
pctl wait bob 'messages.-1.reactions.*.key' contains 👍
pctl wait alice verification.state eq sasReadyToCompare
```

Paths: `key`, `3` / `-1` (index), `*` (map over array), `#` (count).
Operators: `eq ne contains not_contains gt gte lt lte exists missing`.
**Never `sleep` to wait for the app — use `pctl wait`.** On timeout it exits 1
and prints the last value and any app error.

Snapshot top-level keys: `connectionState` (checkingSession, loggedOut,
connecting, syncing, offline), `isLoggedIn`, `loggedInUserId`, `displayName`,
`errorMessage`, `selectedRoomId`, `selectedRoomName`, `rooms[]`, `messages[]`
(`eventId, sender, body, formattedBody, isEdited, isLocalEcho, isHidden,
repliedToEventId, reactions[], messageType, media*`), `typingUsers`,
`ignoredUsers`, `recovery{state, pendingKey, error, isPromptingEntry, ...}`,
`verification{state, emojis, otherUserId, ...}` (null when none),
`appearance`, `notificationsEnabled`.

### See — `pctl shot`

```bash
pctl shot bob                 # prints target/pctl/bob-HHMMSS.png → Read it
pctl shot bob /tmp/x.png --scale 2
```

Rendered in-process: needs no Screen Recording permission, never captures
anything but Parlotte, works headless. Includes sheets/alerts attached to the
window. Doesn't include popovers, menus or context menus.

State the UI keeps in views (open sheets, text in the composer, hover) isn't
in `/state` — screenshot for those.

### Typical scenario

```bash
P=scripts/pctl
$P launch alice --fresh && $P launch bob --fresh
$P login alice alice && $P login bob bob
$P cmd alice create_room name=Probe
$P cmd alice invite room=Probe user=@bob:parlotte.test
$P wait bob 'rooms.*.displayName' contains Probe --timeout 15
$P cmd bob join_room room=Probe
$P cmd alice send_message room=Probe body="hello"
$P cmd bob select_room room=Probe
$P wait bob messages.-1.body eq hello --timeout 15
$P shot bob
$P stop all
```

Debugging a failure: `pctl log <profile>` (relaunch with `--debug` for Rust
tracing), `pctl state <profile> errorMessage`.

## make e2e — the scenario suite

```bash
make e2e                    # Synapse up, build app, run all scenarios
make e2e FILTER=Messaging   # one suite (or a test function name)
```

Scenarios live in `apple/Parlotte/E2E/Tests/` (Swift Testing). Each runs in an
`E2EWorld`: fresh users with unique localparts, fresh headless app processes
on OS-assigned ports, logout + cleanup afterwards — so scenarios are isolated
and suites run in parallel against one long-lived Synapse.

```swift
try await E2EWorld.run("my scenario") { w in
    let (alice, bob) = try await w.pair()                       // logged-in instances
    let room = try await w.sharedRoom("Lobby", owner: alice, member: bob)
    try await alice.cmd("send_message", ["room": room, "body": "hi"])
    try await bob.wait("messages.-1.body", "eq", "hi")          // cross-process: WAIT
}
```

Rules:
- **Anything that crosses processes (one app observing another's action, or
  anything arriving via sync) must be `wait`, never `#expect` on `state`** —
  instant checks on synced state are races (this caused real flakes).
- `send_message` returns at local echo, before the server has it. If order
  matters (two users sending), wait for `messages.-1.isLocalEcho eq false`
  first, or assert order-independently (`messages.*.body contains …`).
- Use `try #require(...)` and `try await expectFailure("…") { … }` — never
  `#expect`. Only thrown failures make the world save each instance's
  screenshot, state JSON and log to `target/e2e/<scenario>/` (path printed).
- `eventually("…") { … }` polls values only reachable through a command
  (e.g. `powerLevels(room:)` via `members`).
- Second device of the same account: `w.app(for: user, device: "phone")`.
- Trace SDK internals: `RUST_LOG="parlotte_core=debug,matrix_sdk_crypto=debug"`
  (passed through to the apps; logs land in the artifacts dir).
- Harness: `apple/Parlotte/E2E/Kit/` (Foundation lives there so scenarios
  don't import it).

## ax-inspect — real UI events

For behaviour that only exists in the view layer (button wiring, focus,
keyboard shortcuts). Needs a `--visible` instance and Accessibility permission
for the terminal. Build once:

```bash
swiftc .claude/skills/ax-inspect.swift -o .claude/skills/ax-inspect \
  -framework AppKit -framework ApplicationServices
```

`dump`, `find TEXT`, `click-text LABEL`, `set-field QUERY VALUE`, `type VALUE`,
`press cmd+k`, `wait-for TEXT [TIMEOUT]`, `tree --json`. Visible instances take
focus while you drive them — tell the user before using it.

## Unit and integration suites

```bash
make test             # Rust core + FFI unit tests (validation, error mapping, pure logic)
make test-swift       # Swift Testing via TestRunner (AppState with MockMatrixClient)
make test-integration # Rust core vs Synapse in Docker (KEEP_RUNNING=1 to leave it up)
                      # scope: core-only behaviour; user flows belong in make e2e
make clippy && cargo fmt --all --check   # what CI enforces
```

Philosophy (see CLAUDE.md): test our code, not matrix-sdk. Swift unit tests
are for AppState logic (optimistic revert, epoch/staleness guards, logout
cleanup, notification selection), not "method X forwards to the client" —
that's what pctl scenarios prove for real.

## CI (.github/workflows/ci.yml)

- `rust` (Linux): fmt, clippy (core, ffi, integration), core + FFI unit tests.
- `integration` (Linux): `scripts/run-integration-tests.sh` (Synapse in Docker).
- `apple` (macOS): Swift unit tests, then the e2e suite against a native
  Synapse (`scripts/synapse-native.sh` — macOS runners have no Docker).
  Failure artifacts (screenshots, state, logs, crash reports, Synapse log)
  are uploaded as `e2e-artifacts`. It only runs when `crates/`, `apple/`,
  `Cargo.*`, `scripts/`, the Synapse config or the workflow change; to force
  it, use "Run workflow" on the CI workflow (`gh workflow run CI`).
- CI builds the Rust library in **debug**, unlike a local
  `./scripts/build-apple.sh` (release). Debug exposes stack-depth bugs
  release hides — reproduce CI-only crashes with `./scripts/build-apple.sh debug`.

Synapse is pinned in `tests/integration/docker-compose.yml` (Renovate bumps
it; the native script reads the same version). A stale local `latest` image
once hid a real login race that only newer Synapse timing exposed — keep it
pinned and current.

## Extending the IPC

Add one `Command` to the table in
`apple/Parlotte/Sources/ParlotteLib/Debug/DebugCommands.swift`; add snapshot
fields in `DebugSnapshot.swift`. DEBUG builds only. Tests:
`apple/Parlotte/Tests/DebugServerTests.swift`.
