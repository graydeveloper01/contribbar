import SwiftUI

struct TodayView: View {
    let snapshot: ContributionSnapshot

    var body: some View {
        let today = snapshot.today
        let month = RangeStats(snapshot.last(30).map(\.period))

        SummaryLayout(
            caption: today.day.formatted(.dateTime.weekday(.wide).month(.wide).day()),
            count: today.contributionCount,
            level: today.contributionLevel,
            countSuffix: today.contributionCount == 1 ? "contribution" : "contributions",
            comparisons: [
                snapshot.yesterday.map { Comparison(delta: today.contributionCount - $0.contributionCount, reference: "yesterday") },
                Comparison(
                    delta: Int((Double(today.contributionCount) - month.average).rounded()),
                    reference: "the 30-day average (\(month.average.formatted(.number.precision(.fractionLength(1)))))"
                ),
            ].compactMap { $0 },
            tiles: [
                .init(title: "Current streak", value: unitCount(snapshot.currentStreak(.daily), "day"), symbol: "flame.fill"),
                .init(title: "Longest streak (year)", value: unitCount(snapshot.longestStreak(.daily), "day"), symbol: "trophy.fill"),
                .init(title: "Active days (30d)", value: "\(month.active) / 30", symbol: "calendar"),
            ]
        )
    }
}

/// The weekly counterpart of Today: this week so far, judged against weeks rather than single days.
struct ThisWeekView: View {
    let snapshot: ContributionSnapshot

    var body: some View {
        let week = snapshot.thisWeek
        // The 12 weeks before this one, all complete, so the average isn't dragged down by a week in progress.
        let previousWeeks = Array(snapshot.weeks.dropLast().suffix(12))
        let previous = RangeStats(previousWeeks)
        let average = previous.average.formatted(.number.precision(.fractionLength(1)))
        let toGo = Int((previous.average - Double(week.count)).rounded(.up))

        SummaryLayout(
            caption: "Week of \(week.start.formatted(.dateTime.month(.wide).day()))",
            count: week.count,
            level: week.level,
            countSuffix: week.count == 1 ? "contribution so far" : "contributions so far",
            comparisons: [
                snapshot.lastWeekToDate.map { Comparison(delta: week.count - $0, reference: "this point last week") },
                // A week in progress shouldn't read as "fewer than average" — show what's left to get there.
                toGo > 0
                    ? Comparison(delta: 0, text: "\(toGo) to go to reach your 12-week average (\(average))", symbol: "flag")
                    : Comparison(delta: 1, text: "Already at your 12-week average (\(average))", symbol: "checkmark"),
            ].compactMap { $0 },
            tiles: [
                .init(title: "Current streak", value: unitCount(snapshot.currentStreak(.weekly), "week"), symbol: "flame.fill"),
                .init(title: "Longest streak (year)", value: unitCount(snapshot.longestStreak(.weekly), "week"), symbol: "trophy.fill"),
                .init(title: "Active weeks (12w)", value: "\(previous.active) / \(previousWeeks.count)", symbol: "calendar"),
            ]
        )
    }
}

struct Comparison {
    let delta: Int
    let text: String
    let symbol: String

    init(delta: Int, text: String, symbol: String) {
        self.delta = delta
        self.text = text
        self.symbol = symbol
    }

    init(delta: Int, reference: String) {
        self.delta = delta
        (symbol, text) = switch delta {
        case 0: ("equal", "Same as \(reference)")
        case 1...: ("arrow.up.right", "\(delta) more than \(reference)")
        default: ("arrow.down.right", "\(-delta) fewer than \(reference)")
        }
    }
}

/// Big count on the left with comparisons beneath it, stat tiles on the right.
private struct SummaryLayout: View {
    struct Tile {
        let title: String
        let value: String
        let symbol: String
    }

    let caption: String
    let count: Int
    let level: ContributionLevel
    let countSuffix: String
    let comparisons: [Comparison]
    let tiles: [Tile]
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 8) {
                Text(caption)
                    .foregroundStyle(.secondary)

                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(palette.color(level))
                        .frame(width: 22, height: 22)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 4 }
                    Text("\(count)")
                        .font(.system(size: 64, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Text(countSuffix)
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }

                ForEach(comparisons, id: \.text) { comparison in
                    Label(comparison.text, systemImage: comparison.symbol)
                        .font(.callout)
                        .foregroundStyle(comparison.delta > 0 ? AnyShapeStyle(palette.accent) : AnyShapeStyle(.secondary))
                }
            }

            Spacer(minLength: 0)

            VStack(spacing: 8) {
                ForEach(tiles, id: \.title) { StatTile(title: $0.title, value: $0.value, symbol: $0.symbol) }
            }
            .frame(width: 220)
        }
    }
}

func unitCount(_ n: Int, _ unit: String) -> String { n == 1 ? "1 \(unit)" : "\(n) \(unit)s" }
