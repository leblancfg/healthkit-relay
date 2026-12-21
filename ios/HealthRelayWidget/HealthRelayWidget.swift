import AppIntents
import HealthKit
import SwiftUI
import WidgetKit

// The status widget: when Health Relay last uploaded, and whether the server answers, on the
// Home Screen and the Lock Screen, with a Sync button. It reads what the app wrote to the
// shared Keychain group (WidgetSnapshot) and checks the server itself at each reload
// (ServerProbe, no token), so a server that stops answering (a VPN turned off) shows even when
// the app has not run. At each reload it also sends what is new in Health, within a few
// seconds (WidgetSync): a Home Screen widget reloads as it comes into view, while the iPhone
// is unlocked and Health can be read. While locked it only shows the status.
//
// When the server computes it (GET /v1/recovery), the widget leads with the recovery score:
// today's number in its zone colour, the last 5 days as a sparkline, and the three inputs
// against their baseline (Recovery.swift). It asks at each reload while unlocked, at most
// every 15 minutes, and shows the last answer in between. A server without it answers 404,
// and the widget shows the sync status alone, as before.

@main
struct HealthRelayWidgets: WidgetBundle {
    var body: some Widget {
        StatusWidget()
    }
}

struct StatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetStore.kind, provider: StatusProvider()) { entry in
            StatusView(entry: entry)
                // The system background: white in light mode, near-black in dark mode, as
                // Apple's own widgets. (.fill.tertiary was translucent and looked washed out on
                // a wallpaper.) The Lock Screen draws its own and ignores this.
                .containerBackground(for: .widget) { Color(uiColor: .systemBackground) }
        }
        .configurationDisplayName("Health Relay")
        .description("Your recovery score from last night, and when your Health data last reached your server.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular, .accessoryCircular, .accessoryInline])
    }
}

struct StatusProvider: TimelineProvider {
    /// WidgetKit asks again after this; it spreads reloads over a daily budget (40 to 70 for
    /// a widget seen often), so this is a wish, not a schedule.
    static let reloadAfter: TimeInterval = 30 * 60
    /// After a sync the budget cut short: the next reload goes on (also a wish).
    static let continueAfter: TimeInterval = 5 * 60
    /// The server is checked again only after this: reloads can come close together.
    static let probeEvery: TimeInterval = 10 * 60

    func placeholder(in context: Context) -> StatusEntry {
        StatusEntry(date: .now, status: WidgetStatus(level: .ok, title: "Uploaded", detail: "Syncing in the background",
                                                     lastSuccess: .now.addingTimeInterval(-12 * 60), symbol: "checkmark.circle.fill"),
                    host: "health.example.com", recovery: RecoverySummary.example)
    }

    func getSnapshot(in context: Context, completion: @escaping (StatusEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context)
                   : entry(probe: WidgetStore.load(WidgetProbe.self, WidgetStore.probeKey), recovery: RecoveryCache.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StatusEntry>) -> Void) {
        Task {
            // The recovery score comes from the server, in parallel with the sync.
            async let recoveryTask = Self.recoveryIfDue()
            let sync = await WidgetSyncRunner.runIfDue(family: context.family)
            var probe = await Self.probeIfDue(skip: sync.reachedServer)
            if sync.reachedServer, let server = WidgetStore.load(WidgetSnapshot.self, WidgetStore.snapshotKey)?.server {
                // The server took a page: it answers.
                probe = WidgetProbe(server: server, reachable: true, checked: .now)
                WidgetStore.save(probe, WidgetStore.probeKey)
            }
            let recovery = await recoveryTask
            let now = Date.now
            let first = entry(probe: probe, recovery: recovery, now: now)
            // A second entry for when the last upload turns stale, so the widget turns orange
            // on time without a reload.
            var entries = [first]
            if first.status.level == .ok, let last = first.status.lastSuccess {
                let stale = last.addingTimeInterval(WidgetStatus.staleAfter + 1)
                if stale > now { entries.append(entry(probe: probe, recovery: recovery, now: stale)) }
            }
            let after = sync.result?.moreLeft == true ? Self.continueAfter : Self.reloadAfter
            completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(after))))
        }
    }

    private func entry(probe: WidgetProbe?, recovery: RecoveryCache?, now: Date = .now) -> StatusEntry {
        let snapshot = WidgetStore.load(WidgetSnapshot.self, WidgetStore.snapshotKey)
        let host = snapshot?.server.flatMap { URL(string: $0)?.host() }
        let run = WidgetStore.load(WidgetRun.self, WidgetStore.runKey)
        let status = WidgetStatus.make(snapshot, probe: probe, run: run, now: now)
        // Not set up or disconnected: no scores, whatever is cached.
        let shown = status.level == .idle || snapshot?.problem == .revoked ? nil : recovery?.shown(server: snapshot?.server, now: now)
        return StatusEntry(date: now, status: status, host: host, recovery: shown)
    }

    /// Asks the server for the recovery score when due, with the widget's copy of the token
    /// (readable only while the iPhone is unlocked; locked, the last answer stays).
    static func recoveryIfDue(now: Date = .now) async -> RecoveryCache? {
        guard let server = WidgetStore.load(WidgetSnapshot.self, WidgetStore.snapshotKey)?.server else {
            RecoveryCache.clear()
            return nil
        }
        var token: String?
        if let keychain = WidgetStore.sharedKeychain, keychain.status(ServerSettings.sharedAccount) != errSecInteractionNotAllowed,
           let settings = ServerSettings.loadShared(keychain), settings.isComplete, settings.baseURL?.absoluteString == server {
            token = settings.token
        }
        return await RecoveryFetch.refreshIfDue(server: server, token: token, now: now)
    }

    /// Checks the server unless it was checked lately; returns the newest probe.
    static func probeIfDue(now: Date = .now, skip: Bool = false) async -> WidgetProbe? {
        let old = WidgetStore.load(WidgetProbe.self, WidgetStore.probeKey)
        if skip { return old }
        guard let server = WidgetStore.load(WidgetSnapshot.self, WidgetStore.snapshotKey)?.server else { return old }
        if let old, old.server == server, now.timeIntervalSince(old.checked) < probeEvery { return old }
        guard let reachable = await ServerProbe.check(server) else { return old }
        let probe = WidgetProbe(server: server, reachable: reachable, checked: .now)
        WidgetStore.save(probe, WidgetStore.probeKey)
        return probe
    }
}

/// Runs WidgetSync from the timeline provider: one run at a time in this process, and at most
/// one a minute across the widget's instances and families.
enum WidgetSyncRunner {
    struct Outcome {
        var result: WidgetSync.Result?
        /// The server confirmed at least one page.
        var reachedServer: Bool { (result?.uploaded ?? 0) > 0 }
    }

    private actor Gate {
        var running = false
        func enter() -> Bool {
            if running { return false }
            running = true
            return true
        }
        func leave() { running = false }
    }

    private static let gate = Gate()
    static let minimumInterval: TimeInterval = 60
    private static let lastRunKey = "widgetSyncLastRun"
    private static let nextKeyKey = "widgetSyncNextKey"

    static func runIfDue(family: WidgetFamily, now: Date = .now) async -> Outcome {
        let defaults = UserDefaults.standard
        if let last = defaults.object(forKey: lastRunKey) as? Date, now.timeIntervalSince(last) < minimumInterval, last <= now {
            return Outcome(result: nil)
        }
        guard await gate.enter() else { return Outcome(result: nil) }
        defer { Task { await gate.leave() } }
        defaults.set(now, forKey: lastRunKey)
        let result = await run()
        defaults.set(result.nextKey, forKey: nextKeyKey)
        if result.skipped != .locked {
            Log.info("widget sync (\(family.description)): \(result.outcome), \(result.uploaded) items, "
                + "\(result.typesCurrent)/\(result.typesTried) types current")
        }
        return Outcome(result: result)
    }

    private static func run() async -> WidgetSync.Result {
        var result = WidgetSync.Result()
        guard let keychain = WidgetStore.sharedKeychain, let positions = AnchorStore.shared, HKHealthStore.isHealthDataAvailable() else {
            result.skipped = .notConfigured
            return result
        }
        // The token copy is readable only while the iPhone is unlocked: locked, nothing is tried.
        if keychain.status(ServerSettings.sharedAccount) == errSecInteractionNotAllowed {
            result.skipped = .locked
            return result
        }
        guard let settings = ServerSettings.loadShared(keychain), settings.isComplete,
              let server = settings.baseURL?.absoluteString else {
            result.skipped = .notConfigured
            return result
        }
        guard positions.existingEpoch != nil else {
            result.skipped = .notReady
            return result
        }
        let keys = positions.anchoredKeys().filter { key in
            HealthTypes.named(key)?.sampleType.map(WidgetSync.syncs) ?? false
        }
        guard !keys.isEmpty else {
            result.skipped = .notReady
            return result
        }
        let budget = WidgetSync.Budget()
        result = await WidgetSync.run(
            keys: WidgetSync.order(keys, from: UserDefaults.standard.string(forKey: nextKeyKey)),
            positions: positions,
            owner: {
                guard let s = ServerSettings.loadShared(keychain), s.isComplete, let epoch = positions.existingEpoch else { return nil }
                return s.connectionKey + ":" + epoch
            },
            pages: WidgetSync.HealthPages(maxBytes: budget.maxBytes),
            uploads: WidgetSync.Sender(settings: settings, device: await DeviceInfo.json()),
            budget: budget)
        if result.skipped == nil {
            let old = WidgetStore.load(WidgetRun.self, WidgetStore.runKey)
            let current = result.complete ? Date.now : (old?.server == server ? old?.current : nil)
            WidgetStore.save(WidgetRun(server: server, at: .now, uploaded: result.uploaded, outcome: result.outcome, current: current),
                             WidgetStore.runKey)
        }
        return result
    }
}

#Preview("Medium", as: .systemMedium) {
    StatusWidget()
} timeline: {
    StatusEntry(date: .now, status: WidgetStatus.make(
        WidgetSnapshot(server: "https://health.example.com", lastSuccess: .now.addingTimeInterval(-720)), probe: nil),
                host: "health.example.com", recovery: RecoverySummary.example)
}

#Preview("Small", as: .systemSmall) {
    StatusWidget()
} timeline: {
    StatusEntry(date: .now, status: WidgetStatus.make(
        WidgetSnapshot(server: "https://health.example.com", lastSuccess: .now.addingTimeInterval(-720)), probe: nil), host: "health.example.com")
    StatusEntry(date: .now, status: WidgetStatus.make(
        WidgetSnapshot(server: "https://health.example.com", lastSuccess: .now.addingTimeInterval(-43_000),
                       reachable: false, reachableChecked: .now), probe: nil), host: "health.example.com")
}
