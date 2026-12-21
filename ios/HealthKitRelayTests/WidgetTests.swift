import AppIntents
import SwiftUI
import WidgetKit
import XCTest
@testable import HealthKitRelay

/// The widget's server check, in process: hosts in `down` fail as an unreachable name would
/// (a tailnet name with the VPN off), others answer `status`.
final class ProbeStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var status: [String: Int] = [:]
    nonisolated(unsafe) static var down: Set<String> = []
    nonisolated(unsafe) static var requests: [URLRequest] = []
    static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let host = request.url?.host ?? ""
        Self.lock.lock()
        Self.requests.append(request)
        let isDown = Self.down.contains(host)
        let code = Self.status[host] ?? 404
        Self.lock.unlock()
        if isDown {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        var headers: [String: String] = [:]
        if (300..<400).contains(code) { headers["Location"] = "https://elsewhere.example/v1/server" }
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!
        if (300..<400).contains(code) {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: headers["Location"]!)!), redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class WidgetTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_797_800_000)
    private let server = "https://health.example.ts.net"

    private func snapshot(lastSuccess ago: TimeInterval? = 600, problem: WidgetSnapshot.Problem? = nil,
                          reachable: Bool? = true, checkedAgo: TimeInterval = 60) -> WidgetSnapshot {
        WidgetSnapshot(server: server, lastSuccess: ago.map { now.addingTimeInterval(-$0) }, lastUploaded: 12,
                       problem: problem, reachable: reachable,
                       reachableChecked: reachable == nil ? nil : now.addingTimeInterval(-checkedAgo), written: now)
    }

    // MARK: What the widget shows

    func testUpToDate() {
        let s = WidgetStatus.make(snapshot(), probe: nil, now: now)
        XCTAssertEqual(s.level, .ok)
        XCTAssertEqual(s.title, "Uploaded")
        XCTAssertEqual(s.lastSuccess, now.addingTimeInterval(-600))
    }

    func testNotSetUp() {
        XCTAssertEqual(WidgetStatus.make(nil, probe: nil, now: now).level, .idle)
        XCTAssertEqual(WidgetStatus.make(WidgetSnapshot(), probe: nil, now: now).title, "Not set up")
        XCTAssertEqual(WidgetStatus.make(snapshot(problem: .notConfigured), probe: nil, now: now).level, .idle)
    }

    func testUnreachableWins() {
        // The app could not reach the server a minute ago: red, whatever the last upload.
        let s = WidgetStatus.make(snapshot(reachable: false), probe: nil, now: now)
        XCTAssertEqual(s.level, .error)
        XCTAssertEqual(s.title, "Server unreachable")
        XCTAssertTrue(s.detail.contains("VPN"))
        XCTAssertEqual(s.shortTitle, "Unreachable", "fits the Lock Screen")
    }

    func testTheWidgetsOwnCheck() {
        // The app last saw the server hours ago (it did not run since); the widget's probe,
        // newer, finds it down: today's case, a VPN turned off.
        let probe = WidgetProbe(server: server, reachable: false, checked: now.addingTimeInterval(-30))
        XCTAssertEqual(WidgetStatus.make(snapshot(checkedAgo: 3600), probe: probe, now: now).title, "Server unreachable")
        // A newer probe that reached it clears an older failure of the app's.
        let up = WidgetProbe(server: server, reachable: true, checked: now.addingTimeInterval(-30))
        XCTAssertEqual(WidgetStatus.make(snapshot(reachable: false, checkedAgo: 600), probe: up, now: now).level, .ok)
        // A probe of another server (the app moved) says nothing.
        let other = WidgetProbe(server: "https://old.example", reachable: false, checked: now)
        XCTAssertEqual(WidgetStatus.make(snapshot(), probe: other, now: now).level, .ok)
    }

    func testOldChecksSayNothing() {
        // Reachability checked 3 h ago, by app and widget: not shown either way.
        let probe = WidgetProbe(server: server, reachable: false, checked: now.addingTimeInterval(-3 * 3600))
        XCTAssertNil(WidgetStatus.reachable(snapshot(reachable: false, checkedAgo: 3 * 3600), probe, now: now))
        XCTAssertEqual(WidgetStatus.make(snapshot(reachable: false, checkedAgo: 3 * 3600), probe: probe, now: now).level, .ok)
    }

    func testRevokedAndHealthAccess() {
        XCTAssertEqual(WidgetStatus.make(snapshot(problem: .revoked), probe: nil, now: now).title, "Disconnected")
        let h = WidgetStatus.make(snapshot(problem: .needsHealthAccess), probe: nil, now: now)
        XCTAssertEqual(h.level, .warning)
        XCTAssertEqual(h.title, "Allow Health access")
    }

    func testNeverSyncedFailedAndStale() {
        XCTAssertEqual(WidgetStatus.make(snapshot(lastSuccess: nil), probe: nil, now: now).title, "Not synced yet")
        XCTAssertEqual(WidgetStatus.make(snapshot(problem: .uploadFailed), probe: nil, now: now).title, "Last sync failed")
        // Asleep and locked all night is normal; 12 h without an upload is not.
        XCTAssertEqual(WidgetStatus.make(snapshot(lastSuccess: 8 * 3600), probe: nil, now: now).level, .ok)
        let stale = WidgetStatus.make(snapshot(lastSuccess: 13 * 3600), probe: nil, now: now)
        XCTAssertEqual(stale.level, .warning)
        XCTAssertEqual(stale.title, "No recent upload")
        var locked = snapshot(lastSuccess: 13 * 3600)
        locked.waitingForUnlock = true
        XCTAssertEqual(WidgetStatus.make(locked, probe: nil, now: now).detail, "Waiting for unlock")
    }

    // MARK: What the app writes

    func testProblemFromAppState() {
        let p = { (outcome: String?) in WidgetBridge.problem(configured: true, revoked: false, needsHealthAccess: false, outcome: outcome) }
        XCTAssertNil(p(nil))
        XCTAssertNil(p("ok"))
        XCTAssertNil(p("locked"), "a sync owed for the unlock is no problem")
        XCTAssertNil(p("cancelled"), "out of background time: it goes on next time")
        XCTAssertEqual(p("upload failed"), .uploadFailed)
        XCTAssertEqual(p("unauthorized"), .revoked)
        XCTAssertEqual(p("failed"), .failed)
        XCTAssertEqual(WidgetBridge.problem(configured: false, revoked: true, needsHealthAccess: true, outcome: "ok"), .notConfigured)
        XCTAssertEqual(WidgetBridge.problem(configured: true, revoked: true, needsHealthAccess: true, outcome: "ok"), .revoked)
        XCTAssertEqual(WidgetBridge.problem(configured: true, revoked: false, needsHealthAccess: true, outcome: "upload failed"), .needsHealthAccess)
    }

    func testReloadsOnlyForWhatTheWidgetShows() {
        let a = snapshot()
        XCTAssertTrue(WidgetSnapshot.needsReload(from: nil, to: a))
        var b = a
        b.written = now.addingTimeInterval(5)
        b.lastUploaded = 99
        XCTAssertFalse(WidgetSnapshot.needsReload(from: a, to: b), "counts and write times are not shown")
        b.lastSuccess = a.lastSuccess!.addingTimeInterval(5 * 60)
        XCTAssertFalse(WidgetSnapshot.needsReload(from: a, to: b), "the widget counts the minutes itself")
        b.lastSuccess = a.lastSuccess!.addingTimeInterval(15 * 60)
        XCTAssertTrue(WidgetSnapshot.needsReload(from: a, to: b))
        var c = a
        c.reachable = false
        XCTAssertTrue(WidgetSnapshot.needsReload(from: a, to: c))
        var d = a
        d.problem = .uploadFailed
        XCTAssertTrue(WidgetSnapshot.needsReload(from: a, to: d))
        var e = a
        e.waitingForUnlock = true
        XCTAssertTrue(WidgetSnapshot.needsReload(from: a, to: e))
    }

    func testStoreRoundTripHoldsNoToken() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "WidgetTests.store"))
        defaults.removePersistentDomain(forName: "WidgetTests.store")
        let s = snapshot()
        WidgetStore.save(s, WidgetStore.snapshotKey, defaults)
        XCTAssertEqual(WidgetStore.load(WidgetSnapshot.self, WidgetStore.snapshotKey, defaults), s)
        let raw = String(decoding: try XCTUnwrap(defaults.data(forKey: WidgetStore.snapshotKey)), as: UTF8.self)
        XCTAssertFalse(raw.lowercased().contains("token"))
        WidgetStore.save(nil as WidgetSnapshot?, WidgetStore.snapshotKey, defaults)
        XCTAssertNil(defaults.data(forKey: WidgetStore.snapshotKey))
    }

    func testSharedGroupIsDeclared() throws {
        // Info.plist names the group the entitlements grant (both generated from project.yml):
        // <team prefix><bundle id>.shared, never the app's own group.
        let group = try XCTUnwrap(WidgetStore.group)
        XCTAssertTrue(group.hasSuffix((Bundle.main.bundleIdentifier ?? "") + ".shared"), group)
    }

    func testOnlyTheWidgetsCopyOfTheTokenIsShared() throws {
        // The app's own item goes to its default group, the first in keychain-access-groups.
        // The shared group holds one copy for the widget (it uploads too, WidgetSync),
        // readable only while the iPhone is unlocked, and Disconnect removes it.
        let saved = ServerSettings.load()
        defer { if saved.url.isEmpty { ServerSettings.clear() } else { try? saved.save() } }
        try ServerSettings(url: "https://h.example", token: "secret-token-widget-test").save()
        let group = try XCTUnwrap(WidgetStore.group)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccessGroup as String: group,
                                    kSecMatchLimit as String: kSecMatchLimitAll, kSecReturnAttributes as String: true,
                                    kSecReturnData as String: true]
        var items: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &items)
        let withToken = (items as? [[String: Any]] ?? []).filter {
            String(decoding: $0[kSecValueData as String] as? Data ?? Data(), as: UTF8.self).contains("secret-token-widget-test")
        }
        XCTAssertEqual(withToken.count, 1, "status \(status)")
        let item = try XCTUnwrap(withToken.first)
        XCTAssertEqual(item[kSecAttrService as String] as? String, SharedKeychain.service, "not the app's own item")
        XCTAssertEqual(item[kSecAttrAccount as String] as? String, ServerSettings.sharedAccount)
        XCTAssertEqual(item[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertEqual(ServerSettings.loadShared()?.token, "secret-token-widget-test")

        ServerSettings.clear()
        XCTAssertNil(ServerSettings.loadShared(), "Disconnect removes the widget's copy")
    }

    // MARK: The widget's server check

    func testProbeURL() {
        XCTAssertEqual(ServerProbe.url("https://health.example.ts.net")?.absoluteString, "https://health.example.ts.net/v1/server")
        XCTAssertEqual(ServerProbe.url(" https://h.example/relay/ ")?.absoluteString, "https://h.example/relay/v1/server")
        XCTAssertEqual(ServerProbe.url("http://192.168.1.10:8080")?.absoluteString, "http://192.168.1.10:8080/v1/server")
        XCTAssertNil(ServerProbe.url("health.example"))
        XCTAssertNil(ServerProbe.url("ftp://h.example"))
    }

    func testProbe() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProbeStub.self]
        let session = ServerProbe.makeSession(config)
        ProbeStub.lock.withLock {
            ProbeStub.status = ["up.example": 200, "old.example": 404, "moved.example": 302]
            ProbeStub.down = ["down.example"]
            ProbeStub.requests = []
        }
        let up = await ServerProbe.check("https://up.example", session: session)
        XCTAssertEqual(up, true)
        let old = await ServerProbe.check("https://old.example", session: session)
        XCTAssertEqual(old, true, "a server before 1.0 answers 404: it is reachable")
        let down = await ServerProbe.check("https://down.example", session: session)
        XCTAssertEqual(down, false)
        let moved = await ServerProbe.check("https://moved.example", session: session)
        XCTAssertEqual(moved, true, "an answer, even a redirect, means reachable")
        let bad = await ServerProbe.check("not a url", session: session)
        XCTAssertNil(bad)
        let requests = ProbeStub.lock.withLock { ProbeStub.requests }
        XCTAssertFalse(requests.contains { $0.url?.host == "elsewhere.example" }, "redirects are not followed")
        XCTAssertFalse(requests.contains { $0.value(forHTTPHeaderField: "Authorization") != nil }, "no token")
    }

    // MARK: The Sync button

    func testSyncButtonWaitsAtMostItsTime() async {
        let slow = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        let start = Date.now
        await WidgetBridge.firstOf(slow, seconds: 0.2)
        XCTAssertLessThan(Date.now.timeIntervalSince(start), 5)
        XCTAssertFalse(slow.isCancelled, "the sync goes on")
        slow.cancel()

        let quick = Task<Void, Never> {}
        let begun = Date.now
        await WidgetBridge.firstOf(quick, seconds: 30)
        XCTAssertLessThan(Date.now.timeIntervalSince(begun), 5)
    }

    /// Renders every family in three states, outside WidgetKit (no Home Screen in a unit test):
    /// each must draw at its size. The images are attached to the test results, and written
    /// to HKR_WIDGET_PREVIEWS when set (CI: TEST_RUNNER_HKR_WIDGET_PREVIEWS, uploaded as the
    /// widget-previews artifact).
    @MainActor
    func testWidgetRenders() throws {
        let live = Date.now
        let states: [(String, WidgetSnapshot)] = [
            ("uploaded", WidgetSnapshot(server: server, lastSuccess: live.addingTimeInterval(-12 * 60), reachable: true, reachableChecked: live)),
            ("unreachable", WidgetSnapshot(server: server, lastSuccess: live.addingTimeInterval(-12 * 3600), reachable: false, reachableChecked: live)),
            ("not-set-up", WidgetSnapshot()),
        ]
        // Sizes of a 6.1-inch iPhone's widgets, in points.
        let families: [(WidgetFamily, CGSize)] = [
            (.systemSmall, CGSize(width: 170, height: 170)), (.systemMedium, CGSize(width: 364, height: 170)),
            (.accessoryRectangular, CGSize(width: 172, height: 76)), (.accessoryCircular, CGSize(width: 76, height: 76)),
            (.accessoryInline, CGSize(width: 240, height: 22)),
        ]
        let dir = ProcessInfo.processInfo.environment["HKR_WIDGET_PREVIEWS"].map { URL(fileURLWithPath: $0) }
        if let dir { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        for (name, snapshot) in states {
            let status = WidgetStatus.make(snapshot, probe: nil, now: live)
            for (family, size) in families {
                let system = family == .systemSmall || family == .systemMedium
                let view = StatusView(entry: StatusEntry(date: live, status: status, host: "health.example.ts.net"), familyOverride: family)
                    .padding(system ? 16 : 4)
                    .frame(width: size.width, height: size.height)
                    .background(system ? Color(.secondarySystemBackground) : Color.black.opacity(0.85),
                                in: RoundedRectangle(cornerRadius: system ? 22 : 12, style: .continuous))
                    .environment(\.colorScheme, system ? .light : .dark)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 3
                let image = try XCTUnwrap(renderer.uiImage, "\(name) \(family)")
                XCTAssertEqual(image.size.width, size.width, accuracy: 1, "\(name) \(family)")
                XCTAssertEqual(image.size.height, size.height, accuracy: 1, "\(name) \(family)")
                let attachment = XCTAttachment(image: image)
                attachment.name = "widget-\(name)-\(family)"
                attachment.lifetime = .keepAlways
                add(attachment)
                if let dir, let png = image.pngData() {
                    try png.write(to: dir.appendingPathComponent("\(name)-\(family).png"))
                }
            }
        }
    }

    func testIntentRunsInTheApp() {
        // LiveActivityIntent: iOS runs perform() in the app's process, which has HealthKit and
        // the sync positions, not in the widget extension.
        XCTAssertTrue((SyncNowIntent() as Any) is any LiveActivityIntent)
        XCTAssertEqual(SyncTrigger.widget.rawValue, "widget")
    }
}
