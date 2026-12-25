import Foundation
import Testing
@testable import Splitty

private let offline = APIError.networkError(URLError(.notConnectedToInternet))
private let lostAnswer = APIError.networkError(URLError(.networkConnectionLost))

/// A write the server applied whose answer never arrived, and what is left on this device once
/// an answer does (ADR 0008).
@MainActor
struct LostAnswerTests {
    private let store = LocalStore(url: nil)
    private let server = FakeServer()
    private let dinner = TestExpense.make(id: 9, paidBy: 2, amount: 10, splitAmounts: [1: 5, 2: 5], date: "2026-08-20T12:00:00Z")
    private var cache: GroupCache { GroupCache(store: store, userId: 1) }

    private func group(net: Int) -> Group {
        Group(id: 1, name: "Lisbon trip", description: nil, netBalanceCents: net,
              createdAt: "2026-01-01T12:00:00Z", members: TestExpense.members)
    }

    private func summary(_ from: Int, _ to: Int, _ cents: Int) -> GroupBalanceSummary {
        GroupBalanceSummary(
            simplifiedDebts: [SimplifiedDebt(from: DebtMember(id: from, name: "", avatarUrl: ""),
                                             to: DebtMember(id: to, name: "", avatarUrl: ""), amountCents: cents)],
            balancesPending: false
        )
    }

    private func launch() -> Outbox {
        let outbox = Outbox(store: store, transport: server.transport, wait: { _ in try await Task.sleep(for: .seconds(3600)) })
        outbox.setUser(1)
        return outbox
    }

    /// The server as it answers reads: with `rows` and the figures they come to.
    private func answering(_ rows: [Expense], net: Int, _ summary: GroupBalanceSummary) -> GroupDataSource {
        let group = group(net: net)
        return source(group: { group }, rows: { rows }, summary: { summary })
    }

    private func unreachable() -> GroupDataSource {
        source(group: { throw offline }, rows: { throw offline }, summary: { throw offline })
    }

    private func source(
        group: @escaping () throws -> Group,
        rows: @escaping () throws -> [Expense],
        summary: @escaping () throws -> GroupBalanceSummary
    ) -> GroupDataSource {
        GroupDataSource(
            group: { _ in try group() }, expenses: { _ in try rows() }, summary: { _ in try summary() },
            waitForBalanceRetry: { _ in try await Task.sleep(for: .seconds(3600)) },
            requestBalanceRefresh: { _ in throw offline },
            deleteExpense: { _, _, _ in throw offline }, deletePayment: { _, _ in throw offline }
        )
    }

    private func saveCopies(rows: [Expense], net: Int, _ summary: GroupBalanceSummary) {
        cache.save(GroupSnapshot(group: group(net: net), expenses: rows, summary: summary, savedAt: Date()), groupId: 1)
        cache.save(groups: [group(net: net)])
    }

    private func list(following outbox: Outbox) async -> GroupsViewModel {
        let list = GroupsViewModel(fetchGroups: { throw offline })
        list.follow(outbox)
        await list.loadGroups(cache: cache)
        return list
    }

    /// Alice pays 30 for herself and Bob.
    private func taxi(_ outbox: Outbox) -> PendingWrite {
        let clientId = UUID()
        let request = NewExpenseRequest(
            groupId: 1, description: "Taxi", amountCents: 3000, paidBy: 1,
            date: Date(timeIntervalSince1970: 1_790_000_000), category: .general, splitMode: .custom,
            splits: [1, 2].map { ExpenseSplitRequest(userId: $0, amountCents: 1500, percentage: nil) }, clientId: clientId
        )
        let row = PendingRows.expense(from: request, id: outbox.makeLocalId(), clientId: clientId, members: TestExpense.members)
        return PendingWrite(id: clientId, groupId: 1, action: .createExpense(request, row: row))
    }

    /// Alice pays Bob back 5.
    private func payment(_ outbox: Outbox) -> PendingWrite {
        let clientId = UUID()
        let draft = SettleDraft(payeeId: 2, amountCents: 500, date: Date(timeIntervalSince1970: 1_790_000_000),
                                currency: .usd, payerId: 1)
        let row = PendingRows.payment(draft, payerId: 1, id: outbox.makeLocalId(), groupId: 1, clientId: clientId,
                                      members: TestExpense.members)
        return PendingWrite(id: clientId, groupId: 1, action: .settle(draft, row: row))
    }

    private func stored(_ write: PendingWrite, id: Int) -> Expense {
        guard let row = write.row else { fatalError("no row") }
        return Expense(
            id: id, groupId: 1, paidBy: row.paidBy, amount: row.amount, description: row.description,
            type: row.type, category: row.category, splitMode: row.splitMode, date: row.date,
            createdAt: row.createdAt, updatedAt: row.updatedAt, paidByUser: row.paidByUser, splits: row.splits,
            clientId: write.id, version: 1
        )
    }

    /// `dinner` at 20 instead of 10: Alice owes Bob 10 instead of 5.
    private func dearerDinner(version: Int? = nil) -> (PendingWrite, Expense) {
        var base = dinner
        base.version = version
        var row = TestExpense.make(id: 9, paidBy: 2, amount: 20, splitAmounts: [1: 10, 2: 10], date: dinner.date)
        row.version = version
        let request = ExpenseUpdateRequest(groupId: 1, expenseId: 9, amountCents: 2000, paidBy: 2, splitMode: .custom,
                                           splits: [1, 2].map { ExpenseSplitRequest(userId: $0, amountCents: 1000, percentage: nil) },
                                           baseVersion: version)
        return (PendingWrite(id: UUID(), groupId: 1, action: .editExpense(request, base: base, row: row)), row)
    }

    // MARK: - Read before the resend

    @Test func anExpenseWhoseAnswerWasLostShowsOnceWhenTheGroupIsRead() async {
        let outbox = launch()
        let write = taxi(outbox)
        server.createAnswers = [.failure(lostAnswer)]
        _ = await outbox.submit(write)
        let read = GroupSession(
            groupId: 1, dataSource: answering([dinner, stored(write, id: 70)], net: 1000, summary(2, 1, 1000)),
            cache: cache, outbox: outbox
        )

        await read.appear().value

        #expect(Set(read.expenses.map(\.id)) == [9, 70])
        #expect(read.netBalanceCents == 1000)
        #expect(read.displaySummary?.simplifiedDebts.map(\.amountCents) == [1000])
        // The row is the answer, so there is nothing left to send.
        #expect(outbox.writes.isEmpty)
        #expect(server.creates.count == 1)
    }

    @Test func aPaymentWhoseAnswerWasLostShowsOnceWhenTheGroupIsRead() async {
        let outbox = launch()
        let write = payment(outbox)
        server.settleAnswers = [.failure(lostAnswer)]
        _ = await outbox.submit(write)
        let read = GroupSession(
            groupId: 1, dataSource: answering([dinner, stored(write, id: 71)], net: 0, .settled), cache: cache, outbox: outbox
        )

        await read.appear().value

        #expect(Set(read.expenses.map(\.id)) == [9, 71])
        #expect(read.netBalanceCents == 0)
        #expect(read.displaySummary?.simplifiedDebts.isEmpty == true)
        #expect(outbox.writes.isEmpty)
    }

    /// An edit names no row of its own, so it stays queued; its row already has it, and it must
    /// not count again.
    @Test func anEditWhoseAnswerWasLostIsNotCountedTwice() async {
        let outbox = launch()
        let (write, edited) = dearerDinner(version: 1)
        server.updateAnswers = [.failure(lostAnswer)]
        _ = await outbox.submit(write)
        var landed = edited
        landed.version = 2
        let read = GroupSession(
            groupId: 1, dataSource: answering([landed], net: -1000, summary(1, 2, 1000)), cache: cache, outbox: outbox
        )

        await read.appear().value

        #expect(read.expenses.map(\.amount) == [20])
        #expect(read.netBalanceCents == -1000)
        #expect(read.displaySummary?.simplifiedDebts.map(\.amountCents) == [1000])
        #expect(outbox.writes.count == 1)
    }

    /// The groups list reads every group's rows in the background, so the copy on disk can hold
    /// the row before the group is opened.
    @Test func aRowAlreadyInTheSavedCopyIsTheAnswerToo() async {
        let outbox = launch()
        let write = taxi(outbox)
        server.createAnswers = [.failure(lostAnswer)]
        _ = await outbox.submit(write)
        saveCopies(rows: [dinner, stored(write, id: 70)], net: 1000, summary(2, 1, 1000))

        let session = GroupSession(groupId: 1, seed: group(net: 1000), dataSource: unreachable(), cache: cache, outbox: launch())

        #expect(Set(session.expenses.map(\.id)) == [9, 70])
        #expect(session.netBalanceCents == 1000)
    }

    /// Someone else's row, or one of this member's from another phone, is never taken for it.
    @Test func onlyTheRowWithTheSameClientIdIsTheAnswer() async {
        let outbox = launch()
        let write = taxi(outbox)
        server.createAnswers = [.failure(lostAnswer)]
        _ = await outbox.submit(write)

        outbox.recognize([dinner, stored(taxi(outbox), id: 70)])

        #expect(outbox.writes.map(\.id) == [write.id])
    }

    // MARK: - Killed after the answer, before the next read

    @Test func aRelaunchAfterTheAnswerShowsWhatWasSent() async {
        saveCopies(rows: [dinner], net: -500, summary(1, 2, 500))
        let outbox = launch()
        let write = taxi(outbox)
        server.createAnswers = [.success(stored(write, id: 70))]
        guard case .confirmed = await outbox.submit(write) else { Issue.record("not sent"); return }

        let relaunched = launch()
        let session = GroupSession(groupId: 1, dataSource: unreachable(), cache: cache, outbox: relaunched)

        #expect(relaunched.writes.isEmpty)
        #expect(Set(session.expenses.map(\.id)) == [9, 70])
        #expect(session.netBalanceCents == 1000)
        #expect(session.displaySummary?.simplifiedDebts.map(\.amountCents) == [1000])
        #expect(await list(following: relaunched).groups.map(\.netBalanceCents) == [1000])
    }

    @Test func aRelaunchAfterADeleteOrAnEditDoesNotBringTheOldRowBack() async {
        saveCopies(rows: [dinner], net: -500, summary(1, 2, 500))
        let outbox = launch()
        let (edit, edited) = dearerDinner(version: 1)
        var landed = edited
        landed.version = 2
        server.updateAnswers = [.success(landed)]
        _ = await outbox.submit(edit)
        #expect(cache.snapshot(groupId: 1)?.expenses.map(\.amount) == [20])
        #expect(cache.snapshot(groupId: 1)?.expenses.first?.version == 2)
        #expect(cache.groups?.groups.first?.netBalanceCents == -1000)

        _ = await outbox.submit(PendingWrite(id: UUID(), groupId: 1, action: .deleteExpense(base: landed)))

        #expect(cache.snapshot(groupId: 1)?.expenses.isEmpty == true)
        #expect(cache.snapshot(groupId: 1)?.summary?.simplifiedDebts.isEmpty == true)
        #expect(cache.groups?.groups.first?.netBalanceCents == 0)
    }

    // MARK: - The groups list

    @Test func theListCountsWhatIsUnsentInAGroupNotOpenedSinceLaunch() async {
        saveCopies(rows: [dinner], net: -500, summary(1, 2, 500))
        let outbox = launch()
        server.createAnswers = [.failure(offline)]
        outbox.enqueue(taxi(outbox))
        await waitUntil { outbox.sendingId == nil && server.creates.count == 1 }

        let list = await list(following: launchOffline())

        #expect(list.groups.map(\.netBalanceCents) == [1000])
        #expect(list.overallBalances == [CurrencyBalance(currency: .usd, cents: 1000)])
        // The card's group is handed to the session, which adds the unsent part itself.
        #expect(list.group(1)?.netBalanceCents == -500)
    }

    @Test func theListKeepsTheFigureWhenTheWriteIsConfirmed() async {
        saveCopies(rows: [dinner], net: -500, summary(1, 2, 500))
        let outbox = launch()
        let write = taxi(outbox)
        server.createAnswers = [.failure(offline)]
        _ = await outbox.submit(write)
        let list = await list(following: outbox)
        #expect(list.groups.map(\.netBalanceCents) == [1000])

        server.createAnswers = [.success(stored(write, id: 70))]
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }

        #expect(list.groups.map(\.netBalanceCents) == [1000])
    }

    /// The server works its balances out after it answers a write, so the read right behind one
    /// can still return the figure from before it.
    @Test func theListKeepsTheFigureWhileTheServerStillReturnsTheOldOne() async {
        saveCopies(rows: [dinner], net: -500, summary(1, 2, 500))
        let outbox = launch()
        let write = taxi(outbox)
        server.createAnswers = [.failure(offline)]
        _ = await outbox.submit(write)
        var net = -500
        let list = GroupsViewModel(fetchGroups: { [self] in [group(net: net)] })
        list.follow(outbox)
        await list.loadGroups(cache: cache)
        server.createAnswers = [.success(stored(write, id: 70))]
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }

        await list.loadGroups(cache: cache)
        #expect(list.groups.map(\.netBalanceCents) == [1000])
        #expect(cache.groups?.groups.map(\.netBalanceCents) == [1000])

        // Once it has caught up its figure is the one to show, even back at an old one.
        net = 700
        await list.loadGroups(cache: cache)
        #expect(list.groups.map(\.netBalanceCents) == [700])
        net = -500
        await list.loadGroups(cache: cache)
        #expect(list.groups.map(\.netBalanceCents) == [-500])
    }

    /// Saved online, but no read after it gets through: the rows and the figures still agree.
    @Test func whatWasJustSavedMovesTheFiguresWhenNoReadFollows() async {
        saveCopies(rows: [dinner], net: -500, summary(1, 2, 500))
        let outbox = launch()
        let session = GroupSession(groupId: 1, dataSource: answering([dinner], net: -500, summary(1, 2, 500)),
                                   cache: cache, outbox: outbox)
        await session.appear().value
        let offlineSession = GroupSession(groupId: 1, dataSource: unreachable(), cache: cache, outbox: outbox)
        await offlineSession.appear().value

        let ride = stored(taxi(outbox), id: 70)
        await offlineSession.report(.expenseCreated(ride)).value
        #expect(offlineSession.netBalanceCents == 1000)
        #expect(offlineSession.displaySummary?.simplifiedDebts.map(\.amountCents) == [1000])

        var dearer = TestExpense.make(id: 9, paidBy: 2, amount: 20, splitAmounts: [1: 10, 2: 10], date: dinner.date)
        dearer.version = 2
        await offlineSession.report(.expenseEdited(dearer)).value
        #expect(offlineSession.netBalanceCents == 500)

        #expect(await offlineSession.delete(ride).value == .deleted)
        #expect(offlineSession.netBalanceCents == -1000)
        #expect(offlineSession.displaySummary?.simplifiedDebts.map(\.amountCents) == [1000])
    }

    /// Someone else paid since the rows were saved: the list has the new balance, so the copy is
    /// read again however recent it is.
    @Test func savedRowsAreReadAgainOnceTheListSaysTheyChanged() {
        var listed = group(net: -500)
        listed.lastActivityAt = "2026-08-20T12:00:00Z"
        let copy = GroupSnapshot(group: listed, expenses: [dinner], summary: nil, savedAt: Date())
        #expect(copy.isCurrent(for: listed))
        #expect(!copy.isCurrent(for: listed, now: Date().addingTimeInterval(3601)))

        var paid = listed
        paid.netBalanceCents = 0
        #expect(!copy.isCurrent(for: paid))

        // An expense that is not this member's moves only the date.
        var active = listed
        active.lastActivityAt = "2026-08-21T12:00:00Z"
        #expect(!copy.isCurrent(for: active))
    }

    private func launchOffline() -> Outbox {
        let outbox = Outbox(store: store, transport: server.transport, isOnline: false,
                            wait: { _ in try await Task.sleep(for: .seconds(3600)) })
        server.createAnswers = [.failure(offline)]
        outbox.setUser(1)
        return outbox
    }
}
