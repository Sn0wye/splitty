import Combine
import Foundation
import Testing
@testable import Splitty

private let offline = APIError.networkError(URLError(.notConnectedToInternet))
private let outstanding = APIError.refused(409, code: .outstandingBalance, message: nil)
private let balancesPending = APIError.refused(409, code: .balancesPending, message: nil)

/// Group details, leaving, removing a member and the profile, queued like any other write
/// (ADR 0008).
@MainActor
@Suite(.appLanguage(.english))
struct OfflineGroupTests {
    private let server = FakeServer()
    private let store = LocalStore(url: nil)
    private let trip = GroupEdit(name: "Trip", description: "Cabin", currency: .usd)
    private let group = Group(id: 1, name: "Trip", description: "Cabin", netBalanceCents: 0,
                              createdAt: "2026-01-01T12:00:00Z", members: TestExpense.members)

    /// Offline, so nothing is sent until `reconnect`. Retries never fire on their own.
    private func outbox(isOnline: Bool = true) -> Outbox {
        let outbox = Outbox(store: store, transport: server.transport, isOnline: isOnline,
                            wait: { _ in try await Task.sleep(for: .seconds(3600)) })
        outbox.setUser(1)
        return outbox
    }

    /// Queues on a server that cannot be reached: the first write tries once and backs off.
    private func unreachableOutbox() async -> Outbox {
        let outbox = outbox()
        server.createAnswers = [.failure(offline)]
        _ = await outbox.submit(expense(outbox, .usd))
        server.calls = []
        server.creates = []
        return outbox
    }

    private func expense(_ outbox: Outbox, _ currency: Currency, amountCents: Int = 1000) -> PendingWrite {
        let id = UUID()
        let request = NewExpenseRequest(
            groupId: 1, description: "Taxi", amountCents: amountCents, paidBy: 1, date: Date(timeIntervalSince1970: 1_790_000_000),
            category: .general, splitMode: .custom,
            splits: [1, 2].map { ExpenseSplitRequest(userId: $0, amountCents: amountCents / 2, percentage: nil) },
            clientId: id, currency: currency
        )
        let row = PendingRows.expense(from: request, id: outbox.makeLocalId(), clientId: id, members: TestExpense.members)
        return PendingWrite(id: id, groupId: 1, action: .createExpense(request, row: row))
    }

    private func stored(_ id: Int) -> Result<Expense, Error> {
        .success(TestExpense.make(id: id, paidBy: 1, amount: 10, splitAmounts: [1: 5, 2: 5]))
    }

    private func edit(_ edit: GroupEdit, base: GroupEdit? = nil, groupId: Int = 1) -> PendingWrite {
        PendingWrite(id: UUID(), groupId: groupId, action: .editGroup(edit, base: base ?? trip))
    }

    private func leave(_ groupId: Int = 1) -> PendingWrite {
        PendingWrite(id: UUID(), groupId: groupId, action: .leaveGroup(name: "Trip"))
    }

    private func remove(_ member: GroupMember) -> PendingWrite {
        PendingWrite(id: UUID(), groupId: 1, action: .removeMember(member))
    }

    private func answer(_ edit: GroupEdit) -> Result<GroupMutationResponse, Error> {
        .success(GroupMutationResponse(id: 1, name: edit.name ?? "Trip", description: edit.description, currency: edit.currency))
    }

    // MARK: - Details and currency

    @Test func anEditSendsOnlyWhatChanged() {
        let form = GroupEdit(name: "Trip", description: "Cabin", currency: .eur)

        #expect(form.changes(against: trip) == GroupEdit(currency: .eur))
        #expect(trip.changes(against: trip).isEmpty)
        #expect(GroupEdit(name: "Trip", description: "", currency: .usd).changes(against: GroupEdit(name: "Trip", currency: .usd)).isEmpty)
    }

    @Test func editsOfTheDetailsGoOutAsOne() async {
        let outbox = await unreachableOutbox()
        outbox.enqueue(edit(GroupEdit(name: "Lisbon")))
        outbox.enqueue(edit(GroupEdit(description: "Alfama"), base: GroupEdit(name: "Lisbon", description: "Cabin", currency: .usd)))
        outbox.enqueue(edit(GroupEdit(name: "Lisbon 2026"), base: GroupEdit(name: "Lisbon", description: "Alfama", currency: .usd)))

        #expect(outbox.writes.count == 2)
        #expect(outbox.shown(group).name == "Lisbon 2026")
        #expect(outbox.shown(group).description == "Alfama")
        server.createAnswers = [stored(5)]
        server.groupEditAnswers = [answer(GroupEdit(name: "Lisbon 2026", description: "Alfama"))]
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }
        #expect(server.groupEdits == [GroupEdit(name: "Lisbon 2026", description: "Alfama")])
    }

    @Test func puttingTheDetailsBackLeavesNothingToSend() async {
        let outbox = outbox(isOnline: false)
        server.createAnswers = [.failure(offline)]
        outbox.enqueue(expense(outbox, .usd))
        await waitUntil { server.creates.count == 1 }
        outbox.enqueue(edit(GroupEdit(name: "Lisbon")))

        outbox.enqueue(edit(GroupEdit(name: "Trip"), base: GroupEdit(name: "Lisbon", description: "Cabin", currency: .usd)))

        #expect(outbox.writes.count == 1)
        #expect(outbox.shown(group).name == "Trip")
    }

    /// Dollars, then a relabel, then euros: each amount has to arrive while the group is in
    /// the currency it was written in.
    @Test func amountsStayOnTheirSideOfACurrencyChange() async {
        let outbox = await unreachableOutbox()
        outbox.enqueue(edit(GroupEdit(currency: .eur)))
        outbox.enqueue(expense(outbox, .eur))
        // A later name joins the earlier edit, a later currency cannot.
        outbox.enqueue(edit(GroupEdit(name: "Lisbon"), base: GroupEdit(name: "Trip", description: "Cabin", currency: .eur)))
        outbox.enqueue(edit(GroupEdit(currency: .gbp), base: GroupEdit(name: "Lisbon", description: "Cabin", currency: .eur)))

        server.createAnswers = [stored(5), stored(6)]
        server.groupEditAnswers = [answer(GroupEdit(name: "Lisbon", currency: .eur)), answer(GroupEdit(name: "Lisbon", currency: .gbp))]
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }

        #expect(server.calls == ["create", "group", "create", "group"])
        #expect(server.creates.map(\.currency) == [.usd, .eur])
        #expect(server.groupEdits == [GroupEdit(name: "Lisbon", currency: .eur), GroupEdit(currency: .gbp)])
    }

    @Test func anEditMadeAfterACurrencyChangeDoesNotFoldBehindIt() async {
        let outbox = outbox()
        server.createAnswers = [.failure(APIError.httpError(429, message: nil))]
        let taxi = expense(outbox, .usd)
        _ = await outbox.submit(taxi)
        outbox.enqueue(edit(GroupEdit(currency: .eur)))
        let row = taxi.row!
        let request = ExpenseUpdateRequest(groupId: 1, expenseId: row.id, description: "Bus", currency: .eur)

        outbox.enqueue(PendingWrite(id: UUID(), groupId: 1, action: .editExpense(
            request, base: row, row: PendingRows.applying(request, to: row, members: [])
        )))

        #expect(outbox.writes.map(\.currency) == [.usd, nil, .eur])
    }

    /// The member relabelled the group knowing the amount was in it, so it is in the new
    /// currency like the rest (ADR 0007).
    @Test func anAmountHeldBackAcrossACurrencyChangeFollowsIt() async {
        let outbox = await unreachableOutbox()
        outbox.enqueue(edit(GroupEdit(currency: .eur)))
        server.createAnswers = [.failure(APIError.httpError(400, message: "No"))]
        server.groupEditAnswers = [answer(GroupEdit(currency: .eur))]
        outbox.resume()
        await waitUntil { outbox.writes.count == 1 }

        #expect(outbox.writes.first?.problem == .refused(message: "No"))
        #expect(outbox.writes.first?.currency == .eur)
    }

    @Test func amountsWaitForARefusedCurrencyChangeAndDiscardingItPutsThemBack() async throws {
        let outbox = await unreachableOutbox()
        let relabel = edit(GroupEdit(currency: .eur))
        outbox.enqueue(relabel)
        outbox.enqueue(expense(outbox, .eur))
        server.createAnswers = [stored(5)]
        server.groupEditAnswers = [.failure(APIError.httpError(400, message: "No"))]
        outbox.resume()
        await waitUntil { outbox.writes.first?.problem != nil }

        #expect(outbox.isHeldByAProblem(try #require(outbox.writes.last)))
        #expect(outbox.shown(group).currency == .usd)
        server.createAnswers = [stored(6)]
        outbox.discard(relabel.id)
        await waitUntil { outbox.writes.isEmpty }
        #expect(server.creates.last?.currency == .usd)
    }

    @Test func theSavedCopiesTakeAConfirmedEdit() async {
        let outbox = outbox()
        outbox.cache?.save(groups: [group])
        // Another member's description comes back with the answer.
        server.groupEditAnswers = [answer(GroupEdit(name: "Lisbon", description: "Theirs", currency: .usd))]

        _ = await outbox.submit(edit(GroupEdit(name: "Lisbon")))

        #expect(outbox.cache?.group(1)?.name == "Lisbon")
        #expect(outbox.cache?.group(1)?.description == "Theirs")
    }

    @Test func theFormSendsNothingWhenNothingChanged() async {
        let outbox = outbox()
        let form = GroupFormViewModel(existingGroupId: 1, outbox: outbox, name: "Trip", description: "Cabin", currency: .usd)

        #expect(await form.save() == 1)

        #expect(server.calls.isEmpty)
        #expect(outbox.writes.isEmpty)
    }

    // MARK: - Leaving

    @Test func aLeaveGoesOutAfterEverythingElseInTheGroup() async {
        let outbox = await unreachableOutbox()
        outbox.enqueue(leave())
        outbox.enqueue(expense(outbox, .usd))
        #expect(outbox.shown([group]).isEmpty)

        server.createAnswers = [stored(5), stored(6)]
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }

        #expect(server.calls == ["create", "create", "leave"])
    }

    @Test func aLeaveWaitsForAWriteThatNeedsTheMember() async throws {
        let outbox = await unreachableOutbox()
        let taxi = try #require(outbox.writes.first)
        outbox.enqueue(leave())
        server.createAnswers = [.failure(APIError.httpError(400, message: "No"))]
        outbox.resume()
        await waitUntil { outbox.writes.first?.problem != nil }

        #expect(server.leaves == 0)
        #expect(outbox.writes.count == 2)
        #expect(outbox.isHeldByAProblem(try #require(outbox.writes.last)))

        outbox.discard(taxi.id)
        await waitUntil { outbox.writes.isEmpty }
        #expect(server.leaves == 1)
    }

    @Test func aLeaveRefusedLaterBringsTheGroupBackAndCanBeTriedAgain() async throws {
        let outbox = await unreachableOutbox()
        outbox.enqueue(leave())
        server.createAnswers = [stored(5)]
        server.leaveAnswers = [outstanding]
        outbox.resume()
        await waitUntil { outbox.writes.first?.problem != nil }

        #expect(outbox.shown([group]).map(\.id) == [1])
        let refused = try #require(outbox.writes.first)
        #expect(refused.membershipRefusal == "You are still in Trip. Settle your balance there before you leave.")

        // The payment that settles it goes first, though it was made later.
        server.calls = []
        server.createAnswers = [stored(6)]
        _ = await outbox.submit(expense(outbox, .usd))
        outbox.tryAgain(refused.id)
        await waitUntil { outbox.writes.isEmpty }
        #expect(server.calls == ["create", "leave"])
    }

    @Test func aLeaveRefusedAtOnceIsShownWhereItWasMade() async {
        let outbox = outbox()
        server.leaveAnswers = [outstanding]

        await #expect(throws: APIError.self) { try await outbox.leave(group) }

        #expect(outbox.writes.isEmpty)
    }

    /// The first try's answer was lost, and by the second the member is out.
    @Test func aResentLeaveTheServerAlreadyAppliedIsDone() async {
        let outbox = outbox()
        server.leaveAnswers = [APIError.networkError(URLError(.timedOut)), APIError.httpError(403, message: nil)]
        _ = await outbox.submit(leave())
        #expect(outbox.writes.count == 1)

        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }
        #expect(server.leaves == 2)
    }

    @Test func balancesStillPendingHoldBackOnlyTheLeave() async {
        let outbox = outbox()
        server.leaveAnswers = [balancesPending]
        guard case .queued = await outbox.submit(leave()) else { Issue.record("not queued"); return }
        #expect(outbox.writes.first?.problem == nil)

        server.groupEditAnswers = [.success(GroupMutationResponse(id: 2, name: "Other", description: nil))]
        let other = edit(GroupEdit(name: "Other"), groupId: 2)
        guard case .confirmed = await outbox.submit(other) else { Issue.record("not sent"); return }

        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }
        #expect(server.calls == ["leave", "group", "leave"])
    }

    @Test func theCopyOfAGroupBeingLeftIsKeptUntilTheServerConfirms() async {
        let outbox = outbox()
        let sessions = GroupSessionStore(defaults: UserDefaults(suiteName: UUID().uuidString)!, outbox: outbox)
        let state = AppState(groupSessions: sessions)
        outbox.cache?.save(GroupSnapshot(group: group, expenses: [], summary: nil, savedAt: Date()), groupId: 1)
        server.leaveAnswers = [offline]
        _ = await outbox.submit(leave())

        state.exitGroup(1)
        #expect(state.exitedGroupId == nil)
        #expect(outbox.cache?.snapshot(groupId: 1) != nil)

        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }
        #expect(outbox.cache?.snapshot(groupId: 1) == nil)
    }

    @Test func aLeaveThatLandsWhileTheGroupIsOpenClosesIt() async {
        let outbox = outbox()
        let state = AppState(groupSessions: GroupSessionStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!, dataSource: { .unreachable }, outbox: outbox
        ))
        state.openGroup(1, seed: group)

        _ = await outbox.submit(leave())

        #expect(state.groupsPath.isEmpty)
        #expect(state.exitedGroupId == 1)
    }

    @Test func theGroupsListFollowsTheQueue() async {
        let outbox = outbox()
        let other = Group(id: 2, name: "Home", description: nil, netBalanceCents: 500, createdAt: "2026-01-01T12:00:00Z", members: [])
        let list = GroupsViewModel(fetchGroups: { [group] in [group, other] })
        list.follow(outbox)
        await list.loadGroups()
        server.leaveAnswers = [offline]
        _ = await outbox.submit(leave(2))
        outbox.enqueue(edit(GroupEdit(name: "Lisbon")))

        #expect(list.groups.map(\.name) == ["Lisbon"])
        #expect(list.overallBalances == [])

        // Sent, and no read since: the list still knows.
        server.groupEditAnswers = [answer(GroupEdit(name: "Lisbon", description: "Cabin", currency: .usd))]
        outbox.resume()
        await waitUntil { outbox.writes.isEmpty }
        #expect(list.groups.map(\.name) == ["Lisbon"])
    }

    // MARK: - Removing a member

    @Test func aRemovedMemberIsGoneAtOnceAndBackWhenRefused() async throws {
        let outbox = await unreachableOutbox()
        let session = GroupSession(groupId: 1, seed: group, dataSource: .unreachable, outbox: outbox)
        outbox.enqueue(remove(TestExpense.members[1]))
        #expect(!session.members.contains { $0.userId == 2 })
        #expect(session.unsentWrites.count == 2)

        server.createAnswers = [stored(5)]
        server.removalAnswers = [outstanding]
        outbox.resume()
        await waitUntil { outbox.writes.first?.problem != nil }

        #expect(session.members.contains { $0.userId == 2 })
        #expect(outbox.writes.first?.membershipRefusal == "Bob is still in the group. Their balance has to be settled first.")
    }

    @Test func aMemberAlreadyGoneCountsAsRemovedAndIsNotShownAgain() async {
        let outbox = outbox()
        let session = GroupSession(groupId: 1, seed: group, dataSource: .unreachable, outbox: outbox)
        server.removalAnswers = [APIError.httpError(404, message: nil)]

        _ = await outbox.submit(remove(TestExpense.members[1]))

        #expect(outbox.writes.isEmpty)
        #expect(!session.members.contains { $0.userId == 2 })
    }

    @Test func aRemovalByAMemberWhoIsOutIsRefused() async {
        let outbox = outbox()
        server.removalAnswers = [APIError.httpError(403, message: nil)]

        guard case .refused = await outbox.submit(remove(TestExpense.members[1])) else { Issue.record("not refused"); return }
    }

    /// A group's name is not an amount: it must not mark the balance as an estimate.
    @Test func aNameOnItsOwnIsNoEstimate() async {
        let outbox = outbox()
        server.groupEditAnswers = [.failure(offline)]
        _ = await outbox.submit(edit(GroupEdit(name: "Lisbon")))

        let session = GroupSession(groupId: 1, seed: group, dataSource: .unreachable, outbox: outbox)

        #expect(session.group?.name == "Lisbon")
        #expect(!session.hasUnsentWrites)
        #expect(session.unsentWrites.count == 1)
    }

    // MARK: - The profile

    private let me = User(id: 1, name: "Alice", email: "alice@example.com", avatarURL: URL(string: "https://example.com/1.png"),
                          createdAt: "", updatedAt: "")

    @Test func aNameAndAPhotoGoOutTogetherWithTheFileKeptUntilThen() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalStore(url: directory.appendingPathComponent("local.sqlite"))
        func launch() -> Outbox {
            let outbox = Outbox(store: store, transport: server.transport, wait: { _ in try await Task.sleep(for: .seconds(3600)) })
            outbox.setUser(1)
            return outbox
        }
        server.profileAnswers = Array(repeating: .failure(offline), count: 9)
        let first = launch()
        _ = try await first.submitProfile(photo: Data([1]))
        _ = try await first.submitProfile(photo: Data([2]))
        _ = try await first.submitProfile(name: "Ali")
        await waitUntil { first.sendingId == nil }
        first.setUser(nil)

        let relaunched = launch()
        #expect(relaunched.writes.count == 1)
        let shown = relaunched.shown(me)
        #expect(shown.name == "Ali")
        let file = try #require(shown.avatarURL)
        #expect(try Data(contentsOf: file) == Data([2]))
        // The photo that was replaced is not left behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).count == 1)

        await waitUntil { relaunched.sendingId == nil }
        server.profileAnswers = [.success(me)]
        relaunched.resume()
        await waitUntil { relaunched.writes.isEmpty }
        #expect(server.profileEdits.last?.0.name == "Ali")
        #expect(server.profileEdits.last?.1 == Data([2]))
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func removingThePhotoTakesTheQueuedOneBack() async throws {
        let outbox = outbox()
        server.profileAnswers = [.failure(offline)]
        _ = try await outbox.submitProfile(name: "Ali", photo: Data([1]))

        _ = try await outbox.submitProfile(removesPhoto: true)

        #expect(outbox.writes.map(\.profileEdit) == [ProfileEdit(name: "Ali", photo: .remove)])
        #expect(outbox.shown(me).avatarURL == nil)
    }

    @Test func signingOutDeletesTheSavedPhoto() async throws {
        let outbox = outbox()
        server.profileAnswers = [.failure(offline)]
        _ = try await outbox.submitProfile(photo: Data([1]))
        let file = try #require(outbox.shown(me).avatarURL)
        #expect(FileManager.default.fileExists(atPath: file.path))

        outbox.purgeSignedInUser()

        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    /// Photo storage being down is no reason to keep an expense waiting.
    @Test func aProfileThatCannotBeSentHoldsNothingElseBack() async throws {
        let outbox = outbox()
        server.profileAnswers = [.failure(offline)]
        _ = try await outbox.submitProfile(name: "Ali")
        server.createAnswers = [stored(5)]

        guard case .confirmed = await outbox.submit(expense(outbox, .usd)) else { Issue.record("not sent"); return }

        #expect(outbox.writes.count == 1)
    }

    @Test func theSignedInMemberShowsTheUnsentProfileUntilTheServersArrives() async throws {
        let outbox = outbox()
        let manager = AuthenticationManager(source: SignedInSource(user: me), store: store, outbox: outbox)
        manager.login(user: me)
        server.profileAnswers = [.failure(offline)]
        _ = try await outbox.submitProfile(name: "Ali")
        await waitUntil { manager.currentUser?.name == "Ali" }
        #expect(manager.profile?.name == "Ali")

        // What the server sends meanwhile does not undo it.
        manager.updateCurrentUser(me)
        #expect(manager.currentUser?.name == "Ali")

        var saved = me
        saved.name = "Ali, saved"
        server.profileAnswers = [.success(saved)]
        outbox.resume()
        await waitUntil { manager.currentUser?.name == "Ali, saved" }
        #expect(outbox.writes.isEmpty)
    }

    @Test func aRefusedNameIsNotShown() async throws {
        let outbox = outbox()
        server.profileAnswers = [.failure(offline), .failure(APIError.httpError(400, message: "Name is taken"))]
        _ = try await outbox.submitProfile(name: "Ali")
        #expect(outbox.shown(me).name == "Ali")

        outbox.resume()
        await waitUntil { outbox.writes.first?.problem != nil }

        #expect(outbox.shown(me).name == "Alice")
    }
}

@MainActor
private struct SignedInSource: AuthenticationSource {
    let user: User
    func isAuthenticated() -> Bool { true }
    func currentUser() async throws -> User { user }
    func logout() {}
}

private extension GroupDataSource {
    static let unreachable = GroupDataSource(
        group: { _ in throw offline },
        expenses: { _ in throw offline },
        summary: { _ in throw offline },
        waitForBalanceRetry: { _ in try await Task.sleep(for: .seconds(3600)) },
        requestBalanceRefresh: { _ in throw offline }
    )
}
