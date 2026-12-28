import SwiftUI

// The recovery score on the home screen: the score now, and what each input adds to it or
// takes from it. The info button opens RecoveryInfoView, the method in plain words.

struct RecoveryCard: View {
    var recovery: RecoverySummary
    var now = Date.now
    @State private var showInfo = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var day: RecoverySummary.Day? { recovery.latest }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Recovery")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button { showInfo = true } label: {
                    Image(systemName: "info.circle")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("How the recovery score works")
                .accessibilityIdentifier("recovery.info")
                // A full-size target without a taller card.
                .padding(-12)
            }
            if let day, let score = day.currentScore {
                scoreLine(day, score)
                inputs(day)
                if let note = RecoveryText.flagNote(day.flags) {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(RecoveryText.noScore(recovery))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .sheet(isPresented: $showInfo) { RecoveryInfoView(zones: recovery.zones) }
    }

    private func scoreLine(_ day: RecoverySummary.Day, _ score: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(score)")
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
                .monospacedDigit()
            if let zone = day.currentZone {
                Text(zone.label)
                    .font(.headline)
                    .foregroundStyle(zone.color)
            }
            Spacer(minLength: 8)
            if let when = RecoveryText.when(day, timeZone: recovery.tz, now: now) {
                Text(when)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func inputs(_ day: RecoverySummary.Day) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
            ForEach(RecoveryInput.list(day, timeZone: recovery.tz)) { input in
                GridRow {
                    Text(input.title)
                    Text(input.value)
                        .foregroundStyle(.secondary)
                        .gridColumnAlignment(.trailing)
                    if let points = input.points {
                        // At the largest text sizes the words need the room.
                        if !typeSize.isAccessibilitySize {
                            PointsBar(points: points)
                        }
                        Text(RecoveryText.signed(points))
                            .fontWeight(.medium)
                            .gridColumnAlignment(.trailing)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(input.accessibility)
            }
        }
        .font(.subheadline)
        .monospacedDigit()
    }
}

/// Points as a bar from a centre line: right adds to the score, left takes from it. Every bar
/// has the same scale, so their lengths compare.
struct PointsBar: View {
    var points: Int

    /// The most one input can add or take (HRV or heart rate at 3 standard deviations).
    static let limit = 32.0

    /// The bar's start and width in a view this wide.
    static func span(_ points: Int, width: Double) -> (x: Double, width: Double) {
        let half = width / 2
        let w = half * min(1, abs(Double(points)) / limit)
        return (points < 0 ? half - w : half, w)
    }

    var body: some View {
        GeometryReader { geo in
            let span = Self.span(points, width: geo.size.width)
            Rectangle()
                .fill(points < 0 ? Color.orange : Color.green)
                .frame(width: span.width, height: 8)
                .offset(x: span.x, y: (geo.size.height - 8) / 2)
            Rectangle()
                .fill(Color.secondary)
                .frame(width: 1, height: geo.size.height)
                .offset(x: geo.size.width / 2 - 0.5)
        }
        .frame(minWidth: 60, maxWidth: .infinity)
        .frame(height: 16)
        .accessibilityHidden(true)
    }
}

/// One row of the card.
struct RecoveryInput: Identifiable, Equatable {
    var id: String
    var title: String
    var value: String
    /// nil from a server that does not send points.
    var points: Int?
    var accessibility: String

    static func list(_ day: RecoverySummary.Day, timeZone: String) -> [RecoveryInput] {
        var out = RecoveryComponentRow.order.compactMap { key -> RecoveryInput? in
            guard let c = day.components?[key] else { return nil }
            let row = RecoveryComponentRow.make(key, c)
            return RecoveryInput(id: key, title: row.title, value: row.value, points: c.points,
                                 accessibility: row.accessibility + spoken(c.points))
        }
        if let update = day.updates?.last {
            let time = RecoveryText.time(update.at, timeZone: timeZone) ?? ""
            out.append(RecoveryInput(id: "day", title: "Daytime", value: time, points: update.points,
                                     accessibility: "Daytime, up to \(time)" + spoken(update.points)))
        }
        return out
    }

    private static func spoken(_ points: Int?) -> String {
        guard let points else { return "" }
        let unit = abs(points) == 1 ? "point" : "points"
        return points == 0 ? ", no change" : points > 0 ? ", adds \(points) \(unit)" : ", takes away \(-points) \(unit)"
    }
}

enum RecoveryText {
    /// "+6", "−4" with a real minus sign, "0".
    static func signed(_ points: Int) -> String {
        points > 0 ? "+\(points)" : points < 0 ? "\u{2212}\(-points)" : "0"
    }

    /// The hour of an update, in the zone the server computed in.
    static func time(_ rfc3339: String, timeZone: String, locale: Locale = .current) -> String? {
        guard let date = try? Date(rfc3339, strategy: .iso8601) else { return nil }
        var style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale)
        style.timeZone = TimeZone(identifier: timeZone) ?? .current
        return date.formatted(style)
    }

    /// What the score is of, when it is not simply this morning's.
    static func when(_ day: RecoverySummary.Day, timeZone: String, now: Date) -> String? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZone) ?? .current
        func key(_ d: Date) -> String {
            let c = calendar.dateComponents([.year, .month, .day], from: d)
            return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        }
        if day.date == key(now) {
            guard let morning = day.score, day.updates?.isEmpty == false else { return nil }
            return "\(morning) this morning"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), day.date == key(yesterday) { return "Yesterday" }
        for back in 2..<14 {
            if let d = calendar.date(byAdding: .day, value: -back, to: now), day.date == key(d) {
                var style = Date.FormatStyle().weekday(.wide)
                style.timeZone = calendar.timeZone
                return d.formatted(style)
            }
        }
        return day.date
    }

    static func flagNote(_ flags: [String]?) -> String? {
        let names = (flags ?? []).compactMap { ["temperature": "wrist temperature", "respiratory_rate": "breathing rate"][$0] }
        guard !names.isEmpty else { return nil }
        let text = names.joined(separator: " and ")
        return text.prefix(1).uppercased() + text.dropFirst() + (names.count == 1 ? " was" : " were") + " higher than usual last night."
    }

    static func noScore(_ r: RecoverySummary) -> String {
        if r.days.contains(where: { $0.missing?.contains("baseline") == true }) {
            return "The first score comes after about two weeks of wearing Apple Watch to sleep."
        }
        return "No score for the last \(r.days.count) days. Wear Apple Watch to sleep to get one."
    }
}

// MARK: How it works

struct RecoveryInfoView: View {
    var zones: RecoverySummary.Zones
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                RecoveryInfoText(zones: zones)
                    .padding(20)
            }
            .navigationTitle("Recovery Score")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

struct RecoveryInfoText: View {
    var zones: RecoverySummary.Zones

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("The score compares last night with your own last 60 days. A typical night is 50. Each input adds points or takes some away, and the bars show how many.")
            VStack(alignment: .leading, spacing: 12) {
                input("Heart rate variability (HRV)", "40%", "All readings from the 24 hours before you woke. Higher than usual adds points.")
                input("Sleeping heart rate", "40%", "The low end of your heart rate while asleep, or your resting heart rate if there is none. Lower than usual adds points.")
                input("Sleep", "20%", "Hours asleep, compared with 7 hours.")
            }
            section("During the day", "At 12:00, 16:00 and 20:00, your heart rate and HRV since waking are compared with the same time on other days. This moves the morning score by 15 points at most, because daytime readings say less about recovery than the night does. Without enough readings, the score stays as it was.")
            section("Good, Fair and Low", "Good is \(zones.green) or more, Fair is \(zones.amber) to \(zones.green - 1), and Low is under \(zones.amber). If your wrist temperature or breathing rate was clearly higher than usual overnight, the score is rated Fair at best.")
            Text("The score is not medical advice, and single days vary a lot.")
                .foregroundStyle(.secondary)
            Link("Full method and research", destination: Links.recovery)
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func input(_ title: String, _ weight: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline)
                Spacer(minLength: 8)
                Text(weight).foregroundStyle(.secondary).monospacedDigit()
            }
            Text(text)
        }
        .accessibilityElement(children: .combine)
    }

    private func section(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(text)
        }
    }
}
