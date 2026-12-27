# Parlotte Roadmap (macOS app)

What's shipped and what's next, at feature level. Implementation details live
in the code, CLAUDE.md and git history.

## Core
- [x] Login / logout with session persistence
- [x] Reopening the window keeps the running session instead of connecting again
- [x] Background sync
- [x] Multiple profiles (separate accounts side by side)
- [ ] Sliding sync (`SyncService` + `RoomListService`) for near-instant startup at scale

## Rooms
- [x] Room list sorted by recent activity, split into direct messages and rooms
- [x] Create rooms and direct messages; private rooms encrypted by default
- [x] Public room directory (explore and join)
- [x] Invite (with user search), accept invites, leave
- [x] Member list and room settings (name, topic)
- [x] Moderation: roles, kick, ban
- [ ] Member sort and filter
- [ ] Room aliases
- [ ] Room upgrades (follow tombstones)

## Spaces
- [ ] Browse and join spaces, hierarchy in the sidebar
- [ ] Create spaces, add rooms, space settings and permissions

## Messaging
- [x] Send and receive messages, history on scroll
- [x] Rooms open on the last message; the reading position holds while history loads
- [x] No scroll bar in the message list: it shrank with every page of history loaded
- [x] Rooms fill the window with history on opening
- [x] Button to jump back to the latest message
- [x] No dropped frames while scrolling: history loads ahead, while the list is still
- [x] Long messages are only built near the visible part of the list, so a page of them no longer freezes the scroll (~400 ms before)
- [ ] No dropped frames when scrolling up very fast without ever pausing (up to ~110 ms per page today)
- [x] Edit, delete, reply, reactions, typing indicators
- [x] Rich text rendering (sanitised HTML, native renderer)
- [x] Images and files (send, display, download)
- [ ] Voice messages
- [ ] Threads
- [ ] Pinned messages
- [ ] Message search
- [ ] URL previews (opt-in)
- [ ] Reaction and read-receipt viewers
- [ ] Custom emoji and stickers
- [ ] Composer autocomplete and slash commands
- [ ] Jump to date / message

## Calls
- [ ] Voice and video calls (Element Call / MatrixRTC)

## Notifications
- [x] Unread badges and read receipts
- [x] Local notifications for rooms you're not looking at
- [ ] Per-room notification mode (all / mentions / muted)
- [ ] Keyword and mention rules
- [ ] Remote push (with the iOS port)

## Security and safety
- [x] Password, SSO and OIDC login
- [x] OIDC sessions survive a token refresh at launch
- [x] End-to-end encryption
- [x] Self-verification via emoji (SAS)
- [x] Key backup and recovery
- [x] Ignore / block users
- [x] Report messages to the homeserver's administrators
- [x] Hardening: tokens in the Keychain, sanitised message HTML, loopback-only SSO callback, authenticated debug IPC
- [ ] Nudge to set up recovery
- [ ] QR verification, verifying other users, device trust badges
- [ ] Device management (list, rename, sign out other sessions)

## UX
- [x] Profile (display name, avatar)
- [x] Light and dark mode, design system
- [x] Redesigned room list, header, composer and message grouping
- [ ] Presence indicators
- [ ] Quick switcher (Cmd+K)

## Testing and CI
- [x] Rust unit tests (input validation, error mapping) and integration tests against Synapse
- [x] Swift state-management tests
- [x] Scriptable app: debug IPC, `scripts/pctl`, headless mode, in-process screenshots
- [x] End-to-end scenario suite (`make e2e`): real headless app instances against Synapse
- [x] CI on every push: Rust, integration, Swift and e2e, with failure artifacts

## Release
- [x] App icon, name, screenshots, listing copy, support and privacy pages
- [x] Privacy manifest, sandbox, signing, export compliance
- [x] Apple-Silicon-only stripped build
- [x] TestFlight builds (latest: 16)
- [x] App Review notes and demo-account setup (`branding/app-store/copy.txt`)
- [x] Demo account seeded (matrix.org)
- [ ] Submitted for App Store review
