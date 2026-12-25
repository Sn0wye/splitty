import Foundation
import Testing
@testable import Splitty

private let offline = APIError.networkError(URLError(.notConnectedToInternet))
private let answerLost = APIError.networkError(URLError(.networkConnectionLost))
private let gone = APIError.httpError(404, message: nil)
private let refused = APIError.httpError(400, message: "This expense does not repeat.")

@MainActor
private func makeOutbox(_ server: FakeServer, store: LocalStore = LocalStore(url: nil), isOnline: Bool = true) -> Outbox {
    let outbox = Outbox(store: store, transport: server.transport, isOnline: isOnline,
                        wait: { _ in try await Task.sleep(for: .seconds(3600)) })
    outbox.setUser(1)
    return outbox
}

private func numbered(_ row: Expense, version: Int) -> Expense {
    var row = row
    row.version = version
    return row
}

// MARK: - Payments

/// Alice (1) paid Bob (2). A payment edit goes through the outbox like any other write.
@MainActor
struct QueuedPaymentEditTests {
    private let date = Date(timeIntervalSince1970: 1_790_000_000)

    private func payment(id: Int = 20, cents: Int = 1_000, version: Int = 1) -> Expense {
        let row = PendingRows.payment(
            SettleDraft(payeeId: 2, amountCents: cents, date: date, payerId: 1),
            payerId: 1, id: id, groupId: 1, clientId: UUID(), members: TestExpense.members, now: date
        )
        return numbered(row, version: version)
    }

    private func settle(_ outbox: Outbox, cents: Int = 1_000) -> PendingWrite {
        let clientId = UUID()
        let draft = SettleDraft(payeeId: 2, amountCents: cents, date: date, currency: .usd, payerId: 1)
        let row = PendingRows.payment(draft, payerId: 1, id: outbox.makeLocalId(), groupId: 1,
                                      clientId: clientId, members: TestExpense.members, now: date)
        return PendingWrite(id: clientId, groupId: 1, action: .settle(draft, row: row))
    }

    private func edit(_ base: Expense, cents: Int? = nil, date: Date? = nil) -> PendingWrite {
        let request = SettlementUpdateRequest(groupId: 1, expenseId: base.id, amountCents: cents, date: date,
                                              baseVersion: base.version, currency: .usd)
        return PendingWrite(id: UUID(), groupId: 1, action: .editSettlement(
            request, base: base, row: PendingRows.applying(request, to: base)
        ))
    }

    @Test func anEditOfAPaymentNotSentYetGoesOutWithIt() async {
        let server = FakeServer()
        let outbox = makeOutbox(server, isOnline: false)
        server.settleAnswers = [.failure(offline)]
        let write = settle(outbox)
        outbox.enqueue(write)
        await waitUntil { outbox.writes.first?.attempts == 1 }

        outbox.enqueue(edit(write.row!, cents: 700))

        #expect(outbox.writes.count == 1)
        #expect(outbox.writes[0].nets == [1: 700, 2: -700])
        server.settleAnswers = [.success(payment(cents: 700))]
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }
        #expect(server.settles.last?.0.amountCents == 700)
        #expect(server.settlementUpdates.isEmpty)
    }

    // The server answers a resend of a payment it already has with that payment, so an amount
    // folded into it would be lost.
    @Test func anEditOfAPaymentThatMayHaveLandedFollowsIt() async {
        let server = FakeServer()
        let outbox = makeOutbox(server, isOnline: false)
        server.settleAnswers = [.failure(answerLost)]
        let write = settle(outbox)
        outbox.enqueue(write)
        await waitUntil { outbox.writes.first?.attempts == 1 }

        outbox.enqueue(edit(write.row!, cents: 700))

        #expect(outbox.writes.count == 2)
        // Together they move the balance by the edited amount.
        #expect(outbox.writes.reduce(into: [:]) { $0 = LedgerMath.adding($0, $1.nets) } == [1: 700, 2: -700])

        server.settleAnswers = [.success(payment(id: 33))]
        server.settlementUpdateAnswers = [.success(payment(id: 33, cents: 700, version: 2))]
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }
        #expect(server.settles.map(\.0.amountCents) == [1_000, 1_000])
        #expect(server.settlementUpdates.map(\.expenseId) == [33])
        #expect(server.settlementUpdates.map(\.baseVersion) == [1])
        #expect(server.settlementUpdates.map(\.amountCents) == [700])
    }

    @Test func twoEditsGoOutAsOneAgainstTheFirstVersion() async throws {
        let server = FakeServer()
        let outbox = makeOutbox(server, isOnline: false)
        server.settlementUpdateAnswers = [.failure(offline)]
        let later = date.addingTimeInterval(86_400)
        let base = payment(version: 3)

        outbox.enqueue(edit(base, cents: 700))
        await waitUntil { outbox.writes.first?.attempts == 1 }
        outbox.enqueue(edit(outbox.writes[0].row!, date: later))

        #expect(outbox.writes.count == 1)
        #expect(outbox.writes[0].nets == [1: -300, 2: 300])
        server.settlementUpdateAnswers = [.success(payment(cents: 700, version: 4))]
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }
        let sent = try #require(server.settlementUpdates.last)
        #expect(sent.amountCents == 700)
        #expect(sent.date == later)
        #expect(sent.baseVersion == 3)
        #expect(sent.opId != nil)
        #expect(sent.opId == server.settlementUpdates.first?.opId)
    }

    // The route takes an amount on every edit.
    @Test func movingOnlyTheDateSendsTheAmountThePaymentHas() async {
        let server = FakeServer()
        let outbox = makeOutbox(server)
        server.settlementUpdateAnswers = [.success(payment(version: 2))]

        _ = await outbox.submit(edit(payment(), date: date.addingTimeInterval(86_400)))

        #expect(server.settlementUpdates.map(\.amountCents) == [1_000])
    }

    @Test func aDeleteReplacesTheQueuedEditAndUndoesTheStoredAmount() async {
        let server = FakeServer()
        let outbox = makeOutbox(server, isOnline: false)
        server.settlementUpdateAnswers = [.failure(offline)]
        let base = payment()
        outbox.enqueue(edit(base, cents: 700))
        await waitUntil { outbox.writes.first?.attempts == 1 }

        outbox.enqueue(PendingWrite(id: UUID(), groupId: 1, action: .deleteSettlement(base: outbox.writes[0].row!)))

        #expect(outbox.writes.map(\.isDelete) == [true])
        #expect(outbox.writes[0].nets == [1: -1_000, 2: 1_000])
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }
        #expect(server.deletes == [20])
    }

    @Test func deletingAPaymentNotSentYetDropsItAndItsEdit() async {
        let server = FakeServer()
        let outbox = makeOutbox(server, isOnline: false)
        server.settleAnswers = [.failure(offline)]
        let write = settle(outbox)
        outbox.enqueue(write)
        await waitUntil { outbox.writes.first?.attempts == 1 }
        outbox.enqueue(edit(write.row!, cents: 700))

        outbox.enqueue(PendingWrite(id: UUID(), groupId: 1, action: .deleteSettlement(base: outbox.writes[0].row!)))

        #expect(outbox.writes.isEmpty)
    }

    @Test func anAmountSomeoneElseChangedWaitsForTheMember() async {
        let server = FakeServer()
        let outbox = makeOutbox(server)
        let theirs = payment(cents: 900, version: 2)
        server.settlementUpdateAnswers = [.failure(APIError.versionConflict(current: theirs, message: nil))]

        _ = await outbox.submit(edit(payment(), cents: 700))

        #expect(outbox.writes.first?.problem == .conflict(theirs: theirs))
        // The server's figures have the 9.00 already.
        #expect(outbox.writes.first?.nets == [1: -200, 2: 200])
    }

    @Test func anAmountMergesWithADateSomeoneElseChanged() async {
        let server = FakeServer()
        let outbox = makeOutbox(server)
        let moved = SettlementUpdateRequest(groupId: 1, expenseId: 20, date: date.addingTimeInterval(-86_400))
        let theirs = numbered(PendingRows.applying(moved, to: payment()), version: 2)
        server.settlementUpdateAnswers = [
            .failure(APIError.versionConflict(current: theirs, message: nil)),
            .success(payment(cents: 700, version: 3))
        ]

        let result = await outbox.submit(edit(payment(), cents: 700))

        guard case .confirmed = result else { Issue.record("expected confirmed, got \(result)"); return }
        #expect(server.settlementUpdates.map(\.baseVersion) == [1, 2])
        #expect(server.settlementUpdates.last?.date == nil)
    }

    @Test func anOfflineEditFromTheSheetShowsAndMovesTheEstimate() async throws {
        let store = LocalStore(url: nil)
        let server = FakeServer()
        server.settlementUpdateAnswers = [.failure(offline)]
        let session = makeSession(rows: [payment(version: 5)], store: store, outbox: makeOutbox(server, store: store, isOnline: false))

        try await session.settleUpDataSource().update(1, 20, 1_500, date)
        session.report(.paymentEdited(id: 20, amountCents: 1_500, date: date))

        #expect(session.expenses.map(\.amount) == [15])
        #expect(session.netBalanceCents == 500)
        let relaunched = makeSession(rows: [payment(version: 5)], store: store,
                                     outbox: makeOutbox(server, store: store, isOnline: false))
        #expect(relaunched.expenses.map(\.amount) == [15])
        #expect(relaunched.netBalanceCents == 500)
    }
}

// MARK: - This and following

/// A weekly expense of 30 split between Alice and Bob: rows 101 to 104, a week apart.
@MainActor
struct QueuedFollowingTests {
    private static let zone = "America/Sao_Paulo"

    private func week(_ index: Int, version: Int = 1) -> Expense {
        var row = TestExpense.make(
            id: 101 + index, paidBy: 1, amount: 30, splitAmounts: [1: 15, 2: 15], splitMode: .equal,
            date: ["2026-09-01T15:00:00Z", "2026-09-08T03:00:00Z", "2026-09-15T03:00:00Z", "2026-09-22T03:00:00Z"][index]
        )
        row.recurringExpenseId = 9
        row.repeatFrequency = .weekly
        row.version = version
        return row
    }

    private var weeks: [Expense] { (0..<4).map { week($0) } }

    private func edit(
        from index: Int,
        in rows: [Expense]? = nil,
        repeats: ExpenseRepeat? = nil,
        end: RepeatEndChange? = nil,
        _ change: (inout ExpenseUpdateRequest) -> Void = { _ in }
    ) -> PendingWrite {
        let rows = rows ?? weeks
        let base = rows[index]
        var request = ExpenseUpdateRequest(
            groupId: 1, expenseId: base.id,
            reach: .following(repeat: repeats, timeZone: Self.zone, end: end), baseVersion: base.version
        )
        change(&request)
        let edited = RecurringProjection.edit(
            request, base: base, later: RecurringProjection.rows(after: base, in: rows), members: [], now: Date()
        )
        return PendingWrite(id: UUID(), groupId: 1, action: .editFollowing(request, base: base, row: edited.row, later: edited.later))
    }

    private func raiseTo40(_ request: inout ExpenseUpdateRequest) {
        request.amountCents = 4_000
        request.paidBy = 1
        request.splitMode = .equal
        request.splits = [1, 2].map { ExpenseSplitRequest(userId: $0, amountCents: 2_000, percentage: nil) }
    }

    private func plainEdit(_ base: Expense, description: String) -> PendingWrite {
        let request = ExpenseUpdateRequest(groupId: 1, expenseId: base.id, description: description, baseVersion: base.version)
        return PendingWrite(id: UUID(), groupId: 1, action: .editExpense(
            request, base: base, row: PendingRows.applying(request, to: base, members: [])
        ))
    }

    private func deleteFollowing(from index: Int, in rows: [Expense]? = nil) -> PendingWrite {
        let rows = rows ?? weeks
        return PendingWrite(id: UUID(), groupId: 1, action: .deleteFollowing(
            base: rows[index], later: RecurringProjection.rows(after: rows[index], in: rows)
        ))
    }

    // MARK: What the timeline shows

    @Test func anEditChangesThisAndTheLaterRowsAndTheBalance() {
        let write = edit(from: 1, raiseTo40)

        let rows = RecurringProjection.applying(write, to: weeks).sorted { $0.id < $1.id }

        #expect(rows.map(\.amount) == [30, 40, 40, 40])
        #expect(rows.map(\.date) == weeks.map(\.date))
        #expect(rows.allSatisfy { $0.recurringExpenseId == 9 })
        // Bob owes Alice 5 more for each of the three.
        #expect(write.nets == [1: 1_500, 2: -1_500])
    }

    @Test func movingTheDayMovesTheLaterRowsWithIt() {
        let write = edit(from: 1) { $0.date = Expense.parseTimestamp("2026-09-09T03:00:00Z") }

        let rows = RecurringProjection.applying(write, to: weeks).sorted { $0.id < $1.id }

        #expect(rows.map { $0.effectiveDate.map(ExpenseService.timestamp(from:)) }
            == ["2026-09-01T15:00:00Z", "2026-09-09T03:00:00Z", "2026-09-16T03:00:00Z", "2026-09-23T03:00:00Z"])
    }

    @Test func anEarlierEndRemovesTheRowsAfterIt() {
        let write = edit(from: 0, end: .on("2026-09-10"))

        let rows = RecurringProjection.applying(write, to: weeks).sorted { $0.id < $1.id }

        #expect(rows.map(\.id) == [101, 102])
        #expect(rows.map(\.installment) == [ExpenseInstallment(number: 1, total: 2), ExpenseInstallment(number: 2, total: 2)])
    }

    @Test func stoppingLeavesPlainExpensesUpToThisOne() {
        let write = edit(from: 1, repeats: .never)

        let rows = RecurringProjection.applying(write, to: weeks).sorted { $0.id < $1.id }

        #expect(rows.map(\.id) == [101, 102])
        #expect(rows.allSatisfy { !$0.isRecurring })
    }

    @Test func aDeleteTakesTheLaterRowsAndUnlinksTheEarlierOnes() {
        let write = deleteFollowing(from: 2)

        let rows = RecurringProjection.applying(write, to: weeks).sorted { $0.id < $1.id }

        #expect(rows.map(\.id) == [101, 102])
        #expect(rows.allSatisfy { !$0.isRecurring })
        #expect(write.nets == [1: -3_000, 2: 3_000])
    }

    @Test func queuedWritesSurviveARelaunch() async {
        let store = LocalStore(url: nil)
        let server = FakeServer()
        server.updateAnswers = [.failure(offline)]
        let outbox = makeOutbox(server, store: store, isOnline: false)
        outbox.enqueue(edit(from: 2, raiseTo40))
        outbox.enqueue(deleteFollowing(from: 3, in: weeks))
        await waitUntil { outbox.writes.first?.attempts == 1 }

        let relaunched = makeOutbox(FakeServer(), store: store, isOnline: false)
        #expect(relaunched.writes.map(\.action) == outbox.writes.map(\.action))
        let session = makeSession(rows: weeks, store: store, outbox: relaunched)
        #expect(session.expenses.map(\.id).sorted() == [101, 102, 103])
        #expect(session.expenses.first { $0.id == 103 }?.amount == 40)
    }

    // MARK: Sending

    /// The server raises the version of every row a "this and following" edit rewrites, so
    /// a later queued edit of one of them would otherwise conflict with the member's own.
    @Test func aLaterEditOfARewrittenRowIsSentAgainstItsNewVersion() async {
        let server = FakeServer()
        let outbox = makeOutbox(server, isOnline: false)
        server.updateAnswers = [.failure(offline)]
        let following = edit(from: 1, raiseTo40)
        outbox.enqueue(following)
        await waitUntil { outbox.writes.first?.attempts == 1 }
        let shown = RecurringProjection.applying(following, to: weeks)
        outbox.enqueue(plainEdit(shown.first { $0.id == 103 }!, description: "Deep clean"))
        outbox.enqueue(plainEdit(shown.first { $0.id == 101 }!, description: "First clean"))

        server.updateAnswers = [following.row!, week(2), week(0)].map { .success(numbered($0, version: 2)) }
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }

        // The first row is before the edit, so its version did not move.
        #expect(server.updates.map(\.expenseId) == [102, 102, 103, 101])
        #expect(server.updates.map(\.baseVersion) == [1, 1, 2, 1])
    }

    // Two versions on means someone else's edit is in there too.
    @Test func anotherMembersEditInTheAnswerIsNotOverwritten() async {
        let server = FakeServer()
        let outbox = makeOutbox(server, isOnline: false)
        server.updateAnswers = [.failure(answerLost)]
        outbox.enqueue(plainEdit(week(1), description: "Mine"))
        await waitUntil { outbox.writes.first?.attempts == 1 }
        outbox.enqueue(plainEdit(outbox.writes[0].row!, description: "Mine again"))
        #expect(outbox.writes.count == 2)

        let theirs = numbered(plainEdit(week(1), description: "Theirs").row!, version: 3)
        server.updateAnswers = [.success(theirs), .failure(APIError.versionConflict(current: theirs, message: nil))]
        outbox.resume()
        await waitUntil { outbox.writes.first?.problem != nil }

        #expect(server.updates.map(\.baseVersion) == [1, 1, 1])
        #expect(outbox.writes.first?.problem == .conflict(theirs: theirs))
    }

    /// Everything on the edited row is copied to the later ones, so another member's change
    /// to it is never carried along without asking.
    @Test func anyChangeByAnotherMemberMakesAFollowingEditWait() async {
        let server = FakeServer()
        let outbox = makeOutbox(server)
        let theirs = numbered(plainEdit(week(1), description: "Theirs").row!, version: 2)
        server.updateAnswers = [.failure(APIError.versionConflict(current: theirs, message: nil))]

        _ = await outbox.submit(edit(from: 1, raiseTo40))

        #expect(outbox.writes.first?.problem == .conflict(theirs: theirs))
    }

    @Test func anEditOfASeriesStoppedElsewhereGoesOutForThisExpenseAlone() async {
        let server = FakeServer()
        let outbox = makeOutbox(server)
        let plain = RecurringProjection.unlinked(week(1))
        server.rows = [plain]
        server.updateAnswers = [.failure(refused), .success(numbered(plain, version: 2))]

        let result = await outbox.submit(edit(from: 1, raiseTo40))

        guard case .confirmed = result else { Issue.record("expected confirmed, got \(result)"); return }
        #expect(server.updates.count == 2)
        #expect(server.updates.last?.reach == nil)
        #expect(server.updates.last?.amountCents == 4_000)
        #expect(outbox.writes.isEmpty)
    }

    @Test func aRefusalForAnyOtherReasonIsShown() async {
        let server = FakeServer()
        let outbox = makeOutbox(server)
        server.rows = weeks
        server.updateAnswers = [.failure(refused)]

        let result = await outbox.submit(edit(from: 1, raiseTo40))

        guard case .refused = result else { Issue.record("expected refused, got \(result)"); return }
        #expect(server.updates.count == 1)
    }

    @Test func aDeleteResentAfterItLandedIsDone() async {
        let server = FakeServer()
        let outbox = makeOutbox(server, isOnline: false)
        server.followingDeleteAnswers = [answerLost, gone]
        outbox.enqueue(deleteFollowing(from: 2))
        await waitUntil { outbox.writes.first?.attempts == 1 }

        server.rows = [week(0), week(1)].map(RecurringProjection.unlinked)
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }

        #expect(server.followingDeletes == [103, 103])
        #expect(server.deletes.isEmpty)
    }

    /// Another member deleted only the first of them, which leaves the rest repeating.
    @Test func aDeleteWhoseFirstRowIsGoneTakesTheRest() async {
        let server = FakeServer()
        let outbox = makeOutbox(server)
        server.rows = [week(0), week(2), week(3)]
        server.followingDeleteAnswers = [gone]

        _ = await outbox.submit(deleteFollowing(from: 1))

        #expect(server.followingDeletes == [102, 103])
        #expect(outbox.writes.isEmpty)
    }

    @Test func aDeleteWithNothingLaterLeftStopsTheRepeat() async {
        let server = FakeServer()
        let outbox = makeOutbox(server)
        server.rows = [week(0), week(1, version: 4)]
        server.followingDeleteAnswers = [gone]
        server.updateAnswers = [.success(week(1))]

        _ = await outbox.submit(deleteFollowing(from: 3))

        #expect(server.updates.map(\.expenseId) == [102])
        #expect(server.updates.first?.baseVersion == 4)
        #expect(server.updates.first?.reach == .following(repeat: .never, timeZone: TimeZone.current.identifier))
    }

    // MARK: Merging

    @Test func aFollowingDeleteTakesTheQueuedEditsOfItsRows() async {
        let server = FakeServer()
        let outbox = makeOutbox(server, isOnline: false)
        server.updateAnswers = [.failure(offline)]
        let following = edit(from: 1, raiseTo40)
        outbox.enqueue(following)
        await waitUntil { outbox.writes.first?.attempts == 1 }
        let shown = RecurringProjection.applying(following, to: weeks).sorted { $0.id < $1.id }

        outbox.enqueue(deleteFollowing(from: 1, in: shown))

        #expect(outbox.writes.count == 1)
        // Undoes the 30s the server has, not the 40s it never saw.
        #expect(outbox.writes[0].nets == [1: -4_500, 2: 4_500])
    }

    @Test func discardingAFollowingEditRedoesTheEditsMadeOnIt() async {
        let server = FakeServer()
        let outbox = makeOutbox(server, isOnline: false)
        server.updateAnswers = [.failure(offline)]
        let following = edit(from: 1, raiseTo40)
        outbox.enqueue(following)
        await waitUntil { outbox.writes.first?.attempts == 1 }
        let shown = RecurringProjection.applying(following, to: weeks)
        outbox.enqueue(plainEdit(shown.first { $0.id == 103 }!, description: "Deep clean"))

        server.updateAnswers = [.success(week(2))]
        outbox.discard(following.id)

        #expect(outbox.writes.map(\.row!.amount) == [30])
        #expect(outbox.writes.map(\.row!.description) == ["Deep clean"])
    }

    @Test func aLaterEditWaitsBehindAConflictOnItsRow() async {
        let server = FakeServer()
        let outbox = makeOutbox(server)
        let theirs = numbered(plainEdit(week(1), description: "Theirs").row!, version: 2)
        server.updateAnswers = [.failure(APIError.versionConflict(current: theirs, message: nil))]
        let following = edit(from: 1, raiseTo40)
        _ = await outbox.submit(following)

        outbox.enqueue(plainEdit(following.changes[2].after!, description: "Deep clean"))
        await Task.yield()

        #expect(server.updates.count == 1)
        #expect(outbox.writes.count == 2)
    }

    // MARK: Plans

    @Test func aQueuedEditOrDeleteShowsInThePlans() {
        let plan = RecurringPlan(id: 9, description: "Dinner", amount: 30, category: .general, paidBy: 1,
                                 frequency: .weekly, nextDueOn: "2026-09-29", endsOn: nil,
                                 progress: .init(added: 4, total: nil))
        let other = RecurringPlan(id: 10, description: "Rent", amount: 900, category: .rent, paidBy: 2,
                                  frequency: .monthly, nextDueOn: "2026-10-01", endsOn: nil,
                                  progress: .init(added: 2, total: nil))
        let now = Expense.parseTimestamp("2026-09-24T12:00:00Z")!

        let edited = RecurringProjection.applying([edit(from: 1, raiseTo40)], to: [plan, other], now: now)
        #expect(edited.map(\.amount) == [40, 900])
        #expect(edited.map(\.nextDueOn) == ["2026-09-29", "2026-10-01"])
        #expect(RecurringProjection.applying([edit(from: 1, repeats: .never)], to: [plan, other], now: now) == [other])
        #expect(RecurringProjection.applying([deleteFollowing(from: 1)], to: [plan, other], now: now) == [other])
    }

    @Test func plansNeverReadComeFromTheRows() {
        let now = Expense.parseTimestamp("2026-09-24T12:00:00Z")!

        let plans = RecurringProjection.plans(in: weeks, now: now)

        #expect(plans.map(\.id) == [9])
        #expect(plans.first?.amount == 30)
        #expect(plans.first?.progress == .init(added: 4, total: nil))
        #expect(RecurringProjection.plans(in: weeks.map(RecurringProjection.unlinked), now: now).isEmpty)
    }
}

// MARK: - Days a shorter month cuts short, and another time zone

/// What the app shows for an unsent edit against the server's rule: `ExpenseService.RestartFrom`
/// and `RecurringDueDays.ShortenedPlace` in the API.
@MainActor
struct RecurringPreviewDayTests {
    private static let zone = "America/Sao_Paulo"
    private let now = Expense.parseTimestamp("2026-03-10T12:00:00Z")!

    /// A monthly expense from 31 January, at midnight in Sao Paulo.
    private func rows(_ days: [String] = ["2026-01-31", "2026-02-28"], time: String = "03:00:00") -> [Expense] {
        days.enumerated().map { index, day in
            var row = TestExpense.make(id: 201 + index, paidBy: 1, amount: 30, splitAmounts: [1: 15, 2: 15], date: "\(day)T\(time)Z")
            row.recurringExpenseId = 9
            row.repeatFrequency = .monthly
            return row
        }
    }

    private func edit(
        _ rows: [Expense], from index: Int, zone: String = Self.zone, repeats: ExpenseRepeat? = nil,
        end: RepeatEndChange? = nil, date: Date? = nil
    ) -> PendingWrite {
        let base = rows[index]
        let request = ExpenseUpdateRequest(groupId: 1, expenseId: base.id, description: "Rent", date: date,
                                           reach: .following(repeat: repeats, timeZone: zone, end: end))
        let edited = RecurringProjection.edit(
            request, base: base, later: RecurringProjection.rows(after: base, in: rows), members: [], now: now
        )
        return PendingWrite(id: UUID(), groupId: 1, action: .editFollowing(request, base: base, row: edited.row, later: edited.later))
    }

    private func plan(next: String, endsOn: String? = nil, total: Int? = nil) -> RecurringPlan {
        RecurringPlan(id: 9, description: "Dinner", amount: 30, category: .general, paidBy: 1, frequency: .monthly,
                      nextDueOn: next, endsOn: endsOn, progress: .init(added: 2, total: total))
    }

    @Test func anEditOnAShortMonthKeepsTheNextDay() {
        let shown = RecurringProjection.applying([edit(rows(), from: 1)], to: [plan(next: "2026-03-31")], now: now)

        #expect(shown.map(\.nextDueOn) == ["2026-03-31"])
        #expect(shown.map(\.description) == ["Rent"])
    }

    /// 31 March to 31 December is ten more, and 30 December would be only nine.
    @Test func anEndIsCountedOnTheDaysTheServerAdds() {
        let write = edit(rows(), from: 1, end: .on("2026-12-31"))

        let shown = RecurringProjection.applying([write], to: [plan(next: "2026-03-31")], now: now)

        #expect(shown.first?.progress == .init(added: 2, total: 12))
    }

    @Test func aNewDateOrFrequencyCountsFromTheEditedDay() {
        let moved = edit(rows(), from: 1, date: Expense.parseTimestamp("2026-02-27T03:00:00Z"))
        let yearly = edit(rows(), from: 1, repeats: .yearly)

        #expect(RecurringProjection.applying([moved], to: [plan(next: "2026-03-31")], now: now).map(\.nextDueOn) == ["2026-03-27"])
        #expect(RecurringProjection.applying([yearly], to: [plan(next: "2026-03-31")], now: now).map(\.nextDueOn) == ["2027-02-28"])
    }

    @Test func plansNeverReadUseTheDayTheExpenseStartedOn() {
        // Noon in UTC, the same day wherever the test runs.
        #expect(RecurringProjection.plans(in: rows(time: "12:00:00"), now: now).map(\.nextDueOn) == ["2026-03-31"])
        // One that really is on the 28th stays there.
        let onThe28th = rows(["2026-01-28", "2026-02-28"], time: "12:00:00")
        #expect(RecurringProjection.plans(in: onThe28th, now: now).map(\.nextDueOn) == ["2026-03-28"])
    }

    /// Midnight in Sao Paulo is the evening before in New York. The server keeps the day and
    /// moves the date to its midnight in the new zone.
    @Test func anEditFromAnotherZoneKeepsTheDays() {
        let rows = rows(["2026-01-15", "2026-02-15"])

        let shown = RecurringProjection.applying(edit(rows, from: 0, zone: "America/New_York"), to: rows).sorted { $0.id < $1.id }

        #expect(shown.map(\.effectiveDate) == ["2026-01-15T05:00:00Z", "2026-02-15T05:00:00Z"].map(Expense.parseTimestamp))
        // From Tokyo it is already noon of the same day.
        let east = RecurringProjection.applying(edit(rows, from: 0, zone: "Asia/Tokyo"), to: rows).sorted { $0.id < $1.id }
        #expect(east.map(\.effectiveDate) == ["2026-01-14T15:00:00Z", "2026-02-14T15:00:00Z"].map(Expense.parseTimestamp))
    }

    @Test func aDateEnteredByHandIsNotMoved() {
        let rows = rows(["2026-01-15", "2026-02-15"], time: "17:42:10")

        let shown = RecurringProjection.applying(edit(rows, from: 0, zone: "America/New_York"), to: rows)

        #expect(shown.allSatisfy { row in rows.contains { $0.id == row.id && $0.effectiveDate == row.effectiveDate } })
    }
}

// MARK: - A session on saved rows

/// A group opened from this device's copy, in balance, with a server that cannot be reached.
@MainActor
private func makeSession(rows: [Expense], store: LocalStore, outbox: Outbox) -> GroupSession {
    let cache = GroupCache(store: store, userId: 1)
    let group = Group(id: 1, name: "Flat", description: nil, netBalanceCents: 0,
                      createdAt: "2026-01-01T12:00:00Z", members: TestExpense.members)
    cache.save(GroupSnapshot(group: group, expenses: rows, summary: nil, savedAt: Date()), groupId: 1)
    return GroupSession(
        groupId: 1,
        dataSource: GroupDataSource(
            group: { _ in throw offline },
            expenses: { _ in throw offline },
            summary: { _ in throw offline },
            waitForBalanceRetry: { _ in try await Task.sleep(for: .seconds(3600)) },
            requestBalanceRefresh: { _ in throw offline },
            deleteExpense: { _, _, _ in throw offline },
            deletePayment: { _, _ in throw offline }
        ),
        cache: cache,
        outbox: outbox
    )
}
