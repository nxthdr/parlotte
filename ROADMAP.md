# Parlotte Roadmap (macOS app)

## Core
- [x] Login / logout with session persistence
- [x] Apple build pipeline (Rust -> XCFramework -> Swift bindings)
- [x] Multi-profile support (`--profile` flag for testing)
- [x] Debug logging (`--debug` flag)
- [x] Background sync (persistent connection instead of 5s polling)
- [ ] Adopt `matrix-sdk-ui` `SyncService` + `RoomListService` (Simplified Sliding Sync, MSC4186) — near-instant startup at scale; replaces the manual `/sync` loop (`sync.rs`) and our hand-rolled room enumeration + recency sort (`client.rs::rooms` / `room.rs::sort_rooms_by_recency`)

## Rooms
- [x] Room list with public/private/encrypted indicators
- [x] Sidebar split between "Direct messages" and "Rooms" (Matrix `m.direct`)
- [x] Room list sorted by most recent activity (pending invites pinned on top, then latest-event timestamp most-recent-first)
- [x] Create rooms (public or private)
- [x] Create direct messages (1:1 room flagged `m.direct`, auto-invite, sorts into DM section)
- [x] User directory search / invite autocomplete (`/user_directory/search`, instead of typing full Matrix IDs)
- [x] Private rooms encrypted by default (Megolm E2EE)
- [x] Public room directory (explore and join)
- [x] Invite users to rooms
- [x] Accept invites
- [x] Leave room
- [x] Room member list
- [x] Room settings (name, topic)
- [ ] Member sort and filter (by role, presence, name)
- [ ] Room aliases / canonical address management
- [x] Power levels editor (kick, ban, change roles)
- [ ] Tombstoned room handling (follow upgrade, retire old room)

## Spaces
- [ ] Join and browse spaces
- [ ] Space sidebar with hierarchy
- [ ] Space lobby / room directory view
- [ ] Create spaces (public or private)
- [ ] Add existing rooms to a space
- [ ] Space settings (name, topic, visibility)
- [ ] Space permissions / power levels

## Messaging
- [x] Timeline-backed message handling (matrix-sdk-ui `Timeline`: snapshot-driven
      UI, automatic local echoes, edit/redaction/reaction aggregation, UTD
      decryption-retry healing, back-pagination — replaces the hand-rolled
      `/messages` reconciliation, optimistic-placeholder and redaction-heuristic code)
- [x] Send and receive text messages
- [x] Message history with pagination on scroll
- [x] Message editing
- [x] Message deletion
- [x] Reply to messages
- [x] Typing indicators
- [x] Reactions (emoji)
- [x] Rich text rendering (HTML formatted messages, sanitised)
- [x] Non-text message indicators (image, file, video, audio, location)
- [x] Media messages (display images, download files)
- [x] Media upload (send images, files)
- [ ] Voice messages (record + send `m.audio` voice notes with waveform, inline playback)
- [ ] Threads
- [ ] Pinned messages
- [ ] Message search (server-assisted)
- [ ] URL previews (opt-in)
- [ ] Reaction viewer (who reacted with what)
- [ ] Per-message read-receipts viewer
- [ ] Custom emoji and sticker packs (MSC2545 image packs)
- [ ] Slash commands and `@` / `:` autocomplete in composer
- [ ] In-app PDF viewer and basic image editor (crop, rotate)
- [ ] Jump to date / jump to message

## Calls
- [ ] Voice and video calls (Element Call / matrix-rtc embed)
- [ ] Call notifications and join-from-banner
- [ ] In-call controls (mute, video, screen share)

## Notifications
- [x] Unread indicators / notification badges
- [x] Read receipts (mark rooms as read)
- [x] Local notifications (banners for new messages in non-focused rooms, tap-to-open, profile toggle)
- [ ] Per-room notification mode (all / mentions / muted)
- [ ] Keyword and mention rules editor
- [ ] Server push rules UI (`m.push_rules`)
- [ ] Remote push (APNs + Sygnal push gateway, pusher registration, NSE for E2EE decryption) — deferred to the iOS port

## Security
- [x] Legacy SSO login (browser-based, works with most Synapse servers)
- [x] Native OIDC login (MAS / OpenID Connect) — MSC3861 via matrix-sdk OAuth, `ASWebAuthenticationSession` on Apple, dynamic client registration, refresh-token persistence
- [x] Device verification (cross-signing)
  - [x] Self-verification via SAS emoji (initiator + receiver flows)
  - [x] Core + FFI: request, accept, start SAS, confirm/mismatch, cancel
  - [x] Incoming verification request listener wired through sync
  - [x] Modal UI for emoji comparison (both ends)
  - [ ] QR code verification
  - [ ] Cross-user verification from member list
  - [ ] Per-device trust badges in member list
- [x] Key backup and recovery (reinstall must not lose encrypted history)
  - [x] Core + FFI: enable/disable/recover + `RecoveryState`
  - [x] Settings UI: status, enable, recovery-key display, key entry
  - [x] Post-login prompt when `RecoveryState::Incomplete` (new device)
  - [x] `is_last_device` warning before logout
  - [x] Reset recovery from this device (lost-key path)
  - [ ] Dismissible nudge to enable recovery when `RecoveryState::Disabled` (never set up) — uninstall skips the logout warning, so unbacked-up users silently lose history on reinstall; banner/prompt with a persistent "don't show again"
- [ ] Device management (list other sessions, rename, sign out remotely)
- [x] Ignore / block users (`m.ignored_user_list`, member-list action + profile management, timeline filtering)
- [x] Hardening pass (2026-04)
  - [x] Access + refresh tokens moved from UserDefaults to Keychain (legacy plaintext auto-migrated and wiped)
  - [x] HTML sanitiser on message formatted bodies (blocks `<img>`/`<iframe>`/`<script>`/`<style>`, `on*=` handlers, `javascript:`/`data:` hrefs) — stops arbitrary senders triggering network fetches via NSAttributedString
  - [x] SSO callback server binds loopback-only and validates CSRF state parameter with constant-time compare
  - [x] Debug IPC server requires bearer token (random per launch, printed to stderr); refuses requests without it
  - [x] `--profile` input validated (`[A-Za-z0-9_-]{1,64}`) before it's used in filesystem paths

## UX
- [x] User profile (display name, avatar, avatar upload + remove)
- [x] Light & dark mode
- [x] Design system (spacing tokens, semantic colors, typography scale)
- [x] Message grouping (consecutive same-sender messages collapse)
- [x] Room avatars in sidebar and headers
- [x] Redesigned room list (two-line rows with avatar, name, subtitle)
- [x] Redesigned room header (avatar, consolidated overflow menu)
- [x] Redesigned message composer (rounded surface with border)
- [x] Sidebar header with user avatar and sync status
- [x] Empty conversation state
- [ ] Presence indicators (online / idle / offline)
- [ ] Quick switcher (Cmd+K to jump to a room or DM)

## Testing
- [x] Unit tests for input validation and error paths (parlotte-core)
- [x] Integration tests against real Synapse (Docker)
- [x] FFI round-trip tests (type conversions, error mapping)
- [x] Swift state management tests (optimistic updates, failure revert, dedup)
- [x] AppState edge-case coverage (pagination guards, invite/create error paths, delete revert)
- [x] Debug IPC server (`--debug-ipc-port`) for AI-driven UI testing
- [x] DebugServer test suite (state snapshots, command dispatch, error paths)
- [x] `ax-inspect` accessibility driver (real keystroke typing, button clicks, field input, wait-for)
- [x] Crash reporting: rely on Xcode Organizer (automatic once distributed via TestFlight / App Store; no in-app code needed)
- [x] CI pipeline (GitHub Actions: build, test, clippy, fmt)
- [x] Persistent sync loop integration test (start sync, receive callback, stop; plus restart-doesn't-duplicate-loop)
- [x] AI/script-drivable app (2026-11): `scripts/pctl` + debug IPC v2
  - [x] Command table covering every user action (rooms, DMs, invites, messages, reply/edit/delete/react, files, moderation, profile, recovery, verification); `GET /help`
  - [x] `POST /wait` path predicates (no sleep-polling); `GET /state?path=`
  - [x] In-process `GET /screenshot` (no Screen Recording permission, never captures the desktop, works headless)
  - [x] `--headless` (invisible, off-screen, no Dock icon / focus steal), `--reset-profile`, `PARLOTTE_DEBUG_TOKEN`
  - [x] `PARLOTTE_INSECURE_TEST_SECRETS` file store for dev builds (no login-keychain prompt after every rebuild)
  - [x] `testing` skill in the current `.claude/skills/<name>/SKILL.md` format
- [x] Bugs found by the new loop: avatar colours changed every launch (`hashValue` is per-process seeded); relaunch sat on "connecting" with an empty room list for up to 30s (catch-up `sync_once` long-polled — now zero timeout)
- [x] End-to-end scenario suite through the real app (`make e2e`, ~25 s): 14 scenarios — moderation (promote/kick/ban/unban), messaging round trip (send/reply/react/edit/delete, E2EE), DMs, unread + typing, attachments, room settings, ignore, session restore, logout, bad password, recovery on a new device, SAS self-verification, public directory, screenshots. Isolated per-scenario users, parallel suites, artifacts on failure
- [x] Bugs found by the e2e suite (2026-11):
  - [x] Recovery never restored history: matrix-sdk defaults to `BackupDownloadStrategy::Manual` (now `AfterDecryptionFailure`), and keys for history synced before the key was entered are now backfilled after `recover()`
  - [x] "Unable to decrypt" never healed: the event cache was subscribed before login, so the SDK's redecryptor (late room keys, backup keys) exited at startup — now subscribed after authentication
  - [x] Ignoring a user blanked the whole open conversation (SDK resets the timeline) — core now back-paginates after a reset that leaves it empty
- [x] Slimmed the suites the e2e scenarios supersede: 23 forwarding-only Swift tests (plus 88 lines of dead mock hooks), 17 duplicate Rust integration tests, 21 FFI field-copy tests — a moderation scenario was added first so nothing lost coverage
- [x] Table-driven input-validation tests in `parlotte-core` (~50 near-identical tests → 7; every room method now checked for both malformed and unknown room IDs, one run reports every failing method)
- [x] CI: FFI unit tests, Synapse integration job (Docker), and the e2e suite on macOS against a native Synapse (`scripts/synapse-native.sh`), with failure artifacts uploaded. The macOS job runs on every push/PR in ~4–8 min (was ~20) thanks to cached Rust (incl. workspace crates) and Synapse installs
- [x] Synapse pinned (`v1.166.0`, Renovate-bumped) instead of a locally-stale `latest`
- [x] Bug found by running against current Synapse: the login screen's login-methods probe could finish after login and replace the authenticated client with an unauthenticated one (sync went silent, every action failed "no access token") — stale probe results are now discarded
- [x] Bug found by the first CI run (debug Rust build): FFI calls ran matrix-sdk futures on the caller's GCD thread (~512 KiB stack) and `send_attachment` / `edit_message` overflowed it (SIGBUS) — every `block_on` now polls on a 16 MiB scoped thread (`stack.rs`). Also fixed: headless mode's styleMask swap freed title-bar views (SIGSEGV on room open)

## Branding
- [x] App icon (SVG master at `branding/icon/parlotte-icon.svg`; full macOS set generated by `scripts/build-icon.sh`)
- [x] App name and bundle identifier finalized (`Parlotte` / `dev.nxthdr.Parlotte`)
- [x] Marketing screenshots for the App Store listing
- [x] App Store description, keywords, category (first-pass copy at `branding/app-store/copy.txt`)
- [x] Support + marketing + privacy-policy URLs hosted and live at `nxthdr.github.io/parlotte/` (Jekyll pages at `docs/`)

## Submission
- [x] Privacy manifest (`PrivacyInfo.xcprivacy`) declaring data collection and required-reason APIs
- [x] Privacy policy URL live (`nxthdr.github.io/parlotte/privacy/`)
- [x] Mac App Store distribution profile and code signing (automatic signing via `scripts/archive.sh`)
- [x] Notarization and hardened runtime (hardened runtime enabled; notarization handled server-side on App Store submission)
- [x] Sandbox entitlements audit (network client/server + user-selected files, see `Resources/Parlotte.entitlements`)
- [x] Apple-Silicon-only (`arm64`) stripped build via `scripts/build-apple.sh` (`archive.sh` forces `ARCHS=arm64`); archive + signed `.pkg` export validated end-to-end
- [x] Export compliance declared (`ITSAppUsesNonExemptEncryption = false`; exemption basis in `COMPLIANCE.md`)
- [x] First TestFlight build uploaded and verified by internal testers
- [x] Release builds pre-fill matrix.org's homeserver (`https://matrix-client.matrix.org`) instead of the dev `localhost:8008` (shipped in build 15)
- [x] App Review notes + demo-account setup drafted (`branding/app-store/copy.txt`); EU DSA declared as non-trader (free app)
- [ ] Report content (Apple guideline 1.2: UGC apps must let users report objectionable content, not just block users)
- [ ] App Store product page complete + submitted for review (demo Matrix account in App Review notes)
