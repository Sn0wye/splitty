import Foundation
import Testing
@testable import Splitty

/// Charts figures worked out on this device must be the ones `GET /group/{id}/stats` gives
/// for the same rows, so the cases follow `GroupStatsTests.cs`.
struct LocalGroupStatsTests {
    private let allTime = StatsQuery(from: nil, to: nil, timeZone: "UTC")
    private let owner = 1
    private let guest = 2

    @Test func settlementsCountInNeitherHalf() {
        let rows = [
            expense(id: 1, cents: 2_000),
            TestExpense.make(id: 2, paidBy: 2, amount: 5, splitAmounts: [2: 5, 1: -5], type: .payment, category: .payment)
        ]

        let stats = GroupStats(rows: rows, userId: guest, query: allTime)

        #expect(stats.group.totalCents == 2_000)
        #expect(stats.group.expenseCount == 1)
        #expect(stats.mine.totalCents == 1_000)
        #expect(stats.mine.expenseCount == 1)
    }

    @Test func anExpenseYouHaveNoSplitInIsAbsentFromMine() {
        let rows = [
            expense(id: 1, cents: 2_500, guestShare: 0, category: .taxi),
            expense(id: 2, cents: 1_000, category: .groceries)
        ]

        let stats = GroupStats(rows: rows, userId: guest, query: allTime)

        #expect(stats.group.totalCents == 3_500)
        #expect(stats.mine.totalCents == 500)
        #expect(stats.mine.expenseCount == 1)
        #expect(stats.mine.categories.map(\.category) == [.groceries])
    }

    @Test func categoriesSortByTotalThenToken() {
        let rows = [
            expense(id: 1, cents: 2_000, category: .taxi),
            expense(id: 2, cents: 1_000, category: .taxi),
            expense(id: 3, cents: 5_000, category: .diningOut),
            expense(id: 4, cents: 3_000, category: .groceries)
        ]

        let stats = GroupStats(rows: rows, userId: owner, query: allTime).group

        #expect(stats.categories.map(\.category) == [.diningOut, .groceries, .taxi])
        #expect(stats.categories.last?.totalCents == 3_000)
        #expect(stats.categories.last?.expenseCount == 2)
    }

    @Test func topRanksByAmountThenDateThenIdAndStopsAtFive() {
        let earlier = "2026-08-13T12:00:00Z"
        let rows = [
            expense(id: 1, cents: 5_000, date: earlier),
            expense(id: 2, cents: 4_000, date: earlier),
            expense(id: 3, cents: 4_000),
            expense(id: 4, cents: 3_000),
            expense(id: 5, cents: 3_000),
            expense(id: 6, cents: 1_000)
        ]

        let category = GroupStats(rows: rows, userId: owner, query: allTime).group.categories[0]

        #expect(category.expenseCount == 6)
        #expect(category.totalCents == 20_000)
        #expect(category.top.map(\.expenseId) == [1, 3, 2, 5, 4])
    }

    // It gets a higher id than any stored one once it is sent.
    @Test func anExpenseNotSentYetRanksAsTheNewest() {
        let rows = [-1_000_001, 9, -1_000_000].map { expense(id: $0, cents: 3_000) }

        let category = GroupStats(rows: rows, userId: owner, query: allTime).group.categories[0]

        #expect(category.top.map(\.expenseId) == [-1_000_001, -1_000_000, 9])
    }

    @Test func mineRanksByYourShare() {
        let rows = [
            expense(id: 1, cents: 10_000, guestShare: 1_000),
            expense(id: 2, cents: 5_000, guestShare: 4_000)
        ]

        let stats = GroupStats(rows: rows, userId: guest, query: allTime)

        #expect(stats.group.categories[0].top.map(\.expenseId) == [1, 2])
        #expect(stats.mine.categories[0].top.map(\.expenseId) == [2, 1])
        #expect(stats.mine.categories[0].top.map(\.amountCents) == [4_000, 1_000])
    }

    @Test func fromIsInclusiveAndToExclusiveAtLocalMidnight() {
        let rows = [
            expense(id: 1, cents: 100, date: "2099-09-01T02:59:59Z"),
            expense(id: 2, cents: 200, date: "2099-09-01T03:00:00Z"),
            expense(id: 3, cents: 400, date: "2099-10-01T02:59:59Z"),
            expense(id: 4, cents: 800, date: "2099-10-01T03:00:00Z")
        ]
        let query = StatsQuery(from: "2099-09-01", to: "2099-10-01", timeZone: "America/Sao_Paulo")

        #expect(GroupStats(rows: rows, userId: owner, query: query).group.totalCents == 600)
    }

    /// São Paulo sprang forward at midnight on 4 November 2018: the day starts at 03:00Z.
    @Test func aMidnightSkippedByDaylightSavingIsTheFirstInstantAfterIt() {
        let rows = [
            expense(id: 1, cents: 100, date: "2018-11-04T02:59:59Z"),
            expense(id: 2, cents: 200, date: "2018-11-04T03:00:00Z")
        ]
        func total(from: String?, to: String?) -> Int {
            let query = StatsQuery(from: from, to: to, timeZone: "America/Sao_Paulo")
            return GroupStats(rows: rows, userId: owner, query: query).group.totalCents
        }

        #expect(total(from: "2018-11-04", to: nil) == 200)
        #expect(total(from: nil, to: "2018-11-04") == 100)
    }

    /// Havana goes back from 01:00 to 00:00 on 1 November 2026, so that midnight happens
    /// twice, at 04:00Z and at 05:00Z. The server takes the earlier.
    @Test func aMidnightThatHappensTwiceIsTheEarlier() {
        let rows = [
            expense(id: 1, cents: 100, date: "2026-11-01T03:59:59Z"),
            expense(id: 2, cents: 200, date: "2026-11-01T04:00:00Z")
        ]
        let query = StatsQuery(from: "2026-11-01", to: nil, timeZone: "America/Havana")

        #expect(GroupStats(rows: rows, userId: owner, query: query).group.totalCents == 200)
    }

    @Test func anUndatedExpenseIsFiledByItsCreationTime() {
        // `TestExpense.make` creates every row on 20 August 2026.
        let rows = [expense(id: 1, cents: 2_000, date: nil)]
        func total(from: String, to: String) -> Int {
            GroupStats(rows: rows, userId: owner, query: StatsQuery(from: from, to: to, timeZone: "UTC")).group.totalCents
        }

        #expect(total(from: "2026-08-20", to: "2026-08-21") == 2_000)
        #expect(total(from: "2026-08-21", to: "2026-08-22") == 0)
    }

    /// Paid by the owner, who takes whatever the guest does not. A guest share of zero leaves
    /// the guest without a split.
    private func expense(
        id: Int,
        cents: Int,
        guestShare: Int? = nil,
        category: ExpenseCategory = .general,
        date: String? = "2026-08-14T12:00:00Z"
    ) -> Expense {
        let share = guestShare ?? cents / 2
        var splits = [owner: Money.amount(cents: cents - share)]
        if share > 0 { splits[guest] = Money.amount(cents: share) }
        return TestExpense.make(id: id, paidBy: owner, amount: Money.amount(cents: cents),
                                splitAmounts: splits, category: category, date: date)
    }
}
