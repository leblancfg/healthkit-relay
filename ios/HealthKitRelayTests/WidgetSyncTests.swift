import XCTest
@testable import HealthKitRelay

/// A clock the tests move: each page read takes `step` seconds.
final class StepClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t = Date(timeIntervalSince1970: 1_797_800_000)
    func now() -> Date { lock.withLock { t } }
    func advance(_ s: TimeInterval) { lock.withLock { t = t.addingTimeInterval(s) } }
}

/// HealthKit as the widget sees it: each type has `left` items after its position; a page
/// moves the position (Data "n") by what it returns.
final class StubPages: WidgetSyncPages, @unchecked Sendable {
    private let lock = NSLock()
    var left: [String: Int] = [:]
    var failure: WidgetSync.Failure?
    var clock: StepClock?
    var step: TimeInterval = 0
    /// Runs once a page is read, before it is returned: another process at work.
    var during: (@Sendable (String) -> Void)?
    private(set) var reads: [String] = []

    static func position(_ n: Int) -> Data { Data("\(n)".utf8) }
    static func number(_ d: Data?) -> Int? { d.flatMap { Int(String(decoding: $0, as: UTF8.self)) } }

    func page(_ key: String, after anchor: Data, limit: Int) async throws -> WidgetSync.Page {
        clock?.advance(step)
        if let failure { throw failure }
        let (n, at) = lock.withLock { () -> (Int, Int) in
            reads.append(key)
            let n = min(left[key] ?? 0, limit)
            left[key] = (left[key] ?? 0) - n
            return (n, StubPages.number(anchor) ?? 0)
        }
        during?(key)
        let items = try (0..<n).map { i in try WireItem(.sample, .object(["uuid": .string("\(key)-\(at + i)")])) }
        return WidgetSync.Page(items: items, anchor: Self.position(at + n), full: n == limit)
    }
}

final class StubUploads: WidgetSyncUploads, @unchecked Sendable {
    private let lock = NSLock()
    var failure: WidgetSync.Failure?
    private(set) var sent = 0
    private(set) var batches = 0

    func send(_ items: [WireItem], timeout: TimeInterval) async throws {
        if let failure { throw failure }
        lock.withLock {
            sent += items.count
            batches += 1
        }
    }
}

final class WidgetSyncTests: XCTestCase {
    private let owner = "conn:epoch"

    private func store(_ positions: [String: Int]) -> AnchorStore {
        let s = AnchorStore(backend: PositionMemory())
        for (key, n) in positions {
            XCTAssertTrue(try s.apply(UploadCommit(key: key, ext: "anchor", from: nil, to: StubPages.position(n))))
        }
        return s
    }

    private func at(_ s: AnchorStore, _ key: String) -> Int? { StubPages.number(s.raw(key, "anchor")) }

    // MARK: Positions: compare-and-set

    /// Two processes send the same page from the same position: the first to finish moves it,
    /// the second leaves it (its page is a duplicate the server drops).
    func testCompareAndSetFirstWinsSecondLeavesIt() throws {
        for backend in [PositionMemory() as PositionBackend, PositionFiles(directory: tempDir())] {
            let s = AnchorStore(backend: backend)
            if let files = backend as? PositionFiles { files.create() }
            XCTAssertTrue(try s.apply(UploadCommit(key: "steps", ext: "anchor", from: nil, to: StubPages.position(10))))
            XCTAssertFalse(try s.apply(UploadCommit(key: "steps", ext: "anchor", from: nil, to: StubPages.position(3))),
                           "a first position is added once")
            let app = UploadCommit(key: "steps", ext: "anchor", from: StubPages.position(10), to: StubPages.position(50))
            let widget = UploadCommit(key: "steps", ext: "anchor", from: StubPages.position(10), to: StubPages.position(20))
            XCTAssertTrue(try s.apply(app))
            XCTAssertFalse(try s.apply(widget), "started from 10, which is no longer the position")
            XCTAssertEqual(at(s, "steps"), 50, "never back to 20, never forward past what was confirmed")
        }
    }

    /// Any interleaving of two writers that each move only from a position they read: every
    /// position ever stored has everything before it confirmed by the server.
    func testRacingWritersNeverSkipUnconfirmedData() async throws {
        let s = store(["hr": 0])
        let confirmed = Confirmed()
        await withTaskGroup(of: Void.self) { group in
            for writer in 0..<2 {
                group.addTask {
                    for _ in 0..<200 {
                        let stored = s.raw("hr", "anchor")!
                        let from = StubPages.number(stored)!
                        let to = from + Int.random(in: 1...5)
                        confirmed.add(from..<to) // the server confirmed the page [from, to)
                        _ = try? s.apply(UploadCommit(key: "hr", ext: "anchor", from: stored, to: StubPages.position(to)))
                        _ = writer
                    }
                }
            }
        }
        let end = at(s, "hr")!
        XCTAssertTrue(confirmed.covers(0..<end), "position \(end) skips data no upload confirmed")
    }

    func testMoveFromFilesKeepsWhatTheKeychainHas() throws {
        let files = PositionFiles(directory: tempDir())
        files.create()
        try files.write("steps.anchor", StubPages.position(7))
        try files.write("hr.anchor", StubPages.position(9))
        try files.write("activity-summaries.txt", Data("2026-12-01".utf8))
        try files.write(PositionNames.epoch, Data("old-epoch".utf8))
        let keychain = PositionMemory()
        try keychain.write("hr.anchor", StubPages.position(30)) // the widget's newer one: kept
        AnchorStore.migrateLegacyFiles(files, into: keychain)
        let s = AnchorStore(backend: keychain)
        XCTAssertEqual(at(s, "steps"), 7)
        XCTAssertEqual(at(s, "hr"), 30)
        XCTAssertEqual(s.value(for: "activity-summaries"), "2026-12-01")
        XCTAssertEqual(s.existingEpoch, "old-epoch", "uploads under way during the update still apply")
        XCTAssertFalse(files.exists, "files deleted once moved")
        XCTAssertEqual(Set(s.anchoredKeys()), ["steps", "hr"])
    }

    func testResetDropsEpochSoNoRunMovesAnything() throws {
        let s = store(["steps": 5])
        let epoch = s.epoch
        XCTAssertEqual(s.existingEpoch, epoch)
        s.reset()
        XCTAssertNil(s.existingEpoch)
        XCTAssertTrue(s.isEmpty)
        XCTAssertFalse(try s.apply(UploadCommit(key: "steps", ext: "anchor", from: StubPages.position(5), to: StubPages.position(9))),
                       "an upload started before the reset moves nothing")
    }

    // MARK: The run

    private func run(_ s: AnchorStore, _ pages: StubPages, _ uploads: StubUploads = StubUploads(), keys: [String]? = nil,
                     budget: WidgetSync.Budget = WidgetSync.Budget(), clock: StepClock = StepClock(),
                     owner: @escaping @Sendable () -> String? = { "conn:epoch" }) async -> WidgetSync.Result {
        await WidgetSync.run(keys: keys ?? s.anchoredKeys().sorted(), positions: s, owner: owner, pages: pages, uploads: uploads,
                             budget: budget, now: { clock.now() })
    }

    func testSendsWhatIsNewAndMovesPositions() async {
        let s = store(["steps": 100, "hr": 0])
        let pages = StubPages()
        pages.left = ["steps": 30, "hr": 250]
        let uploads = StubUploads()
        let r = await run(s, pages, uploads)
        XCTAssertEqual(r.uploaded, 280)
        XCTAssertEqual(uploads.sent, 280)
        XCTAssertEqual(at(s, "steps"), 130)
        XCTAssertEqual(at(s, "hr"), 250)
        XCTAssertEqual(r.typesCurrent, 2)
        XCTAssertTrue(r.complete)
        XCTAssertEqual(r.outcome, "ok")
        XCTAssertNil(r.nextKey)
    }

    func testItemCapStopsCleanly() async {
        let s = store(["hr": 0])
        let pages = StubPages()
        pages.left = ["hr": 10_000]
        var budget = WidgetSync.Budget()
        budget.maxItems = 250
        let r = await run(s, pages, budget: budget)
        XCTAssertEqual(r.uploaded, 300, "no page starts once 250 are sent: three pages of 100")
        XCTAssertLessThanOrEqual(r.uploaded, budget.maxItems + budget.pageLimit)
        XCTAssertEqual(at(s, "hr"), 300, "positioned exactly after what was sent")
        XCTAssertTrue(r.moreLeft)
        XCTAssertEqual(r.outcome, "partial")
        XCTAssertEqual(r.nextKey, "hr", "the next reload goes on here")
    }

    func testTimeBudgetStopsCleanly() async {
        let s = store(["a": 0, "b": 0, "c": 0])
        let pages = StubPages()
        pages.left = ["a": 1000, "b": 1000, "c": 1000]
        let clock = StepClock()
        pages.clock = clock
        pages.step = 1 // each page takes a second
        var budget = WidgetSync.Budget()
        budget.seconds = 5
        let r = await run(s, pages, budget: budget, clock: clock)
        // Pages start at 0, 1, 2, 3 s; at 4 s only 1 s is left, under the 1.5 s a page needs.
        XCTAssertEqual(pages.reads.count, 4)
        XCTAssertEqual(r.uploaded, 400)
        XCTAssertTrue(r.moreLeft)
        XCTAssertEqual(at(s, "a"), 400)
        XCTAssertEqual(at(s, "b"), 0)
    }

    func testLockedSkipsSilentlyAndMovesNothing() async {
        let s = store(["steps": 42])
        let pages = StubPages()
        pages.left = ["steps": 10]
        pages.failure = .locked
        let uploads = StubUploads()
        let r = await run(s, pages, uploads)
        XCTAssertEqual(r.skipped, .locked)
        XCTAssertEqual(r.outcome, "locked")
        XCTAssertEqual(uploads.batches, 0, "nothing sent")
        XCTAssertEqual(at(s, "steps"), 42)
        XCTAssertFalse(r.moreLeft)
    }

    func testNoAccessToATypeLeavesItToTheApp() async {
        let s = store(["steps": 1])
        let pages = StubPages()
        pages.failure = .notAuthorized
        let uploads = StubUploads()
        let r = await run(s, pages, uploads)
        XCTAssertNil(r.skipped)
        XCTAssertEqual(uploads.batches, 0)
        XCTAssertEqual(at(s, "steps"), 1)
    }

    func testNotSetUpReadsNothing() async {
        let s = store(["steps": 1])
        let pages = StubPages()
        pages.left = ["steps": 5]
        let r = await run(s, pages, owner: { nil })
        XCTAssertEqual(r.skipped, .notConfigured)
        XCTAssertTrue(pages.reads.isEmpty)
    }

    func testUploadFailureMovesNothing() async {
        let s = store(["steps": 5])
        let pages = StubPages()
        pages.left = ["steps": 20]
        let uploads = StubUploads()
        uploads.failure = .upload("offline")
        let r = await run(s, pages, uploads)
        XCTAssertEqual(r.error, .upload("offline"))
        XCTAssertEqual(r.outcome, "upload failed")
        XCTAssertEqual(at(s, "steps"), 5)
        XCTAssertFalse(r.complete)
    }

    /// The app syncs the same type while the widget's page is on its way: the app's position
    /// stands; the widget's page was a duplicate.
    func testTheAppMovingMeanwhileWins() async throws {
        let s = store(["hr": 10])
        let pages = StubPages()
        pages.left = ["hr": 300]
        pages.during = { key in
            _ = try? s.apply(UploadCommit(key: key, ext: "anchor", from: StubPages.position(10), to: StubPages.position(500)))
        }
        let r = await run(s, pages)
        XCTAssertEqual(at(s, "hr"), 500)
        XCTAssertEqual(r.uploaded, 100, "one page, then the widget leaves the type to the app")
        XCTAssertEqual(r.typesCurrent, 0)
    }

    /// Disconnected, paired elsewhere or erased meanwhile: no position moves.
    func testConnectionChangeMovesNothing() async {
        let s = store(["hr": 10])
        let pages = StubPages()
        pages.left = ["hr": 50]
        let current = Owner("conn:epoch")
        pages.during = { _ in current.set("other:epoch") }
        let r = await run(s, pages, owner: { current.get() })
        XCTAssertEqual(at(s, "hr"), 10)
        XCTAssertEqual(r.error, .upload("connection changed"))
    }

    func testTypesTakeTurns() {
        let keys = ["HKQuantityTypeIdentifierBodyMass", "HKQuantityTypeIdentifierStepCount", "HKCategoryTypeIdentifierMindfulSession",
                    "HKQuantityTypeIdentifierDietaryWater"]
        XCTAssertEqual(WidgetSync.order(keys, from: nil),
                       ["HKQuantityTypeIdentifierStepCount", "HKCategoryTypeIdentifierMindfulSession",
                        "HKQuantityTypeIdentifierBodyMass", "HKQuantityTypeIdentifierDietaryWater"])
        XCTAssertEqual(WidgetSync.order(keys, from: "HKQuantityTypeIdentifierBodyMass"),
                       ["HKQuantityTypeIdentifierStepCount", "HKQuantityTypeIdentifierBodyMass",
                        "HKQuantityTypeIdentifierDietaryWater", "HKCategoryTypeIdentifierMindfulSession"])
    }

    // MARK: What the widget shows

    func testWidgetRunCountsAsLastUploadOnlyWhenCurrent() {
        let now = Date(timeIntervalSince1970: 1_797_800_000)
        let snap = WidgetSnapshot(server: "https://h.example", lastSuccess: now.addingTimeInterval(-3 * 3600))
        let run = WidgetRun(server: "https://h.example", at: now, uploaded: 40, outcome: "ok", current: now.addingTimeInterval(-60))
        XCTAssertEqual(WidgetStatus.lastSuccess(snap, run), now.addingTimeInterval(-60))
        var partial = run
        partial.current = nil
        XCTAssertEqual(WidgetStatus.lastSuccess(snap, partial), snap.lastSuccess)
        var elsewhere = run
        elsewhere.server = "https://other.example"
        XCTAssertEqual(WidgetStatus.lastSuccess(snap, elsewhere), snap.lastSuccess)
    }

    func testConfirmsAsTheApp() {
        XCTAssertTrue(WidgetSync.confirms(200, Data(#"{"records":1}"#.utf8), records: 1))
        XCTAssertFalse(WidgetSync.confirms(200, Data("{}".utf8), records: 1))
        XCTAssertTrue(WidgetSync.confirms(200, Data(), records: 0))
        XCTAssertFalse(WidgetSync.confirms(500, Data(), records: 0))
    }

    // MARK: Helpers

    private var dirs: [URL] = []

    private func tempDir() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("positions-\(UUID().uuidString)", isDirectory: true)
        dirs.append(u)
        return u
    }

    override func tearDown() {
        for d in dirs {
            try? FileManager.default.removeItem(at: d)
            try? FileManager.default.removeItem(at: d.appendingPathExtension("epoch"))
        }
    }
}

final class Confirmed: @unchecked Sendable {
    private let lock = NSLock()
    private var ranges: [Range<Int>] = []
    func add(_ r: Range<Int>) { lock.withLock { ranges.append(r) } }
    func covers(_ r: Range<Int>) -> Bool {
        lock.withLock {
            var covered = Set<Int>()
            for x in ranges { covered.formUnion(x) }
            return r.allSatisfy(covered.contains)
        }
    }
}

final class Owner: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    init(_ v: String?) { value = v }
    func get() -> String? { lock.withLock { value } }
    func set(_ v: String?) { lock.withLock { value = v } }
}
