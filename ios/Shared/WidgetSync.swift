import Foundation
import HealthKit
import UIKit

// A small sync from the widget extension, while its timeline reloads. A Home Screen widget is
// on screen only while the iPhone is unlocked, and WidgetKit reloads widgets as they become
// visible (within a daily budget), so a reload is a chance to read Health and send what is
// new, even when iOS does not wake the app.
//
// What it does, and what it leaves to the app:
// - Only types the app already synced (they have a position): no first backfill, no
//   authorization question, no type the user did not share.
// - Only quantity and category samples (steps, heart rate, sleep...), in pages of at most
//   `Budget.pageLimit`: workouts, routes, ECGs, documents and characteristics stay with the
//   app, which has the time and memory for them.
// - A time budget (`Budget.seconds`, about 5 s) and a cap on items per run: it starts no page
//   once either is spent, and stops cleanly. The timeline then asks for a reload in a few
//   minutes, and the next reload goes on where this one stopped.
// - One try per upload, through an ephemeral session with no redirect; nothing to finish in
//   the background.
// - A position moves only after the server confirmed the page, by compare-and-set from the
//   position the page started at (AnchorStore.apply), and only while the connection and the
//   set of positions are those the run started with. The app moves positions the same way, so
//   neither process moves one past data the server did not confirm; when both send the same
//   page, the server keeps one copy (it de-duplicates by sample UUID).
// - Locked iPhone (Health or the token unreadable), no access in Health, not set up: nothing
//   is read or sent; the widget only shows the status.

/// Reads pages from HealthKit (WidgetSync.HealthPages), or a stub in tests.
protocol WidgetSyncPages: Sendable {
    func page(_ key: String, after anchor: Data, limit: Int) async throws -> WidgetSync.Page
}

/// Sends a page to the server (WidgetSync.Sender), or a stub in tests.
protocol WidgetSyncUploads: Sendable {
    func send(_ items: [WireItem], timeout: TimeInterval) async throws
}

enum WidgetSync {
    /// What bounds one run.
    struct Budget: Sendable {
        /// Wall time for reading and sending, from the start of the run.
        var seconds: TimeInterval = 5
        /// No page starts with less than this left: a page is read, encoded and sent in that.
        var minimumForPage: TimeInterval = 1.5
        /// Samples (and deletions) per page, per type.
        var pageLimit = 100
        /// Items (samples, their series records, deletions) per run.
        var maxItems = 1500
        /// Bytes of one page's upload body; a larger page is left to the app.
        var maxBytes = 2 << 20
        /// The longest one upload may wait for the server.
        var uploadTimeout: TimeInterval = 6

        func timeLeft(since start: Date, now: Date) -> TimeInterval { seconds - now.timeIntervalSince(start) }

        /// Whether another page may start, `sent` items into the run.
        func allowsPage(since start: Date, now: Date, sent: Int) -> Bool {
            timeLeft(since: start, now: now) >= minimumForPage && sent < maxItems
        }
    }

    /// A page of one type, encoded for the server.
    struct Page: Sendable {
        var items: [WireItem]
        /// The position after this page (an archived HKQueryAnchor).
        var anchor: Data
        /// The page reached its limit: there is probably more.
        var full: Bool
    }

    enum Failure: Error, Equatable {
        /// Health cannot be read: the iPhone is locked (HKError.errorDatabaseInaccessible).
        case locked
        /// No access to this type (not granted, or the extension is not entitled).
        case notAuthorized
        /// The server did not take the page (network, HTTP error): nothing more this run.
        case upload(String)
        /// The token was revoked.
        case unauthorized
        /// This page is too large for the widget; the app sends it.
        case tooLarge
    }

    struct Result: Equatable, Sendable {
        enum Skip: String, Sendable {
            /// No server, or the token cannot be read (locked).
            case notConfigured
            /// The app has not synced yet (no positions).
            case notReady
            case locked
            /// Ran too recently (another widget instance, a reload burst).
            case tooSoon
        }

        var uploaded = 0
        /// Types read to their end.
        var typesCurrent = 0
        var typesTried = 0
        /// Stopped by the budget with work left: reload soon.
        var moreLeft = false
        var skipped: Skip?
        var error: Failure?
        /// The key to start from next time (types are taken in turn).
        var nextKey: String?

        /// In a word, for the shared record (WidgetRun) and the log.
        var outcome: String {
            if let skipped { return skipped == .locked ? "locked" : skipped.rawValue }
            switch error {
            case .upload?: return "upload failed"
            case .unauthorized?: return "unauthorized"
            case .locked?: return "locked"
            default: break
            }
            return moreLeft ? "partial" : "ok"
        }

        /// Every type tried is current, and nothing failed.
        var complete: Bool { skipped == nil && error == nil && !moreLeft }
    }

    /// The quantity and category types first, the most frequent ones at the head (steps, heart
    /// rate, energy, distance, sleep), then the others in turn from `start`.
    static let first: [String] = [
        "HKQuantityTypeIdentifierStepCount",
        "HKQuantityTypeIdentifierHeartRate",
        "HKQuantityTypeIdentifierActiveEnergyBurned",
        "HKQuantityTypeIdentifierBasalEnergyBurned",
        "HKQuantityTypeIdentifierDistanceWalkingRunning",
        "HKQuantityTypeIdentifierAppleExerciseTime",
        "HKQuantityTypeIdentifierAppleStandTime",
        "HKCategoryTypeIdentifierAppleStandHour",
        "HKQuantityTypeIdentifierFlightsClimbed",
        "HKCategoryTypeIdentifierSleepAnalysis",
        "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
        "HKQuantityTypeIdentifierRestingHeartRate",
        "HKQuantityTypeIdentifierOxygenSaturation",
        "HKQuantityTypeIdentifierRespiratoryRate",
        "HKQuantityTypeIdentifierEnvironmentalAudioExposure",
        "HKQuantityTypeIdentifierHeadphoneAudioExposure",
        "HKQuantityTypeIdentifierWalkingSpeed",
        "HKQuantityTypeIdentifierWalkingStepLength",
        "HKQuantityTypeIdentifierPhysicalEffort",
    ]

    /// The order of one run: the frequent types, then the rest starting after `start` (the
    /// last run's stop), so every type gets its turn across reloads.
    static func order(_ keys: [String], from start: String?) -> [String] {
        let set = Set(keys)
        let head = first.filter(set.contains)
        let rest = keys.filter { !head.contains($0) }.sorted()
        guard let start, let i = rest.firstIndex(where: { $0 >= start }) else { return head + rest }
        return head + rest[i...] + rest[..<i]
    }

    /// One run over `keys` (types with a position, in order). `owner` names the connection
    /// and the set of positions now (nil: not set up); a position moves only while it is the
    /// one the run started with.
    static func run(keys: [String], positions: AnchorStore, owner: @Sendable () -> String?,
                    pages: WidgetSyncPages, uploads: WidgetSyncUploads, budget: Budget = Budget(),
                    now: @Sendable () -> Date = { .now }) async -> Result {
        var result = Result()
        guard let started = owner() else {
            result.skipped = .notConfigured
            return result
        }
        let start = now()
        var keyIndex = 0
        typeLoop: while keyIndex < keys.count {
            let key = keys[keyIndex]
            guard budget.allowsPage(since: start, now: now(), sent: result.uploaded) else {
                result.moreLeft = true
                result.nextKey = key
                break
            }
            result.typesTried += 1
            pageLoop: while true {
                guard let stored = positions.raw(key, "anchor") else { break pageLoop } // the app's job
                let page: Page
                do {
                    page = try await pages.page(key, after: stored, limit: budget.pageLimit)
                } catch Failure.locked {
                    // The first read tells: locked is locked for every type.
                    if result.uploaded == 0 && result.typesCurrent == 0 { result.skipped = .locked } else { result.error = .locked }
                    result.nextKey = key
                    break typeLoop
                } catch {
                    // No access to this type, too large, HealthKit refused: the app syncs it.
                    break pageLoop
                }
                if page.items.isEmpty {
                    // Nothing new: the position may still move (HealthKit's anchor goes on),
                    // only from where it was.
                    if owner() == started { _ = try? positions.apply(UploadCommit(key: key, ext: "anchor", from: stored, to: page.anchor)) }
                    result.typesCurrent += 1
                    break pageLoop
                }
                let left = budget.timeLeft(since: start, now: now())
                if left < budget.minimumForPage / 2 {
                    result.moreLeft = true
                    result.nextKey = key
                    break typeLoop
                }
                do {
                    try await uploads.send(page.items, timeout: min(budget.uploadTimeout, max(1, left + 1)))
                } catch let failure as Failure {
                    result.error = failure
                    result.nextKey = key
                    break typeLoop
                } catch {
                    result.error = .upload(error.localizedDescription)
                    result.nextKey = key
                    break typeLoop
                }
                result.uploaded += page.items.count
                // Disconnected, paired elsewhere, positions reset (erase) meanwhile: the page is
                // on the server, but this run's positions are no longer the app's.
                guard owner() == started else {
                    result.error = .upload("connection changed")
                    break typeLoop
                }
                let moved = (try? positions.apply(UploadCommit(key: key, ext: "anchor", from: stored, to: page.anchor))) ?? false
                // Not moved: the app moved it meanwhile; its position stands (on or past this page).
                guard moved, page.full else {
                    result.typesCurrent += moved ? 1 : 0
                    break pageLoop
                }
                guard budget.allowsPage(since: start, now: now(), sent: result.uploaded) else {
                    result.moreLeft = true
                    result.nextKey = key
                    break typeLoop
                }
            }
            keyIndex += 1
        }
        if !result.moreLeft && result.error == nil && result.skipped == nil { result.nextKey = nil }
        return result
    }
}

// MARK: HealthKit and the server, in the extension

extension WidgetSync {
    /// Whether this type is one the widget syncs: quantity and category samples.
    static func syncs(_ type: HKSampleType) -> Bool {
        type is HKQuantityType || type is HKCategoryType
    }

    /// Pages from HealthKit, encoded like the app's (SampleEncoder).
    struct HealthPages: WidgetSyncPages, @unchecked Sendable {
        let store: HKHealthStore
        let encoder: SampleEncoder
        let maxBytes: Int

        init(store: HKHealthStore = HKHealthStore(), maxBytes: Int) {
            self.store = store
            encoder = SampleEncoder(store: store, units: UnitResolver(store: store))
            self.maxBytes = maxBytes
        }

        func page(_ key: String, after anchor: Data, limit: Int) async throws -> Page {
            guard let type = HealthTypes.named(key)?.sampleType, WidgetSync.syncs(type),
                  let previous = AnchorStore.unarchive(anchor) else { throw Failure.notAuthorized }
            let (samples, deleted, next) = try await query(type, previous, limit)
            var items: [WireItem] = []
            var bytes = 0, counted = 0
            for s in samples {
                let out = await encoder.encode(s)
                for r in out.records { items.append(try WireItem(.record, r)) }
                items.append(try WireItem(.sample, out.sample))
                bytes = items.dropFirst(counted).reduce(bytes) { $0 + $1.data.count }
                counted = items.count
                if bytes > maxBytes { throw Failure.tooLarge }
            }
            for d in deleted { items.append(try WireItem(.deletion, WireEncoder.deletion(d, type: type))) }
            return Page(items: items, anchor: try AnchorStore.archive(next), full: samples.count + deleted.count >= limit)
        }

        private func query(_ type: HKSampleType, _ anchor: HKQueryAnchor, _ limit: Int) async throws
            -> ([HKSample], [HKDeletedObject], HKQueryAnchor) {
            do {
                return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<([HKSample], [HKDeletedObject], HKQueryAnchor), Error>) in
                    let once = ResumeOnceThrowing(cont)
                    let raised = store.safeExecute {
                        HKAnchoredObjectQuery(type: type, predicate: nil, anchor: anchor, limit: limit) { _, samples, deleted, next, error in
                            if let error { once.fail(error) } else if let next { once.succeed((samples ?? [], deleted ?? [], next)) } else { once.fail(SyncError.noAnchor) }
                        }
                    }
                    if let raised { once.fail(SyncError.disallowed(raised)) }
                }
            } catch let error as HKError where error.code == .errorDatabaseInaccessible {
                throw Failure.locked
            } catch let error as HKError where error.code == .errorAuthorizationDenied || error.code == .errorAuthorizationNotDetermined {
                throw Failure.notAuthorized
            }
        }
    }

    /// POST <server>/v1/samples with the token, once, no redirect, trigger "widget".
    struct Sender: WidgetSyncUploads {
        let settings: ServerSettings
        let device: JSON
        var session: URLSession = Sender.session

        static let session: URLSession = ServerProbe.makeSession()

        func send(_ items: [WireItem], timeout: TimeInterval) async throws {
            guard let url = settings.endpoint else { throw Failure.upload("not set up") }
            let batch = WireBatch(device: device, items: items, trigger: "widget", appState: "background")
            var request = URLRequest(url: url, timeoutInterval: timeout)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(settings.token)", forHTTPHeaderField: "Authorization")
            request.httpBody = try batch.body()
            let data: Data, response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                throw Failure.upload(error.localizedDescription)
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 { throw Failure.unauthorized }
            guard WidgetSync.confirms(code, data, records: batch.recordCount) else { throw Failure.upload("HTTP \(code)") }
        }
    }

    /// As Uploader.confirms: 2xx, and a server that knows records when the batch has some.
    static func confirms(_ code: Int, _ answer: Data, records: Int) -> Bool {
        guard (200..<300).contains(code) else { return false }
        guard records > 0 else { return true }
        let body = try? JSONSerialization.jsonObject(with: answer) as? [String: Any]
        return body?["records"] != nil
    }
}

/// The device as batches describe it.
enum DeviceInfo {
    @MainActor
    static func json() -> JSON {
        var info = utsname()
        uname(&info)
        let model = withUnsafeBytes(of: &info.machine) { buf in
            String(decoding: buf.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return [
            "model": .string(model),
            "system_version": .string(UIDevice.current.systemVersion),
            "app_version": .string(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""),
            "sdk": .string(SDKHealthTypes.sdk),
        ]
    }
}
