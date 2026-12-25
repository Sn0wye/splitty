import SwiftUI

/// The writes this device holds for a group, with what can be done about each one the server
/// refused. Nothing here is ever dropped without the member choosing to (ADR 0008).
struct PendingChangesSheet: View {
    @ObservedObject var session: GroupSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(session.unsentWrites) { write in
                    PendingChangeRow(
                        write: write,
                        currency: session.currency,
                        isSending: session.outbox?.isSending(write) == true,
                        actions: actions(for: write)
                    )
                }
            }
            .overlay(alignment: .top) {
                if session.unsentWrites.isEmpty {
                    EmptyStateView(symbol: "checkmark", title: L10n.Sync.allSent, detail: L10n.Sync.allSentDetail) {}
                }
            }
            .navigationTitle(Text(L10n.Sync.unsentTitle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: { Text(L10n.Common.done) }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func actions(for write: PendingWrite) -> [PendingChangeAction] {
        guard let outbox = session.outbox, let problem = write.problem else { return [] }
        let discard = PendingChangeAction(title: L10n.Sync.discard, role: .destructive) {
            outbox.discard(write.id)
        }
        switch problem {
        case .conflict(let theirs):
            guard let mine = Self.overwriting(theirs, with: write.action) else { return [discard] }
            return [
                PendingChangeAction(title: L10n.Sync.keepMine) {
                    outbox.resolve(write.id) { $0.action = mine }
                },
                PendingChangeAction(title: L10n.Sync.keepTheirs, role: .destructive) {
                    outbox.discard(write.id)
                }
            ]
        case .deletedElsewhere:
            return [
                PendingChangeAction(title: L10n.Sync.saveAsNew) { saveAsNew(write, outbox: outbox) },
                discard
            ]
        case .overCap(let capCents):
            guard capCents > 0, let capped = Self.capped(write.action, at: capCents) else { return [discard] }
            return [
                PendingChangeAction(title: L10n.Sync.recordAmount(Money.formatted(cents: capCents, currency: session.currency))) {
                    outbox.resolve(write.id) { $0.action = capped }
                },
                discard
            ]
        case .currencyChanged:
            return [
                PendingChangeAction(title: L10n.Sync.saveAnyway) {
                    outbox.resolve(write.id) { write in write.action = Self.withoutCurrency(write.action) }
                },
                discard
            ]
        case .refused:
            return [discard]
        }
    }

    /// `action`, an edit, made against `theirs` and keeping the member's version. Nil for a
    /// write that is not an edit.
    private static func overwriting(_ theirs: Expense, with action: PendingWrite.Action) -> PendingWrite.Action? {
        switch action {
        case .editExpense(let request, _, let row):
            return .editExpense(EditMerge.overwriting(request, theirs: theirs), base: theirs, row: row)
        case .editSettlement(var request, _, let row):
            request.baseVersion = theirs.version
            return .editSettlement(request, base: theirs, row: row)
        case .editFollowing(let request, _, let row, let later):
            // Every field goes, not only the changed ones: the server copies the whole
            // expense onto the later ones, and those should get this member's version.
            let mine = EditMerge.overwriting(request.sendingAll(of: row), theirs: theirs)
            return .editFollowing(mine, base: theirs, row: row, later: later)
        case .createExpense, .deleteExpense, .settle, .deleteSettlement, .deleteFollowing:
            return nil
        }
    }

    /// `action`, a payment or an edit of one, lowered to what may be paid.
    private static func capped(_ action: PendingWrite.Action, at cents: Int) -> PendingWrite.Action? {
        let amount = SettlementUpdateRequest(groupId: 0, expenseId: 0, amountCents: cents)
        switch action {
        case .settle(let draft, let row):
            let capped = SettleDraft(payeeId: draft.payeeId, amountCents: cents, date: draft.date,
                                     currency: draft.currency, payerId: draft.payerId)
            return .settle(capped, row: PendingRows.applying(amount, to: row))
        case .editSettlement(var request, let base, let row):
            request.amountCents = cents
            return .editSettlement(request, base: base, row: PendingRows.applying(amount, to: row))
        default:
            return nil
        }
    }

    /// The edit, recorded as a new row: the one it edited is gone for good, and a delete is
    /// never undone, so this has its own id. An edit of a repeating expense becomes one plain
    /// expense, since a repeat may only start today or later.
    private func saveAsNew(_ write: PendingWrite, outbox: Outbox) {
        let edited = write.row
        let clientId = UUID()
        outbox.discard(write.id)

        if edited.type == .payment {
            guard let payee = edited.peer, let date = edited.effectiveDate else { return }
            let cents = Money.cents(from: edited.amount)
            let draft = SettleDraft(payeeId: payee.id, amountCents: cents, date: date,
                                    currency: session.currency, payerId: edited.paidBy)
            let row = PendingRows.payment(draft, payerId: edited.paidBy, id: outbox.makeLocalId(),
                                          groupId: write.groupId, clientId: clientId, members: session.members)
            outbox.enqueue(PendingWrite(id: clientId, groupId: write.groupId, action: .settle(draft, row: row)))
            session.report(.paymentRecorded(payerId: edited.paidBy, payeeId: payee.id, amountCents: cents, date: date,
                                            currentUserId: outbox.userId ?? edited.paidBy, clientId: clientId, queued: true))
            return
        }

        let create = NewExpenseRequest(
            groupId: write.groupId,
            description: edited.description,
            amountCents: Money.cents(from: edited.amount),
            paidBy: edited.paidBy,
            date: edited.effectiveDate,
            category: edited.category,
            splitMode: edited.splitMode ?? .custom,
            splits: ExpenseSplitRequest.all(of: edited),
            clientId: clientId,
            currency: session.currency
        )
        let row = PendingRows.expense(from: create, id: outbox.makeLocalId(), clientId: clientId, members: session.members)
        outbox.enqueue(PendingWrite(id: clientId, groupId: write.groupId, action: .createExpense(create, row: row)))
        session.report(.expenseCreated(row))
    }

    private static func withoutCurrency(_ action: PendingWrite.Action) -> PendingWrite.Action {
        switch action {
        case .createExpense(var request, let row):
            request.currency = nil
            return .createExpense(request, row: row)
        case .editExpense(var request, let base, let row):
            request.currency = nil
            return .editExpense(request, base: base, row: row)
        case .settle(var draft, let row):
            draft.currency = nil
            return .settle(draft, row: row)
        case .editSettlement(var request, let base, let row):
            request.currency = nil
            return .editSettlement(request, base: base, row: row)
        case .editFollowing(var request, let base, let row, let later):
            request.currency = nil
            return .editFollowing(request, base: base, row: row, later: later)
        case .deleteExpense, .deleteSettlement, .deleteFollowing:
            return action
        }
    }
}

struct PendingChangeAction: Identifiable {
    let id = UUID()
    let title: String
    var role: ButtonRole? = nil
    let perform: () -> Void
}

private struct PendingChangeRow: View {
    let write: PendingWrite
    let currency: Currency
    let isSending: Bool
    let actions: [PendingChangeAction]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(kind)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color("muted-foreground"))
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(Color("foreground"))
                }
                Spacer()
                Text(Money.formatted(cents: Money.cents(from: write.row.amount), currency: currency))
                    .monospacedDigit()
                    .foregroundStyle(Color("foreground"))
            }

            if let status {
                Text(status)
                    .font(.subheadline)
                    .foregroundStyle(write.problem == nil ? Color("muted-foreground") : Color("negative"))
            }

            // The other member's version, so choosing between the two is an informed choice.
            if case .conflict(let theirs) = write.problem {
                Text(L10n.Sync.theirVersion(
                    Self.name(of: theirs),
                    Money.formatted(cents: Money.cents(from: theirs.amount), currency: currency)
                ))
                .font(.subheadline)
                .foregroundStyle(Color("muted-foreground"))
            }

            if !actions.isEmpty {
                HStack(spacing: 10) {
                    ForEach(actions) { action in
                        Button(role: action.role, action: action.perform) {
                            Text(action.title)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    /// A payment has no text of its own to tell two versions apart by, so its day stands in.
    private static func name(of row: Expense) -> String {
        guard row.type == .payment, let date = row.effectiveDate else { return row.description }
        return date.formatted(.dateTime.day().month().year().inAppLanguage())
    }

    private var title: String {
        write.row.type == .payment ? L10n.Sync.payment : write.row.description
    }

    private var kind: String {
        switch write.action {
        case .createExpense: L10n.Sync.kindNewExpense
        case .editExpense, .editSettlement: L10n.Sync.kindEdit
        case .editFollowing: L10n.Sync.kindEditFollowing
        case .deleteExpense, .deleteSettlement: L10n.Sync.kindDelete
        case .deleteFollowing: L10n.Sync.kindDeleteFollowing
        case .settle: L10n.Sync.kindNewPayment
        }
    }

    private var status: String? {
        if isSending { return L10n.Sync.sending }
        switch write.problem {
        case nil: return L10n.Sync.rowWaiting
        case .conflict: return L10n.Sync.problemConflict
        case .deletedElsewhere: return L10n.Sync.problemDeleted
        case .overCap(let cap):
            return cap > 0
                ? L10n.Sync.problemOverCap(Money.formatted(cents: cap, currency: currency))
                : L10n.Sync.problemNothingOwed
        case .currencyChanged: return L10n.Sync.problemCurrency
        case .refused(let message): return message
        }
    }
}
