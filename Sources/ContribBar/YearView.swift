import SwiftUI

/// The classic GitHub contribution grid, drawn in a Canvas with hover details. Weekly, each
/// column collapses into one tall cell for the week's total, keeping the same months and width.
struct YearView: View {
    let snapshot: ContributionSnapshot
    let granularity: Granularity
    let width: CGFloat

    @State private var hovered: ContributionDay?
    @State private var hoveredWeek: Period?
    @Environment(\.palette) private var palette

    private let gap: CGFloat = 2
    private let labelWidth: CGFloat = 28
    private let headerHeight: CGFloat = 16

    var body: some View {
        let columns = snapshot.weekColumns
        let cell = ((width - labelWidth) - gap * CGFloat(columns.count - 1)) / CGFloat(max(columns.count, 1))
        let step = cell + gap
        let height = headerHeight + step * 7 - gap
        let weekly = granularity == .weekly
        // Each grid column's week total; nil for the partial first column, which weeks leave out.
        let weekByColumn: [Period?] = {
            let byStart = Dictionary(uniqueKeysWithValues: snapshot.weeks.map { ($0.id, $0) })
            return columns.map { $0.compactMap { $0 }.first.flatMap { byStart[$0.date] } }
        }()

        VStack(alignment: .leading, spacing: 10) {
            Canvas { context, _ in
                // Month labels: at the first week column that starts in a new month.
                var lastMonth: Int?
                var lastLabelX = -CGFloat.infinity
                for (index, week) in columns.enumerated() {
                    guard let first = week.compactMap({ $0 }).first else { continue }
                    let month = Calendar.current.component(.month, from: first.day)
                    defer { lastMonth = month }
                    guard month != lastMonth else { continue }
                    let x = labelWidth + CGFloat(index) * step
                    guard x - lastLabelX > 26 else { continue }  // avoid overlapping a partial first month
                    lastLabelX = x
                    context.draw(
                        Text(first.day, format: .dateTime.month(.abbreviated))
                            .font(.caption2)
                            .foregroundStyle(.secondary),
                        at: CGPoint(x: x, y: 0),
                        anchor: .topLeading
                    )
                }

                if weekly {
                    for (col, week) in weekByColumn.enumerated() {
                        guard let week else { continue }
                        let rect = CGRect(x: labelWidth + CGFloat(col) * step, y: headerHeight, width: cell, height: step * 7 - gap)
                        let path = Path(roundedRect: rect, cornerRadius: 3)
                        context.fill(path, with: .color(palette.color(week.level)))
                        if week == hoveredWeek {
                            context.stroke(path, with: .color(.primary.opacity(0.8)), lineWidth: 1.5)
                        }
                    }
                    return
                }

                // Weekday labels on Mon/Wed/Fri rows, like GitHub.
                for (row, name) in [(1, "Mon"), (3, "Wed"), (5, "Fri")] {
                    context.draw(
                        Text(name).font(.caption2).foregroundStyle(.secondary),
                        at: CGPoint(x: 0, y: headerHeight + CGFloat(row) * step + cell / 2),
                        anchor: .leading
                    )
                }

                for (col, week) in columns.enumerated() {
                    for (row, day) in week.enumerated() {
                        guard let day else { continue }
                        let rect = CGRect(
                            x: labelWidth + CGFloat(col) * step,
                            y: headerHeight + CGFloat(row) * step,
                            width: cell,
                            height: cell
                        )
                        let path = Path(roundedRect: rect, cornerRadius: 2)
                        context.fill(path, with: .color(palette.color(day.contributionLevel)))
                        if day == hovered {
                            context.stroke(path, with: .color(.primary.opacity(0.8)), lineWidth: 1.5)
                        }
                    }
                }
            }
            .frame(width: width, height: height)
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    let col = Int(((point.x - labelWidth) / step).rounded(.down))
                    let row = Int(((point.y - headerHeight) / step).rounded(.down))
                    let inGrid = columns.indices.contains(col) && (0..<7).contains(row)
                    hovered = inGrid && !weekly ? columns[col][row] : nil
                    hoveredWeek = inGrid && weekly ? weekByColumn[col] : nil
                case .ended:
                    hovered = nil
                    hoveredWeek = nil
                }
            }

            HStack {
                Group {
                    if let day = hovered {
                        Text("\(day.contributionCount.contributionsLabel) on \(day.day, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day().year())")
                    } else if let week = hoveredWeek {
                        if week == snapshot.thisWeek {
                            Text("\(week.count.contributionsLabel) so far this week")
                        } else {
                            Text("\(week.count.contributionsLabel) in the week of \(week.start, format: .dateTime.month(.abbreviated).day().year())")
                        }
                    } else {
                        Text("Hover over a \(granularity.unit) for details")
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)

                Spacer()

                HStack(spacing: 3) {
                    Text("Less").padding(.trailing, 2)
                    ForEach(ContributionLevel.allCases, id: \.self) { level in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(palette.color(level))
                            .frame(width: 10, height: 10)
                    }
                    Text("More").padding(.leading, 2)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            let periods = snapshot.periods(granularity)
            HStack(spacing: 8) {
                StatTile(title: "Current streak", value: unitCount(snapshot.currentStreak(granularity), granularity.unit), symbol: "flame.fill")
                StatTile(title: "Longest streak", value: unitCount(snapshot.longestStreak(granularity), granularity.unit), symbol: "trophy.fill")
                StatTile(
                    title: "Active \(granularity.unit)s",
                    value: "\(RangeStats(periods).active) / \(periods.count)",
                    symbol: "calendar"
                )
            }
        }
    }
}
