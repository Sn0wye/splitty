import Foundation
import Testing
@testable import Splitty

private let offline = APIError.networkError(URLError(.notConnectedToInternet))
/// The request went out and nothing came back, so the server may have it.
private let lostAnswer = APIError.networkError(URLError(.networkConnectionLost))
private let serverError = APIError.httpError(500, message: nil)
private let outage = APIError.httpError(503, message: nil)

/// What the queue does when a send fails: what waits, what goes on, and what the screens show
/// meanwhile (ADR 0008).
@MainActor
struct OutboxFailureTests {
    private let server = FakeServer()
    private let store = LocalStore(url: nil)
    private let clock = ManualClock()

    private func outbox(isOnline: Bool = true) -> Outbox {
        let clock = clock
        let outbox = Outbox(store: store, transport: server.transport, isOnline: isOnline, wait: { try await clock.wait($0) })
        outbox.setUser(1)
        return outbox
    }

    private func expense(_ outbox: Outbox, group: Int, _ description: String = "Taxi", cents: Int = 3000) -> PendingWrite {
        let clientId = UUID()
        let request = NewExpenseRequest(
            groupId: group, description: description, amountCents: cents, paidBy: 1,
            date: Date(timeIntervalSince1970: 1_790_000_000), category: .general, splitMode: .custom,
            splits: [1, 2].map { ExpenseSplitRequest(userId: $0, amountCents: cents / 2, percentage: nil) },
            clientId: clientId
        )
        let row = PendingRows.expense(from: request, id: outbox.makeLocalId(), clientId: clientId, members: TestExpense.members)
        return PendingWrite(id: clientId, groupId: group, action: .createExpense(request, row: row))
    }

    /// `write`'s row as the server stores it.
    private func stored(_ write: PendingWrite, id: Int, version: Int = 1) -> Expense {
        guard let row = write.row else { fatalError("no row") }
        return Expense(
            id: id, groupId: row.groupId, paidBy: row.paidBy, amount: row.amount, description: row.description,
            type: row.type, category: row.category, splitMode: row.splitMode, date: row.date,
            createdAt: row.createdAt, updatedAt: row.updatedAt, paidByUser: row.paidByUser, splits: row.splits,
            clientId: write.id, version: version
        )
    }

    private func sent() -> [String] { server.creates.map { "\($0.groupId) \($0.description)" } }

    // MARK: - One write the server fails on

    @Test func aWriteTheServerFailsOnHoldsUpOnlyItsOwnGroup() async {
        let outbox = outbox(isOnline: false)
        let stuck = expense(outbox, group: 1, "Stuck"), behind = expense(outbox, group: 1, "Behind")
        let other = expense(outbox, group: 2, "Other")
        server.createAnswers = [.failure(serverError), .success(stored(other, id: 20))]
        for write in [stuck, behind, other] { outbox.enqueue(write) }
        await waitUntil { outbox.writes.count == 2 && outbox.sendingId == nil }

        #expect(sent() == ["1 Stuck", "2 Other"])
        #expect(outbox.writes.map(\.id) == [stuck.id, behind.id])

        // Its own timer brings it back, and the rest of the group goes after it.
        server.createAnswers = [.success(stored(stuck, id: 10)), .success(stored(behind, id: 11))]
        clock.fire()
        await waitUntil { outbox.writes.isEmpty }
        #expect(sent().suffix(2) == ["1 Stuck", "1 Behind"])
    }

    /// Failing for hours must not slow down what the member does in the other groups.
    @Test func aWriteThatNeverGetsThroughDoesNotSlowTheOthersDown() async {
        let outbox = outbox()
        server.createAnswers = Array(repeating: .failure(serverError), count: 6)
        outbox.enqueue(expense(outbox, group: 1, "Stuck"))
        for attempt in 1...6 {
            await waitUntil { server.creates.count == attempt && outbox.sendingId == nil }
            if attempt < 6 { clock.fire() }
        }
        let other = expense(outbox, group: 2, "Other")
        server.createAnswers = [.success(stored(other, id: 20))]

        guard case .confirmed = await outbox.submit(other) else { Issue.record("not sent at once"); return }
        #expect(clock.delays == Outbox.retryDelays)
    }

    /// Ten groups waiting and a server that is down: two requests to find out, then one each time.
    @Test func anOutageIsNotABurstOfRequests() async {
        let outbox = outbox(isOnline: false)
        let writes = (1...10).map { expense(outbox, group: $0) }
        server.createAnswers = Array(repeating: .failure(outage), count: 4)
        for write in writes { outbox.enqueue(write) }
        await waitUntil { server.creates.count == 2 && outbox.sendingId == nil }
        for round in 3...4 {
            clock.fire()
            await waitUntil { server.creates.count == round && outbox.sendingId == nil }
        }
        // Each round tries a group that has not failed yet, so one bad write cannot hide the rest.
        #expect(server.creates.map(\.groupId) == [1, 2, 3, 4])

        // The outage ends: everything goes, what failed during it included.
        server.createAnswers = [5, 1, 2, 3, 4, 6, 7, 8, 9, 10].map { .success(stored(writes[$0 - 1], id: $0)) }
        clock.fire()
        await waitUntil { outbox.writes.isEmpty }
        #expect(server.creates.count == 14)
    }

    @Test func aLostConnectionStopsTheWholeQueue() async {
        let outbox = outbox(isOnline: false)
        server.createAnswers = [.failure(lostAnswer)]
        for group in 1...3 { outbox.enqueue(expense(outbox, group: group)) }
        await waitUntil { server.creates.count == 1 && outbox.sendingId == nil }
        await Task.yield()

        #expect(server.creates.count == 1)
    }

    // MARK: - A form that is saved meanwhile

    private func elapsed(_ work: () async -> Void) async -> Duration {
        let started = ContinuousClock.now
        await work()
        return ContinuousClock.now - started
    }

    @Test func savingWhileTheQueueWaitsToRetryDoesNotWait() async {
        let outbox = outbox()
        server.createAnswers = [.failure(lostAnswer)]
        _ = await outbox.submit(expense(outbox, group: 1))

        let time = await elapsed { _ = await outbox.submit(expense(outbox, group: 2)) }

        #expect(time < .seconds(4))
        #expect(server.creates.count == 1)
    }

    /// Two saves in a row: the first one's send fails while the second waits its turn.
    @Test func aSaveBehindASendThatFailsStopsWaitingWithIt() async {
        let outbox = outbox()
        server.createAnswers = [.failure(lostAnswer)]
        outbox.enqueue(expense(outbox, group: 1))

        let time = await elapsed { _ = await outbox.submit(expense(outbox, group: 2)) }

        #expect(time < .seconds(4))
        #expect(outbox.writes.count == 2)
    }

    /// A connection that takes the request and never answers: one form finds out, the next ones
    /// do not each wait as long.
    @Test func onlyTheFirstSaveWaitsForAStalledConnection() async {
        var transport = server.transport
        transport.create = { _ in try await Task.sleep(for: .seconds(3600)); throw offline }
        let outbox = Outbox(store: store, transport: transport)
        outbox.setUser(1)
        _ = await outbox.submit(expense(outbox, group: 1), timeout: .milliseconds(50))

        let time = await elapsed { _ = await outbox.submit(expense(outbox, group: 2)) }

        #expect(time < .seconds(4))
        outbox.setUser(nil)
    }

    // MARK: - Someone else's queue

    /// The sender of the member who signed out finishes late. It must not leave the next one's
    /// queue thinking nothing is being sent.
    @Test func aSendLeftOverFromAnotherMemberDoesNotTouchTheQueue() async {
        var transport = server.transport
        let gate = AsyncStream<Void>.makeStream()
        let sent = Counter()
        transport.create = { request in
            await sent.add()
            // Does not notice that it was cancelled.
            if request.groupId == 1 { await Task { for await _ in gate.stream { break } }.value }
            else { try await Task.sleep(for: .seconds(3600)) }
            throw offline
        }
        let outbox = Outbox(store: store, transport: transport)
        outbox.setUser(1)
        outbox.enqueue(expense(outbox, group: 1))
        await waitUntil { outbox.sendingId != nil }

        outbox.setUser(2)
        let mine = expense(outbox, group: 2)
        outbox.enqueue(mine)
        await waitUntil { outbox.sendingId == mine.id }
        gate.continuation.yield()
        try? await Task.sleep(for: .milliseconds(100))
        outbox.enqueue(expense(outbox, group: 3))
        try? await Task.sleep(for: .milliseconds(100))

        #expect(outbox.sendingId == mine.id)
        #expect(await sent.count == 2)
        #expect(outbox.writes.count == 2)
        outbox.setUser(nil)
    }
}

private actor Counter {
    private(set) var count = 0
    func add() { count += 1 }
}

/// Holds every retry until the test lets it go.
@MainActor
final class ManualClock {
    private(set) var delays: [Duration] = []
    private var waiting: [UUID: CheckedContinuation<Void, Error>] = [:]

    func wait(_ delay: Duration) async throws {
        delays.append(delay)
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiting[id] = $0 }
        } onCancel: {
            Task { @MainActor in self.waiting.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
        }
    }

    func fire() {
        let due = waiting
        waiting = [:]
        for continuation in due.values { continuation.resume() }
    }
}
