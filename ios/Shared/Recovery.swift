import Foundation
import SwiftUI

// The recovery score the app and the widget show: GET <server>/v1/recovery, computed by the
// server from last night's heart rate variability, sleeping heart rate and sleep, and updated
// through the day (docs/recovery.md). The widget asks at each reload while the iPhone is
// unlocked (the token is readable only then), and keeps the last answer in its own
// container, not the shared Keychain group, so it still shows it offline or locked. A server
// without the endpoint answers 404: the widget then shows the sync status alone, and the app
// no recovery card. The app keeps its own copy of the answer the same way.

/// The body of GET /v1/recovery.
struct RecoverySummary: Codable, Equatable, Sendable {
    var tz: String
    var updated: String
    var method: String
    var zones: Zones
    /// Oldest first; the last one is today.
    var days: [Day]

    struct Zones: Codable, Equatable, Sendable {
        var green: Int
        var amber: Int
    }

    struct Day: Codable, Equatable, Sendable {
        var date: String
        var score: Int?
        var zone: RecoveryZone?
        var flags: [String]?
        var components: [String: Component]?
        var missing: [String]?
        /// Today only, oldest first: the score as updated through the day. `score` stays the morning's.
        var updates: [Update]?

        /// The score and zone now: the last update's, or the morning's.
        var currentScore: Int? { updates?.last?.score ?? score }
        var currentZone: RecoveryZone? { updates?.last.map(\.zone) ?? zone }

        init(date: String, score: Int?, zone: RecoveryZone?, flags: [String]? = nil,
             components: [String: Component]? = nil, missing: [String]? = nil, updates: [Update]? = nil) {
            self.date = date
            self.score = score
            self.zone = zone
            self.flags = flags
            self.components = components
            self.missing = missing
            self.updates = updates
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            date = try c.decode(String.self, forKey: .date)
            score = try c.decodeIfPresent(Int.self, forKey: .score)
            // A zone this version does not know is no zone, not a failure.
            zone = (try? c.decodeIfPresent(String.self, forKey: .zone)).flatMap { $0.flatMap(RecoveryZone.init(rawValue:)) }
            flags = try c.decodeIfPresent([String].self, forKey: .flags)
            components = try c.decodeIfPresent([String: Component].self, forKey: .components)
            missing = try c.decodeIfPresent([String].self, forKey: .missing)
            // An update this version cannot read leaves the morning's score.
            updates = try? c.decodeIfPresent([Update].self, forKey: .updates)
        }
    }

    struct Update: Codable, Equatable, Sendable {
        var at: String
        var score: Int
        var zone: RecoveryZone
        /// Added to the morning's score, or taken from it.
        var points: Int
    }

    struct Component: Codable, Equatable, Sendable {
        var value: Double
        var unit: String
        var baseline: Double?
        /// Standard deviations from the baseline; + is better for recovery.
        var z: Double
        /// What it adds to the score, or takes from it; servers before day updates do not say.
        var points: Int?
        var source: String?
    }

    /// The last day with a score: today's, or an earlier one when last night has none yet.
    var latest: Day? { days.last { $0.score != nil } }
    var today: Day? { days.last }
}

enum RecoveryZone: String, Codable, Sendable, CaseIterable {
    case green, amber, red

    var color: Color {
        switch self {
        case .green: .green
        case .amber: .orange
        case .red: .red
        }
    }

    /// The zone's colour for words: darker in light mode, where the system colours are too pale
    /// to read as text.
    var textColor: Color {
        let light: UIColor = switch self {
        case .green: UIColor(red: 0.10, green: 0.45, blue: 0.20, alpha: 1)
        case .amber: UIColor(red: 0.70, green: 0.29, blue: 0, alpha: 1)
        case .red: UIColor(red: 0.78, green: 0, blue: 0.08, alpha: 1)
        }
        let dark = UIColor(color)
        return Color(UIColor { $0.userInterfaceStyle == .dark ? dark : light })
    }

    /// Spoken and shown next to the score, so the zone does not rest on colour alone.
    var label: String {
        switch self {
        case .green: "Good"
        case .amber: "Fair"
        case .red: "Low"
        }
    }
}

/// One input of the score, as a short row: "HRV 58 ms", with how it compares.
struct RecoveryComponentRow: Equatable, Sendable {
    enum Trend: Equatable, Sendable { case better, usual, worse, muchWorse }

    var key: String
    var title: String
    var value: String
    /// Above or below the baseline, in the unit's own direction (a lower heart rate is "down").
    var arrow: String
    var trend: Trend
    /// The input and its value in words.
    var spoken: String
    /// How it compares, in the value's own direction: a raised heart rate is "higher".
    var comparison: String
    var accessibility: String { "\(spoken), \(comparison)" }

    static let order = ["hrv", "hr", "sleep"]

    /// Half a standard deviation is the smallest change worth showing; 1.5 is a lot.
    static func trend(_ z: Double) -> Trend {
        if z >= 0.5 { return .better }
        if z <= -1.5 { return .muchWorse }
        if z <= -0.5 { return .worse }
        return .usual
    }

    static func rows(_ day: RecoverySummary.Day?) -> [RecoveryComponentRow] {
        guard let components = day?.components else { return [] }
        return order.compactMap { key in components[key].map { make(key, $0) } }
    }

    static func make(_ key: String, _ c: RecoverySummary.Component) -> RecoveryComponentRow {
        let t = trend(c.z)
        // The value's direction against its baseline, whatever is good for recovery.
        let above = c.baseline.map { c.value > $0 } ?? (c.z > 0)
        let arrow = t == .usual ? "" : (above ? "arrow.up" : "arrow.down")
        let direction = above ? "higher" : "lower"
        let comparison = switch t {
        case .usual: "about usual"
        case .muchWorse: "much \(direction) than usual"
        case .better, .worse: "\(direction) than usual"
        }
        switch key {
        case "hrv":
            let v = "\(Int(c.value.rounded())) ms"
            return RecoveryComponentRow(key: key, title: "HRV", value: v, arrow: arrow, trend: t,
                                        spoken: "Heart rate variability \(Int(c.value.rounded())) milliseconds", comparison: comparison)
        case "hr":
            let title = c.source == "resting" ? "Resting HR" : "Sleeping HR"
            return RecoveryComponentRow(key: key, title: title, value: "\(Int(c.value.rounded())) bpm", arrow: arrow, trend: t,
                                        spoken: "\(c.source == "resting" ? "Resting" : "Sleeping") heart rate \(Int(c.value.rounded())) beats per minute",
                                        comparison: comparison)
        default:
            let minutes = Int((c.value * 60).rounded())
            let v = "\(minutes / 60)h\(String(format: "%02d", minutes % 60))"
            return RecoveryComponentRow(key: key, title: "Sleep", value: v, arrow: arrow, trend: t,
                                        spoken: "Sleep \(minutes / 60) hours \(minutes % 60) minutes",
                                        // Sleep is compared with 7 hours, not with other nights.
                                        comparison: t == .usual ? "about 7 hours" : above ? "over 7 hours" : "under 7 hours")
        }
    }
}

/// The sparkline's geometry, apart from drawing so it can be tested: one point per day with a
/// score, x spread evenly over the days, y on a fixed 0 to 100 scale (so a flat line means
/// steady, not "zoomed in"), and the segments between consecutive scored days.
struct Sparkline: Equatable {
    struct Point: Equatable {
        var x: Double
        var y: Double
        var zone: RecoveryZone?
    }

    var points: [Point?]
    /// Index pairs of consecutive days that both have a score.
    var segments: [(Int, Int)]

    static func == (a: Sparkline, b: Sparkline) -> Bool {
        a.points == b.points && a.segments.map { [$0.0, $0.1] } == b.segments.map { [$0.0, $0.1] }
    }

    /// `inset` keeps the end dots inside the frame.
    static func make(_ days: [RecoverySummary.Day], size: CGSize, inset: Double = 3) -> Sparkline {
        let n = days.count
        let w = max(0, size.width - 2 * inset), h = max(0, size.height - 2 * inset)
        let points: [Point?] = days.enumerated().map { i, d in
            guard let s = d.currentScore else { return nil }
            let x = inset + (n > 1 ? w * Double(i) / Double(n - 1) : w / 2)
            let y = inset + h * (1 - Double(min(100, max(0, s))) / 100)
            return Point(x: x, y: y, zone: d.currentZone)
        }
        var segments: [(Int, Int)] = []
        for i in 0..<max(0, n - 1) where points[i] != nil && points[i + 1] != nil {
            segments.append((i, i + 1))
        }
        return Sparkline(points: points, segments: segments)
    }

    /// The y of a score line, for the zone guides.
    static func y(_ score: Int, height: Double, inset: Double = 3) -> Double {
        inset + max(0, height - 2 * inset) * (1 - Double(score) / 100)
    }
}

/// What the app or the widget last heard about recovery from its server.
struct RecoveryCache: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        case ok
        /// The server answered 404: no recovery endpoint (an older version, or no query API).
        case unsupported
    }

    var server: String
    var state: State
    var summary: RecoverySummary?
    var fetched: Date

    /// Asked again after this; the server caches its answer for 5 minutes.
    static let refreshAfter: TimeInterval = 15 * 60
    /// A server without the endpoint is asked again after this (it may be updated).
    static let unsupportedRetry: TimeInterval = 6 * 60 * 60
    /// Older than this, the scores are not shown: they would be yesterday's as today's.
    static let showFor: TimeInterval = 36 * 60 * 60

    func isDue(now: Date) -> Bool {
        let age = now.timeIntervalSince(fetched)
        if age < 0 { return true }
        return age >= (state == .unsupported ? Self.unsupportedRetry : Self.refreshAfter)
    }

    /// The summary to show for this server now, if any.
    func shown(server: String?, now: Date) -> RecoverySummary? {
        guard state == .ok, server == self.server, now.timeIntervalSince(fetched) < Self.showFor else { return nil }
        return summary
    }

    // The app's or the widget's own UserDefaults: its container, protected until the first
    // unlock after a restart, and readable by nothing else.
    static let key = "recoveryCache"

    static func load(_ defaults: UserDefaults = .standard) -> RecoveryCache? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(RecoveryCache.self, from: $0) }
    }

    func save(_ defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    static func clear(_ defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }
}

/// GET <server>/v1/recovery with the device's token, no redirects, a short timeout.
enum RecoveryFetch {
    enum Outcome: Equatable {
        case ok(RecoverySummary)
        case unsupported
        /// Network error, a 401 (the status line says so), or an answer we cannot read: keep
        /// what we had.
        case failed(String)
    }

    static func url(_ server: String, days: Int = 5, timeZone: TimeZone = .current) -> URL? {
        guard var c = URLComponents(string: server.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = c.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = c.host, !host.isEmpty else { return nil }
        c.path = (c.path.hasSuffix("/") ? c.path : c.path + "/") + "v1/recovery"
        c.queryItems = [URLQueryItem(name: "days", value: String(days)), URLQueryItem(name: "tz", value: timeZone.identifier)]
        return c.url
    }

    static func get(_ server: String, token: String, session: URLSession = ServerProbe.session,
                    timeout: TimeInterval = 8, timeZone: TimeZone = .current) async -> Outcome {
        guard let url = url(server, timeZone: timeZone) else { return .failed("bad address") }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch code {
            case 200:
                guard let s = try? JSONDecoder().decode(RecoverySummary.self, from: data) else { return .failed("unreadable answer") }
                return .ok(s)
            case 404:
                return .unsupported
            default:
                return .failed("HTTP \(code)")
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Fetches when due and updates the cache; returns the cache as it now is.
    static func refreshIfDue(server: String, token: String?, now: Date = .now, defaults: UserDefaults = .standard,
                             session: URLSession = ServerProbe.session) async -> RecoveryCache? {
        var cache = RecoveryCache.load(defaults)
        if let c = cache, c.server != server {
            RecoveryCache.clear(defaults)
            cache = nil
        }
        if let cache, !cache.isDue(now: now) { return cache }
        guard let token, !token.isEmpty else { return cache }
        switch await get(server, token: token, session: session) {
        case .ok(let summary):
            let c = RecoveryCache(server: server, state: .ok, summary: summary, fetched: now)
            c.save(defaults)
            return c
        case .unsupported:
            let c = RecoveryCache(server: server, state: .unsupported, summary: nil, fetched: now)
            c.save(defaults)
            return c
        case .failed:
            return cache
        }
    }
}

extension RecoverySummary {
    /// Made-up days for the widget gallery and previews.
    static let example: RecoverySummary = {
        func day(_ date: String, _ score: Int?, _ hrv: Double, _ hr: Double, _ sleep: Double) -> Day {
            Day(date: date, score: score, zone: score.map { $0 >= 40 ? .green : $0 >= 20 ? .amber : .red },
                components: ["hrv": Component(value: hrv, unit: "ms", baseline: 52, z: (log(hrv) - log(52)) / 0.18),
                             "hr": Component(value: hr, unit: "bpm", baseline: 49.5, z: (49.5 - hr) / 1.6, source: "sleep"),
                             "sleep": Component(value: sleep, unit: "h", baseline: 7, z: min(1, sleep - 7))])
        }
        return RecoverySummary(tz: "America/Toronto", updated: "2026-12-21T07:42:10-05:00",
                               method: "v1: 0.4 HRV + 0.4 sleeping HR + 0.2 sleep vs 60-day baselines",
                               zones: Zones(green: 40, amber: 20),
                               days: [day("2026-12-17", 52, 53, 49, 7.2), day("2026-12-18", 44, 49, 50, 6.9),
                                      day("2026-12-19", 27, 42, 52, 6.1), day("2026-12-20", 48, 51, 49, 7.4),
                                      day("2026-12-21", 63, 58, 48, 7.6)])
    }()
}
