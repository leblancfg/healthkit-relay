import Foundation
import Security

// What the widget shows, shared by the app (which writes it) and the widget extension (which
// reads it, checks the server and syncs a little, WidgetSync). Both targets compile this file.
// Kept in a Keychain group the two share (WidgetStore): times, counts and the server's
// address, never Health data. The same group holds the sync positions (AnchorStore) and a
// copy of the server token the widget uploads with (ServerSettings.shareWithWidget), readable
// only while the iPhone is unlocked.

/// The app's side: written after each sync and whenever the server's state changes
/// (WidgetBridge, app only).
struct WidgetSnapshot: Codable, Equatable, Sendable {
    enum Problem: String, Codable, Sendable {
        /// Not set up, or disconnected.
        case notConfigured
        /// The server no longer accepts this iPhone's token.
        case revoked
        /// Health asks again: the app must be opened.
        case needsHealthAccess
        /// The last sync could not send (network, server error).
        case uploadFailed
        /// The last sync stopped for another reason (Health refused, server too old...).
        case failed
    }

    /// The server's address, without the token (for display and the widget's reachability
    /// check, which needs no token).
    var server: String?
    var lastSuccess: Date?
    var lastUploaded = 0
    var problem: Problem?
    /// A sync is waiting for the iPhone to be unlocked.
    var waitingForUnlock = false
    /// Whether the app last reached the server, and when it checked.
    var reachable: Bool?
    var reachableChecked: Date?
    var written = Date.distantPast

    /// Whether the widget should be asked to reload for this change. Each reload from a
    /// background app counts against the widget's daily budget (40 to 70), so only changes the
    /// widget shows: a new state, or a new upload time once the shown one is 15 minutes old
    /// (the widget counts the minutes itself).
    static func needsReload(from old: WidgetSnapshot?, to new: WidgetSnapshot) -> Bool {
        guard let old else { return true }
        if old.server != new.server || old.problem != new.problem || old.reachable != new.reachable
            || old.waitingForUnlock != new.waitingForUnlock { return true }
        switch (old.lastSuccess, new.lastSuccess) {
        case (nil, nil): return false
        case (nil, _?), (_?, nil): return true
        case let (o?, n?): return n.timeIntervalSince(o) >= 15 * 60
        }
    }
}

/// The widget's side: its own look at the server, at each timeline reload.
struct WidgetProbe: Codable, Equatable, Sendable {
    var server: String
    var reachable: Bool
    var checked: Date
}

/// The widget's own last sync (WidgetSync), written by the extension.
struct WidgetRun: Codable, Equatable, Sendable {
    var server: String
    var at: Date
    var uploaded: Int
    /// "ok" (every type the widget syncs is current), "partial" (out of time; the next
    /// reload goes on), "locked", "upload failed"... (WidgetSync.Result.outcome).
    var outcome: String
    /// When a run last left every type it syncs current: shown as the last upload when newer
    /// than the app's.
    var current: Date?
}

/// Where the app and the widget keep what the widget shows: a Keychain access group the two
/// share (`<team>.<app bundle id>.shared`), readable after the first unlock since a restart, so
/// a Lock Screen widget reads it while the phone is locked. (An App Group would need to be
/// registered in the developer portal; a Keychain group within the team needs nothing.) The
/// app's own items, the server token among them, stay in the app's default group, which the
/// widget cannot read.
protocol WidgetBackend {
    func data(_ key: String) -> Data?
    func set(_ data: Data?, _ key: String)
}

/// Generic password items in the shared group, one per key.
struct SharedKeychain: WidgetBackend, Sendable {
    let group: String
    static let service = "health-relay-widget"

    private func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service,
         kSecAttrAccount as String: key, kSecAttrAccessGroup as String: group]
    }

    func data(_ key: String) -> Data? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    /// errSecSuccess, errSecItemNotFound, or errSecInteractionNotAllowed while the iPhone is
    /// locked (for an item readable only when unlocked).
    func status(_ key: String) -> OSStatus {
        var q = query(key)
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(q as CFDictionary, nil)
    }

    func set(_ data: Data?, _ key: String) {
        set(data, key, accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
    }

    /// What the widget shows is readable after the first unlock (a Lock Screen widget shows it
    /// while locked); the token only when unlocked (ServerSettings.shareWithWidget).
    func set(_ data: Data?, _ key: String, accessible: CFString) {
        guard let data else {
            SecItemDelete(query(key) as CFDictionary)
            return
        }
        let update: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: accessible]
        if SecItemUpdate(query(key) as CFDictionary, update as CFDictionary) == errSecItemNotFound {
            SecItemAdd(query(key).merging(update) { $1 } as CFDictionary, nil)
        }
    }
}

/// Tests keep the store in a UserDefaults suite.
extension UserDefaults: WidgetBackend {
    func set(_ data: Data?, _ key: String) {
        if let data { set(data, forKey: key) } else { removeObject(forKey: key) }
    }

    func data(_ key: String) -> Data? { data(forKey: key) }
}

enum WidgetStore {
    static let snapshotKey = "widgetSnapshot"
    static let probeKey = "widgetProbe"
    static let runKey = "widgetRun"
    /// The kind of the status widget, for WidgetCenter.
    static let kind = "HealthRelayStatus"

    /// Info.plist's HKRKeychainGroup (`$(AppIdentifierPrefix)<app bundle id>.shared`), the same
    /// in app and widget, as in their keychain-access-groups entitlements.
    static var group: String? {
        (Bundle.main.object(forInfoDictionaryKey: "HKRKeychainGroup") as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    static var shared: WidgetBackend? { sharedKeychain }
    static var sharedKeychain: SharedKeychain? { group.map(SharedKeychain.init(group:)) }

    static func load<T: Decodable>(_ type: T.Type, _ key: String, _ backend: WidgetBackend? = Self.shared) -> T? {
        guard let data = backend?.data(key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func save<T: Encodable>(_ value: T?, _ key: String, _ backend: WidgetBackend? = Self.shared) {
        guard let backend else { return }
        backend.set(value.flatMap { try? JSONEncoder().encode($0) }, key)
    }
}

/// What the widget shows, from the app's snapshot and its own probe.
struct WidgetStatus: Equatable, Sendable {
    enum Level: String, Sendable {
        case ok, warning, error, idle
    }

    var level: Level
    /// A few words: "Uploaded", "Server unreachable".
    var title: String
    /// One short line under it.
    var detail: String
    /// The last upload, shown as a live relative time ("12 min ago") without reloads.
    var lastSuccess: Date?
    var symbol: String

    /// The title for the Lock Screen's small spaces.
    var shortTitle: String {
        switch title {
        case "Server unreachable": "Unreachable"
        case "Allow Health access": "Health access"
        case "No recent upload": "No upload"
        case "Last sync failed": "Sync failed"
        case "Not synced yet": "Not synced"
        default: title
        }
    }

    /// No upload for this long is worth a look: the phone sleeps locked overnight (Health
    /// cannot be read then), so a few quiet hours are normal.
    static let staleAfter: TimeInterval = 12 * 60 * 60
    /// A server check older than this no longer says anything.
    static let probeValidFor: TimeInterval = 2 * 60 * 60

    /// The newest word on reachability: the app's (status call, sync) or the widget's probe,
    /// whichever is more recent and still fresh.
    static func reachable(_ s: WidgetSnapshot, _ probe: WidgetProbe?, now: Date) -> Bool? {
        var best: (Date, Bool)?
        if let r = s.reachable, let at = s.reachableChecked { best = (at, r) }
        if let p = probe, p.server == s.server, best.map({ p.checked > $0.0 }) ?? true { best = (p.checked, p.reachable) }
        guard let (at, r) = best, now.timeIntervalSince(at) < probeValidFor else { return nil }
        return r
    }

    /// The last time everything was current: the app's last sync, or the widget's own when it
    /// is newer (same server, every type it syncs current).
    static func lastSuccess(_ s: WidgetSnapshot, _ run: WidgetRun?) -> Date? {
        guard let run, run.server == s.server, let current = run.current else { return s.lastSuccess }
        return max(current, s.lastSuccess ?? current)
    }

    static func make(_ snapshot: WidgetSnapshot?, probe: WidgetProbe?, run: WidgetRun? = nil, now: Date = .now) -> WidgetStatus {
        guard let s = snapshot, s.server != nil, s.problem != .notConfigured else {
            return WidgetStatus(level: .idle, title: "Not set up", detail: "Open Health Relay to connect a server",
                                lastSuccess: nil, symbol: "link")
        }
        let last = lastSuccess(s, run)
        if s.problem == .revoked {
            return WidgetStatus(level: .error, title: "Disconnected", detail: "The server no longer accepts this iPhone",
                                lastSuccess: last, symbol: "link.badge.plus")
        }
        if reachable(s, probe, now: now) == false {
            return WidgetStatus(level: .error, title: "Server unreachable", detail: "Check Wi-Fi or VPN (Tailscale)",
                                lastSuccess: last, symbol: "wifi.exclamationmark")
        }
        if s.problem == .needsHealthAccess {
            return WidgetStatus(level: .warning, title: "Allow Health access", detail: "Open Health Relay",
                                lastSuccess: last, symbol: "heart.fill")
        }
        guard let last else {
            return WidgetStatus(level: .warning, title: "Not synced yet", detail: "Open Health Relay to sync",
                                lastSuccess: nil, symbol: "arrow.triangle.2.circlepath")
        }
        if s.problem == .uploadFailed || s.problem == .failed {
            return WidgetStatus(level: .warning, title: "Last sync failed", detail: "Tap Sync or open the app",
                                lastSuccess: last, symbol: "exclamationmark.triangle.fill")
        }
        if now.timeIntervalSince(last) > staleAfter {
            return WidgetStatus(level: .warning, title: "No recent upload",
                                detail: s.waitingForUnlock ? "Waiting for unlock" : "Tap Sync or open the app",
                                lastSuccess: last, symbol: "clock.badge.exclamationmark")
        }
        return WidgetStatus(level: .ok, title: "Uploaded", detail: s.waitingForUnlock ? "Next sync after unlock" : "Syncing in the background",
                            lastSuccess: last, symbol: "checkmark.circle.fill")
    }
}

/// The widget's server check: GET <server>/v1/server, no token, no redirect. Any HTTP answer
/// means the server is reachable (an older server answers 404); a network error means not.
/// Tells a VPN that went off (a tailnet name no longer resolves) apart from a quiet phone.
enum ServerProbe {
    static func url(_ server: String) -> URL? {
        guard var c = URLComponents(string: server.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = c.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = c.host, !host.isEmpty else { return nil }
        c.path = (c.path.hasSuffix("/") ? c.path : c.path + "/") + "v1/server"
        c.query = nil
        return c.url
    }

    static func check(_ server: String, session: URLSession = ServerProbe.session, timeout: TimeInterval = 8) async -> Bool? {
        guard let url = url(server) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (_, response) = try await session.data(for: request)
            return response is HTTPURLResponse
        } catch is CancellationError {
            return nil
        } catch let error as URLError where error.code == .cancelled {
            return nil
        } catch {
            return false
        }
    }

    /// No cache, no cookies, no redirects: only the address the app was set up with.
    static let session = makeSession()

    static func makeSession(_ config: URLSessionConfiguration = .ephemeral) -> URLSession {
        config.waitsForConnectivity = false
        config.timeoutIntervalForResource = 10
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
