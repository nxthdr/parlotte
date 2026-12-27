import AppKit
import Foundation

/// A Matrix account registered on the test homeserver for one scenario.
public struct E2EUser: Sendable {
    /// Logical name used in the scenario ("alice").
    public let name: String
    /// Unique server localpart ("alice_3f9a1c") so scenarios never collide.
    public let localpart: String
    public let userId: String
    public let password: String
}

/// Per-scenario context: registers isolated users, launches app instances,
/// and on failure saves each instance's screenshot, state and log.
///
///     try await E2EWorld.run("dm round trip") { w in
///         let alice = try await w.app(for: w.user("alice"))
///         ...
///     }
///
/// Every scenario gets fresh users (unique localparts) and fresh profiles, so
/// scenarios are independent and can run in parallel against one long-lived
/// Synapse. Instances are logged out and quit afterwards, pass or fail.
public final class E2EWorld: @unchecked Sendable {
    public static let homeserver = ProcessInfo.processInfo.environment["PARLOTTE_HOMESERVER"] ?? "http://localhost:8008"

    /// Where artifacts go: target/e2e/<scenario>/ at the repo root.
    static let artifactsRoot: URL = {
        if let dir = ProcessInfo.processInfo.environment["PARLOTTE_E2E_ARTIFACTS"] {
            return URL(fileURLWithPath: dir)
        }
        // Walk up from the runner (apple/Parlotte/.build/<triple>/debug/) to
        // the repo root, marked by the workspace Cargo.toml.
        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        while dir.path != "/" {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("Cargo.toml").path) {
                return dir.appendingPathComponent("target/e2e")
            }
            dir.deleteLastPathComponent()
        }
        return URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("parlotte-e2e")
    }()

    /// The app binary built next to the runner (`swift build --product Parlotte`).
    static let appBinary: URL = {
        if let path = ProcessInfo.processInfo.environment["PARLOTTE_APP_BIN"] {
            return URL(fileURLWithPath: path)
        }
        return URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
            .deletingLastPathComponent().appendingPathComponent("Parlotte")
    }()

    public let scenario: String
    let id: String
    let dir: URL
    private var apps: [E2EApp] = []
    private let lock = NSLock()

    init(scenario: String) throws {
        self.scenario = scenario
        self.id = String(UUID().uuidString.lowercased().prefix(6))
        let slug = scenario.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        dir = Self.artifactsRoot.appendingPathComponent(String(slug))
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    /// Run a scenario. Throws the scenario's error after capturing artifacts.
    public static func run(_ scenario: String, _ body: (E2EWorld) async throws -> Void) async throws {
        try await preflight()
        let world = try E2EWorld(scenario: scenario)
        do {
            try await body(world)
            await world.teardown()
            try? FileManager.default.removeItem(at: world.dir)
        } catch {
            for app in world.allApps { await app.captureArtifacts(into: world.dir) }
            await world.teardown()
            throw E2EError.setup("""
                \(error)
                artifacts (screenshots, state, logs): \(world.dir.path)
                """)
        }
    }

    private var allApps: [E2EApp] { lock.withLock { apps } }

    private func teardown() async {
        await withTaskGroup(of: Void.self) { group in
            for app in allApps { group.addTask { await app.shutdown() } }
        }
        let defaults = UserDefaults(suiteName: "Parlotte")
        for app in allApps {
            // Preferences that outlive a logout. They pile up in one file that
            // every launch reads.
            for key in defaults?.dictionaryRepresentation().keys ?? [:].keys where key.hasPrefix("parlotte.\(app.profile).") {
                defaults?.removeObject(forKey: key)
            }
            // Drop the per-profile SDK store + secrets; the run is over.
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            try? FileManager.default.removeItem(at: support.appendingPathComponent("Parlotte/\(app.profile)"))
        }
    }

    // MARK: - Users & apps

    /// Register a fresh account (`<name>_<scenario id>`).
    public func user(_ name: String, password: String = "e2e-password-123") async throws -> E2EUser {
        let localpart = "\(name)_\(id)"
        var req = URLRequest(url: URL(string: "\(Self.homeserver)/_matrix/client/v3/register")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "username": localpart, "password": password, "auth": ["type": "m.login.dummy"],
        ])
        let (data, response) = try await URLSession.shared.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        guard (response as? HTTPURLResponse)?.statusCode == 200, let userId = json["user_id"] as? String else {
            throw E2EError.setup("registering \(localpart) failed: \(String(data: data, encoding: .utf8) ?? "?")")
        }
        return E2EUser(name: name, localpart: localpart, userId: userId, password: password)
    }

    /// Launch a fresh headless instance for `user` and (by default) log it in.
    /// Use a different `device` to run a second session of the same account.
    public func app(for user: E2EUser, device: String = "1", login: Bool = true) async throws -> E2EApp {
        let profile = "e2e-\(user.localpart)-\(device)"
        let app = E2EApp(
            user: user, profile: profile, binary: Self.appBinary,
            logURL: dir.appendingPathComponent("\(profile).log")
        )
        lock.withLock { apps.append(app) }
        try await app.launch(fresh: true)
        if login { try await app.login() }
        return app
    }

    /// Write a small, valid PNG (generated with AppKit) into the scenario
    /// dir and return its path — for `send_file` / `set_avatar`.
    public func pngFile(named name: String = "image.png", size: Int = 16) throws -> String {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ) else { throw E2EError.setup("couldn't allocate bitmap") }
        for x in 0..<size { for y in 0..<size { rep.setColor(.systemPurple, atX: x, y: y) } }
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw E2EError.setup("couldn't encode PNG")
        }
        let url = dir.appendingPathComponent(name)
        try png.write(to: url)
        return url.path
    }

    // MARK: - Preflight

    private static let preflightResult = Task<String?, Never> {
        guard FileManager.default.isExecutableFile(atPath: appBinary.path) else {
            return "app binary not found at \(appBinary.path) — run `swift build --product Parlotte` (make e2e does this)"
        }
        guard let url = URL(string: "\(homeserver)/health"),
              let (_, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else {
            return "homeserver not reachable at \(homeserver) — run `make synapse`"
        }
        return nil
    }

    static func preflight() async throws {
        if let problem = await preflightResult.value { throw E2EError.setup(problem) }
    }
}
