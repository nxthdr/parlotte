// End-to-end scenario runner: real app instances against a real homeserver.
// Run via `make e2e` (starts Synapse and builds the app first). Swift Testing
// arguments pass through, e.g. `swift run E2ERunner --filter Messaging`.
import Testing

await Testing.__swiftPMEntryPoint() as Never
