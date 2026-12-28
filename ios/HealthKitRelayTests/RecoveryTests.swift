import SwiftUI
import WidgetKit
import XCTest
@testable import HealthKitRelay

/// GET /v1/recovery in process: answers `status` with `body` for every request, records them.
final class RecoveryStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var fail = false
    nonisolated(unsafe) static var requests: [URLRequest] = []
    static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let (status, body, fail) = Self.lock.withLock {
            Self.requests.append(request)
            return (Self.status, Self.body, Self.fail)
        }
        if fail {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class RecoveryTests: XCTestCase {
    private let server = "https://health.example.ts.net"
    private let now = Date(timeIntervalSince1970: 1_797_800_000)

    /// What the server sends (server/recovery_test.go's shape): a day without a score, a
    /// flagged one, components with and without a source.
    private let json = """
    {"tz":"America/Toronto","updated":"2026-02-05T10:00:00-05:00","method":"v1: test","zones":{"green":40,"amber":20},
     "days":[
      {"date":"2026-02-01","score":55,"zone":"green","components":{"hrv":{"value":51.2,"unit":"ms","baseline":50.1,"z":0.12},
        "hr":{"value":49.8,"unit":"bpm","baseline":50.2,"z":0.25,"source":"sleep"},"sleep":{"value":7.5,"unit":"h","baseline":7,"z":0.5}}},
      {"date":"2026-02-02","score":38,"zone":"amber","components":{"hr":{"value":56,"unit":"bpm","baseline":55,"z":-0.6,"source":"resting"},
        "sleep":{"value":6.25,"unit":"h","baseline":7,"z":-0.75}},"missing":["hrv"]},
      {"date":"2026-02-03","score":null,"components":{},"missing":["hrv","hr","sleep"]},
      {"date":"2026-02-04","score":66,"zone":"amber","flags":["temperature"],"components":{}},
      {"date":"2026-02-05","score":0,"zone":"red","components":{"hrv":{"value":25,"unit":"ms","baseline":50,"z":-3},
        "hr":{"value":60,"unit":"bpm","baseline":50,"z":-3,"source":"sleep"},"sleep":{"value":4.5,"unit":"h","baseline":7,"z":-2.5}}}
     ]}
    """

    private func summary() throws -> RecoverySummary {
        try JSONDecoder().decode(RecoverySummary.self, from: Data(json.utf8))
    }

    // MARK: Decoding and zones

    func testDecodes() throws {
        let s = try summary()
        XCTAssertEqual(s.days.count, 5)
        XCTAssertEqual(s.zones, .init(green: 40, amber: 20))
        XCTAssertNil(s.days[2].score)
        XCTAssertNil(s.days[2].zone)
        XCTAssertEqual(s.days[2].missing, ["hrv", "hr", "sleep"])
        XCTAssertEqual(s.days[3].flags, ["temperature"])
        XCTAssertEqual(s.days[1].components?["hr"]?.source, "resting")
        XCTAssertEqual(s.today?.date, "2026-02-05")
        XCTAssertEqual(s.latest?.score, 0)
    }

    func testLatestSkipsAnUnscoredToday() throws {
        var s = try summary()
        s.days[4].score = nil
        s.days[4].zone = nil
        XCTAssertEqual(s.latest?.date, "2026-02-04", "before last night is in, the widget shows the day before")
    }

    func testUnknownZoneIsNoZone() throws {
        let day = try JSONDecoder().decode(RecoverySummary.Day.self,
                                           from: Data(#"{"date":"2026-02-01","score":50,"zone":"purple","components":{}}"#.utf8))
        XCTAssertEqual(day.score, 50)
        XCTAssertNil(day.zone)
    }

    func testZoneColoursAndWords() {
        XCTAssertEqual(RecoveryZone.green.color, .green)
        XCTAssertEqual(RecoveryZone.amber.color, .orange)
        XCTAssertEqual(RecoveryZone.red.color, .red)
        XCTAssertEqual(RecoveryZone.allCases.map(\.label), ["Good", "Fair", "Low"])
    }

    // MARK: Component rows

    func testComponentRows() throws {
        let s = try summary()
        let good = RecoveryComponentRow.rows(s.days[0])
        XCTAssertEqual(good.map(\.title), ["HRV", "Sleeping HR", "Sleep"])
        XCTAssertEqual(good.map(\.value), ["51 ms", "50 bpm", "7h30"])
        XCTAssertEqual(good.map(\.trend), [.usual, .usual, .better])
        XCTAssertEqual(good[2].arrow, "arrow.up")
        XCTAssertEqual(good[0].arrow, "", "within half a standard deviation: no arrow")

        let resting = RecoveryComponentRow.rows(s.days[1])
        XCTAssertEqual(resting.map(\.title), ["Resting HR", "Sleep"], "no HRV that night")
        XCTAssertEqual(resting[0].trend, .worse)
        XCTAssertEqual(resting[0].arrow, "arrow.up", "a higher heart rate points up, and is worse")
        XCTAssertEqual(resting[1].value, "6h15")

        let bad = RecoveryComponentRow.rows(s.days[4])
        XCTAssertEqual(bad.map(\.trend), [.muchWorse, .muchWorse, .muchWorse])
        XCTAssertEqual(bad.map(\.arrow), ["arrow.down", "arrow.up", "arrow.down"])
        XCTAssertTrue(bad[1].accessibility.hasSuffix("60 beats per minute, much higher than usual"), "a raised heart rate is higher, not below")
        XCTAssertTrue(bad[2].accessibility.hasSuffix("under 7 hours"))
        XCTAssertTrue(RecoveryComponentRow.rows(s.days[2]).isEmpty)
    }

    func testTrendBoundaries() {
        XCTAssertEqual(RecoveryComponentRow.trend(0.5), .better)
        XCTAssertEqual(RecoveryComponentRow.trend(0.49), .usual)
        XCTAssertEqual(RecoveryComponentRow.trend(-0.49), .usual)
        XCTAssertEqual(RecoveryComponentRow.trend(-0.5), .worse)
        XCTAssertEqual(RecoveryComponentRow.trend(-1.5), .muchWorse)
    }

    // MARK: Sparkline

    func testSparklineGeometry() throws {
        let s = try summary()
        let line = Sparkline.make(s.days, size: CGSize(width: 108, height: 58), inset: 4)
        XCTAssertEqual(line.points.count, 5)
        XCTAssertNil(line.points[2], "no score, no point")
        XCTAssertEqual(line.points[0]?.x ?? 0, 4, accuracy: 0.001)
        XCTAssertEqual(line.points[4]?.x ?? 0, 104, accuracy: 0.001)
        XCTAssertEqual(line.points[4]?.y ?? 0, 54, accuracy: 0.001, "0 is at the bottom")
        XCTAssertEqual(line.points[0]?.y ?? 0, 4 + 50 * 0.45, accuracy: 0.001)
        XCTAssertEqual(line.points[3]?.zone, .amber)
        XCTAssertEqual(line.segments.map { [$0.0, $0.1] }, [[0, 1], [3, 4]], "a gap around the missing day")
        XCTAssertEqual(Sparkline.y(100, height: 58, inset: 4), 4, accuracy: 0.001)
        XCTAssertEqual(Sparkline.y(40, height: 58, inset: 4), 4 + 50 * 0.6, accuracy: 0.001)
        let one = Sparkline.make([s.days[0]], size: CGSize(width: 100, height: 50), inset: 0)
        XCTAssertEqual(one.points[0]?.x ?? 0, 50, accuracy: 0.001)
        XCTAssertTrue(one.segments.isEmpty)
    }

    // MARK: Fetching and the cache

    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryStub.self]
        return ServerProbe.makeSession(config)
    }

    private func stub(_ status: Int, _ body: String = "", fail: Bool = false) {
        RecoveryStub.lock.withLock {
            RecoveryStub.status = status
            RecoveryStub.body = Data(body.utf8)
            RecoveryStub.fail = fail
            RecoveryStub.requests = []
        }
    }

    private func defaults() -> UserDefaults {
        let name = "recovery-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        addTeardownBlock { d.removePersistentDomain(forName: name) }
        return d
    }

    func testURL() {
        let tz = TimeZone(identifier: "America/Toronto")!
        XCTAssertEqual(RecoveryFetch.url("https://h.example/relay/", timeZone: tz)?.absoluteString,
                       "https://h.example/relay/v1/recovery?days=5&tz=America/Toronto")
        XCTAssertEqual(RecoveryFetch.url("http://192.168.1.10:8080", days: 7, timeZone: tz)?.absoluteString,
                       "http://192.168.1.10:8080/v1/recovery?days=7&tz=America/Toronto")
        XCTAssertNil(RecoveryFetch.url("health.example"))
    }

    func testFetchOutcomes() async throws {
        stub(200, json)
        let ok = await RecoveryFetch.get(server, token: "tok", session: session())
        XCTAssertEqual(ok, .ok(try summary()))
        let request = try XCTUnwrap(RecoveryStub.lock.withLock { RecoveryStub.requests.first })
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertEqual(request.httpMethod, "GET")

        stub(404, #"{"error":"not found"}"#)
        let old = await RecoveryFetch.get(server, token: "tok", session: session())
        XCTAssertEqual(old, .unsupported)
        stub(401, #"{"error":"unauthorized"}"#)
        let refused = await RecoveryFetch.get(server, token: "tok", session: session())
        XCTAssertEqual(refused, .failed("HTTP 401"))
        stub(200, "{not json")
        let garbled = await RecoveryFetch.get(server, token: "tok", session: session())
        XCTAssertEqual(garbled, .failed("unreadable answer"))
        stub(0, fail: true)
        if case .failed = await RecoveryFetch.get(server, token: "tok", session: session()) {} else { XCTFail("offline") }
    }

    func testCacheRefreshAndFallback() async throws {
        let d = defaults()
        stub(200, json)
        let first = await RecoveryFetch.refreshIfDue(server: server, token: "tok", now: now, defaults: d, session: session())
        XCTAssertEqual(first?.state, .ok)
        XCTAssertEqual(RecoveryCache.load(d), first)

        // Within 15 minutes: no request.
        stub(500)
        let soon = await RecoveryFetch.refreshIfDue(server: server, token: "tok", now: now.addingTimeInterval(600), defaults: d, session: session())
        XCTAssertEqual(soon, first)
        XCTAssertTrue(RecoveryStub.lock.withLock { RecoveryStub.requests.isEmpty })

        // Later, the server fails: the last answer stays.
        let later = await RecoveryFetch.refreshIfDue(server: server, token: "tok", now: now.addingTimeInterval(1200), defaults: d, session: session())
        XCTAssertEqual(later, first)
        XCTAssertEqual(RecoveryStub.lock.withLock { RecoveryStub.requests.count }, 1)

        // Locked (no token): the last answer, no request.
        stub(200, json)
        let locked = await RecoveryFetch.refreshIfDue(server: server, token: nil, now: now.addingTimeInterval(1800), defaults: d, session: session())
        XCTAssertEqual(locked, first)
        XCTAssertTrue(RecoveryStub.lock.withLock { RecoveryStub.requests.isEmpty })

        // Shown for 36 hours, for its own server only.
        XCTAssertNotNil(first?.shown(server: server, now: now.addingTimeInterval(35 * 3600)))
        XCTAssertNil(first?.shown(server: server, now: now.addingTimeInterval(37 * 3600)))
        XCTAssertNil(first?.shown(server: "https://other.example", now: now))

        // Another server: the old answer goes.
        stub(0, fail: true)
        let other = await RecoveryFetch.refreshIfDue(server: "https://other.example", token: "tok", now: now, defaults: d, session: session())
        XCTAssertNil(other)
        XCTAssertNil(RecoveryCache.load(d))
    }

    func testOlderServerIsAskedRarely() async {
        let d = defaults()
        stub(404)
        let c = await RecoveryFetch.refreshIfDue(server: server, token: "tok", now: now, defaults: d, session: session())
        XCTAssertEqual(c?.state, .unsupported)
        XCTAssertNil(c?.shown(server: server, now: now))
        XCTAssertFalse(c!.isDue(now: now.addingTimeInterval(5 * 3600)))
        XCTAssertTrue(c!.isDue(now: now.addingTimeInterval(6 * 3600)))
    }

    // MARK: The score through the day, and the app's card

    private func component(_ value: Double, _ unit: String, _ z: Double, _ points: Int?, source: String? = nil) -> RecoverySummary.Component {
        RecoverySummary.Component(value: value, unit: unit, baseline: nil, z: z, points: points, source: source)
    }

    /// Feb 5, 2026: 63 in the morning, and with `points` an update at 16:00.
    private func scored(_ points: Int? = nil, zone: RecoveryZone = .green, flags: [String]? = nil) throws -> RecoverySummary {
        var s = try summary()
        s.days[4] = RecoverySummary.Day(
            date: "2026-02-05", score: 63, zone: .green, flags: flags,
            components: ["hrv": component(58, "ms", 0.8, 9), "hr": component(48, "bpm", 0.6, 6, source: "sleep"),
                         "sleep": component(6.62, "h", -0.38, -2)],
            updates: points.map { [.init(at: "2026-02-05T12:00:00-05:00", score: 61, zone: .green, points: -2),
                                   .init(at: "2026-02-05T16:00:00-05:00", score: 63 + $0, zone: zone, points: $0)] })
        return s
    }

    /// 17:00 in Toronto on Feb 5, 2026.
    private let evening = Date(timeIntervalSince1970: 1_770_328_800)

    func testUpdatesDecodeAndLead() throws {
        let body = """
        {"date":"2026-02-05","score":63,"zone":"green","components":{"hrv":{"value":58,"unit":"ms","z":0.8,"points":9}},
         "updates":[{"at":"2026-02-05T12:00:00-05:00","score":48,"zone":"green","points":-15,"components":{}}]}
        """
        let day = try JSONDecoder().decode(RecoverySummary.Day.self, from: Data(body.utf8))
        XCTAssertEqual(day.score, 63)
        XCTAssertEqual(day.currentScore, 48)
        XCTAssertEqual(day.components?["hrv"]?.points, 9)
        XCTAssertEqual(try summary().days[0].currentScore, 55, "no updates: the morning's")
        // An update with a zone this version does not know: the morning's score stands.
        let odd = try JSONDecoder().decode(RecoverySummary.Day.self, from: Data(body.replacingOccurrences(of: "\"zone\":\"green\",\"points\"", with: "\"zone\":\"blue\",\"points\"").utf8))
        XCTAssertEqual(odd.currentScore, 63)
        XCTAssertEqual(odd.currentZone, .green)
    }

    func testInputRows() throws {
        let day = try XCTUnwrap(try scored(-4).latest)
        let rows = RecoveryInput.list(day, timeZone: "America/Toronto")
        XCTAssertEqual(rows.map(\.title), ["Typical night", "HRV", "Sleeping HR", "Sleep", "Daytime"])
        XCTAssertEqual(rows.map(\.points), [50, 9, 6, -2, -4])
        XCTAssertEqual(rows.compactMap(\.points).reduce(0, +), day.currentScore, "the column adds up to the score")
        XCTAssertEqual(rows[1].accessibility, "Heart rate variability 58 milliseconds, adds 9 points")
        XCTAssertTrue(rows[3].accessibility.hasSuffix("takes away 2 points"))
        // A server that sends no points: values only.
        XCTAssertEqual(RecoveryInput.list(try summary().days[0], timeZone: "America/Toronto").map(\.points), [nil, nil, nil])
    }

    func testPointsBar() {
        XCTAssertEqual(PointsBar.span(16, width: 100).x, 50)
        XCTAssertEqual(PointsBar.span(16, width: 100).width, 25)
        XCTAssertEqual(PointsBar.span(-16, width: 100).x, 25)
        XCTAssertEqual(PointsBar.span(-90, width: 100).x, 0, "never past the edge")
        XCTAssertEqual(PointsBar.span(0, width: 100).width, 0)
    }

    func testCardWords() throws {
        let tz = "America/Toronto"
        XCTAssertEqual(RecoveryText.signed(6), "+6")
        XCTAssertEqual(RecoveryText.signed(-4), "\u{2212}4")
        XCTAssertEqual(RecoveryText.signed(0), "0")
        XCTAssertEqual(RecoveryText.time("2026-02-05T16:00:00-05:00", timeZone: tz, locale: Locale(identifier: "fr_CA"))?.contains("16"), true)
        XCTAssertNil(RecoveryText.time("soon", timeZone: tz))

        let updated = try XCTUnwrap(try scored(-4).latest), plain = try XCTUnwrap(try scored().latest)
        XCTAssertEqual(RecoveryText.when(updated, timeZone: tz, now: evening), "63 this morning")
        XCTAssertNil(RecoveryText.when(plain, timeZone: tz, now: evening), "this morning's score needs no date")
        XCTAssertEqual(RecoveryText.when(updated, timeZone: tz, now: evening.addingTimeInterval(24 * 3600)), "Yesterday")

        XCTAssertEqual(RecoveryText.hour(16, locale: Locale(identifier: "en_US")).filter { !$0.isWhitespace }, "4PM")
        func note(_ s: RecoverySummary, _ now: Date) throws -> String? {
            RecoveryText.flagNote(try XCTUnwrap(s.latest), zones: s.zones, timeZone: tz, now: now)
        }
        XCTAssertNil(try note(scored(), evening))
        XCTAssertEqual(try note(scored(3, zone: .amber, flags: ["temperature"]), evening), "Rated Fair because wrist temperature was higher than usual.")
        var low = try scored(flags: ["temperature", "respiratory_rate"])
        low.days[4].score = 30
        low.days[4].zone = .amber
        XCTAssertEqual(try note(low, evening), "Wrist temperature and breathing rate were higher than usual last night.")
        XCTAssertEqual(try note(low, evening.addingTimeInterval(24 * 3600)), "Wrist temperature and breathing rate were higher than usual that night.")
        var none = try summary()
        none.days = [.init(date: "2026-02-05", score: nil, zone: nil, missing: ["baseline"])]
        XCTAssertTrue(RecoveryText.noScore(none).contains("two weeks"))
        none.days[0].missing = ["sleep"]
        XCTAssertFalse(RecoveryText.noScore(none).contains("two weeks"))
    }

    /// The card in its states and the explanation, in light and dark and at a large text size.
    /// Written to HKR_WIDGET_PREVIEWS with the widget's.
    @MainActor
    func testRecoveryCardRenders() throws {
        var empty = try summary()
        empty.days = empty.days.map { .init(date: $0.date, score: nil, zone: nil, missing: ["baseline"]) }
        var old = try summary() // a server that sends no points
        old.days[4] = old.days[0]
        old.days[4].date = "2026-02-05"
        var low = try scored()
        low.days[4].score = 9
        low.days[4].zone = .red
        low.days[4].components = ["hrv": component(38, "ms", -1.7, -18), "hr": component(57, "bpm", -1.2, -13, source: "sleep"),
                                  "sleep": component(5.1, "h", -1.9, -10)]
        let cards: [(String, RecoverySummary)] = [
            ("morning", try scored()), ("updated", try scored(-4)), ("flagged", try scored(3, zone: .amber, flags: ["temperature"])),
            ("low", low), ("no-score", empty), ("no-points", old),
        ]
        let dir = ProcessInfo.processInfo.environment["HKR_WIDGET_PREVIEWS"].map { URL(fileURLWithPath: $0) }
        if let dir { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        func render(_ view: some View, _ label: String, _ scheme: ColorScheme, _ size: DynamicTypeSize = .large, grouped: Bool = true) throws {
            let renderer = ImageRenderer(content: view
                .frame(width: 353)
                .padding(20)
                .background(Color(grouped ? .systemGroupedBackground : .systemBackground))
                .environment(\.colorScheme, scheme)
                .environment(\.dynamicTypeSize, size))
            renderer.scale = 3
            let image = try XCTUnwrap(renderer.uiImage, label)
            XCTAssertEqual(image.size.width, 393, accuracy: 1, label)
            let attachment = XCTAttachment(image: image)
            attachment.name = label
            attachment.lifetime = .keepAlways
            add(attachment)
            if let dir, let png = image.pngData() { try png.write(to: dir.appendingPathComponent("\(label).png")) }
        }
        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            for (name, recovery) in cards {
                try render(RecoveryCard(recovery: recovery, now: evening), "card-\(name)-\(suffix)", scheme)
            }
            try render(RecoveryCard(recovery: try scored(3, zone: .amber, flags: ["temperature"]), now: evening), "card-accessibility3-\(suffix)", scheme, .accessibility3)
            try render(RecoveryInfoText(zones: .init(green: 40, amber: 20)), "card-info-\(suffix)", scheme, grouped: false)
        }
        for (size, name) in [(DynamicTypeSize.xxxLarge, "xxxlarge"), (.accessibility1, "accessibility1")] {
            try render(RecoveryCard(recovery: try scored(-4), now: evening), "card-\(name)-light", .light, size)
        }
    }

    // MARK: Rendering

    /// The recovery layouts in every family, in light and dark, with a full week, a missing
    /// day and a flag, and a server that does not answer. Attached to the results, and written
    /// to HKR_WIDGET_PREVIEWS as in WidgetTests.testWidgetRenders.
    @MainActor
    func testRecoveryWidgetRenders() throws {
        let live = Date.now
        let ok = WidgetStatus.make(WidgetSnapshot(server: server, lastSuccess: live.addingTimeInterval(-12 * 60), reachable: true,
                                                  reachableChecked: live), probe: nil, now: live)
        let down = WidgetStatus.make(WidgetSnapshot(server: server, lastSuccess: live.addingTimeInterval(-3 * 3600), reachable: false,
                                                    reachableChecked: live), probe: nil, now: live)
        var flagged = try summary()
        flagged.days[4] = RecoverySummary.Day(date: "2026-02-05", score: 58, zone: .amber, flags: ["temperature"],
                                              components: flagged.days[0].components)
        let states: [(String, WidgetStatus, RecoverySummary)] = [
            ("recovery", ok, .example), ("recovery-gap-flag", ok, flagged), ("recovery-red-unreachable", down, try summary()),
        ]
        let families: [(WidgetFamily, CGSize)] = [
            (.systemSmall, CGSize(width: 170, height: 170)), (.systemMedium, CGSize(width: 364, height: 170)),
            (.accessoryRectangular, CGSize(width: 172, height: 76)), (.accessoryInline, CGSize(width: 240, height: 22)),
        ]
        let dir = ProcessInfo.processInfo.environment["HKR_WIDGET_PREVIEWS"].map { URL(fileURLWithPath: $0) }
        if let dir { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        for (name, status, recovery) in states {
            for (family, size) in families {
                for scheme in [ColorScheme.light, .dark] {
                    let system = family == .systemSmall || family == .systemMedium
                    if !system && scheme == .light { continue } // the Lock Screen is dark
                    let view = StatusView(entry: StatusEntry(date: live, status: status, host: "health.example.ts.net", recovery: recovery),
                                          familyOverride: family)
                        .padding(system ? 16 : 4)
                        .frame(width: size.width, height: size.height)
                        .background(system ? Color(.secondarySystemBackground) : Color.black.opacity(0.85),
                                    in: RoundedRectangle(cornerRadius: system ? 22 : 12, style: .continuous))
                        .environment(\.colorScheme, scheme)
                    let renderer = ImageRenderer(content: view)
                    renderer.scale = 3
                    let label = "\(name)-\(family)-\(scheme == .dark ? "dark" : "light")"
                    let image = try XCTUnwrap(renderer.uiImage, label)
                    XCTAssertEqual(image.size.width, size.width, accuracy: 1, label)
                    XCTAssertEqual(image.size.height, size.height, accuracy: 1, label)
                    let attachment = XCTAttachment(image: image)
                    attachment.name = "widget-\(label)"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                    if let dir, let png = image.pngData() {
                        try png.write(to: dir.appendingPathComponent("\(label).png"))
                    }
                }
            }
        }
    }
}
