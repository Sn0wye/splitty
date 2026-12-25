import Foundation

/// The changes to a group that go through the outbox. Each throws what the server refused on
/// the first send, so the screen that asked can say why.
extension Outbox {
    /// Creates a group on this device and returns the id it goes by: the server's if it
    /// answered in time, a local one until it does.
    func createGroup(_ details: GroupEdit, by user: User) async throws -> Int {
        let id = makeLocalId()
        let clientId = UUID()
        // A photo not uploaded yet is a file whose path changes with an app update.
        let avatar = user.avatarURL.flatMap { $0.isFileURL ? nil : $0.absoluteString } ?? ""
        let member = GroupMember(id: id, userId: user.id, name: user.name, email: user.email, avatarUrl: avatar)
        let group = Group(
            id: id, name: details.name ?? "", description: details.description, currency: details.currency ?? .usd,
            netBalanceCents: 0, createdAt: ExpenseService.timestamp(from: Date()), members: [member], clientId: clientId
        )
        let write = PendingWrite(id: clientId, groupId: id, action: .createGroup(group))
        if case .refused(let error) = await submit(write) { throw error }
        return currentId(id)
    }

    /// `base` is the group as the member saw it. Only what differs is sent, so an edit never
    /// undoes another member's change to the rest (last write wins, field by field).
    func edit(_ groupId: Int, to edit: GroupEdit, from base: GroupEdit) async throws {
        let changes = edit.changes(against: base)
        guard !changes.isEmpty else { return }
        try await send(.editGroup(changes, base: base), groupId: groupId)
    }

    /// A group the server never had goes at once, with everything in it.
    func leave(_ group: Group) async throws {
        if isOnlyHere(group.id) { return dropGroup(group.id) }
        try await send(.leaveGroup(name: group.name), groupId: group.id)
    }

    func remove(_ member: GroupMember, from groupId: Int) async throws {
        try await send(.removeMember(member), groupId: groupId)
    }

    private func send(_ action: PendingWrite.Action, groupId: Int) async throws {
        let write = PendingWrite(id: UUID(), groupId: groupId, action: action)
        if case .refused(let error) = await submit(write) { throw error }
    }
}

/// The money writes that go through the outbox, so they work without a network and are
/// safe to send twice (ADR 0008).
extension ExpenseFormDataSource {
    /// `row` finds the row an edit starts from as the timeline shows it, queued edits
    /// included, so the edit sends only what the member changed. `later` finds the expenses
    /// a "this and following" edit of that row also changes.
    static func queued(
        outbox: Outbox,
        members: [GroupMember],
        currency: Currency,
        row: @escaping @MainActor (Int) -> Expense?,
        later: @escaping @MainActor (Expense) -> [Expense] = { _ in [] }
    ) -> ExpenseFormDataSource {
        ExpenseFormDataSource(
            create: { request in
                let clientId = UUID()
                var request = request
                request.clientId = clientId
                request.currency = currency
                let local = PendingRows.expense(
                    from: request,
                    id: await outbox.makeLocalId(),
                    clientId: clientId,
                    recurringId: request.repeats == nil ? nil : await outbox.makeLocalId(),
                    members: members
                )
                let write = PendingWrite(id: clientId, groupId: request.groupId, action: .createExpense(request, row: local))
                switch await outbox.submit(write) {
                case .confirmed(let stored): return stored ?? local
                case .queued: return local
                case .refused(let error): throw error
                }
            },
            update: { request in
                // The row may have got its real id since the sheet opened on it.
                let request = request.addressed(to: await outbox.currentId(request.expenseId))
                guard let base = await row(request.expenseId) else {
                    return try await ExpenseService.shared.updateExpense(request)
                }
                if base.id < 0, let create = await outbox.write(touching: base.id), await outbox.isSending(create) {
                    throw OfflineWriteError.stillSending
                }
                // A row not sent yet takes every field, unless the edit has to follow its create:
                // this one alone of a repeating expense.
                var patch = base.id < 0 && !base.isRecurring ? request : request.changes(against: base)
                patch.baseVersion = base.version
                patch.currency = currency
                let edited: Expense
                let action: PendingWrite.Action
                let now = Date()
                if case .following = request.reach {
                    // Kept even when it changes no field: it makes the later expenses the
                    // same as this one, or changes how the expense repeats.
                    let projected = RecurringProjection.edit(
                        patch, base: base, later: await later(base), members: members, now: now
                    )
                    edited = projected.row
                    action = .editFollowing(patch, base: base, row: edited, later: projected.later)
                } else {
                    guard !patch.isEmpty else { return base }
                    edited = PendingRows.applying(patch, to: base, members: members, now: now)
                    action = .editExpense(patch, base: base, row: edited)
                }
                let write = PendingWrite(id: UUID(), groupId: request.groupId, action: action, createdAt: now)
                switch await outbox.submit(write) {
                case .confirmed(let stored): return stored ?? edited
                case .queued: return edited
                case .refused(let error): throw error
                }
            }
        )
    }
}

/// How a settlement went out through the outbox.
enum SettleUpSend {
    /// The server recorded it. `clientId` matches it to the row on the next read.
    case confirmed(clientId: UUID)
    /// Kept to send later.
    case queued(clientId: UUID)
}

extension SettleUpDataSource {
    /// `row` finds the payment an edit starts from as the timeline shows it.
    static func queued(
        outbox: Outbox,
        members: [GroupMember],
        currency: Currency,
        row: @escaping @MainActor (Int) -> Expense?
    ) -> SettleUpDataSource {
        var source = SettleUpDataSource.live
        source.send = { groupId, payerId, payeeId, amountCents, date in
            let clientId = UUID()
            let draft = SettleDraft(payeeId: payeeId, amountCents: amountCents, date: date,
                                    currency: currency, payerId: payerId)
            let row = PendingRows.payment(
                draft,
                payerId: payerId,
                id: await outbox.makeLocalId(),
                groupId: groupId,
                clientId: clientId,
                members: members
            )
            let write = PendingWrite(id: clientId, groupId: groupId, action: .settle(draft, row: row))
            switch await outbox.submit(write) {
            case .confirmed: return .confirmed(clientId: clientId)
            case .queued: return .queued(clientId: clientId)
            case .refused(let error): throw error
            }
        }
        source.update = { groupId, expenseId, amountCents, date in
            guard let base = await row(await outbox.currentId(expenseId)) else {
                throw OfflineWriteError.stillSending
            }
            if base.id < 0 {
                // Recorded a moment ago: until its row is back from the server there is
                // nothing to edit, unless it is still here waiting to be sent.
                guard let settle = await outbox.write(touching: base.id), await !outbox.isSending(settle) else {
                    throw OfflineWriteError.stillSending
                }
            }
            var request = SettlementUpdateRequest(groupId: groupId, expenseId: base.id,
                                                  baseVersion: base.version, currency: currency)
            if amountCents != Money.cents(from: base.amount) { request.amountCents = amountCents }
            if FieldGroup.wholeSeconds(date) != FieldGroup.wholeSeconds(base.effectiveDate) { request.date = date }
            guard !request.sent.isEmpty else { return }
            let write = PendingWrite(
                id: UUID(),
                groupId: groupId,
                action: .editSettlement(request, base: base, row: PendingRows.applying(request, to: base))
            )
            if case .refused(let error) = await outbox.submit(write) { throw error }
        }
        return source
    }
}

enum OfflineWriteError: LocalizedError {
    /// The row's create is on the wire, or its answer has not been read back; editing it now
    /// could race the server.
    case stillSending

    var errorDescription: String? {
        switch self {
        case .stillSending: L10n.Sync.stillSending
        }
    }
}
