import Foundation
import Testing
@testable import Splitty

private let offline = APIError.networkError(URLError(.notConnectedToInternet))
/// The request went out and nothing came back, so the server may have it.
private let lostAnswer = APIError.networkError(URLError(.networkConnectionLost))
/// What the API answers to a create it had and someone deleted: a version conflict without a row.
private let deletedSince = APIError.refused(409, code: .versionConflict, message: nil)
private let gone = APIError.httpError(404, message: nil)

/// What becomes of a change whose row another member deleted (ADR 0008).
@MainActor
@Suite(.appLanguage(.english))
struct SaveAsNewTests {
    private let server = FakeServer()
    private let store = LocalStore(url: nil)
    private let date = Date(timeIntervalSince1970: 1_790_000_000)
    private let group = Group(id: 1, name: "Trip", description: nil, netBalanceCents: 0,
                              createdAt: "2026-01-01T12:00:00Z", members: TestExpense.members)

    private func outbox() -> Outbox {
        let outbox = Outbox(store: store, transport: server.transport, wait: { _ in try await Task.sleep(for: .seconds(3600)) })
        outbox.setUser(1)
        return outbox
    }

    private func create(_ outbox: Outbox, repeats: RepeatStart? = nil) -> PendingWrite {
        let clientId = UUID()
        let request = NewExpenseRequest(
            groupId: 1, description: "Rent", amountCents: 1000, paidBy: 1, date: date, category: .rent, splitMode: .custom,
            splits: splits(1000), repeats: repeats, clientId: clientId, currency: .usd
        )
        let row = PendingRows.expense(from: request, id: outbox.makeLocalId(), clientId: clientId,
                                      recurringId: repeats == nil ? nil : outbox.makeLocalId(), members: TestExpense.members)
        return PendingWrite(id: clientId, groupId: 1, action: .createExpense(request, row: row))
    }

    private func settle(_ outbox: Outbox) -> PendingWrite {
        let clientId = UUID()
        let draft = SettleDraft(payeeId: 2, amountCents: 1000, date: date, currency: .usd, payerId: 1)
        let row = PendingRows.payment(draft, payerId: 1, id: outbox.makeLocalId(), groupId: 1,
                                      clientId: clientId, members: TestExpense.members)
        return PendingWrite(id: clientId, groupId: 1, action: .settle(draft, row: row))
    }

    private func splits(_ cents: Int) -> [ExpenseSplitRequest] {
        [1, 2].map { ExpenseSplitRequest(userId: $0, amountCents: cents / 2, percentage: nil) }
    }

    private func edit(_ row: Expense, _ change: (inout ExpenseUpdateRequest) -> Void) -> PendingWrite {
        var request = ExpenseUpdateRequest(groupId: 1, expenseId: row.id, baseVersion: row.version, currency: .usd)
        change(&request)
        if case .following = request.reach {
            let projected = RecurringProjection.edit(request, base: row, later: [], members: TestExpense.members, now: Date())
            return PendingWrite(id: UUID(), groupId: 1, action: .editFollowing(request, base: row, row: projected.row, later: []))
        }
        let edited = PendingRows.applying(request, to: row, members: TestExpense.members)
        return PendingWrite(id: UUID(), groupId: 1, action: .editExpense(request, base: row, row: edited))
    }

    /// Sends `write` and loses the answer, so what comes later is queued behind it.
    private func loseAnswer(to write: PendingWrite, in outbox: Outbox) async {
        server.createAnswers = [.failure(lostAnswer)]
        server.settleAnswers = [.failure(lostAnswer)]
        _ = await outbox.submit(write)
        #expect(outbox.writes.first?.mayBeApplied == true)
    }

    /// The resend finds that someone deleted the row meanwhile.
    private func resendAfterTheDelete(_ outbox: Outbox) async {
        server.createAnswers = [.failure(deletedSince)]
        server.settleAnswers = [.failure(deletedSince)]
        outbox.resume()
        await waitUntil { outbox.sendingId == nil && outbox.writes.first.map { $0.problem != nil } ?? true }
    }

    // MARK: - A create

    @Test func aCreateGoesOutUnderANewClientId() async throws {
        let outbox = outbox()
        let write = create(outbox)
        await loseAnswer(to: write, in: outbox)
        await resendAfterTheDelete(outbox)
        #expect(outbox.writes.first?.problem == .deletedElsewhere)

        server.createAnswers = [.failure(offline)]
        let row = try #require(outbox.saveAsNew(write.id, in: group))
        await waitUntil { server.creates.count == 3 && outbox.sendingId == nil }

        #expect(server.creates[1].clientId == write.id)
        #expect(server.creates[2].clientId != write.id)
        #expect(server.creates[2].clientId == row.clientId)
        #expect(outbox.writes.map(\.id) == [row.clientId])
        #expect(outbox.writes.first?.mayBeApplied == false)
    }

    @Test func aRepeatingExpenseKeepsRepeating() async throws {
        let outbox = outbox()
        let repeats = RepeatStart(frequency: .monthly, timeZone: "UTC", endsOn: "2027-09-21")
        let write = create(outbox, repeats: repeats)
        await loseAnswer(to: write, in: outbox)
        await resendAfterTheDelete(outbox)

        server.createAnswers = [.failure(offline)]
        let row = try #require(outbox.saveAsNew(write.id, in: group))
        await waitUntil { server.creates.count == 3 && outbox.sendingId == nil }

        #expect(server.creates.last?.repeats == repeats)
        #expect(server.creates.last?.date == date)
        #expect(row.repeatFrequency == .monthly)
        #expect(row.isRecurring)
    }

    /// More than 30 days late by then: the server refuses it, and the member can start it today.
    @Test func aRepeatingExpenseThatStartedTooLongAgoAsksForANewStart() async throws {
        let outbox = outbox()
        let write = create(outbox, repeats: RepeatStart(frequency: .monthly, timeZone: "UTC"))
        await loseAnswer(to: write, in: outbox)
        await resendAfterTheDelete(outbox)

        server.createAnswers = [.failure(APIError.refused(400, code: .repeatStartsTooEarly, message: nil))]
        let row = try #require(outbox.saveAsNew(write.id, in: group))
        await waitUntil { outbox.writes.first?.problem != nil }

        #expect(outbox.writes.first?.problem == .repeatStartsTooEarly)
        #expect(outbox.writes.first?.id == row.clientId)
    }

    @Test func theNewRowCarriesTheEditsQueuedBehindTheCreate() async throws {
        let outbox = outbox()
        let write = create(outbox)
        await loseAnswer(to: write, in: outbox)
        let first = edit(try #require(write.row)) { $0.description = "Rent and water" }
        outbox.enqueue(first)
        outbox.enqueue(edit(try #require(first.row)) { $0.amountCents = 3000; $0.splits = splits(3000) })
        await resendAfterTheDelete(outbox)

        server.createAnswers = [.failure(offline)]
        let row = try #require(outbox.saveAsNew(write.id, in: group))
        await waitUntil { server.creates.count == 3 && outbox.sendingId == nil }

        #expect(row.description == "Rent and water")
        #expect(row.amount == 30)
        #expect(server.creates.last?.description == "Rent and water")
        #expect(server.creates.last?.amountCents == 3000)
        #expect(outbox.writes.count == 1)
        #expect(server.updates.isEmpty)
    }

    @Test func aNewPaymentCarriesItsEditsToo() async throws {
        let outbox = outbox()
        let write = settle(outbox)
        await loseAnswer(to: write, in: outbox)
        let row = try #require(write.row)
        let request = SettlementUpdateRequest(groupId: 1, expenseId: row.id, amountCents: 700)
        outbox.enqueue(PendingWrite(id: UUID(), groupId: 1, action: .editSettlement(
            request, base: row, row: PendingRows.applying(request, to: row)
        )))
        await resendAfterTheDelete(outbox)

        server.settleAnswers = [.failure(offline)]
        let saved = try #require(outbox.saveAsNew(write.id, in: group))
        await waitUntil { server.settles.count == 3 && outbox.sendingId == nil }

        #expect(server.settles.last?.0.amountCents == 700)
        #expect(server.settles.last?.1 != write.id)
        #expect(server.settles.last?.1 == saved.clientId)
        #expect(outbox.writes.count == 1)
    }

    /// "This and following" edits change how the new expense repeats; one of the first expense
    /// alone does not, so it goes out behind the create.
    @Test func editsOfARepeatingExpenseReachAsFarAsTheyDid() async throws {
        let outbox = outbox()
        let write = create(outbox, repeats: RepeatStart(frequency: .monthly, timeZone: "UTC"))
        await loseAnswer(to: write, in: outbox)
        let following = edit(try #require(write.row)) {
            $0.description = "New rent"
            $0.reach = .following(repeat: .weekly, timeZone: "UTC")
        }
        outbox.enqueue(following)
        let alone = edit(try #require(following.row)) { $0.description = "First rent"; $0.reach = .this }
        outbox.enqueue(alone)
        await resendAfterTheDelete(outbox)

        var stored = try #require(following.row)
        stored = Expense(
            id: 50, groupId: 1, paidBy: 1, amount: 10, description: "New rent", type: .expense, category: .rent,
            splitMode: .custom, date: stored.date, createdAt: stored.createdAt, updatedAt: stored.updatedAt,
            paidByUser: stored.paidByUser, splits: stored.splits, recurringExpenseId: 8, repeatFrequency: .weekly, version: 1
        )
        server.createAnswers = [.success(stored)]
        server.updateAnswers = [.success(stored)]
        _ = outbox.saveAsNew(write.id, in: group)
        await waitUntil { outbox.writes.isEmpty }

        #expect(server.creates.last?.description == "New rent")
        #expect(server.creates.last?.repeats?.frequency == .weekly)
        #expect(server.updates.map(\.expenseId) == [50])
        #expect(server.updates.first?.description == "First rent")
        #expect(server.updates.first?.reach == .this)
    }

    // MARK: - Deleted here as well

    @Test(arguments: [false, true])
    func deletingItHereTooLeavesNothingToAsk(isPayment: Bool) async throws {
        let outbox = outbox()
        let write = isPayment ? settle(outbox) : create(outbox)
        await loseAnswer(to: write, in: outbox)
        let row = try #require(write.row)
        outbox.enqueue(PendingWrite(id: UUID(), groupId: 1, action: isPayment ? .deleteSettlement(base: row) : .deleteExpense(base: row)))
        #expect(outbox.writes.count == 2)

        await resendAfterTheDelete(outbox)

        #expect(outbox.writes.isEmpty)
        #expect(server.deletes.isEmpty)
    }

    @Test func deletingAllOfANewRepeatingExpenseLeavesNothingToAsk() async throws {
        let outbox = outbox()
        let write = create(outbox, repeats: RepeatStart(frequency: .weekly, timeZone: "UTC"))
        await loseAnswer(to: write, in: outbox)
        outbox.enqueue(PendingWrite(id: UUID(), groupId: 1, action: .deleteFollowing(base: try #require(write.row), later: [])))

        await resendAfterTheDelete(outbox)

        #expect(outbox.writes.isEmpty)
        #expect(server.followingDeletes.isEmpty)
    }

    /// The member deleted the first expense and kept the repeats, so there is still something to save.
    @Test func deletingOnlyTheFirstOfANewRepeatingExpenseStillAsks() async throws {
        let outbox = outbox()
        let write = create(outbox, repeats: RepeatStart(frequency: .weekly, timeZone: "UTC"))
        await loseAnswer(to: write, in: outbox)
        outbox.enqueue(PendingWrite(id: UUID(), groupId: 1, action: .deleteExpense(base: try #require(write.row))))
        await resendAfterTheDelete(outbox)
        #expect(outbox.writes.first?.problem == .deletedElsewhere)

        var stored = try #require(write.row)
        stored = TestExpense.make(id: 50, paidBy: 1, amount: 10, splitAmounts: [1: 5, 2: 5], date: stored.date)
        server.createAnswers = [.success(stored)]
        _ = outbox.saveAsNew(write.id, in: group)
        await waitUntil { outbox.writes.isEmpty }

        #expect(server.creates.last?.repeats?.frequency == .weekly)
        #expect(server.deletes == [50])
    }

    // MARK: - An edit

    private func repeating(id: Int, date: String = "2026-09-21T00:00:00Z") -> Expense {
        var row = TestExpense.make(id: id, paidBy: 1, amount: 10, splitAmounts: [1: 5, 2: 5], splitMode: .custom, date: date)
        row.recurringExpenseId = 8
        row.repeatFrequency = .monthly
        row.version = 1
        return row
    }

    private func refusedEdit(of row: Expense, reach: EditReach, in outbox: Outbox) async -> PendingWrite {
        let write = edit(row) { $0.description = "New rent"; $0.reach = reach }
        server.updateAnswers = [.failure(gone)]
        _ = await outbox.submit(write)
        #expect(outbox.writes.first?.problem == .deletedElsewhere)
        server.createAnswers = [.failure(offline)]
        return write
    }

    @Test func anEditOfThisAndFollowingKeepsRepeating() async throws {
        let outbox = outbox()
        let write = await refusedEdit(of: repeating(id: 20), reach: .following(repeat: nil, timeZone: "UTC"), in: outbox)

        let row = try #require(outbox.saveAsNew(write.id, in: group))
        await waitUntil { server.creates.count == 1 && outbox.sendingId == nil }

        #expect(server.creates.first?.repeats == RepeatStart(frequency: .monthly, timeZone: "UTC"))
        #expect(server.creates.first?.description == "New rent")
        #expect(row.repeatFrequency == .monthly)
    }

    /// Only that one expense was deleted. The group still repeats it, and must not twice.
    @Test func anEditDoesNotStartASecondRepeatBesideTheOneTheGroupStillHas() async throws {
        let outbox = outbox()
        outbox.cache?.save(GroupSnapshot(group: nil, expenses: [repeating(id: 21, date: "2026-10-21T00:00:00Z")],
                                         summary: nil, savedAt: Date()), groupId: 1)
        let write = await refusedEdit(of: repeating(id: 20), reach: .following(repeat: nil, timeZone: "UTC"), in: outbox)

        _ = outbox.saveAsNew(write.id, in: group)
        await waitUntil { server.creates.count == 1 && outbox.sendingId == nil }

        #expect(server.creates.first?.repeats == nil)
    }

    @Test func anEditOfOneExpenseAloneBecomesOneExpense() async throws {
        let outbox = outbox()
        let write = await refusedEdit(of: repeating(id: 20), reach: .this, in: outbox)

        _ = outbox.saveAsNew(write.id, in: group)
        await waitUntil { server.creates.count == 1 && outbox.sendingId == nil }

        #expect(server.creates.first?.repeats == nil)
    }

    /// The second edit was made while the first was on its way. One new row holds both.
    @Test func twoEditsOfADeletedRowBecomeOneNewRow() async throws {
        let outbox = outbox()
        var row = TestExpense.make(id: 20, paidBy: 1, amount: 10, splitAmounts: [1: 5, 2: 5], splitMode: .custom)
        row.version = 1
        let first = edit(row) { $0.description = "Lunch" }
        server.updateAnswers = [.failure(lostAnswer)]
        _ = await outbox.submit(first)
        outbox.enqueue(edit(try #require(first.row)) { $0.category = .taxi })
        #expect(outbox.writes.count == 2)
        server.updateAnswers = [.failure(gone)]
        outbox.resume()
        await waitUntil { outbox.writes.first?.problem != nil }

        server.createAnswers = [.failure(offline)]
        _ = outbox.saveAsNew(first.id, in: group)
        await waitUntil { server.creates.count == 1 && outbox.sendingId == nil }

        #expect(server.creates.first?.description == "Lunch")
        #expect(server.creates.first?.category == .taxi)
        #expect(outbox.writes.count == 1)
        #expect(server.updates.count == 2)
    }

    // MARK: - The notice

    @Test func theNoticeFitsWhatWasLost() {
        let outbox = outbox()
        let row = TestExpense.make(id: 20, paidBy: 1, amount: 10, splitAmounts: [1: 5, 2: 5])
        #expect(create(outbox).deletedElsewhereNotice == "This was saved, but someone deleted it afterwards.")
        #expect(settle(outbox).deletedElsewhereNotice == "This was saved, but someone deleted it afterwards.")
        #expect(edit(row) { $0.description = "Lunch" }.deletedElsewhereNotice == "Someone deleted this before your edit arrived.")
    }

    @Test(arguments: AppLanguage.allCases)
    func theNoticesAreTranslated(language: AppLanguage) {
        let (new, edited) = AppLanguage.$pinned.withValue(language) { (L10n.Sync.problemDeletedSaved, L10n.Sync.problemDeleted) }
        #expect(new != edited)
        if language != .english { #expect(new != "This was saved, but someone deleted it afterwards.") }
    }
}
