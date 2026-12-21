import Foundation

// What the widget shows, shared by the app (which writes it) and the widget extension (which
// reads it and checks the server). Both targets compile this file. Kept in the App Group's
// UserDefaults: times, counts and the server's address, never Health data or the token.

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

/// The App Group's UserDefaults; nil when the group is missing (a build without it).
enum WidgetStore {
    static let snapshotKey = "widgetSnapshot"
    static let probeKey = "widgetProbe"
    /// The kind of the status widget, for WidgetCenter.
    static let kind = "HealthRelayStatus"

    /// Info.plist's HKRAppGroup (group.<bundle id of the app>), the same in app and widget.
    static var groupID: String? { Bundle.main.object(forInfoDictionaryKey: "HKRAppGroup") as? String }

    static var defaults: UserDefaults? { groupID.flatMap { UserDefaults(suiteName: $0) } }

    static func load<T: Decodable>(_ type: T.Type, _ key: String, _ defaults: UserDefaults? = Self.defaults) -> T? {
        guard let data = defaults?.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func save<T: Encodable>(_ value: T?, _ key: String, _ defaults: UserDefaults? = Self.defaults) {
        guard let defaults else { return }
        if let value, let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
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

    static func make(_ snapshot: WidgetSnapshot?, probe: WidgetProbe?, now: Date = .now) -> WidgetStatus {
        guard let s = snapshot, s.server != nil, s.problem != .notConfigured else {
            return WidgetStatus(level: .idle, title: "Not set up", detail: "Open Health Relay to connect a server",
                                lastSuccess: nil, symbol: "link")
        }
        let last = s.lastSuccess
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
