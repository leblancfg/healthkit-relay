import AppIntents
import SwiftUI
import WidgetKit

// The recovery layouts of the widget (StatusView switches to them when the server answered
// GET /v1/recovery): the score with its zone, a 5-day sparkline, the three inputs against
// their baseline, and the sync status as a footer.

struct RecoveryView: View {
    var entry: StatusEntry
    var recovery: RecoverySummary
    var family: WidgetFamily
    @Environment(\.widgetRenderingMode) private var renderingMode

    /// Colours only when the widget is drawn in full colour; tinted (iOS 18) and Lock Screen
    /// widgets get shapes and words instead.
    private var fullColor: Bool { renderingMode == .fullColor }
    private var day: RecoverySummary.Day? { recovery.latest }
    private var isToday: Bool { day?.date == recovery.today?.date }

    private func zoneColor(_ zone: RecoveryZone?) -> Color {
        guard fullColor, let zone else { return .primary }
        return zone.color
    }

    var body: some View {
        switch family {
        case .accessoryInline: inline
        case .accessoryRectangular: rectangular
        case .systemMedium, .systemLarge, .systemExtraLarge: medium
        default: small
        }
    }

    // MARK: Pieces

    private var scoreText: String { day?.currentScore.map(String.init) ?? "–" }

    /// "Recovery 61, good. Last 5 days: 40, 55, no score, 34, 61."
    private var accessibilitySummary: String {
        var s = "Recovery \(scoreText)"
        if let zone = day?.currentZone { s += ", \(zone.label.lowercased())" }
        if !isToday, let date = day?.date { s += ", from \(date)" }
        if day?.flags?.isEmpty == false { s += ", \(flagText)" }
        let history = recovery.days.map { $0.currentScore.map(String.init) ?? "no score" }.joined(separator: ", ")
        return s + ". Last \(recovery.days.count) days: \(history)."
    }

    private var flagText: String {
        (day?.flags ?? []).map { $0 == "temperature" ? "temperature up" : $0 == "respiratory_rate" ? "breathing rate up" : $0 }
            .joined(separator: ", ")
    }

    /// The zone in words, and why when a flag capped it.
    private var zoneLine: some View {
        HStack(spacing: 3) {
            if let zone = day?.currentZone {
                Text(zone.label)
                    .foregroundStyle(zoneColor(zone))
            }
            if day?.flags?.isEmpty == false {
                Image(systemName: "thermometer.medium")
                    .foregroundStyle(fullColor ? Color.orange : Color.primary)
                    .accessibilityHidden(true)
            }
            if !isToday {
                Text("yesterday")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption2.weight(.semibold))
        .lineLimit(1)
    }

    /// The sync status, small: "Synced 12 min ago", red when the server does not answer.
    private var footer: some View {
        let s = entry.status
        let tint: Color = switch s.level {
        case .ok, .idle: .secondary
        case .warning: .orange
        case .error: .red
        }
        return HStack(spacing: 3) {
            Image(systemName: s.level == .ok ? "arrow.triangle.2.circlepath" : s.symbol)
                .accessibilityHidden(true)
            if s.level == .ok, let last = s.lastSuccess {
                Text("Synced")
                Ago(date: last, short: true)
            } else {
                Text(s.shortTitle)
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 10))
        .foregroundStyle(fullColor ? tint : Color.secondary)
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    // MARK: Families

    private var medium: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Recovery")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(scoreText)
                        .font(.system(size: 38, weight: .bold, design: .rounded))
                        .foregroundStyle(zoneColor(day?.currentZone))
                        .widgetAccentable()
                        .minimumScaleFactor(0.7)
                    zoneLine
                }
                .frame(width: 78, alignment: .leading)
                RecoverySparkline(days: recovery.days, zones: recovery.zones, fullColor: fullColor, guides: true)
                    .frame(maxWidth: .infinity)
                    .frame(height: 58)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilitySummary)
            HStack(spacing: 10) {
                ForEach(RecoveryComponentRow.rows(day), id: \.key) { row in
                    ComponentChip(row: row, fullColor: fullColor)
                }
                Spacer(minLength: 0)
            }
            Spacer(minLength: 0)
            footer
        }
    }

    private var small: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Recovery")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(scoreText)
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                    .foregroundStyle(zoneColor(day?.currentZone))
                    .widgetAccentable()
                zoneLine
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilitySummary)
            RecoverySparkline(days: recovery.days, zones: recovery.zones, fullColor: fullColor, guides: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(true)
            footer
        }
    }

    private var rectangular: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Recovery")
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                Text(scoreText)
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .widgetAccentable()
                if let zone = day?.currentZone {
                    Text(zone.label)
                        .font(.caption2)
                        .lineLimit(1)
                }
            }
            RecoverySparkline(days: recovery.days, zones: recovery.zones, fullColor: false, guides: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.vertical, 4)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private var inline: some View {
        Text("Recovery \(scoreText)" + (day?.currentZone.map { " · \($0.label)" } ?? ""))
            .accessibilityLabel(accessibilitySummary)
    }
}

/// "HRV 58 ms ↑", tinted by how it compares with the baseline.
struct ComponentChip: View {
    var row: RecoveryComponentRow
    var fullColor: Bool

    private var tint: Color {
        guard fullColor else { return .primary }
        return switch row.trend {
        case .better: .green
        case .usual: .primary
        case .worse: .orange
        case .muchWorse: .red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(row.title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 2) {
                Text(row.value)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                if !row.arrow.isEmpty {
                    Image(systemName: row.arrow)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(tint)
                }
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.accessibility)
    }
}

/// The days' scores on a 0 to 100 scale, each dot and the segment leading to it in its day's
/// zone colour; today's dot larger. Days without a score leave a gap. Faint lines mark the
/// zone boundaries.
struct RecoverySparkline: View {
    var days: [RecoverySummary.Day]
    var zones: RecoverySummary.Zones
    var fullColor: Bool
    var guides: Bool

    private func color(_ zone: RecoveryZone?) -> Color {
        guard fullColor, let zone else { return .primary }
        return zone.color
    }

    var body: some View {
        GeometryReader { geo in
            let line = Sparkline.make(days, size: geo.size, inset: 4)
            ZStack {
                if guides {
                    ForEach([zones.green, zones.amber], id: \.self) { score in
                        let y = Sparkline.y(score, height: geo.size.height, inset: 4)
                        Path { p in
                            p.move(to: CGPoint(x: 0, y: y))
                            p.addLine(to: CGPoint(x: geo.size.width, y: y))
                        }
                        .stroke(Color.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                    }
                }
                ForEach(Array(line.segments.enumerated()), id: \.offset) { _, seg in
                    if let a = line.points[seg.0], let b = line.points[seg.1] {
                        Path { p in
                            p.move(to: CGPoint(x: a.x, y: a.y))
                            p.addLine(to: CGPoint(x: b.x, y: b.y))
                        }
                        .stroke(color(b.zone).opacity(fullColor ? 0.9 : 0.8), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    }
                }
                ForEach(Array(line.points.enumerated()), id: \.offset) { i, point in
                    if let point {
                        let last = i == line.points.count - 1
                        Circle()
                            .fill(color(point.zone))
                            .frame(width: last ? 7 : 4.5, height: last ? 7 : 4.5)
                            .position(x: point.x, y: point.y)
                            .widgetAccentable(last)
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }
}
