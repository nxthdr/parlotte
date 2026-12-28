# Parlotte Roadmap (macOS app)

What's shipped and what's next, at feature level. Implementation details live
in the code, CLAUDE.md and git history.

## Core
- [x] Login / logout with session persistence
- [x] Background sync
- [x] Multiple profiles (separate accounts side by side)
- [ ] Sliding sync for near-instant startup at scale

## Rooms
- [x] Room list sorted by recent activity, split into direct messages and rooms
- [x] Create rooms and direct messages; private rooms encrypted by default
- [x] Public room directory (explore, search and join)
- [x] Invite (with user search), accept invites, leave
- [x] Member list and room settings (name, topic)
- [x] Moderation: roles, kick, ban
- [x] Member sort and filter
- [ ] Room aliases
- [ ] Room upgrades (follow tombstones)

## Spaces
- [ ] Browse and join spaces, hierarchy in the sidebar
- [ ] Create spaces, add rooms, space settings and permissions

## Messaging
- [x] Send and receive messages
- [x] Smooth scrolling through message history
- [x] Edit, delete, reply, reactions, typing indicators
- [x] Rich text rendering
- [x] Images and files (send, display, download)
- [x] Voice messages
- [x] Threads
- [x] Pinned messages
- [x] Message search
- [x] URL previews (opt-in)
- [x] Reaction and read-receipt viewers
- [x] Custom emoji and stickers
- [x] Mention people with @ suggestions
- [x] Emoji autocomplete and slash commands
- [x] Jump to date / message

## Calls
- [ ] Voice and video calls (Element Call / MatrixRTC)

## Notifications
- [x] Unread badges and read receipts
- [x] Local notifications for rooms you're not looking at
- [x] Per-room notification mode (all / mentions / muted)
- [ ] Keyword and mention rules
- [ ] Remote push (with the iOS port)

## Security and safety
- [x] Password, SSO and OIDC login
- [x] End-to-end encryption
- [x] Self-verification via emoji (SAS)
- [x] Key backup and recovery
- [x] Ignore / block users
- [x] Report messages to the homeserver's administrators
- [x] Security hardening (credential storage, message rendering, login)
- [x] Nudge to set up recovery
- [ ] QR verification, verifying other users, device trust badges
- [x] Device management (list, rename, sign out other sessions)

## UX
- [x] Profile (display name, avatar)
- [x] Light and dark mode, design system
- [x] Redesigned room list, header, composer and message grouping
- [ ] Presence indicators
- [x] Quick switcher (Cmd+K)

## Testing and CI
- [x] Unit, integration and end-to-end tests
- [x] Scriptable app for automated testing
- [x] CI on every push

## Release
- [x] App Store listing and compliance
- [x] TestFlight builds
- [x] App Review preparation
- [ ] Submitted for App Store review
