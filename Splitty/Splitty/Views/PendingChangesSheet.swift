import SwiftUI

/// The writes this device holds, with what can be done about each one the server refused.
/// Nothing here is ever dropped without the member choosing to (ADR 0008).
struct PendingChangesSheet: View {
    @ObservedObject var outbox: Outbox
    /// Nil shows everything unsent: every group, one that is hidden while a leave waits
    /// included, and the member's profile.
    var groupId: Int?
    /// A group as this device last read it. Nil for one it kept nothing of.
    let group: (Int) -> Group?
    /// Tells the group on screen about a write made from here.
    let report: (GroupMoneyWrite, _ groupId: Int) -> Void
    @Environment(\.dismiss) private var dismiss
    /// The group the server refused to create, while asking whether to give it up.
    @State private var discardedGroup: PendingWrite?

    var body: some View {
        NavigationStack {
            List {
                if let groupId {
                    rows(outbox.writes(for: groupId), in: group(groupId))
                } else {
                    ForEach(groupIds, id: \.self) { id in
                        let group = group(id).map(outbox.shown)
                        Section(group?.name ?? L10n.Errors.groupUnavailable) {
                            rows(outbox.writes(for: id), in: group)
                        }
                    }
                    let profile = outbox.writes.filter { $0.profileEdit != nil }
                    if !profile.isEmpty {
                        Section(L10n.Profile.title) { rows(profile, in: nil) }
                    }
                }
            }
            .overlay(alignment: .top) {
                if groupId.map({ outbox.writes(for: $0) }) ?? outbox.writes == [] {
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
            .alert(
                discardCopy.title,
                isPresented: Binding(get: { discardedGroup != nil }, set: { if !$0 { discardedGroup = nil } }),
                presenting: discardedGroup
            ) { write in
                Button(discardCopy.confirmationLabel, role: .destructive) { outbox.discard(write.id) }
                Button(role: .cancel) {} label: { Text(L10n.Common.cancel) }
            } message: { _ in
                Text(discardCopy.message)
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var discardCopy: LeaveCopy {
        LeaveCopy(memberCount: 1, groupName: discardedGroup?.newGroup?.name ?? "", isOnlyHere: true)
    }

    /// In the order their first write was made.
    private var groupIds: [Int] {
        outbox.writes.compactMap(\.groupId).reduce(into: []) { ids, id in
            if !ids.contains(id) { ids.append(id) }
        }
    }

    /// Problems first: whatever waits on one is below it.
    private func rows(_ writes: [PendingWrite], in group: Group?) -> some View {
        ForEach(writes.filter { $0.problem != nil } + writes.filter { $0.problem == nil }) { write in
            PendingChangeRow(
                write: write,
                currency: group?.currency ?? write.currency ?? .usd,
                isSending: outbox.isSending(write),
                isHeld: outbox.isHeldByAProblem(write),
                actions: actions(for: write, in: group)
            )
        }
    }

    /// A leave or a removal can be taken back while it waits: the group or the member is
    /// hidden, so there is no other place to do it.
    private func membershipActions(for write: PendingWrite) -> [PendingChangeAction] {
        guard !outbox.isSending(write) else { return [] }
        let undo = PendingChangeAction(
            title: write.isLeave ? L10n.Sync.stayInGroup : L10n.Sync.keepMember
        ) { outbox.discard(write.id) }
        guard write.problem != nil else { return [undo] }
        return [PendingChangeAction(title: L10n.Common.tryAgain) { outbox.tryAgain(write.id) }, undo]
    }

    private func actions(for write: PendingWrite, in group: Group?) -> [PendingChangeAction] {
        if write.isMembership { return membershipActions(for: write) }
        guard let problem = write.problem else { return [] }
        let discard = PendingChangeAction(title: L10n.Sync.discard, role: .destructive) {
            // A group takes everything made in it along, so that asks first.
            if write.newGroup == nil { outbox.discard(write.id) } else { discardedGroup = write }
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
                PendingChangeAction(title: L10n.Sync.saveAsNew) { saveAsNew(write, in: group) },
                discard
            ]
        case .overCap(let capCents):
            let currency = group?.currency ?? write.currency ?? .usd
            guard capCents > 0, let capped = Self.capped(write.action, at: capCents) else { return [discard] }
            return [
                PendingChangeAction(title: L10n.Sync.recordAmount(Money.formatted(cents: capCents, currency: currency))) {
                    outbox.resolve(write.id) { $0.action = capped }
                },
                discard
            ]
        case .currencyChanged:
            return [
                PendingChangeAction(title: L10n.Sync.saveAnyway) {
                    outbox.resolve(write.id) { $0.currency = nil }
                },
                discard
            ]
        case .refused where write.newGroup != nil:
            return [PendingChangeAction(title: L10n.Common.tryAgain) { outbox.tryAgain(write.id) }, discard]
        case .repeatStartsTooEarly:
            // Any other day, or an end, is set by editing the expense, which is still in the group.
            guard case .createExpense(let request, let row) = write.action, let repeats = request.repeats,
                  let id = row.recurringExpenseId else { return [discard] }
            return [
                PendingChangeAction(title: L10n.Sync.startToday) {
                    outbox.resolve(write.id) { $0.action = Self.startingToday(request, row: row, repeats: repeats, id: id) }
                },
                discard
            ]
        case .refused, .outstandingBalance:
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
        default:
            return nil
        }
    }

    private static func startingToday(
        _ request: NewExpenseRequest, row: Expense, repeats: RepeatStart, id: Int
    ) -> PendingWrite.Action {
        let restarted = RecurringProjection.restarted(request)
        let moved = PendingRows.applying(
            ExpenseUpdateRequest(groupId: row.groupId, expenseId: row.id, date: restarted.date), to: row, members: []
        )
        return .createExpense(
            restarted, row: RecurringProjection.starting(moved, repeating: restarted.repeats ?? repeats, as: id)
        )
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
    private func saveAsNew(_ write: PendingWrite, in group: Group?) {
        guard let edited = write.row, let groupId = write.groupId else { return }
        let currency = group?.currency ?? write.currency ?? .usd
        let members = group?.members ?? []
        let clientId = UUID()
        outbox.discard(write.id)

        if edited.type == .payment {
            guard let payee = edited.peer, let date = edited.effectiveDate else { return }
            let cents = Money.cents(from: edited.amount)
            let draft = SettleDraft(payeeId: payee.id, amountCents: cents, date: date,
                                    currency: currency, payerId: edited.paidBy)
            let row = PendingRows.payment(draft, payerId: edited.paidBy, id: outbox.makeLocalId(),
                                          groupId: groupId, clientId: clientId, members: members)
            outbox.enqueue(PendingWrite(id: clientId, groupId: groupId, action: .settle(draft, row: row)))
            report(.paymentRecorded(payerId: edited.paidBy, payeeId: payee.id, amountCents: cents, date: date,
                                    currentUserId: outbox.userId ?? edited.paidBy, clientId: clientId, queued: true), groupId)
            return
        }

        let create = NewExpenseRequest(
            groupId: groupId,
            description: edited.description,
            amountCents: Money.cents(from: edited.amount),
            paidBy: edited.paidBy,
            date: edited.effectiveDate,
            category: edited.category,
            splitMode: edited.splitMode ?? .custom,
            splits: ExpenseSplitRequest.all(of: edited),
            clientId: clientId,
            currency: currency
        )
        let row = PendingRows.expense(from: create, id: outbox.makeLocalId(), clientId: clientId, members: members)
        outbox.enqueue(PendingWrite(id: clientId, groupId: groupId, action: .createExpense(create, row: row)))
        report(.expenseCreated(row), groupId)
    }
}

extension PendingChangesSheet {
    /// The unsent changes of the group on screen.
    init(session: GroupSession, outbox: Outbox) {
        self.init(outbox: outbox, groupId: session.groupId, group: { _ in session.group }) { write, _ in session.report(write) }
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
    /// Whether it waits for another change that needs the member.
    let isHeld: Bool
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
                if let row = write.row {
                    Text(Money.formatted(cents: Money.cents(from: row.amount), currency: currency))
                        .monospacedDigit()
                        .foregroundStyle(Color("foreground"))
                }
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
                // One under the other when a language's words are too long for one line.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { actionButtons }
                    VStack(alignment: .leading, spacing: 8) { actionButtons }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var actionButtons: some View {
        ForEach(actions) { action in
            Button(role: action.role, action: action.perform) {
                Text(action.title)
            }
            .buttonStyle(.bordered)
        }
    }

    /// A payment has no text of its own to tell two versions apart by, so its day stands in.
    private static func name(of row: Expense) -> String {
        guard row.type == .payment, let date = row.effectiveDate else { return row.description }
        return date.formatted(.dateTime.day().month().year().inAppLanguage())
    }

    private var title: String {
        switch write.action {
        case .createGroup(let group):
            return group.name
        case .editGroup(let edit, _):
            return [edit.name, edit.description, edit.currency?.localizedName]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        case .leaveGroup(let name):
            return name
        case .removeMember(let member):
            return MemberDisplay(member).name
        case .editProfile(let edit):
            let photo: String? = switch edit.photo {
            case .set: L10n.Sync.newPhoto
            case .remove: L10n.Sync.photoRemoved
            case nil: nil
            }
            return [edit.name, photo].compactMap { $0 }.joined(separator: " · ")
        default:
            guard let row = write.row else { return "" }
            return row.type == .payment ? L10n.Sync.payment : row.description
        }
    }

    private var kind: String {
        switch write.action {
        case .createExpense: L10n.Sync.kindNewExpense
        case .createGroup: L10n.Groups.newGroup
        case .editGroup: L10n.Sync.kindGroup
        case .leaveGroup: L10n.GroupSettings.leaveGroup
        case .removeMember: L10n.GroupSettings.removeMember
        case .editExpense, .editSettlement, .editProfile: L10n.Sync.kindEdit
        case .editFollowing: L10n.Sync.kindEditFollowing
        case .deleteExpense, .deleteSettlement: L10n.Sync.kindDelete
        case .deleteFollowing: L10n.Sync.kindDeleteFollowing
        case .settle: L10n.Sync.kindNewPayment
        }
    }

    private var status: String? {
        if isSending { return L10n.Sync.sending }
        switch write.problem {
        case nil: return isHeld ? L10n.Sync.waitsForAbove : L10n.Sync.rowWaiting
        case .conflict: return L10n.Sync.problemConflict
        case .deletedElsewhere: return L10n.Sync.problemDeleted
        case .overCap(let cap):
            return cap > 0
                ? L10n.Sync.problemOverCap(Money.formatted(cents: cap, currency: currency))
                : L10n.Sync.problemNothingOwed
        case .currencyChanged: return L10n.Sync.problemCurrency
        case .refused(let message): return message
        case .repeatStartsTooEarly: return L10n.Sync.problemRepeatStart
        case .outstandingBalance:
            return write.isLeave ? L10n.Sync.problemYourBalance : L10n.Sync.problemTheirBalance
        }
    }
}

/// Says that a leave or a removal the server refused did not happen, and why. Opens the
/// unsent changes, where it can be tried again or taken back.
struct RefusedMembershipNotice: View {
    let write: PendingWrite
    let onOpen: () -> Void

    var body: some View {
        if let message = write.membershipRefusal {
            Button(action: onOpen) {
                ErrorNotice(message: message, opens: true)
            }
            .buttonStyle(.plain)
        }
    }
}

extension PendingWrite {
    /// What to say when this is a leave or a removal the server refused.
    var membershipRefusal: String? {
        switch (action, problem) {
        case (.leaveGroup(let name), .outstandingBalance): L10n.Sync.leaveRefused(name)
        case (.leaveGroup(let name), .refused(let reason)): L10n.Sync.leaveFailed(name, reason)
        case (.removeMember(let member), .outstandingBalance): L10n.Sync.removalRefused(MemberDisplay(member).name)
        case (.removeMember(let member), .refused(let reason)): L10n.Sync.removalFailed(MemberDisplay(member).name, reason)
        default: nil
        }
    }
}
