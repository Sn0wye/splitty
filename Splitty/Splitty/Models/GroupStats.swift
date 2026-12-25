//
//  GroupStats.swift
//  Splitty
//

import Foundation

/// Group spend and one member's share over one range, per leaf category. Worked out from the
/// rows on this device, so it works without a network and counts writes not sent yet. The
/// figures are the ones `GET /group/{id}/stats` gives for the same rows (`GroupStatsService`).
struct GroupStats: Codable, Equatable {
    let group: SpendStats
    let mine: SpendStats

    subscript(lens: ChartsLens) -> SpendStats {
        switch lens {
        case .group: group
        case .mine: mine
        }
    }
}

extension GroupStats {
    init(rows: [Expense], userId: Int, query: StatsQuery) {
        let calendar = RecurringDueDays.calendar(in: TimeZone(identifier: query.timeZone) ?? .current)
        let from = query.from.flatMap { Self.startOfDay($0, calendar: calendar) }
        let to = query.to.flatMap { Self.startOfDay($0, calendar: calendar) }
        let spent = rows.filter { row in
            guard row.type == .expense, let date = row.effectiveDate else { return false }
            if let from, date < from { return false }
            if let to, date >= to { return false }
            return true
        }

        group = SpendStats(rows: spent.map { ($0, Money.cents(from: $0.amount)) })
        let shares = spent.map { row -> (row: Expense, cents: Int) in
            let mine = row.splits.filter { $0.userId == userId }
            return (row, mine.reduce(0) { $0 + Money.cents(from: $1.amount) })
        }
        // Every split is positive, so zero means the member has none.
        mine = SpendStats(rows: shares.filter { $0.cents != 0 })
    }

    /// The instant a `yyyy-MM-dd` day starts. A midnight skipped by a daylight-saving jump is
    /// the first instant after it, and one that happens twice is the earlier, as on the server.
    static func startOfDay(_ day: String, calendar: Calendar) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
              let noon = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
        else { return nil }
        return calendar.startOfDay(for: noon)
    }
}

struct SpendStats: Codable, Equatable {
    @DecodedCents var totalCents: Int
    let expenseCount: Int
    /// Non-zero categories only, largest first.
    let categories: [CategoryStats]

    private enum CodingKeys: String, CodingKey {
        case totalCents = "total"
        case expenseCount, categories
    }
}

extension SpendStats {
    private static let topPerCategory = 5

    init(rows: [(row: Expense, cents: Int)]) {
        var categories: [CategoryStats] = []
        for (category, rows) in Dictionary(grouping: rows, by: \.row.category) {
            let largest = rows.map { row, cents in
                TopExpense(expenseId: row.id, description: row.description,
                           date: row.date ?? row.createdAt, amountCents: cents)
            }.sorted(by: TopExpense.ranksAbove)
            let stats = CategoryStats(
                category: category,
                totalCents: rows.reduce(0) { $0 + $1.cents },
                expenseCount: rows.count,
                top: Array(largest.prefix(Self.topPerCategory))
            )
            if stats.totalCents != 0 { categories.append(stats) }
        }
        // The largest first, ties by the name the API gives the category.
        categories.sort {
            if $0.totalCents != $1.totalCents { return $0.totalCents > $1.totalCents }
            return $0.category.rawValue < $1.category.rawValue
        }
        self.init(
            totalCents: rows.reduce(0) { $0 + $1.cents },
            expenseCount: rows.count,
            categories: categories
        )
    }
}

struct CategoryStats: Codable, Equatable {
    let category: ExpenseCategory
    @DecodedCents var totalCents: Int
    let expenseCount: Int
    /// This category's five largest expenses, which is enough to derive the top five
    /// overall or under any heading.
    let top: [TopExpense]

    private enum CodingKeys: String, CodingKey {
        case category
        case totalCents = "total"
        case expenseCount, top
    }

    init(category: ExpenseCategory, totalCents: Int, expenseCount: Int, top: [TopExpense]) {
        self.category = category
        _totalCents = DecodedCents(wrappedValue: totalCents)
        self.expenseCount = expenseCount
        self.top = top
    }

    /// A category this build does not know files under `general`, as it does on an
    /// expense, rather than failing the whole screen.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        category = (try? container.decode(ExpenseCategory.self, forKey: .category)) ?? .general
        _totalCents = try container.decode(DecodedCents.self, forKey: .totalCents)
        expenseCount = try container.decode(Int.self, forKey: .expenseCount)
        top = try container.decode([TopExpense].self, forKey: .top)
    }
}

struct TopExpense: Codable, Equatable {
    let expenseId: Int
    let description: String
    /// The effective date, `date ?? createdAt`, as the API serialized it.
    let date: String
    /// The full amount under group spend, the caller's split under share.
    @DecodedCents var amountCents: Int

    private enum CodingKeys: String, CodingKey {
        case expenseId, description, date
        case amountCents = "amount"
    }

    var effectiveDate: Date? { Expense.parseTimestamp(date) }

    /// The server's order: amount, then date, then id, all descending.
    static func ranksAbove(_ lhs: TopExpense, _ rhs: TopExpense) -> Bool {
        if lhs.amountCents != rhs.amountCents { return lhs.amountCents > rhs.amountCents }
        let lhsDate = lhs.effectiveDate ?? .distantPast
        let rhsDate = rhs.effectiveDate ?? .distantPast
        if lhsDate != rhsDate { return lhsDate > rhsDate }
        return rank(ofId: lhs.expenseId) > rank(ofId: rhs.expenseId)
    }

    /// An expense not sent yet has a negative id, lower for each newer one. It will get a
    /// higher id than any the server has given, so it ranks as the newest.
    private static func rank(ofId id: Int) -> Int { id < 0 ? Int.max / 2 - id : id }
}

/// Group = group spend, Mine = share.
enum ChartsLens: CaseIterable, Identifiable {
    case group
    case mine

    var id: Self { self }
}

/// A period as the stats route takes it: local dates, `to` exclusive, read in `timeZone`.
struct StatsQuery: Equatable {
    let from: String?
    let to: String?
    let timeZone: String
}

/// A named period, resolved to two local dates.
enum ChartsRange: CaseIterable, Identifiable {
    case month
    case threeMonths
    case year
    case allTime

    var id: Self { self }

    /// `calendar` must be Gregorian, since `YYYY-MM-DD` names Gregorian dates.
    func query(now: Date, calendar: Calendar) -> StatsQuery {
        let timeZone = calendar.timeZone.identifier
        let bounds: (from: Date, to: Date)? = switch self {
        case .month:
            monthBounds(now: now, calendar: calendar, monthsBack: 0)
        case .threeMonths:
            monthBounds(now: now, calendar: calendar, monthsBack: 2)
        case .year:
            calendar.dateInterval(of: .year, for: now).map { ($0.start, $0.end) }
        case .allTime:
            nil
        }

        guard let bounds else { return StatsQuery(from: nil, to: nil, timeZone: timeZone) }
        return StatsQuery(
            from: Self.localDate(bounds.from, calendar: calendar),
            to: Self.localDate(bounds.to, calendar: calendar),
            timeZone: timeZone
        )
    }

    private func monthBounds(now: Date, calendar: Calendar, monthsBack: Int) -> (from: Date, to: Date)? {
        guard let month = calendar.dateInterval(of: .month, for: now),
              let start = calendar.date(byAdding: .month, value: -monthsBack, to: month.start)
        else { return nil }
        return (start, month.end)
    }

    private static func localDate(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
