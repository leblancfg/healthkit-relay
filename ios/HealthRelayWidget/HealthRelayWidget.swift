import AppIntents
import SwiftUI
import WidgetKit

// The status widget: when Health Relay last uploaded, and whether the server answers, on the
// Home Screen and the Lock Screen, with a Sync button. It reads what the app wrote to the App
// Group (WidgetSnapshot) and checks the server itself at each reload (ServerProbe, no token),
// so a server that stops answering (a VPN turned off) shows even when the app has not run.
// It reads no Health data: syncing stays in the app (SyncNowIntent runs there).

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
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Health Relay")
        .description("When your Health data last reached your server, and whether the server answers.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular, .accessoryCircular, .accessoryInline])
    }
}

struct StatusProvider: TimelineProvider {
    /// WidgetKit asks again after this; it spreads reloads over a daily budget (40 to 70 for
    /// a widget seen often), so this is a wish, not a schedule.
    static let reloadAfter: TimeInterval = 30 * 60
    /// The server is checked again only after this: reloads can come close together.
    static let probeEvery: TimeInterval = 10 * 60

    func placeholder(in context: Context) -> StatusEntry {
        StatusEntry(date: .now, status: WidgetStatus(level: .ok, title: "Uploaded", detail: "Syncing in the background",
                                                     lastSuccess: .now.addingTimeInterval(-12 * 60), symbol: "checkmark.circle.fill"),
                    host: "health.example.com")
    }

    func getSnapshot(in context: Context, completion: @escaping (StatusEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : entry(probe: WidgetStore.load(WidgetProbe.self, WidgetStore.probeKey)))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StatusEntry>) -> Void) {
        Task {
            let probe = await Self.probeIfDue()
            let now = Date.now
            let first = entry(probe: probe, now: now)
            // A second entry for when the last upload turns stale, so the widget turns orange
            // on time without a reload.
            var entries = [first]
            if first.status.level == .ok, let last = first.status.lastSuccess {
                let stale = last.addingTimeInterval(WidgetStatus.staleAfter + 1)
                if stale > now { entries.append(entry(probe: probe, now: stale)) }
            }
            completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(Self.reloadAfter))))
        }
    }

    private func entry(probe: WidgetProbe?, now: Date = .now) -> StatusEntry {
        let snapshot = WidgetStore.load(WidgetSnapshot.self, WidgetStore.snapshotKey)
        let host = snapshot?.server.flatMap { URL(string: $0)?.host() }
        return StatusEntry(date: now, status: WidgetStatus.make(snapshot, probe: probe, now: now), host: host)
    }

    /// Checks the server unless it was checked lately; returns the newest probe.
    static func probeIfDue(now: Date = .now) async -> WidgetProbe? {
        let old = WidgetStore.load(WidgetProbe.self, WidgetStore.probeKey)
        guard let server = WidgetStore.load(WidgetSnapshot.self, WidgetStore.snapshotKey)?.server else { return old }
        if let old, old.server == server, now.timeIntervalSince(old.checked) < probeEvery { return old }
        guard let reachable = await ServerProbe.check(server) else { return old }
        let probe = WidgetProbe(server: server, reachable: reachable, checked: .now)
        WidgetStore.save(probe, WidgetStore.probeKey)
        return probe
    }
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
