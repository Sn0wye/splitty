import Foundation
import Testing
@testable import Splitty

@MainActor
struct GroupSessionTests {
    @Test func seededOpenShowsHeaderWhileTimelineLoads() async throws {
        let data = ControlledGroupData()
        let store = GroupSessionStore(dataSource: { data.source() })
        let seed = group(id: 1, name: "From list", net: 725)
        let session = store.open(1, seed: seed)

        #expect(session.group?.name == "From list")
        #expect(session.group?.netBalanceCents == 725)
        #expect(session.members.count == seed.members.count)
        #expect(!session.hasLoadedExpenses)
        #expect(!session.isLoading)

        let load = session.appear()
        await data.waitForExpenseCall(1)
        #expect(!session.hasLoadedExpenses)
        #expect(!session.isLoading)
        data.release(call: 1)
        await load.value
        #expect(session.hasLoadedExpenses)
        #expect(data.groupCallCount == 1)
        #expect(data.expenseCallCount == 1)
        #expect(data.summaryCallCount == 1)
    }

    @Test func reopeningEarlierGroupShowsCachedRowsWhileRefreshing() async {
        let data = ControlledGroupData()
        data.expensesForCall = { call in
            [TestExpense.make(id: call, paidBy: 1, amount: 10, splitAmounts: [1: 10])]
        }
        let store = GroupSessionStore(dataSource: { data.source() })

        let first = store.open(1)
        let firstLoad = first.appear()
        await data.waitForExpenseCall(1)
        data.release(call: 1)
        await firstLoad.value

        let secondLoad = store.open(2).appear()
        await data.waitForExpenseCall(2)
        data.release(call: 2)
        await secondLoad.value

        let reopened = store.open(1)
        #expect(reopened === first)
        #expect(reopened.expenses.map(\.id) == [1])
        #expect(reopened.hasLoadedExpenses)

        let refresh = reopened.appear()
        await data.waitForExpenseCall(3)
        #expect(!reopened.isLoading)
        #expect(reopened.expenses.map(\.id) == [1])
        data.release(call: 3)
        await refresh.value
        #expect(reopened.expenses.map(\.id) == [3])
    }

    @Test func appHasTwoTabsAndOpeningAGroupPushesItOnGroups() {
        #expect(AppTab.allCases == [.groups, .settings])
        let appState = AppState(groupSessions: GroupSessionStore(defaults: isolatedDefaults(), dataSource: {
            ControlledGroupData().source()
        }))
        appState.setSignedInUser(700_124)
        appState.selectedTab = .settings
        appState.openGroup(1, seed: group(id: 1))
        #expect(appState.selectedTab == .groups)
        #expect(appState.groupsPath == [1])

        appState.openGroup(2, seed: group(id: 2))
        #expect(appState.groupsPath == [2])
        #expect(appState.currentGroupId == 2)
    }

    @Test func leavingAGroupPopsToTheListAndKeepsItsNotice() {
        let appState = AppState(groupSessions: GroupSessionStore(defaults: isolatedDefaults(), dataSource: {
            ControlledGroupData().source()
        }))
        appState.setSignedInUser(700_125)
        appState.openGroup(1, seed: group(id: 1))
        appState.exitGroup(1, message: "You left")
        #expect(appState.groupsPath.isEmpty)
        #expect(appState.selectedTab == .groups)
        #expect(appState.groupNotice == "You left")
        #expect(appState.exitedGroupId == 1)
        #expect(appState.currentGroupId == nil)

        appState.openGroup(2, seed: group(id: 2))
        #expect(appState.groupNotice == nil)
        appState.selectedTab = .settings
        appState.leaveUnavailableGroup(message: "Gone")
        #expect(appState.groupsPath.isEmpty)
        #expect(appState.selectedTab == .groups)
        #expect(appState.groupNotice == "Gone")
        #expect(appState.groupSessions.session(for: 2) == nil)

        appState.openGroup(3, seed: group(id: 3))
        appState.setSignedInUser(nil)
        #expect(appState.groupsPath.isEmpty)
        #expect(appState.currentGroupId == nil)
    }

    @Test func editedExpensePublishesReturnedFieldsBeforeReload() async {
        let data = ControlledGroupData()
        data.autoRelease = true
        let original = TestExpense.make(id: 7, paidBy: 1, amount: 10, splitAmounts: [1: 5, 2: 5])
        data.expensesForCall = { _ in [original] }
        let session = GroupSessionStore(dataSource: { data.source() }).open(1)
        await session.appear().value

        data.autoRelease = false
        let edited = Expense(
            id: 7, groupId: 1, paidBy: 2, amount: 25, description: "Train",
            type: .expense, category: .busTrain, splitMode: .custom,
            date: "2026-09-01T12:00:00Z", createdAt: original.createdAt,
            updatedAt: original.updatedAt, paidByUser: TestExpense.user(2),
            splits: [ExpenseSplit(id: 9, expenseId: 7, userId: 1, amount: 25,
                                  percentage: nil, user: TestExpense.user(1))]
        )
        data.expensesForCall = { call in call < 3 ? [original] : [edited] }
        let reload = session.report(.expenseEdited(edited))
        let published = session.expenses.first
        #expect(published?.amount == 25)
        #expect(published?.description == "Train")
        #expect(published?.paidBy == 2)
        #expect(published?.splits.map(\.userId) == [1])
        #expect(session.balancesPending)
        await data.waitForExpenseCall(2)
        data.release(call: 2)
        await reload.value
        #expect(session.expenses.first?.description == "Train")
        await data.waitForExpenseCall(3)
        data.release(call: 3)

        // Once a read confirms the edit, the row is the server's again.
        data.autoRelease = true
        data.cancelBalanceRetry = true
        await session.refresh()
        #expect(session.expenses.first?.description == "Train")
        data.expensesForCall = { _ in [original] }
        await session.refresh()
        #expect(session.expenses.first?.description == "Dinner")
    }

    @Test func editedPaymentPublishesAmountAndDateBeforeReload() async throws {
        let data = ControlledGroupData()
        data.autoRelease = true
        let row = TestExpense.make(id: 8, paidBy: 1, amount: 10,
                                   splitAmounts: [1: 10, 2: -10], type: .payment)
        data.expensesForCall = { _ in [row] }
        let session = GroupSessionStore(dataSource: { data.source() }).open(1)
        await session.appear().value

        data.autoRelease = false
        let date = try #require(Expense.parseTimestamp("2026-09-10T12:00:00Z"))
        let edited = Expense(
            id: row.id, groupId: row.groupId, paidBy: row.paidBy, amount: 25,
            description: row.description, type: row.type, category: row.category,
            splitMode: row.splitMode, date: "2026-09-10T12:00:00Z",
            createdAt: row.createdAt, updatedAt: row.updatedAt,
            paidByUser: row.paidByUser, splits: row.splits
        )
        data.expensesForCall = { call in call < 3 ? [row] : [edited] }
        let reload = session.report(.paymentEdited(id: 8, amountCents: 2_500, date: date))
        #expect(session.expenses.first?.amount == 25)
        #expect(session.expenses.first?.date == "2026-09-10T12:00:00Z")
        await data.waitForExpenseCall(2)
        data.release(call: 2)
        await reload.value
        #expect(session.expenses.first?.amount == 25)
        await data.waitForExpenseCall(3)
        data.release(call: 3)

        // Once a read confirms the edit, the row is the server's again.
        data.autoRelease = true
        data.cancelBalanceRetry = true
        await session.refresh()
        #expect(session.expenses.first?.amount == 25)
        data.expensesForCall = { _ in [row] }
        await session.refresh()
        #expect(session.expenses.first?.amount == 10)
    }

    @Test(arguments: [404, 500])
    func deleteRemovesImmediatelyAndEitherKeepsGoneOrRestoresWithError(status: Int) async {
        let data = ControlledGroupData()
        data.autoRelease = true
        data.holdDelete = true
        data.deleteError = APIError.httpError(status, message: nil)
        let row = TestExpense.make(id: 7, paidBy: 1, amount: 10, splitAmounts: [1: 10])
        data.expensesForCall = { _ in [row] }
        let session = GroupSessionStore(dataSource: { data.source() }).open(1)
        await session.appear().value

        let deletion = session.delete(row)
        #expect(session.expenses.isEmpty)
        await data.waitForDeleteCall()
        #expect(data.expenseDeleteCount == 1)
        #expect(data.paymentDeleteCount == 0)
        data.releaseDelete()
        let succeeded = await deletion.value
        #expect(succeeded == (status == 404 ? .alreadyGone : .failed(APIError.httpError(500, message: nil).displayMessage)))
        #expect(session.expenses.map(\.id) == (status == 404 ? [] : [7]))
        #expect((session.actionErrorMessage == nil) == (status == 404))
    }

    @Test func settlementDeleteUsesItsRouteAndPendingRowsCannotDelete() async {
        let data = ControlledGroupData()
        data.autoRelease = true
        let row = TestExpense.make(id: 8, paidBy: 1, amount: 10,
                                   splitAmounts: [1: 10, 2: -10], type: .payment)
        data.expensesForCall = { _ in [row] }
        let session = GroupSessionStore(dataSource: { data.source() }).open(1)
        await session.appear().value
        #expect(await session.delete(row).value == .deleted)
        #expect(data.paymentDeleteCount == 1)
        #expect(data.expenseDeleteCount == 0)

        session.report(.paymentRecorded(payerId: 1, payeeId: 2, amountCents: 500,
                                        date: Date(), currentUserId: 1))
        guard let pending = session.expenses.first(where: session.isPendingPayment) else {
            Issue.record("Expected a pending payment")
            return
        }
        #expect(await session.delete(pending).value == .failed(L10n.Errors.generic))
        #expect(data.paymentDeleteCount == 1)
    }

    @Test func aChartsRowAbsentFromTheTimelineStillUsesSessionDelete() async {
        let data = ControlledGroupData()
        data.autoRelease = true
        let session = GroupSessionStore(dataSource: { data.source() }).open(1)
        await session.appear().value
        let fetched = TestExpense.make(id: 91, paidBy: 1, amount: 10, splitAmounts: [1: 10])

        #expect(await session.delete(fetched).value == .deleted)
        #expect(data.expenseDeleteCount == 1)
        #expect(data.paymentDeleteCount == 0)
        #expect(session.expenses.isEmpty)
    }

    @Test func settledCacheGetsASettleUpDebtReadThroughTheSession() async throws {
        let data = ControlledGroupData()
        data.autoRelease = true
        data.summaryForCall = { call in
            GroupBalanceSummary(
                simplifiedDebts: [SimplifiedDebt(
                    from: DebtMember(id: 1, name: "You", avatarUrl: ""),
                    to: DebtMember(id: 2, name: "Bob", avatarUrl: ""),
                    amountCents: call == 1 ? 1_000 : 2_000
                )],
                balancesPending: false
            )
        }
        let session = GroupSessionStore(dataSource: { data.source() }).open(1)
        await session.appear().value
        #expect(data.summaryCallCount == 1)

        let summary = try await session.summaryForSettleUp()
        #expect(summary.simplifiedDebts.first?.amountCents == 2_000)
        #expect(data.summaryCallCount == 2)
    }

    @Test func aWriteUpdatesACachedGroupThatIsNotCurrent() async {
        let data = ControlledGroupData()
        data.autoRelease = true
        let store = GroupSessionStore(dataSource: { data.source() })
        let cached = store.open(1, seed: group(id: 1))
        let current = store.open(2, seed: group(id: 2))
        let row = TestExpense.make(id: 71, paidBy: 1, amount: 10, splitAmounts: [1: 10])
        data.expensesForCall = { _ in [row] }

        store.report(.expenseCreated(row), groupId: 1)

        #expect(cached.expenses.map(\.id) == [71])
        #expect(cached.balancesPending)
        #expect(current.expenses.isEmpty)
        #expect(store.current === current)
        store.discard()
    }

    @Test func settleUpResultRecordsANewPendingPayment() throws {
        let data = ControlledGroupData()
        let session = GroupSessionStore(dataSource: { data.source() }).open(1, seed: group(id: 1, net: -5_000))
        let date = try #require(Expense.parseTimestamp("2026-03-01T12:00:00Z"))
        session.record(SettleUpResult(payerId: 1, payeeId: 2, amountCents: 2_350,
                                     date: date, settlementId: nil), currentUserId: 1)

        let payment = try #require(session.expenses.first)
        #expect(payment.id < 0)
        #expect(payment.groupId == 1)
        #expect(payment.amount == 23.50)
        #expect(payment.effectiveDate == date)
        #expect(session.groupedExpenses.first?.date == Calendar.current.startOfDay(for: date))
        #expect(session.groupedExpenses.first?.expenses.map(\.id) == [payment.id])
        #expect(session.isPendingPayment(payment))
        #expect(session.netBalanceCents == -2_650)
        #expect(session.balancesPending)
        session.discard()
    }

    @Test func aReceivedPaymentIsRecordedWithThePeerAsPayerAndLowersYourNet() throws {
        let data = ControlledGroupData()
        let session = GroupSessionStore(dataSource: { data.source() }).open(1, seed: group(id: 1, net: 5_000))
        let date = try #require(Expense.parseTimestamp("2026-03-01T12:00:00Z"))
        session.record(SettleUpResult(payerId: 2, payeeId: 1, amountCents: 2_350,
                                     date: date, settlementId: nil), currentUserId: 1)

        let payment = try #require(session.expenses.first)
        #expect(payment.paidBy == 2)
        #expect(payment.peer?.id == 1)
        #expect(session.isPendingPayment(payment))
        #expect(session.netBalanceCents == 2_650)
        session.discard()
    }

    @Test func settleUpResultEditsTheExistingPayment() async throws {
        let data = ControlledGroupData()
        data.autoRelease = true
        let original = TestExpense.make(id: 8, paidBy: 1, amount: 10,
                                        splitAmounts: [1: 10, 2: -10], type: .payment)
        data.expensesForCall = { _ in [original] }
        let session = GroupSession(groupId: 1, dataSource: data.source())
        await session.appear().value
        data.autoRelease = false
        let date = try #require(Expense.parseTimestamp("2026-09-10T12:00:00Z"))

        session.record(SettleUpResult(payerId: 1, payeeId: 2, amountCents: 2_500,
                                     date: date, settlementId: 8), currentUserId: 1)
        #expect(session.expenses.map(\.id) == [8])
        #expect(session.expenses.first?.amount == 25)
        #expect(session.expenses.first?.effectiveDate == date)
        #expect(session.balancesPending)
        session.discard()
    }

    @Test func cardsUseTheSessionsAdjustedPendingNetAndThenItsSettledNet() async throws {
        let data = ControlledGroupData()
        data.autoRelease = true
        data.groupForCall = { call in self.group(id: 1, net: call < 3 ? -5_000 : -2_400) }
        data.summaryForCall = { call in
            GroupBalanceSummary(simplifiedDebts: [], balancesPending: call == 2)
        }
        let gate = BalanceRetryGate()
        let store = GroupSessionStore(dataSource: {
            var source = data.source()
            source.waitForBalanceRetry = { _ in try await gate.wait() }
            return source
        })
        let session = store.open(1, seed: group(id: 1, net: -5_000))
        await session.appear().value
        let date = try #require(Expense.parseTimestamp("2026-03-01T12:00:00Z"))
        let stored = TestExpense.make(id: 73, paidBy: 1, amount: 23.50,
                                      splitAmounts: [1: 23.50, 2: -23.50], type: .payment,
                                      category: .payment, date: "2026-03-01T12:00:00Z")
        data.expensesForCall = { _ in [stored] }
        let refresh = session.record(SettleUpResult(payerId: 1, payeeId: 2, amountCents: 2_350,
                                                    date: date, settlementId: nil), currentUserId: 1)
        #expect(store.liveBalance(for: 1) == GroupLiveBalance(netBalanceCents: -2_650, balancesPending: true))
        #expect(store.liveBalance(for: 99) == nil)
        await refresh.value
        await gate.waitForStart()
        // The current group can change while the previous group's watcher finishes.
        store.open(2, seed: group(id: 2))
        #expect(store.liveBalance(for: 1)?.netBalanceCents == session.netBalanceCents)
        #expect(store.liveBalance(for: 1)?.balancesPending == true)

        gate.unblock()
        await waitUntil { !session.balancesPending }
        #expect(store.liveBalance(for: 1) == GroupLiveBalance(netBalanceCents: -2_400, balancesPending: false))
        #expect(store.liveBalance(for: 1)?.netBalanceCents == session.netBalanceCents)
        store.discard()
    }

    @Test func currentGroupPersistsPerUserAndClearsOnLeave() async {
        let defaults = isolatedDefaults()
        let data = ControlledGroupData()
        data.autoRelease = true
        let store = GroupSessionStore(defaults: defaults, dataSource: { data.source() })
        store.setSignedInUser(1)
        store.open(11, seed: group(id: 11))
        store.open(12, seed: group(id: 12))
        store.setSignedInUser(nil)
        #expect(store.currentGroupId == nil)
        #expect(store.session(for: 11) == nil)
        #expect(store.session(for: 12) == nil)

        store.setSignedInUser(2)
        #expect(store.currentGroupId == nil)
        store.open(22, seed: group(id: 22))
        store.setSignedInUser(nil)

        let relaunched = GroupSessionStore(defaults: defaults, dataSource: { data.source() })
        relaunched.setSignedInUser(1)
        let restored = relaunched.current
        #expect(relaunched.currentGroupId == 12)
        await restored?.appear().value
        #expect(restored?.group?.id == 12)
        relaunched.remove(12)
        #expect(relaunched.currentGroupId == nil)
        #expect(relaunched.session(for: 12) == nil)
        relaunched.setSignedInUser(nil)
        relaunched.setSignedInUser(1)
        #expect(relaunched.currentGroupId == nil)
        relaunched.setSignedInUser(2)
        #expect(relaunched.currentGroupId == 22)
        relaunched.discard()
    }

    @Test func deleteRoutesToACachedNonCurrentSession() async {
        let data = ControlledGroupData()
        data.autoRelease = true
        let row = TestExpense.make(id: 74, paidBy: 1, amount: 10, splitAmounts: [1: 10])
        data.expensesForCall = { _ in [row] }
        let store = GroupSessionStore(dataSource: { data.source() })
        let cached = store.open(1)
        await cached.appear().value
        let current = store.open(2, seed: group(id: 2))
        #expect(await store.delete(row, groupId: 1).value == .deleted)
        #expect(cached.expenses.isEmpty)
        #expect(store.current === current)
        #expect(await store.delete(row, groupId: 99).value == .failed(L10n.Errors.generic))
        store.discard()
    }

    // MARK: - Recurring expenses

    @Test func deletingFollowingRemovesLaterRowsOfTheSameRecurringExpenseOnly() async {
        let data = ControlledGroupData()
        data.autoRelease = true
        data.holdDelete = true
        let earlier = rent(id: 1, date: "2026-07-01T12:00:00Z")
        let deleted = rent(id: 2, date: "2026-08-01T12:00:00Z")
        let later = rent(id: 3, date: "2026-09-01T12:00:00Z")
        let otherRule = rent(id: 4, date: "2026-09-02T12:00:00Z", recurringExpenseId: 41)
        let plain = TestExpense.make(id: 5, paidBy: 1, amount: 10, splitAmounts: [1: 10], date: "2026-09-03T12:00:00Z")
        let rows = [earlier, deleted, later, otherRule, plain]
        data.expensesForCall = { _ in rows }
        let session = GroupSessionStore(dataSource: { data.source() }).open(1)
        await session.appear().value

        let deletion = session.delete(deleted, scope: .following)
        #expect(Set(session.expenses.map(\.id)) == [1, 4, 5])

        data.expensesForCall = { _ in [earlier, otherRule, plain] }
        await data.waitForDeleteCall()
        data.releaseDelete()
        #expect(await deletion.value == .deleted)
        #expect(data.deleteScopes == [.following])
        #expect(Set(session.expenses.map(\.id)) == [1, 4, 5])
    }

    @Test func aFailedFollowingDeletePutsEveryRowBack() async {
        let data = ControlledGroupData()
        data.autoRelease = true
        data.deleteError = APIError.httpError(500, message: nil)
        let rows = [
            rent(id: 1, date: "2026-07-01T12:00:00Z"),
            rent(id: 2, date: "2026-08-01T12:00:00Z"),
            rent(id: 3, date: "2026-09-01T12:00:00Z")
        ]
        data.expensesForCall = { _ in rows }
        let session = GroupSessionStore(dataSource: { data.source() }).open(1)
        await session.appear().value
        let before = session.expenses.map(\.id)

        let outcome = await session.delete(rows[0], scope: .following).value

        #expect(outcome.failureMessage != nil)
        #expect(session.expenses.map(\.id) == before)
    }

    // The server rewrote the later rows, so the session reads them again instead of
    // holding on to the one row the edit returned.
    @Test func aFollowingEditRefetchesTheRewrittenRows() async {
        let data = ControlledGroupData()
        data.autoRelease = true
        let edited = rent(id: 2, date: "2026-08-01T12:00:00Z")
        let staleLater = rent(id: 3, date: "2026-09-01T12:00:00Z")
        data.expensesForCall = { _ in [edited, staleLater] }
        let session = GroupSessionStore(dataSource: { data.source() }).open(1)
        await session.appear().value
        #expect(data.expenseCallCount == 1)

        let raised = rent(id: 2, date: "2026-08-01T12:00:00Z", amount: 45)
        let raisedLater = rent(id: 3, date: "2026-09-01T12:00:00Z", amount: 45)
        data.expensesForCall = { _ in [raised, raisedLater] }
        await session.report(.expenseEditedWithFollowing(raised)).value

        #expect(data.expenseCallCount == 2)
        #expect(session.expenses.map(\.amount) == [45, 45])
    }

    private func rent(id: Int, date: String, recurringExpenseId: Int = 40, amount: Double = 30) -> Expense {
        var row = TestExpense.make(id: id, paidBy: 1, amount: amount,
                                   splitAmounts: [1: amount / 2, 2: amount / 2], date: date)
        row.recurringExpenseId = recurringExpenseId
        row.repeatFrequency = .monthly
        return row
    }

    private func isolatedDefaults() -> UserDefaults {
        UserDefaults(suiteName: "GroupSessionTests.\(UUID().uuidString)")!
    }

    private func group(id: Int, name: String? = nil, net: Int = 0) -> Group {
        Group(
            id: id,
            name: name ?? "Group \(id)",
            description: nil,
            netBalanceCents: net,
            createdAt: "2026-01-01T12:00:00Z",
            members: TestExpense.members
        )
    }
}

@MainActor
private final class BalanceRetryGate {
    private var started = false
    private var retryWaiter: CheckedContinuation<Void, Never>?

    func wait() async throws {
        started = true
        await withCheckedContinuation { continuation in retryWaiter = continuation }
        try Task.checkCancellation()
    }

    func waitForStart(sourceLocation: SourceLocation = #_sourceLocation) async {
        await waitUntil({ started }, sourceLocation: sourceLocation)
    }

    func unblock() {
        retryWaiter?.resume()
        retryWaiter = nil
    }
}
