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
            VStack(alignment: .leading, spacing: 2) {
                header
                if let day, let when = RecoveryText.when(day, timeZone: recovery.tz, now: now) {
                    Text(when)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if let day {
                if typeSize.isAccessibilitySize { stackedInputs(day) } else { inputs(day) }
                if let note = RecoveryText.flagNote(day, zones: recovery.zones, timeZone: recovery.tz, now: now) {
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

    /// The title, score and zone on one line; at the largest text sizes, the score below.
    private var header: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))
        return HStack(alignment: typeSize.isAccessibilitySize ? .top : .center) {
            layout {
                Text("Recovery")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if let day, let score = day.currentScore {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(score)")
                            .font(.system(.largeTitle, design: .rounded, weight: .bold))
                            .monospacedDigit()
                        if let zone = day.currentZone {
                            Text(zone.label)
                                .font(.headline)
                                .foregroundStyle(zone.textColor)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            Spacer(minLength: 8)
            Button { showInfo = true } label: {
                Image(systemName: "info.circle")
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("How the recovery score works")
            .accessibilityIdentifier("recovery.info")
            // A full-size target without a taller card.
            .padding(.vertical, -12)
        }
    }

    /// A column of figures that adds up to the score. VoiceOver reads each row once, from its
    /// first cell: a modifier on a GridRow would apply to every cell.
    private func inputs(_ day: RecoverySummary.Day) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
            ForEach(RecoveryInput.list(day, timeZone: recovery.tz)) { input in
                GridRow {
                    Text(input.title)
                        .foregroundStyle(input.isStart ? .secondary : .primary)
                        .gridCellColumns(input.isStart ? 2 : 1)
                        .accessibilityLabel(input.accessibility)
                    if !input.isStart {
                        Text(input.value)
                            .foregroundStyle(.secondary)
                            .gridColumnAlignment(.trailing)
                            .accessibilityHidden(true)
                    }
                    if let points = input.points {
                        PointsBar(points: input.isStart ? 0 : points)
                        figure(input, points)
                            .gridColumnAlignment(.trailing)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .font(.subheadline)
        .monospacedDigit()
    }

    /// The same for the largest text sizes: the value under the title, and no bars.
    private func stackedInputs(_ day: RecoverySummary.Day) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(RecoveryInput.list(day, timeZone: recovery.tz)) { input in
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(input.title)
                        Spacer(minLength: 8)
                        if let points = input.points { figure(input, points) }
                    }
                    if !input.value.isEmpty { Text(input.value).foregroundStyle(.secondary) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(input.accessibility)
            }
        }
        .font(.subheadline)
        .monospacedDigit()
    }

    private func figure(_ input: RecoveryInput, _ points: Int) -> some View {
        Text(input.isStart ? "\(points)" : RecoveryText.signed(points))
            .fontWeight(input.isStart ? .regular : .medium)
            .foregroundStyle(input.isStart ? .secondary : .primary)
    }
}

/// Points as a bar from a centre line: right adds to the score, left takes from it. Every bar
/// has the same scale, so their lengths compare.
struct PointsBar: View {
    var points: Int

    /// What HRV or heart rate adds at 3 standard deviations. With an input missing the others
    /// count for more and can pass it; the bar then stops at the edge.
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
                .fill(Color.primary.opacity(0.55))
                .frame(width: span.width, height: 8)
                .offset(x: span.x, y: (geo.size.height - 8) / 2)
            Rectangle()
                .fill(Color.secondary)
                .frame(width: 1, height: geo.size.height)
                .offset(x: geo.size.width / 2 - 0.5)
        }
        .frame(minWidth: 40, maxWidth: .infinity)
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
    /// The typical night's 50, which the others add to or take from.
    var isStart: Bool { id == "start" }

    static func list(_ day: RecoverySummary.Day, timeZone: String) -> [RecoveryInput] {
        let rows = RecoveryComponentRow.order.compactMap { key -> RecoveryInput? in
            guard let c = day.components?[key] else { return nil }
            let row = RecoveryComponentRow.make(key, c)
            return RecoveryInput(id: key, title: row.title, value: row.value, points: c.points,
                                 accessibility: c.points == nil ? row.accessibility : row.spoken + spoken(c.points))
        }
        // Without points there is nothing to add up.
        guard rows.contains(where: { $0.points != nil }) else { return rows }
        var out = [RecoveryInput(id: "start", title: "Typical night", value: "", points: 50,
                                 accessibility: "A typical night, 50 points")] + rows
        if let update = day.updates?.last {
            let time = RecoveryText.time(update.at, timeZone: timeZone) ?? ""
            out.append(RecoveryInput(id: "day", title: "Daytime", value: "to \(time)", points: update.points,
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

    /// The hour of an update ("4 PM"), in the zone the server computed in.
    static func time(_ rfc3339: String, timeZone: String, locale: Locale = .current) -> String? {
        guard let date = try? Date(rfc3339, strategy: .iso8601) else { return nil }
        return hour(date, TimeZone(identifier: timeZone) ?? .current, locale)
    }

    /// An hour of the day the way the reader's region writes it.
    static func hour(_ h: Int, locale: Locale = .current) -> String {
        hour(Date(timeIntervalSince1970: Double(h) * 3600), .gmt, locale)
    }

    private static func hour(_ date: Date, _ zone: TimeZone, _ locale: Locale) -> String {
        var style = Date.FormatStyle(locale: locale).hour()
        style.timeZone = zone
        return date.formatted(style)
    }

    /// What the score is of, when it is not simply this morning's.
    static func when(_ day: RecoverySummary.Day, timeZone: String, now: Date) -> String? {
        let calendar = Self.calendar(timeZone)
        func key(_ d: Date) -> String { dayKey(d, calendar) }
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

    /// Why a score in the Good range is rated Fair, or what else was unusual that night.
    static func flagNote(_ day: RecoverySummary.Day, zones: RecoverySummary.Zones, timeZone: String, now: Date) -> String? {
        let names = (day.flags ?? []).compactMap { ["temperature": "wrist temperature", "respiratory_rate": "breathing rate"][$0] }
        guard !names.isEmpty else { return nil }
        let what = names.joined(separator: " and ") + (names.count == 1 ? " was" : " were") + " higher than usual"
        if day.currentZone == .amber, let score = day.currentScore, score >= zones.green { return "Rated Fair because \(what)." }
        let night = day.date == dayKey(now, calendar(timeZone)) ? "last night" : "that night"
        return what.prefix(1).uppercased() + what.dropFirst() + " \(night)."
    }

    private static func calendar(_ timeZone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZone) ?? .current
        return calendar
    }

    /// YYYY-MM-DD, as the server names days.
    private static func dayKey(_ d: Date, _ calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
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
            Text("A typical night for you is 50. Each input adds points or takes some away, depending on how last night compares with your last 60 days.")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 12) {
                input("Heart rate variability (HRV)", "40%", "All readings from the 24 hours before you woke. Higher than usual adds points.")
                input("Sleeping heart rate", "40%", "The low end of your heart rate while asleep, or your resting heart rate if there is none. Lower than usual adds points.")
                input("Sleep", "20%", "Compared with 7 hours, not with your other nights.")
                Text("If one is missing, the others count for more.")
                    .foregroundStyle(.secondary)
            }
            section("During the day", "At \(RecoveryText.hour(12)), \(RecoveryText.hour(16)) and \(RecoveryText.hour(20)), your heart rate over the last 4 hours and your HRV since waking are compared with the same time on your last 60 days. This moves the morning score by 15 points at most, because daytime readings say less about recovery than the night does. Without enough readings, the score stays as it was.")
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
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func section(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}
