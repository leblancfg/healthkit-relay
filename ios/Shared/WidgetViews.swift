import AppIntents
import SwiftUI
import WidgetKit

// The status widget's views, in Shared/ so the app's unit tests can render them
// (WidgetTests.testWidgetRenders); the widget extension shows them.

struct StatusEntry: TimelineEntry {
    var date: Date
    var status: WidgetStatus
    var host: String?
}

struct StatusView: View {
    var entry: StatusEntry
    /// Set to render one family outside a widget (WidgetTests); nil: the widget's own.
    var familyOverride: WidgetFamily?
    @Environment(\.widgetFamily) private var widgetFamily
    private var family: WidgetFamily { familyOverride ?? widgetFamily }

    private var tint: Color {
        switch entry.status.level {
        case .ok: .green
        case .warning: .orange
        case .error: .red
        case .idle: .secondary
        }
    }

    var body: some View {
        switch family {
        case .accessoryInline: inline
        case .accessoryCircular: circular
        case .accessoryRectangular: rectangular
        case .systemMedium: medium
        default: small
        }
    }

    /// "12 min ago", counted live by the system between reloads.
    @ViewBuilder private var lastUpload: some View {
        if let last = entry.status.lastSuccess {
            Text(last, style: .relative) + Text(" ago")
        } else {
            Text("Never")
        }
    }

    private var syncButton: some View {
        Button(intent: SyncNowIntent()) {
            Label("Sync", systemImage: "arrow.triangle.2.circlepath")
        }
        .tint(.accentColor)
    }

    private var small: some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: entry.status.symbol)
                .font(.title2)
                .foregroundStyle(tint)
            Text(entry.status.title)
                .font(.headline)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
            lastUpload
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            if entry.status.level != .idle {
                syncButton
                    .font(.caption)
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var medium: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: entry.status.symbol)
                .font(.largeTitle)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.status.title)
                    .font(.headline)
                Text(entry.status.detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                HStack(spacing: 4) {
                    Text("Last upload")
                    lastUpload
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                if let host = entry.host {
                    Text(host)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if entry.status.level != .idle {
                    syncButton
                        .font(.caption)
                        .buttonStyle(.bordered)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var rectangular: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Label(entry.status.title, systemImage: entry.status.symbol)
                    .font(.headline)
                    .widgetAccentable()
                    .lineLimit(1)
                lastUpload
                    .font(.caption)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if entry.status.level != .idle {
                Button(intent: SyncNowIntent()) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Sync now")
            }
        }
    }

    private var circular: some View {
        Button(intent: SyncNowIntent()) {
            ZStack {
                AccessoryWidgetBackground()
                VStack(spacing: 0) {
                    Image(systemName: entry.status.symbol)
                        .font(.title3)
                        .widgetAccentable()
                    if let last = entry.status.lastSuccess {
                        Text(last, style: .offset)
                            .font(.system(size: 9))
                            .multilineTextAlignment(.center)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                    }
                }
                .padding(4)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(entry.status.title). Sync now")
    }

    private var inline: some View {
        if let last = entry.status.lastSuccess, entry.status.level == .ok {
            return Text("Health Relay ") + Text(last, style: .relative)
        }
        return Text("Health Relay: \(entry.status.title)")
    }
}
