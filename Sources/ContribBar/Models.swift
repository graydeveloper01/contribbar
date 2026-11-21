import Foundation

enum ContributionLevel: String, Decodable, CaseIterable, Sendable {
    case none = "NONE"
    case first = "FIRST_QUARTILE"
    case second = "SECOND_QUARTILE"
    case third = "THIRD_QUARTILE"
    case fourth = "FOURTH_QUARTILE"
}

struct ContributionDay: Decodable, Identifiable, Hashable, Sendable {
    let date: String  // yyyy-MM-dd, in the local timezone we query with
    let contributionCount: Int
    let contributionLevel: ContributionLevel

    var id: String { date }
    var day: Date { DayFormat.date(from: date) ?? .distantPast }
    var period: Period { Period(id: date, start: day, count: contributionCount, level: contributionLevel) }
}

/// Whether the panel and menu bar count by day or by week.
enum Granularity: String, CaseIterable, Identifiable {
    case daily, weekly

    static let key = "granularity"  // must match `UserDefaults.granularity`, which is observed via KVO
    var id: Self { self }
    var title: String { rawValue.capitalized }
    var unit: String { self == .daily ? "day" : "week" }
}

/// One bar or cell: a day, or a week (Sunday–Saturday) when counting weekly.
struct Period: Identifiable, Hashable, Sendable {
    let id: String  // yyyy-MM-dd of its first day
    let start: Date
    let count: Int
    let level: ContributionLevel
}

struct ContributionWeek: Decodable, Sendable {
    let contributionDays: [ContributionDay]
}

struct ContributionSnapshot: Sendable {
    let login: String
    let totalContributions: Int
    let fetchedAt: Date
    /// Chronological, contiguous days ending at local today (today is always present).
    let days: [ContributionDay]

    init(login: String, totalContributions: Int, weeks: [ContributionWeek], fetchedAt: Date) {
        self.login = login
        self.totalContributions = totalContributions
        self.fetchedAt = fetchedAt
        let today = DayFormat.string(fetchedAt)
        var days = weeks.flatMap(\.contributionDays).filter { $0.date <= today }
        if days.last?.date != today {
            days.append(ContributionDay(date: today, contributionCount: 0, contributionLevel: .none))
        }
        self.days = days

        // Weeks run Sunday–Saturday like GitHub's grid columns. A partial first week (the year's
        // window rarely starts on a Sunday) would look like a slow week, so it's left out.
        var columns = Self.weekColumns(of: days).map { $0.compactMap { $0 } }
        if columns.count > 1, columns[0].count < 7 { columns.removeFirst() }
        self.weekDays = columns
        let totals = columns.map { $0.reduce(0) { $0 + $1.contributionCount } }
        // GitHub only has daily levels, so weekly ones are quartiles of this year's active weeks —
        // a typical week for you looks typical whatever your volume. The current week is still filling up.
        let thresholds = Self.quartiles(of: totals.dropLast().filter { $0 > 0 })
        self.weeks = zip(columns, totals).map { days, total in
            Period(id: days[0].date, start: days[0].day, count: total, level: Self.level(total, thresholds))
        }
    }

    /// Complete weeks plus the current one, chronological; the last is always this week (so far).
    let weeks: [Period]
    private let weekDays: [[ContributionDay]]

    var today: ContributionDay { days[days.count - 1] }
    var yesterday: ContributionDay? { days.dropLast().last }

    func last(_ n: Int) -> [ContributionDay] { Array(days.suffix(n)) }
    func lastWeeks(_ n: Int) -> [Period] { Array(weeks.suffix(n)) }

    func periods(_ granularity: Granularity) -> [Period] {
        granularity == .daily ? days.map(\.period) : weeks
    }

    var thisWeek: Period { weeks[weeks.count - 1] }

    /// Last week's total over the same weekdays this week has had so far (Sunday through today).
    var lastWeekToDate: Int? {
        guard weekDays.count > 1 else { return nil }
        let elapsed = weekDays[weekDays.count - 1].count
        return weekDays[weekDays.count - 2].prefix(elapsed).reduce(0) { $0 + $1.contributionCount }
    }

    /// Consecutive active days ending today — or yesterday, so a streak isn't "broken" before you've had a chance to commit today.
    /// Weekly: consecutive active weeks ending this week, or last week while this one is still empty.
    func currentStreak(_ granularity: Granularity) -> Int {
        var recent = periods(granularity).reversed()[...]
        if recent.first?.count == 0 { recent = recent.dropFirst() }
        return recent.prefix { $0.count > 0 }.count
    }

    func longestStreak(_ granularity: Granularity) -> Int {
        var best = 0, run = 0
        for period in periods(granularity) {
            run = period.count > 0 ? run + 1 : 0
            best = max(best, run)
        }
        return best
    }

    /// Days laid out GitHub-style: one column per week, Sunday at index 0. Padding cells are nil.
    var weekColumns: [[ContributionDay?]] { Self.weekColumns(of: days) }

    private static func weekColumns(of days: [ContributionDay]) -> [[ContributionDay?]] {
        guard let first = days.first else { return [] }
        let leading = Calendar.current.component(.weekday, from: first.day) - 1  // weekday 1 == Sunday
        let cells: [ContributionDay?] = Array(repeating: nil, count: leading) + days.map(Optional.some)
        return stride(from: 0, to: cells.count, by: 7).map { start in
            let week = Array(cells[start..<min(start + 7, cells.count)])
            return week + Array(repeating: nil, count: 7 - week.count)
        }
    }

    private static func quartiles(of values: [Int]) -> [Int] {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return [] }
        return [0.25, 0.5, 0.75].map { sorted[Int((Double(sorted.count - 1) * $0).rounded())] }
    }

    private static func level(_ count: Int, _ thresholds: [Int]) -> ContributionLevel {
        guard count > 0 else { return .none }
        guard thresholds.count == 3 else { return .second }  // no history to compare with yet
        if count <= thresholds[0] { return .first }
        if count <= thresholds[1] { return .second }
        if count <= thresholds[2] { return .third }
        return .fourth
    }
}

struct RangeStats {
    let total: Int
    let active: Int  // days or weeks with any contributions
    let average: Double
    let best: Period?

    init(_ periods: [Period]) {
        total = periods.reduce(0) { $0 + $1.count }
        active = periods.filter { $0.count > 0 }.count
        average = periods.isEmpty ? 0 : Double(total) / Double(periods.count)
        best = periods.max { $0.count < $1.count }.flatMap { $0.count > 0 ? $0 : nil }
    }
}

enum DayFormat {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func string(_ date: Date) -> String { formatter.string(from: date) }
    static func date(from string: String) -> Date? { formatter.date(from: string) }
}
