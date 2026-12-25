import Foundation
import Testing
@testable import Splitty

private let offline = APIError.networkError(URLError(.notConnectedToInternet))
/// The request went out and nothing came back, so the server may have it.
private let lostAnswer = APIError.networkError(URLError(.networkConnectionLost))
private let me = User(id: 1, name: "Alice", email: "alice@example.com", createdAt: "", updatedAt: "")

/// Groups and repeating expenses made without a network (ADR 0008).
@MainActor
@Suite(.appLanguage(.english))
struct OfflineCreateTests {
    private let server = FakeServer()
    private let store = LocalStore(url: nil)
    private let defaults = UserDefaults(suiteName: UUID().uuidString)!

    private func outbox(isOnline: Bool = false) -> Outbox {
        let outbox = Outbox(store: store, transport: server.transport, isOnline: isOnline,
                            wait: { _ in try await Task.sleep(for: .seconds(3600)) })
        outbox.setUser(1)
        return outbox
    }

    /// A group made with no network: its create has been tried once and is waiting.
    private func offlineGroup(_ outbox: Outbox, currency: Currency = .usd, failing error: Error = offline) async throws -> Int {
        server.groupCreateAnswers = [.failure(error)]
        let id = try await outbox.createGroup(GroupEdit(name: "Trip", currency: currency), by: me)
        await waitUntil { server.groupCreates.count == 1 && outbox.sendingId == nil }
        #expect(outbox.unsentGroup(id)?.name == "Trip")
        return id
    }

    private func created(_ id: Int, name: String = "Trip", currency: Currency = .usd) -> Result<GroupMutationResponse, Error> {
        .success(GroupMutationResponse(id: id, name: name, description: nil, currency: currency))
    }

    private func request(
        _ description: String, groupId: Int, cents: Int = 1000, date: Date = Date(), repeats: RepeatStart? = nil
    ) -> NewExpenseRequest {
        NewExpenseRequest(
            groupId: groupId, description: description, amountCents: cents, paidBy: 1, date: date,
            category: .general, splitMode: .equal,
            splits: [ExpenseSplitRequest(userId: 1, amountCents: cents, percentage: nil)], repeats: repeats
        )
    }

    private func stored(_ id: Int, groupId: Int, recurringId: Int? = nil, version: Int = 1) -> Result<Expense, Error> {
        var row = TestExpense.make(id: id, paidBy: 1, amount: 10, splitAmounts: [1: 10])
        row.groupId = groupId
        row.recurringExpenseId = recurringId
        row.repeatFrequency = recurringId == nil ? nil : .weekly
        row.version = version
        return .success(row)
    }

    private func sessions(_ outbox: Outbox) -> GroupSessionStore {
        let server = server
        let sessions = GroupSessionStore(defaults: defaults, dataSource: {
            GroupDataSource(
                group: { id in
                    #expect(id > 0, "asked the server for a group it does not have")
                    return Group(id: id, name: "Trip", description: nil, netBalanceCents: 0, createdAt: "2026-01-01T12:00:00Z",
                                 members: [GroupMember(id: 9, userId: 1, name: "Alice", email: "", avatarUrl: "")])
                },
                expenses: { _ in await server.rows },
                summary: { _ in .settled }
            )
        }, outbox: outbox)
        sessions.setSignedInUser(1)
        return sessions
    }

    // MARK: - A group

    @Test func aGroupMadeOfflineIsListedAndSurvivesARelaunch() async throws {
        let outbox = outbox()
        let id = try await offlineGroup(outbox)

        #expect(id < 0)
        #expect(outbox.shown([]).map(\.id) == [id])
        let relaunched = self.outbox()
        #expect(relaunched.shown([]).map(\.name) == ["Trip"])
        #expect(relaunched.shown([]).first?.members.map(\.userId) == [1])
        #expect(relaunched.makeLocalId() < id, "a local id was given out twice")
    }

    /// The ids are kept apart from the queue, which is empty again once everything is sent.
    @Test func localIdsNeverRepeatAcrossLaunches() async throws {
        let first = outbox()
        var given = [first.makeLocalId(), first.makeLocalId()]
        let second = outbox()
        given.append(second.makeLocalId())

        #expect(Set(given).count == 3)
    }

    @Test func theGroupGoesFirstAndEverythingMadeInItFollowsUnderItsRealId() async throws {
        let outbox = outbox()
        let sessions = sessions(outbox)
        let id = try await offlineGroup(outbox)
        let session = sessions.open(id)
        let form = session.expenseFormDataSource()
        for name in ["Taxi", "Lunch"] {
            session.report(.expenseCreated(try await form.create(request(name, groupId: id))))
        }
        #expect(session.expenses.count == 2)
        #expect(server.creates.isEmpty)

        server.groupCreateAnswers = [created(8)]
        server.createAnswers = [stored(50, groupId: 8), stored(51, groupId: 8)]
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }

        #expect(server.calls == ["new group", "new group", "create", "create"])
        #expect(server.groupCreates.map(\.1).count == 2 && Set(server.groupCreates.map(\.1)).count == 1)
        #expect(server.creates.map(\.groupId) == [8, 8])
        #expect(session.groupId == 8)
        #expect(sessions.session(for: id) === session, "the screen opened under the local id lost its session")
        #expect(sessions.session(for: 8) === session)
        #expect(sessions.currentGroupId == 8)
    }

    /// Killed right after the server's answer was saved: the queue, the saved copies and the
    /// group to reopen all have the real id.
    @Test func aRelaunchAfterTheAnswerFindsEverythingUnderTheRealId() async throws {
        let outbox = outbox()
        let sessions = sessions(outbox)
        let id = try await offlineGroup(outbox)
        sessions.open(id)
        _ = try await sessions.open(id).expenseFormDataSource().create(request("Taxi", groupId: id))
        server.groupCreateAnswers = [created(8)]
        server.createAnswers = [.failure(offline)]
        outbox.resume()
        await waitUntil { server.creates.count == 1 && outbox.sendingId == nil }
        // What a kill before the defaults were written would leave.
        defaults.set(id, forKey: "currentGroupId.1")
        server.createAnswers = [.failure(offline)]

        let relaunched = self.outbox()
        #expect(relaunched.writes.map(\.groupId) == [8])
        #expect(relaunched.writes.first?.row?.groupId == 8)
        #expect(relaunched.cache?.group(8)?.name == "Trip")
        #expect(relaunched.shown(relaunched.cache?.groups?.groups ?? []).map(\.id) == [8])
        let reopened = self.sessions(relaunched)
        #expect(reopened.currentGroupId == 8)
        #expect(reopened.current?.expenses.map(\.description) == ["Taxi"])
    }

    /// The app was killed between the server creating the group and saving its answer.
    @Test func aLostAnswerIsAskedForAgainUnderTheSameIdAndTheListShowsOneGroup() async throws {
        let outbox = outbox()
        let id = try await offlineGroup(outbox, failing: lostAnswer)
        let clientId = try #require(outbox.writes.first?.id)
        var listed = Group(id: 8, name: "Trip", description: nil, netBalanceCents: 0, createdAt: "2026-01-01T12:00:00Z", members: [])
        listed.clientId = clientId

        #expect(outbox.shown([listed]).map(\.id) == [id])

        server.groupCreateAnswers = [created(8)]
        let relaunched = self.outbox()
        await waitUntil { relaunched.writes.isEmpty }
        #expect(server.groupCreates.map(\.1) == [clientId, clientId])
        #expect(relaunched.shown([listed]).map(\.id) == [8])
    }

    /// Without the id nothing made in the group could be sent, so this is not taken as done.
    @Test func anAnswerThatCannotBeReadIsAskedForAgain() async throws {
        let outbox = outbox()
        let id = try await offlineGroup(outbox)
        server.groupCreateAnswers = [.failure(APIError.decodingError(URLError(.cannotParseResponse)))]
        outbox.resume()
        await waitUntil { server.groupCreates.count == 2 && outbox.sendingId == nil }

        #expect(outbox.unsentGroup(id) != nil)
        #expect(outbox.writes.first?.problem == nil)
    }

    @Test func aGroupThatCannotBeSentDoesNotHoldUpOtherGroups() async throws {
        let outbox = outbox()
        let id = try await offlineGroup(outbox)
        _ = try await ExpenseFormDataSource.queued(outbox: outbox, members: [], currency: .usd) { _ in nil }
            .create(request("Taxi", groupId: id))
        server.groupCreateAnswers = [.failure(APIError.httpError(503, message: nil))]
        server.createAnswers = [stored(70, groupId: 3)]
        outbox.resume()
        _ = try await ExpenseFormDataSource.queued(outbox: outbox, members: [], currency: .usd) { _ in nil }
            .create(request("Elsewhere", groupId: 3))
        await waitUntil { outbox.writes.count == 2 }

        #expect(server.creates.map(\.groupId) == [3])
    }

    // MARK: - Saving from a screen opened before the answer

    @Test func aSheetOpenedOnTheLocalGroupSavesToTheRealOne() async throws {
        let outbox = outbox()
        let sessions = sessions(outbox)
        let id = try await offlineGroup(outbox)
        let session = sessions.open(id)
        let sheet = session.expenseFormDataSource()
        let taxi = try await sheet.create(request("Taxi", groupId: id))
        session.report(.expenseCreated(taxi))
        server.groupCreateAnswers = [created(8)]
        server.createAnswers = [stored(50, groupId: 8)]
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }
        await waitUntil { session.row(50) != nil }

        server.createAnswers = [.failure(offline)]
        _ = try await sheet.create(request("Lunch", groupId: id))
        await waitUntil { server.creates.count == 2 }
        #expect(server.creates.last?.groupId == 8)
        // The row the sheet opened on has its real id too.
        _ = try await sheet.update(ExpenseUpdateRequest(groupId: id, expenseId: taxi.id, description: "Bus"))
        guard case .editExpense(let edit, let base, _) = outbox.writes.last?.action else { Issue.record("no edit"); return }
        #expect(edit.expenseId == 50 && edit.groupId == 8 && base.id == 50)

        try await outbox.edit(id, to: GroupEdit(name: "Lisbon", currency: .usd), from: GroupEdit(name: "Trip", currency: .usd))
        #expect(outbox.writes.last?.groupId == 8)
    }

    // MARK: - Group details

    /// The network is up and the server is not: the sheet closes instead of waiting for a send
    /// that cannot happen before the group's retry.
    @Test func savingInAGroupWaitingForItsRetryDoesNotWait() async throws {
        let outbox = outbox(isOnline: true)
        let id = try await offlineGroup(outbox)
        let session = sessions(outbox).open(id)

        let started = ContinuousClock.now
        session.report(.expenseCreated(try await session.expenseFormDataSource().create(request("Taxi", groupId: id))))

        #expect(ContinuousClock.now - started < .seconds(4))
        #expect(session.expenses.map(\.description) == ["Taxi"])
        #expect(server.creates.isEmpty)
    }

    /// Nothing is on the server yet, so there is one create, with the last values, and every
    /// amount in the currency the group ends up with.
    @Test func editingAnUnsentGroupChangesItsCreate() async throws {
        let outbox = outbox()
        let id = try await offlineGroup(outbox)
        let session = sessions(outbox).open(id)
        _ = try await session.expenseFormDataSource().create(request("Taxi", groupId: id))
        try await outbox.edit(id, to: GroupEdit(name: "Lisbon", description: "June", currency: .eur), from: GroupEdit(name: "Trip", currency: .usd))
        _ = try await session.expenseFormDataSource().create(request("Lunch", groupId: id))

        #expect(outbox.writes.count == 3)
        #expect(session.group?.name == "Lisbon")
        #expect(outbox.writes.compactMap(\.currency) == [.eur, .eur])
        #expect(outbox.writes.first?.newGroup?.description == "June")
    }

    /// The server may have the first name already and would answer a resend with it, so the
    /// edit follows as one.
    @Test func editingAGroupThatMayHaveLandedFollowsIt() async throws {
        let outbox = outbox()
        let id = try await offlineGroup(outbox, failing: lostAnswer)
        _ = try await sessions(outbox).open(id).expenseFormDataSource().create(request("Taxi", groupId: id))
        try await outbox.edit(id, to: GroupEdit(name: "Lisbon", currency: .eur), from: GroupEdit(name: "Trip", currency: .usd))
        #expect(outbox.shown([]).first?.name == "Lisbon")

        server.groupCreateAnswers = [created(8)]
        server.createAnswers = [stored(50, groupId: 8)]
        server.groupEditAnswers = [created(8, name: "Lisbon", currency: .eur)]
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }

        #expect(server.groupCreates.last?.0.name == "Trip")
        #expect(server.creates.map(\.currency) == [.usd])
        #expect(server.groupEdits == [GroupEdit(name: "Lisbon", currency: .eur)])
        #expect(server.calls.suffix(3) == ["new group", "create", "group"])
    }

    // MARK: - A refused create

    @Test func aRefusedGroupKeepsItsExpensesAndGoesOutOnceCorrected() async throws {
        let outbox = outbox()
        let id = try await offlineGroup(outbox, failing: lostAnswer)
        let session = sessions(outbox).open(id)
        _ = try await session.expenseFormDataSource().create(request("Taxi", groupId: id))
        // Queued behind the create, which might have landed. It has not.
        try await outbox.edit(id, to: GroupEdit(description: "June"), from: GroupEdit())
        server.groupCreateAnswers = [.failure(APIError.httpError(400, message: "No such name"))]
        outbox.resume()
        await waitUntil { outbox.writes.first?.problem != nil }

        #expect(outbox.shown([]).map(\.id) == [id])
        #expect(outbox.writes(for: id).count == 3)
        #expect(server.creates.isEmpty)
        #expect(outbox.isHeldByAProblem(try #require(outbox.writes.dropFirst().first)))

        server.groupCreateAnswers = [created(8, name: "Lisbon")]
        server.createAnswers = [stored(50, groupId: 8)]
        try await outbox.edit(id, to: GroupEdit(name: "Lisbon"), from: GroupEdit(name: "Trip"))
        await waitUntil { outbox.writes.isEmpty }
        #expect(server.groupCreates.last?.0.name == "Lisbon")
        #expect(server.groupCreates.last?.0.description == "June")
        #expect(server.groupEdits.isEmpty)
        #expect(server.creates.map(\.groupId) == [8])
    }

    @Test func aGroupRefusedWhileTheFormIsOpenIsNotKept() async {
        let outbox = outbox(isOnline: true)
        server.groupCreateAnswers = [.failure(APIError.httpError(400, message: "No"))]

        await #expect(throws: APIError.self) { try await outbox.createGroup(GroupEdit(name: "Trip"), by: me) }

        #expect(outbox.writes.isEmpty)
    }

    // MARK: - Leaving

    @Test func leavingAGroupNeverSentDropsItWithEverythingInIt() async throws {
        let outbox = outbox()
        let appState = AppState(groupSessions: sessions(outbox))
        let id = try await offlineGroup(outbox)
        appState.openGroup(id)
        _ = try await appState.groupSessions.open(id).expenseFormDataSource().create(request("Taxi", groupId: id))
        let group = try #require(outbox.unsentGroup(id))
        #expect(outbox.isOnlyHere(id))
        #expect(LeaveCopy(memberCount: 1, groupName: "Trip", isOnlyHere: true).message.contains("never saved"))

        try await outbox.leave(group)

        #expect(outbox.writes.isEmpty)
        #expect(outbox.shown([]).isEmpty)
        #expect(appState.groupsPath.isEmpty)
        #expect(server.leaves == 0)
    }

    /// The server may have it, so dropping it here would leave it there.
    @Test func leavingAGroupThatMayHaveLandedIsSentAfterIt() async throws {
        let outbox = outbox()
        let id = try await offlineGroup(outbox, failing: lostAnswer)
        try await outbox.leave(try #require(outbox.unsentGroup(id)))
        #expect(!outbox.isOnlyHere(id))
        #expect(outbox.shown([]).isEmpty)

        server.groupCreateAnswers = [created(8)]
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }
        #expect(server.calls == ["new group", "new group", "leave"])
    }

    @Test func leavingAGroupTheServerThenRefusesLeavesNothing() async throws {
        let outbox = outbox()
        let id = try await offlineGroup(outbox, failing: lostAnswer)
        try await outbox.leave(try #require(outbox.unsentGroup(id)))
        server.groupCreateAnswers = [.failure(APIError.httpError(400, message: "No"))]
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }

        #expect(server.leaves == 0)
    }

    // MARK: - Inviting

    @Test func invitingWaitsForTheGroupsRealId() async throws {
        let outbox = outbox(isOnline: true)
        let id = try await offlineGroup(outbox)
        server.groupCreateAnswers = [created(8)]

        #expect(await outbox.serverId(ofGroup: id) == 8)
        #expect(await outbox.serverId(ofGroup: 3) == 3)
    }

    @Test func invitingOfflineHasNoIdToOffer() async throws {
        let outbox = outbox()
        let id = try await offlineGroup(outbox)

        #expect(await outbox.serverId(ofGroup: id) == nil)
        #expect(server.groupCreates.count == 1)
    }

    // MARK: - The forms and the list

    @Test func theFormReturnsTheLocalIdWithoutANetwork() async {
        let outbox = outbox()
        server.groupCreateAnswers = [.failure(offline)]
        let form = GroupFormViewModel(outbox: outbox, currency: .gbp, currentUser: { me })
        form.name = " Trip "

        let id = await form.save()

        #expect(id.map { $0 < 0 } == true)
        #expect(outbox.shown([]).first?.name == "Trip")
        #expect(outbox.shown([]).first?.currency == .gbp)
    }

    /// A list read that left before the group was created must not take it off the list.
    @Test func theListKeepsAGroupCreatedWhileItWasBeingRead() async throws {
        let outbox = outbox()
        _ = try await offlineGroup(outbox)
        let gate = AsyncStream<Void>.makeStream()
        let list = GroupsViewModel(fetchGroups: { for await _ in gate.stream { break }; return [] })
        list.follow(outbox)
        let load = Task { await list.loadGroups(cache: outbox.cache) }
        await waitUntil { list.isLoading }
        server.groupCreateAnswers = [created(8)]
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }
        gate.continuation.yield()
        await load.value

        #expect(list.groups.map(\.id) == [8])
    }

    // MARK: - A repeating expense

    private let day = 86_400.0

    private func weekly(endsAfter count: Int? = nil, from start: Date) -> RepeatStart {
        let calendar = RecurringDueDays.calendar(in: .current)
        return RepeatStart(frequency: .weekly, timeZone: TimeZone.current.identifier, endsOn: count.map {
            RecurringDueDays.dayString(start.addingTimeInterval(Double($0 - 1) * 7 * day), calendar: calendar)
        })
    }

    /// A session of server group 3, which was read and has no rows, with a weekly expense in it.
    private func repeating(
        _ outbox: Outbox, endsAfter count: Int? = 4, from start: Date = Date()
    ) async throws -> (GroupSession, Expense) {
        let sessions = sessions(outbox)
        let session = sessions.open(3)
        await session.appear().value
        server.createAnswers = [.failure(offline)]
        let row = try await session.expenseFormDataSource().create(
            request("Gym", groupId: 3, date: start, repeats: weekly(endsAfter: count, from: start))
        )
        session.report(.expenseCreated(row))
        await waitUntil { server.creates.count == 1 && outbox.sendingId == nil }
        retained.append(sessions)
        return (session, try #require(session.expenses.first))
    }

    private let retained = Retained()

    @Test func aRepeatingExpenseIsShownWithItsRepeatAndInPlans() async throws {
        let outbox = outbox()
        let (session, row) = try await repeating(outbox)

        #expect(row.isRecurring)
        #expect(row.repeatFrequency == .weekly)
        #expect(row.installment == ExpenseInstallment(number: 1, total: 4))
        let plans = RecurringProjection.applying(session.unsentWrites, to: [])
        #expect(plans.map(\.progressText) == ["1 of 4"])
        #expect(plans.first?.nextDueOn == RecurringDueDays.dayString(
            Date().addingTimeInterval(7 * day), calendar: RecurringDueDays.calendar(in: .current)))
        #expect(plans.first?.latestExpense(in: session.expenses)?.id == row.id)
    }

    @Test func anEditOfThisAndFollowingChangesTheCreate() async throws {
        let outbox = outbox()
        let (session, row) = try await repeating(outbox)

        session.report(.expenseEditedWithFollowing(try await session.expenseFormDataSource().update(ExpenseUpdateRequest(
            groupId: 3, expenseId: row.id, description: "Pool", amountCents: 1500, paidBy: 1, splitMode: .equal,
            splits: [ExpenseSplitRequest(userId: 1, amountCents: 1500, percentage: nil)],
            reach: .following(repeat: .monthly, timeZone: "UTC", end: .never)
        ))))

        #expect(outbox.writes.count == 1)
        guard case .createExpense(let create, let shown) = outbox.writes.first?.action else { Issue.record("no create"); return }
        #expect(create.description == "Pool" && create.amountCents == 1500)
        #expect(create.repeats == RepeatStart(frequency: .monthly, timeZone: "UTC"))
        #expect(shown.repeatFrequency == .monthly && shown.installment == nil)
        #expect(session.expenses.map(\.description) == ["Pool"])
    }

    @Test func stoppingAnUnsentRepeatLeavesAPlainExpense() async throws {
        let outbox = outbox()
        let (session, row) = try await repeating(outbox)

        _ = try await session.expenseFormDataSource().update(ExpenseUpdateRequest(
            groupId: 3, expenseId: row.id, reach: .following(repeat: .never, timeZone: "UTC")
        ))

        guard case .createExpense(let create, let shown) = outbox.writes.first?.action else { Issue.record("no create"); return }
        #expect(create.repeats == nil)
        #expect(!shown.isRecurring)
        #expect(RecurringProjection.applying(session.unsentWrites, to: []).isEmpty)
    }

    /// The repeats keep the first values, so the server needs both the create and the edit, and
    /// a later change of everything goes on top of the two.
    @Test func editsWithEitherReachFollowTheCreateInOrder() async throws {
        let outbox = outbox()
        let (session, row) = try await repeating(outbox)
        let form = session.expenseFormDataSource()
        session.report(.expenseEdited(try await form.update(
            ExpenseUpdateRequest(groupId: 3, expenseId: row.id, description: "Trial", reach: .this))))
        session.report(.expenseEditedWithFollowing(try await form.update(ExpenseUpdateRequest(
            groupId: 3, expenseId: row.id, category: .groceries, reach: .following(repeat: nil, timeZone: "UTC")
        ))))
        #expect(outbox.writes.count == 3)
        #expect(session.expenses.map(\.description) == ["Trial"])

        server.createAnswers = [stored(50, groupId: 3, recurringId: 7)]
        server.updateAnswers = [stored(50, groupId: 3, recurringId: 7, version: 2), .failure(offline)]
        outbox.resume()
        await waitUntil { server.updates.count == 2 && outbox.sendingId == nil }

        #expect(server.creates.last?.description == "Gym")
        #expect(server.creates.last?.repeats?.frequency == .weekly)
        #expect(server.updates.map(\.expenseId) == [50, 50])
        #expect(server.updates.map(\.baseVersion) == [1, 2])
        #expect(server.updates.first?.reach == .this)
        guard case .editFollowing(_, let base, let shown, _) = outbox.writes.last?.action else { Issue.record("no edit"); return }
        #expect(base.recurringExpenseId == 7)
        #expect(shown.description == "Trial" && shown.category == .groceries)
    }

    @Test func deletingThisAndFollowingBeforeItIsSentDropsIt() async throws {
        let outbox = outbox()
        let (session, row) = try await repeating(outbox)
        _ = try await session.expenseFormDataSource().update(
            ExpenseUpdateRequest(groupId: 3, expenseId: row.id, description: "Trial", reach: .this))

        #expect(await session.delete(row, scope: .following).value == .deleted)

        #expect(outbox.writes.isEmpty)
        #expect(session.expenses.isEmpty)
    }

    /// Only the first one goes; what it repeats still comes.
    @Test func deletingOnlyThisOneStillSendsTheRepeat() async throws {
        let outbox = outbox()
        let (session, row) = try await repeating(outbox)

        #expect(await session.delete(row, scope: .this).value == .deleted)
        #expect(session.expenses.isEmpty)
        #expect(outbox.writes.count == 2)
        #expect(RecurringProjection.applying(session.unsentWrites, to: []).count == 1)

        server.createAnswers = [stored(50, groupId: 3, recurringId: 7)]
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }
        #expect(server.deletes == [50])
        #expect(server.followingDeletes.isEmpty)
    }

    @Test(arguments: [
        APIError.refused(400, code: .repeatStartsTooEarly, message: "x"),
        APIError.httpError(400, message: "A repeating expense cannot start before today.")
    ])
    func oneSentTooLateWaitsForANewStart(_ refusal: APIError) async throws {
        let outbox = outbox()
        let start = Date().addingTimeInterval(-40 * day)
        let (session, _) = try await repeating(outbox, endsAfter: 3, from: start)
        server.createAnswers = [.failure(refusal)]
        outbox.resume()
        await waitUntil { outbox.writes.first?.problem != nil }

        #expect(outbox.writes.first?.problem == .repeatStartsTooEarly)
        #expect(session.expenses.count == 1)
        guard case .createExpense(let create, _) = outbox.writes.first?.action else { Issue.record("no create"); return }
        let today = Date()
        let restarted = RecurringProjection.restarted(create, now: today)
        #expect(restarted.date == today)
        #expect(restarted.repeats == weekly(endsAfter: 3, from: today))
        #expect(restarted.description == "Gym" && restarted.clientId == create.clientId)
    }
}

/// Keeps the stores a helper made alive for the length of a test.
@MainActor
private final class Retained {
    private var objects: [AnyObject] = []
    func append(_ object: AnyObject) { objects.append(object) }
}
