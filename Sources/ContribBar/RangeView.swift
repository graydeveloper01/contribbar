import Charts
import SwiftUI

/// Shared view for the range tabs (7 or 30 days, 12 or 26 weeks): summary tiles plus a hoverable bar chart.
struct RangeView: View {
    enum Kind {
        case days7, days30, weeks12, weeks26

        var granularity: Granularity { self == .days7 || self == .days30 ? .daily : .weekly }
        /// Label every nth bar on the x-axis, counting back from the latest.
        var labelEvery: Int {
            switch self {
            case .days7: 1
            case .days30: 5
            case .weeks12: 2
            case .weeks26: 4
            }
        }
        /// Counts above the bars, where there's room for them.
        var showsValues: Bool { self == .days7 || self == .weeks12 }
        var axisFormat: Date.FormatStyle {
            self == .days7 ? .dateTime.weekday(.abbreviated) : .dateTime.month(.abbreviated).day()
        }
    }

    let periods: [Period]
    let kind: Kind
    @State private var hoveredKey: String?
    @Environment(\.palette) private var palette

    private var hovered: Period? {
        periods.first { $0.id == hoveredKey }
    }

    private var unit: String { kind.granularity.unit }

    var body: some View {
        let stats = RangeStats(periods)
        let yMax = max(Int((Double(stats.best?.count ?? 0) * 1.2).rounded(.up)), 4)

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                StatTile(title: "Total", value: stats.total.formatted(), symbol: "sum")
                StatTile(
                    title: kind.granularity == .daily ? "Daily average" : "Weekly average",
                    value: stats.average.formatted(.number.precision(.fractionLength(1))),
                    symbol: "chart.line.uptrend.xyaxis"
                )
                StatTile(title: "Active \(unit)s", value: "\(stats.active) / \(periods.count)", symbol: "calendar")
                StatTile(title: "Best \(unit)", value: bestLabel(stats.best), symbol: "star.fill")
            }

            Chart(periods) { period in
                BarMark(
                    x: .value("Period", period.id),  // categorical, so labels center under bars
                    y: .value("Contributions", period.count)
                )
                .foregroundStyle(palette.color(period.level == .none ? .first : period.level))
                .cornerRadius(3)
                .opacity(hovered == nil || hovered == period ? 1 : 0.45)
                .annotation(position: .top, spacing: 2) {
                    if kind.showsValues && period.count > 0 {
                        // Explicit (non-vibrant) color: `.secondary` washes out over Liquid Glass.
                        Text("\(period.count)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }
                }
            }
            .chartYScale(domain: 0...yMax)
            .chartXSelection(value: $hoveredKey)
            .chartXAxis { xAxis }
            .frame(height: 140)

            Group {
                if let period = hovered {
                    Text(hoverLabel(period))
                } else {
                    Text("Hover over a bar for details")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    private var xAxis: some AxisContent {
        // Category axes label every value regardless of `values:`, so filter inside the label.
        let shown = Set(periods.reversed().enumerated().filter { $0.offset % kind.labelEvery == 0 }.map(\.element.id))
        return AxisMarks { value in
            AxisValueLabel {
                if let key = value.as(String.self), shown.contains(key), let date = DayFormat.date(from: key) {
                    // Fixed size: the latest label, centered under the last bar, would otherwise be cut short ("2…").
                    Text(date, format: kind.axisFormat).fixedSize()
                }
            }
        }
    }

    private func hoverLabel(_ period: Period) -> String {
        let count = period.count.contributionsLabel
        switch kind.granularity {
        case .daily:
            return "\(count) on \(period.start.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()))"
        case .weekly:
            if period == periods.last { return "\(count) so far this week" }
            return "\(count) in the week of \(period.start.formatted(.dateTime.month(.abbreviated).day()))"
        }
    }

    private func bestLabel(_ period: Period?) -> String {
        guard let period else { return "–" }
        return "\(period.count) · \(period.start.formatted(kind.axisFormat))"
    }
}
