# Parlotte

A fast, responsive, polished Matrix client — an alternative to the Element ecosystem. Built with a Rust core and native platform UIs.

## Vision

Parlotte aims to be a commercial-quality Matrix client. It should feel fast, look beautiful, and be a joy to use. The Matrix ecosystem needs clients that compete with proprietary messaging apps on UX.

## Architecture

```
parlotte/
├── crates/
│   ├── parlotte-core/     # Pure Rust. Wraps matrix-rust-sdk. All platform-agnostic logic.
│   └── parlotte-ffi/      # UniFFI bridge. Exposes core to Swift (and future bindings).
├── apple/                 # macOS + iOS SwiftUI app (future)
├── tests/integration/     # Integration tests against a real Synapse server (Docker)
└── scripts/               # Build and test automation
```

### Core (`parlotte-core`)

The core is the heart of parlotte. It wraps `matrix-sdk` (v0.18) behind a clean, platform-agnostic API. Every platform UI consumes only this API — no platform-specific code touches the Matrix SDK directly.

Key type: `ParlotteClient` — owns a `matrix_sdk::Client` and a `tokio::Runtime`. All public methods are synchronous (via `block_on_large_stack`, `stack.rs`), making them trivial to call from any FFI boundary. Never call `runtime.block_on` directly: it polls on the caller's thread, and FFI callers' small stacks (GCD: ~512 KiB) overflow on matrix-sdk futures.

Modules:
- `client.rs` — `ParlotteClient`: login, logout, rooms, messages, sync, event listener
- `devices.rs` — the account's sessions: list, rename, sign out (password, SSO page or OIDC account page)
- `error.rs` — `ParlotteError` enum with `From<matrix_sdk::Error>` conversions
- `room.rs` — `RoomInfo` data type
- `message.rs` — `MessageInfo`, `SessionInfo` data types
- `sync.rs` — `SyncManager` for background sync lifecycle
- `checkpoint.rs` — a sync position a few seconds old, gone back to when a
  session is restored: the SDK saves its own position before the messages, so
  dying in between lost them
- `timeline.rs` — `TimelineManager`: wraps the `matrix-sdk-ui` `Timeline` for the
  active room. Subscribes to the diff stream and emits full `MessageInfo`
  snapshots via a `TimelineListener` callback; handles back-pagination and
  local-echo sends (message/reply/reaction). The Timeline is backed by the
  event cache, which `ensure_event_cache` subscribes at the first sync /
  timeline — never before authentication, or the SDK's redecryptor dies and
  "Unable to decrypt" events never heal.

### FFI (`parlotte-ffi`)

Uses UniFFI **proc-macro approach** (not UDL files). Types are annotated with `#[derive(uniffi::Object)]`, `#[derive(uniffi::Record)]`, `#[derive(uniffi::Error)]`, and `#[uniffi::export]`.

The FFI crate re-wraps core types with UniFFI annotations rather than annotating core types directly — this keeps `parlotte-core` free of FFI concerns.

### Apple (`apple/`)

macOS app (macOS 15+, Apple Silicon only), with iOS (17+) planned. SwiftUI only — no UIKit, no AppKit, no legacy frameworks. The Swift code consumes `ParlotteSDK` (a Swift package wrapping the UniFFI-generated bindings).

Structure:
- `apple/ParlotteSDK/` — Swift package with 3 targets: `RustFramework` (static lib), `ParlotteFFI` (UniFFI-generated Swift), `ParlotteSDK` (hand-written async actor wrapper)
- `apple/Parlotte/` — SwiftUI app package, depends on ParlotteSDK
  - `Sources/ParlotteLib/` — Library target with AppState and models (testable)
  - `Sources/ParlotteApp/` — Executable target with @main entry point and views
  - `Sources/TestRunner/` — Executable test runner (works without Xcode)
  - `Tests/` — Swift Testing test suite for AppState state management
- `scripts/build-apple.sh` — Builds Rust static lib, generates Swift bindings, copies to ParlotteSDK

## Development Commands

A root `Makefile` wraps the common flows — run `make help` to list targets
(`make run`, `make pair`, `make test`, `make app`, …). The raw commands below
are what those targets invoke.

```bash
# Run every check (lint, unit, Swift, e2e), one line per step; STEPS="fmt rust" for some
make check

# Prepare a git worktree: clones the main checkout's cargo cache, builds bindings.
# NAME=x creates .claude/worktrees/x first.
make worktree

# Build everything (Rust)
cargo build

# Run unit tests (no Docker needed)
cargo test -p parlotte-core

# Run integration tests (reuses a running Synapse, else starts one)
./scripts/run-integration-tests.sh --test-threads=1

# Run integration tests and keep Synapse running after
KEEP_RUNNING=1 ./scripts/run-integration-tests.sh --test-threads=1

# Build Apple XCFramework + Swift bindings
./scripts/build-apple.sh

# Build a real Parlotte.app bundle (needed for notifications/keychain;
# `swift run` is fine for everything else)
./scripts/build-app.sh

# Build and run macOS app
cd apple/Parlotte && swift run Parlotte

# Reuse or start local Synapse (Docker, else native) and register alice + bob
# for multi-instance testing. `make pair` does this and launches both apps.
./scripts/create-test-users.sh

# Run with a named profile (for multi-instance testing)
cd apple/Parlotte && swift run Parlotte --profile alice

# Run with debug logging from the Rust core
cd apple/Parlotte && swift run Parlotte --debug

# Run Swift state management tests (no Xcode required)
cd apple/Parlotte && swift run TestRunner

# End-to-end scenarios: real headless app instances vs local Synapse (~1 min)
make e2e                     # or: make e2e FILTER=Messaging

# Drive the real app headlessly (debug IPC): launch, act, wait, screenshot.
# See .claude/skills/testing/SKILL.md for the full command/predicate reference.
scripts/pctl build
scripts/pctl launch alice --fresh && scripts/pctl login alice alice
scripts/pctl cmd alice send_message room=General body=hi
scripts/pctl wait bob messages.-1.body eq hi --timeout 15
scripts/pctl shot bob            # PNG path; rendered in-process
scripts/pctl stop all
```

**Verifying changes:** prefer a `pctl` scenario against local Synapse over
reasoning about the code — it exercises SwiftUI → AppState → FFI → core →
server for real, and `pctl shot` shows the result. Debug-only app flags:
`--debug-ipc-port N`, `--headless`, `--reset-profile`; env
`PARLOTTE_DEBUG_TOKEN` (IPC bearer token) and `PARLOTTE_INSECURE_TEST_SECRETS=1`
(tokens in 0600 files, not the Keychain — unsigned rebuilds otherwise trigger a
login-keychain prompt on every launch; set by pctl and `make alice/bob/pair`).

> The generated Apple bindings (`apple/ParlotteSDK/RustFramework/`,
> `Sources/ParlotteFFI/`, `Sources/ParlotteFFIHeaders/`) are build artifacts and
> are **gitignored** — regenerate them with `./scripts/build-apple.sh` (or
> `make bindings`). FFI changes won't appear in `git status`; only the Rust
> sources are tracked.

## Releasing to TestFlight

macOS builds go to TestFlight (and eventually the App Store) via two scripts,
wrapped by `make archive` / `make upload` / `make release`.

1. **Bump the build number.** Increment `CURRENT_PROJECT_VERSION` in
   `apple/Parlotte/project.yml` and note what changed in the comment above it.
   App Store Connect **rejects duplicate build numbers**, so every upload needs
   a higher one (the marketing version `MARKETING_VERSION` only changes for a
   real release).
2. **Archive** — `make archive` (`scripts/archive.sh`): builds the release Rust
   lib + bindings, regenerates the Xcode project, archives `arm64`-only, and
   exports a signed `build/export/Parlotte.pkg`. Uses automatic signing via
   `DEVELOPMENT_TEAM` from the gitignored `apple/Parlotte/Config.xcconfig`;
   Xcode must be signed into the matching Apple ID.
3. **Upload** — `make upload` (`scripts/upload.sh`): validates and uploads the
   `.pkg` with an App Store Connect API key (no Apple ID password). Reads
   `ASC_KEY_ID` / `ASC_ISSUER_ID` from the gitignored
   `apple/Parlotte/AppStoreConnect.local`, with the `.p8` key in
   `~/.appstoreconnect/private_keys/`.

`make release` runs both in sequence. The build appears under Parlotte →
TestFlight → macOS Builds after ~10–20 min of processing. One-time credential
setup is documented at the top of `scripts/upload.sh`.

## Parallel worktrees and build caches

- Builds queue on a machine-wide lock: make, `pctl build` and `build-apple.sh` take it; wrap raw `cargo`/`swift build` commands in `scripts/build-lock.sh`.
- `pctl` instances are private to their worktree (same profile name, separate app); `pctl clean` deletes them. The homeserver is shared: register your own user names, don't reset it.
- Every debug build (tests, clippy, `build-apple.sh debug`) shares `target/debug`; don't pass `--target aarch64-apple-darwin`, or matrix-sdk is compiled and stored again.
- `MACOSX_DEPLOYMENT_TARGET` is set in `.cargo/config.toml`; overriding it for one command rebuilds matrix-sdk.
- Cargo never deletes old artifacts, so delete `target/debug` after toolchain or dependency updates. Not `cargo clean`: `target/synapse-native` holds the shared test server.

## Testing Philosophy

**Test our code, not the SDK.** We are clients of `matrix-sdk` — we trust it works. Our tests verify:

- Input validation (invalid room IDs, user IDs, URLs produce the right `ParlotteError` variant)
- Error mapping (`From` impls convert SDK errors into our error types correctly)
- Type construction and invariants
- State management (sync manager lifecycle, optimistic UI updates)
- Event listener registration

**Swift state management tests** (`swift run TestRunner` from `apple/Parlotte`): Test AppState logic — optimistic updates and failure revert, staleness/epoch guards, logout cleanup, notification selection, room selection. Uses `MockMatrixClient` with `MatrixClientProtocol` for dependency injection. Uses Swift Testing framework (`import Testing`), not XCTest. Don't add tests that only assert "method X forwarded its arguments to the client" — a `pctl` scenario proves that for real.

**End-to-end scenarios** (`make e2e`, `apple/Parlotte/E2E/`): the highest-value suite — two real headless app instances per scenario against Synapse, asserting on the *other* user's app. New user-facing features should get a scenario here. Cross-process checks must use `wait`; other checks use `try #require` / `expectFailure`, never `#expect` (only thrown failures capture screenshots, state and logs).

**Driving the app by hand** (`scripts/pctl`): the debug IPC (`apple/Parlotte/Sources/ParlotteLib/Debug/`) exposes every user action as a command, `POST /wait` predicates, and in-process screenshots. New user-facing features should get a command in `DebugCommands.swift` so they're drivable.

**Unit tests** (`cargo test -p parlotte-core`): Fast, no external dependencies. Embedded in each source file under `#[cfg(test)]`.

**Integration tests** (`cargo test -p parlotte-integration`): Run the Rust core against a real Synapse in Docker, for core-only behaviour no app scenario reaches — sync-loop lifecycle, store persistence, edit-spoof rejection, pagination, error mapping. User-facing flows belong in the e2e suite, not here. Synapse is pinned in `tests/integration/docker-compose.yml` (Renovate bumps it).

When adding a new feature:
1. Write the implementation in `parlotte-core`
2. Add unit tests for validation and error paths (a row in the tables in `client.rs` tests: `room_ops`, `user_methods_reject_malformed_user_id`, …)
3. Add UniFFI annotations in `parlotte-ffi`
4. Expose it as a debug-IPC command (`DebugCommands.swift`) and add an e2e scenario for the happy path (`apple/Parlotte/E2E/Tests`)
5. Add a Rust integration test only for core behaviour the scenario can't observe

## Roadmap

`ROADMAP.md` at the repo root tracks shipped and planned features, and is the
canonical "what's done" source. When a commit ships or plans a user-visible
feature, **update it before committing**: tick its box, or add an entry.

**Keep it general**: one short line per feature, in words a user would
recognise. Bug fixes, performance work, refactors, measurements and
implementation details don't get entries; they belong in commit messages. If
the work improves a feature already listed, leave the roadmap alone.

## Coding Conventions

### Rust

- **Edition 2021**, workspace dependencies in root `Cargo.toml`
- `thiserror` for error types, `tracing` for logging
- Public API on `ParlotteClient` is synchronous (`block_on`). Internal code is async.
- `#![recursion_limit = "512"]` needed in `parlotte-core` due to matrix-sdk's deep type nesting
- Use `matches!()` for enum comparisons when the type doesn't implement `PartialEq`
- Tests in the same file under `#[cfg(test)] mod tests`

### Swift

- SwiftUI only, minimum macOS 15 / iOS 17; macOS ships Apple Silicon (`arm64`) only
- `@Observable` macro (not `ObservableObject`/`@Published`)
- Swift concurrency (`async/await`, actors) — no Combine, no callbacks in Swift layer
- `MatrixClient` actor wraps blocking FFI calls with `Task.detached`
- `AppState` is `@Observable @MainActor` — single source of truth for all UI state

### General

- No speculative abstractions. Build what's needed now.
- Keep the core API surface small. Add methods only when a platform UI needs them.
- Every public method on `ParlotteClient` should handle invalid input gracefully (return `ParlotteError`, don't panic).

## Architecture Decisions

| Decision | Choice | Rationale |
|---|---|---|
| Matrix SDK | `matrix-sdk` 0.18 | Official Rust SDK, actively maintained, used by Element X |
| Message handling | `matrix-sdk-ui` `Timeline` | Snapshot-driven UI: SDK merges local echoes, edits, redactions, reactions, UTD-retry and pagination — far less custom reconciliation than the raw `/messages` API |
| Sync strategy | Standard `/sync` | Simpler starting point. Migration target for scale is `matrix-sdk-ui` `SyncService` + `RoomListService` (Simplified Sliding Sync, MSC4186 — native, no proxy), which would also supersede the manual sync loop and the hand-rolled room list + recency sort |
| FFI | UniFFI proc-macros | No UDL duplication, native async support, maintained by Mozilla |
| Storage | SQLite via `matrix-sdk-sqlite` | Persistent, performant, works on all platforms |
| Async runtime | tokio, owned by `ParlotteClient` | `matrix-sdk` requires tokio; embedding the runtime simplifies FFI |
| Test server | Synapse in Docker | Official reference server; `docker compose` for reproducible setup |
| CPU architecture | Apple Silicon only (`arm64`) | The statically-linked Rust core is large, so a universal binary nearly doubles the download for an x86_64 slice no supported user needs (deployment target is macOS 15). `build-apple.sh` builds arm64 only, `archive.sh` passes `ARCHS=arm64` to `xcodebuild` (so SwiftPM package products are arm64 too), and `[profile.release]` (`strip = true`, `codegen-units = 1`) strips the lib at build time. Combined effect: install ~216 MB → ~52 MB, download ~87 MB → ~27 MB. To restore Intel: re-add the x86_64 target in `build-apple.sh` and drop the `ARCHS=arm64` override in `archive.sh`. |
| License | MIT | Permissive license, easy for anyone to use and contribute |

## Integration Test Infrastructure

Docker Compose (`tests/integration/docker-compose.yml`):
- `synapse-init`: One-shot container that generates Synapse config from env vars via `/start.py migrate_config`
- `synapse`: Runs the homeserver on `0.0.0.0:8008`, loads generated config + `extra-config.yaml` (open registration, no rate limits)
- Volume `synapse-data`: Persists between restarts. `docker compose down -v` wipes everything.

`./scripts/synapse.sh up` is how everything gets a server: it reuses a Parlotte Synapse already on the port, else starts this one, or a native one (`scripts/synapse-native.sh`) without Docker. `SYNAPSE_PORT` selects another port (always native).

The `./scripts/run-integration-tests.sh` script handles the full lifecycle (start, wait, test, teardown); it leaves a server it didn't start alone. Pass `KEEP_RUNNING=1` to leave Synapse up for debugging.
