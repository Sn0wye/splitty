//
//  GroupView.swift
//  Splitty
//
//  Created by Snowye on 06/02/25.
//

import SwiftUI

struct GroupView: View {
    @ObservedObject var session: GroupSession
    var onAddExpense: () -> Void = {}
    @EnvironmentObject private var appState: AppState
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var authManager = AuthenticationManager.shared
    @State private var isTitleCollapsed = false
    @State private var showingSettings = false
    @State private var showingSettleUpSheet = false
    @State private var showingBalancesSheet = false
    @State private var showingPendingChanges = false
    @State private var showingChartsSheet = false
    /// Set when the Charts sheet asks for an expense, so the form opens once it is gone.
    @State private var addExpenseAfterCharts = false
    @State private var showingInviteSheet = false
    @State private var pendingDeletion: Expense?
    /// The timeline row resting open on its delete button, if any. One at a time.
    @State private var openSwipeRow: Int?
    @State private var selectedExpenseId: Int?
    @State private var selectedExpense: Expense?
    @State private var backgroundedAt: Date?
    /// What the timeline is filtered by, while `isSearching`.
    @State private var searchText = ""
    /// The toolbar's search icon swaps the header for the search field.
    @State private var isSearching = false
    @State private var showingPlans = false
    @StateObject private var plans: PlansViewModel

    /// Roughly the height of the in-list title, so the toolbar picks the name up
    /// as the header leaves rather than while it is still readable.
    private let titleCollapseOffset: CGFloat = 52

    private var groupId: Int { session.groupId }

    init(
        session: GroupSession,
        plansDataSource: PlansDataSource? = nil,
        onAddExpense: @escaping () -> Void = {}
    ) {
        self.session = session
        self.onAddExpense = onAddExpense
        // The view is rebuilt per group (`.id(groupId)` on the Groups stack), so the group is fixed.
        _plans = StateObject(wrappedValue: PlansViewModel(
            groupId: session.groupId,
            dataSource: plansDataSource ?? .live(session: session)
        ))
    }

    /// Pushed onto the Groups tab's stack, so the system back button and edge swipe
    /// return to the list.
    var body: some View {
        groupScreen
            .environment(\.currency, session.currency)
    }

    private var groupScreen: some View {
        ZStack {
            if session.isLoading {
                SplittyLoader()
            } else {
                content
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The background ignores the safe area, the stack does not: otherwise the
        // floating button anchors below the tab bar instead of above it.
        .background(Color("background").ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        // Without this the bar is a material: rows scrolling under it stay visible
        // as a smear behind the status bar.
        .toolbarBackground(Color("background"), for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(session.group?.name ?? "")
                    .font(.headline)
                    .foregroundColor(Color("foreground"))
                    .opacity(isTitleCollapsed || isSearching ? 1 : 0)
            }

            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    withAnimation(.snappy) { isSearching = true }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 17, weight: .regular))
                        .foregroundColor(Color("foreground"))
                }
                .disabled(session.expenses.isEmpty)
                .accessibilityLabel(L10n.Group.searchPrompt)
                .accessibilityIdentifier("group.search.open")
            }

            ToolbarItem(placement: .navigationBarTrailing) {
                moreMenu
            }

            ToolbarItem(placement: .navigationBarTrailing) {
                AddExpenseButton(action: onAddExpense)
                    .disabled(session.group == nil)
                    .accessibilityIdentifier("group.addExpense")
            }
        }
        .navigationDestination(isPresented: $showingPlans) {
            PlansScreen(viewModel: plans, expenseId: latestExpenseId) { expenseId in
                if let currentUserId {
                    detail(for: expenseId, currentUserId: currentUserId)
                }
            }
            // A stop or an edit made from here, or one the server has now answered.
            .onChange(of: session.unsentWrites.map(\.id)) { Task { await plans.load() } }
            .environment(\.currency, session.currency)
        }
        .navigationDestination(isPresented: $showingSettings) {
            if let group = session.group, let currentUserId {
                GroupSettingsView(
                    group: group,
                    expenses: session.expenses,
                    currentUserId: currentUserId,
                    outbox: session.outbox,
                    onGroupSaved: {
                        session.beginRefresh()
                    },
                    onGroupUnavailable: { message in
                        appState.leaveUnavailableGroup(message: message)
                    },
                    onGroupExited: { message in
                        appState.exitGroup(groupId, message: message)
                    }
                )
            }
        }
        .sheet(isPresented: $showingSettleUpSheet) {
            if let currentUserId {
                SettleUpSheet(
                    session: session,
                    currentUserId: currentUserId,
                    dataSource: session.settleUpDataSource()
                )
            }
        }
        .sheet(isPresented: $showingPendingChanges) {
            if let outbox = session.outbox { PendingChangesSheet(session: session, outbox: outbox) }
        }
        .sheet(isPresented: $showingBalancesSheet) {
            if session.group != nil, let currentUserId {
                BalancesView(
                    session: session,
                    currentUserId: currentUserId
                )
            }
        }
        .sheet(isPresented: $showingChartsSheet, onDismiss: {
            guard addExpenseAfterCharts else { return }
            addExpenseAfterCharts = false
            onAddExpense()
        }) {
            if let currentUserId {
                ChartsView(
                    groupId: groupId,
                    currentUserId: currentUserId,
                    members: session.members,
                    expenses: session.expenses,
                    hasExpenses: session.hasExpenses,
                    onAddExpense: { addExpenseAfterCharts = true },
                    dataSource: .onDevice(userId: currentUserId) { session.expenses }
                )
                // Another member's expense counts as soon as the group has it.
                .task { session.beginRefresh() }
            }
        }
        .sheet(isPresented: $showingInviteSheet) {
            if let group = session.group {
                NavigationStack {
                    InviteView(groupId: group.id, groupName: group.name, outbox: session.outbox)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(L10n.Common.done) { showingInviteSheet = false }
                            }
                        }
                }
            }
        }
        // An alert, not a confirmation dialog: deleting is destructive and irreversible,
        // and the question is worth a modal that names what it is about. One a recurring
        // expense added asks the same two-way question the detail screen does.
        .alert(
            deletionTitle,
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }
            ),
            presenting: pendingDeletion
        ) { expense in
            if expense.isRecurring {
                Button(role: .destructive) {
                    pendingDeletion = nil
                    remove(expense, scope: .this)
                } label: { Text(L10n.Repeat.deleteOnlyThis) }
                Button(role: .destructive) {
                    pendingDeletion = nil
                    remove(expense, scope: .following)
                } label: { Text(L10n.Repeat.deleteThisAndFollowing) }
            } else {
                Button(role: .destructive) {
                    pendingDeletion = nil
                    remove(expense)
                } label: { Text(L10n.Common.delete) }
            }
            Button(role: .cancel) { pendingDeletion = nil } label: { Text(L10n.Common.cancel) }
        } message: { expense in
            Text(expense.isRecurring ? L10n.Repeat.deleteMessage : L10n.Group.deleteUndone)
        }
        .task {
            await session.appear().value
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                backgroundedAt = .now
            } else if phase == .active, let backgroundedAt {
                self.backgroundedAt = nil
                if Date.now.timeIntervalSince(backgroundedAt) >= 60 {
                    session.appear()
                }
            }
        }
    }

    private var currentUserId: Int? { authManager.currentUser?.id }

    private var content: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if !isSearching {
                    headerSection
                    syncStatus

                    if let actionErrorMessage = session.actionErrorMessage {
                        ErrorNotice(message: actionErrorMessage)
                            .padding(.horizontal, 20)
                            .padding(.bottom, 16)
                    }
                }

                timeline
            }
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .background(Color("background"))
        .scrollDismissesKeyboard(.immediately)
        .closesOpenSwipeRow($openSwipeRow)
        .accessibilityIdentifier("group.timeline")
        .performanceScrollSignpost(.timelineScroll)
        .safeAreaInset(edge: .top, spacing: 0) {
            if isSearching {
                searchBar
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .refreshable {
            session.outbox?.resume()
            await session.refresh()
        }
        // The title lives in the scroll content, so the toolbar picks it up as it leaves.
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > titleCollapseOffset
        } action: { _, collapsed in
            guard collapsed != isTitleCollapsed else { return }
            withAnimation(.easeInOut(duration: 0.2)) { isTitleCollapsed = collapsed }
        }
        .navigationDestination(item: $selectedExpenseId) { expenseId in
            if let currentUserId {
                detail(for: expenseId, currentUserId: currentUserId)
            }
        }
    }

    /// Pinned under the bar while searching. Cancel empties the query and brings the
    /// header back.
    private var searchBar: some View {
        HStack(spacing: 12) {
            TimelineSearchField(text: $searchText, focusesOnAppear: true)
            Button(L10n.Common.cancel) {
                searchText = ""
                withAnimation(.snappy) { isSearching = false }
            }
            .foregroundStyle(Color("foreground"))
            .accessibilityIdentifier("group.search.cancel")
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .padding(.bottom, 12)
        .background(Color("background"))
    }

    /// Everything but search, Settle up and Add, behind one toolbar button, so the header
    /// leaves the screen to the timeline.
    private var moreMenu: some View {
        Menu {
            Button { showingBalancesSheet = true } label: {
                Label(L10n.Group.balances, systemImage: "person.2")
            }
            .disabled(session.group == nil || currentUserId == nil)
            Button { showingChartsSheet = true } label: {
                Label(L10n.Group.charts, systemImage: "chart.pie")
            }
            .disabled(session.group == nil || currentUserId == nil)
            Button { showingPlans = true } label: {
                Label(L10n.Plans.title, systemImage: "repeat")
            }
            Divider()
            Button { showingSettings = true } label: {
                Label(L10n.Group.settings, systemImage: "gearshape")
            }
            .disabled(session.group == nil || currentUserId == nil)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 17, weight: .regular))
                .foregroundColor(Color("foreground"))
        }
        .accessibilityIdentifier("group.more")
    }

    /// The name, then the balance with Settle up beside it.
    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(session.group?.name ?? L10n.Common.loading)
                .font(.largeTitle)
                .fontWeight(.bold)
                .foregroundColor(Color("foreground"))

            // Side by side while both fit; at larger text sizes Settle up drops below.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    balanceText
                    Spacer(minLength: 0)
                    settleUpButton
                }
                VStack(alignment: .leading, spacing: 12) {
                    balanceText
                    settleUpButton
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 20)
    }

    @ViewBuilder
    private var settleUpButton: some View {
        if session.members.count >= 2 {
            ActionButton(title: L10n.Group.settleUp, color: Color("foreground"), textColor: Color("background")) {
                showingSettleUpSheet = true
            }
            .disabled(currentUserId == nil)
            .fixedSize()
        }
    }

    /// A recurring expense is edited or stopped from one of its expenses, so a Plans row
    /// opens the newest one.
    private func latestExpenseId(of plan: RecurringPlan) -> Int? {
        guard let expense = plan.latestExpense(in: session.expenses) else { return nil }
        selectedExpense = expense
        return expense.id
    }

    @ViewBuilder
    private var timeline: some View {
        if let failure = session.loadFailure {
            LoadFailureView(failure: failure, title: L10n.Group.loadFailed) {
                await session.refresh()
            }
        } else if !session.hasLoadedExpenses {
            SplittyLoader(size: 32)
                .frame(maxWidth: .infinity)
                .padding(32)
        } else if session.expenses.isEmpty {
            GroupEmptyState(
                memberCount: session.members.count,
                onAddExpense: onAddExpense,
                onInvite: { showingInviteSheet = true }
            )
            .disabled(session.group == nil)
        } else {
            let days = visibleDays
            LazyVStack(spacing: 0) {
                if days.isEmpty {
                    TimelineNoResults(query: searchQuery)
                } else {
                    if session.expenses.count == 1 && searchQuery.isEmpty {
                        FirstBalanceTip()
                    }
                    ForEach(days) { groupedExpense in
                        TimelineDateHeader(title: groupedExpense.dateString)
                        ForEach(groupedExpense.expenses) { expense in
                            expenseRow(expense)
                        }
                    }
                }
            }
            .background(Color("card"))
            .clipShape(
                UnevenRoundedRectangle(
                    topLeadingRadius: 28,
                    topTrailingRadius: 28,
                    style: .continuous
                )
            )
        }
    }

    private var searchQuery: String {
        isSearching ? searchText.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    /// The timeline's days, narrowed to what the search finds. Filtered only while there
    /// is a query, so an idle timeline costs nothing extra per render.
    private var visibleDays: [GroupedExpense] {
        searchQuery.isEmpty
            ? session.groupedExpenses
            : session.groupedExpenses.matching(search: searchQuery, currency: session.currency)
    }

    @ViewBuilder
    private func expenseRow(_ expense: Expense) -> some View {
        if let currentUserId {
            expenseRow(expense, currentUserId: currentUserId)
        }
    }

    /// A tap rather than a `NavigationLink`: a link in a list draws a disclosure chevron,
    /// and these rows already say where they go. Any member may delete anything,
    /// including a settlement someone else recorded — membership is the only authorization
    /// boundary in the system.
    @ViewBuilder
    private func expenseRow(_ expense: Expense, currentUserId: Int) -> some View {
        if session.isPendingPayment(expense) {
            ExpenseRow(expense: expense, currentUserId: currentUserId, syncState: session.syncState(for: expense))
                .opacity(0.6)
                .accessibilityValue(L10n.Common.updating)
        } else {
            SwipeToDeleteRow(id: expense.id, openRow: $openSwipeRow) {
                selectedExpense = expense
                selectedExpenseId = expense.id
            } onDelete: {
                pendingDeletion = expense
            } content: {
                ExpenseRow(expense: expense, currentUserId: currentUserId, syncState: session.syncState(for: expense))
            }
        }
    }

    /// Pushed screens, which do not inherit this view's `currency`.
    @ViewBuilder
    private func detail(for expenseId: Int, currentUserId: Int) -> some View {
        let opened = selectedExpense?.id == expenseId ? selectedExpense : nil
        if let expense = session.row(expenseId) ?? opened.flatMap(session.row(for:)) ?? opened {
            switch expense.type {
            case .expense:
                ExpenseDetailView(
                    expense: expense,
                    members: session.members,
                    currentUserId: currentUserId,
                    timelineExpenses: session.expenses
                )
                .environment(\.currency, session.currency)
            case .payment:
                SettlementDetailView(
                    settlement: expense,
                    currentUserId: currentUserId,
                    session: session
                )
                .environment(\.currency, session.currency)
            }
        }
    }

    /// The session drops the row synchronously, so animating the call is what lets it
    /// leave and the rows below close the gap. No bounce: nothing was thrown.
    private func remove(_ expense: Expense, scope: ExpenseScope? = nil) {
        withAnimation(.snappy) {
            _ = session.delete(expense, scope: scope)
        }
    }

    private var deletionTitle: String {
        guard let expense = pendingDeletion else { return L10n.Group.deleteQuestion }
        return expense.type == .payment
            ? L10n.Group.deletePayment(Money.formatted(amount: expense.amount, currency: session.currency))
            : L10n.Group.deleteExpense(expense.description)
    }

    /// Offline, an old copy, or writes not sent yet. Opens the unsent writes when there are any.
    @ViewBuilder
    private var syncStatus: some View {
        let unsent = session.unsentWrites
        let refused = unsent.filter { $0.membershipRefusal != nil }
        ForEach(refused) { write in
            RefusedMembershipNotice(write: write) { showingPendingChanges = true }
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
        }
        let writes = unsent.filter { $0.membershipRefusal == nil }
        SyncStatusBanner(
            isOffline: session.isOffline,
            savedAt: session.savedAt,
            waitingCount: writes.filter { $0.problem == nil }.count,
            attentionCount: writes.filter { $0.problem != nil }.count,
            onOpen: { showingPendingChanges = true }
        )
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private var balanceText: some View {
        if let balanceCents = session.netBalanceCents {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(BalanceCopy.overall(cents: balanceCents, currency: session.currency))
                    // A recomputation is outstanding, so this number predates the last write.
                    // Greyed with a spinner rather than presented as final.
                    .foregroundColor(Color("muted-foreground"))
                    .opacity(session.balancesPending ? 0.5 : 1)

                    if session.balancesPending {
                        ProgressView()
                            .controlSize(.mini)
                    }
                }
                // Counts writes the server has not seen, so it is an estimate until they land.
                if session.hasUnsentWrites {
                    Text(L10n.Sync.estimate)
                        .font(.footnote)
                        .foregroundColor(Color("muted-foreground"))
                }
            }
        } else {
            Text(L10n.Group.loadingBalance)
                .foregroundColor(Color("muted-foreground"))
        }
    }
}

/// The day a run of timeline rows belongs to.
struct TimelineDateHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.title2.weight(.semibold))
            .foregroundColor(Color("card-foreground"))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 8)
            .background(Color("card"))
    }
}

/// Filters the timeline as you type.
struct TimelineSearchField: View {
    @Binding var text: String
    var focusesOnAppear = false
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Color("muted-foreground"))
                .accessibilityHidden(true)

            TextField(L10n.Group.searchPrompt, text: $text)
                .focused($isFocused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .foregroundStyle(Color("foreground"))
                .accessibilityIdentifier("group.search")

            if !text.isEmpty {
                Button {
                    text = ""
                    isFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color("muted-foreground"))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.Group.clearSearch)
                .accessibilityIdentifier("group.search.clear")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
        .background(Color("muted"), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { isFocused = true }
        .task {
            guard focusesOnAppear else { return }
            isFocused = true
        }
    }
}

/// What the timeline card holds when the search finds nothing.
struct TimelineNoResults: View {
    let query: String

    var body: some View {
        EmptyStateView(
            symbol: "magnifyingglass",
            title: L10n.Group.noResults,
            detail: L10n.Group.noResultsDetail(query)
        ) {}
        .padding(.bottom, 32)
        .accessibilityElement(children: .combine)
    }
}

struct GroupEmptyState: View {
    let memberCount: Int
    let onAddExpense: () -> Void
    let onInvite: () -> Void

    var body: some View {
        EmptyStateView(
            symbol: "receipt",
            title: L10n.Group.noExpenses,
            detail: L10n.Onboarding.firstExpenseHint
        ) {
            PrimaryButton(title: L10n.Tabs.addExpense, action: onAddExpense)
            if memberCount < 2 {
                OnboardingSecondaryButton(title: L10n.Onboarding.invitePeople, action: onInvite)
            }
        }
    }
}

struct FirstBalanceTip: View {
    var body: some View {
        Label(L10n.Onboarding.balanceHint, systemImage: "lightbulb")
            .font(.subheadline)
            .foregroundStyle(Color("muted-foreground"))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
    }
}

struct ActionButton: View {
    let title: String
    let color: Color
    let textColor: Color
    let action: () -> Void
    
    var body: some View {
        Button(action: action) {
            ActionButtonLabel(title: title, color: color, textColor: textColor)
        }
        .buttonStyle(.pressable(scale: 0.94))
    }
}

struct ActionButtonLabel: View {
    let title: String
    let color: Color
    let textColor: Color

    var body: some View {
        Text(title)
            .font(.system(size: 14, weight: .medium))
            .foregroundColor(textColor)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(color)
            .cornerRadius(20)
    }
}

/// Marks an expense a recurring expense added. The glyph is decoration: the words say it.
struct RepeatBadge: View {
    let text: String

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "repeat")
                .accessibilityHidden(true)
        }
        .labelStyle(.titleAndIcon)
        .font(.caption.weight(.medium))
        .foregroundStyle(Color("muted-foreground"))
        .accessibilityElement(children: .combine)
    }
}

struct ExpenseRow: View {
    @Environment(\.currency) private var currency
    let expense: Expense
    let currentUserId: Int
    /// Set while this device holds a write for the row the server has not confirmed.
    var syncState: RowSyncState? = nil
    
    var body: some View {
        HStack(spacing: 16) {
            leadingIcon
            
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.headline)
                        .foregroundColor(Color("card-foreground"))
                    if let syncState {
                        RowSyncBadge(state: syncState)
                    }
                }
                
                paymentText

                if let badge = expense.repeatBadge {
                    RepeatBadge(text: badge)
                }
            }
            
            Spacer()
            
            VStack(alignment: .trailing, spacing: 4) {
                balanceLabel
                balanceAmount
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .background(Color("card"))
        .overlay(
            Rectangle()
                .frame(height: 0.5)
                .foregroundColor(Color("border")),
            alignment: .bottom
        )
    }
    
    private var categoryIcon: some View {
        ZStack {
            Circle()
                .fill(categoryColor)
                .frame(width: 40, height: 40)
            
            Image(systemName: categoryIconName)
                .font(.system(size: 18))
                .foregroundColor(.white)
        }
    }

    @ViewBuilder
    private var leadingIcon: some View {
        if let removedDisplay {
            MemberAvatar(display: removedDisplay)
        } else {
            categoryIcon
        }
    }
    
    private var categoryColor: Color {
        expense.category.tint
    }
    
    private var categoryIconName: String {
        expense.category.glyph
    }

    private var isUserPaid: Bool { expense.paidBy == currentUserId }

    private var involvement: ExpenseInvolvement { expense.involvement(of: currentUserId) }

    private var paidByDisplay: MemberDisplay {
        MemberDisplay(expense.paidByUser)
    }

    private var peerDisplay: MemberDisplay? {
        expense.peer.map(MemberDisplay.init)
    }

    private var removedDisplay: MemberDisplay? {
        if paidByDisplay.isRemoved { return paidByDisplay }
        if expense.type == .payment, let peerDisplay, peerDisplay.isRemoved { return peerDisplay }
        return nil
    }
    
    /// A payment's description is written by the server, in English, and stored.
    /// Deriving the title from the split instead keeps every settlement row in the
    /// reader's language — including rows someone else recorded. Expenses keep their
    /// description: that one is the user's own words.
    private var title: String {
        expense.type == .payment
            ? L10n.Settlement.paymentTo(peerDisplay?.name ?? L10n.Common.someone)
            : expense.description
    }

    private var paymentText: some View {
        SwiftUI.Group {
            // Settlements live in the same timeline as expenses, in their own row style
            // rather than a separate feed.
            if expense.type == .payment {
                Text(isUserPaid ? L10n.Group.youPaidPeer(peerDisplay?.name ?? L10n.Common.someone) : L10n.Group.payerPaidPayee(paidByDisplay.name, payeeLabel))
            } else {
                Text(isUserPaid
                     ? L10n.Group.youPaidAmount(Money.formatted(amount: expense.amount, currency: currency))
                     : L10n.Group.payerPaidAmount(paidByDisplay.name, Money.formatted(amount: expense.amount, currency: currency)))
            }
        }
        .font(.subheadline)
        .foregroundColor(Color("muted-foreground"))
    }

    private var payeeLabel: String {
        expense.peer?.id == currentUserId ? L10n.Common.youLowercase : peerDisplay?.name ?? L10n.Common.someone
    }
    
    @ViewBuilder
    private var balanceLabel: some View {
        switch involvement {
        case .notInvolved:
            Text(L10n.Group.notInvolved)
                .font(.caption)
                .foregroundColor(Color("muted-foreground"))
        case .payment:
            Text(L10n.Group.payment)
                .font(.caption)
                .foregroundColor(Color("muted-foreground"))
        case .paidForYourself:
            Text(L10n.Group.youPaidForYourself)
                .font(.caption)
                .foregroundColor(Color("muted-foreground"))
        case .lent:
            Text(L10n.Group.youLent)
                .font(.caption)
                .foregroundColor(Color("positive"))
        case .borrowed:
            Text(L10n.Group.youBorrowed)
                .font(.caption)
                .foregroundColor(Color("negative"))
        }
    }
    
    @ViewBuilder
    private var balanceAmount: some View {
        if expense.type == .payment {
            // A payment between two other members still shows its amount: the row reads
            // as group history, so it is dimmed rather than dropped.
            Text(Money.formatted(amount: expense.amount, currency: currency))
                .font(.headline)
                .fontWeight(.semibold)
                .foregroundColor(Color(involvement == .notInvolved ? "muted-foreground" : "card-foreground"))
        } else if case .lent(let amount) = involvement {
            // What the payer lent is the total less their own share.
            Text(Money.formatted(amount: amount, currency: currency))
                .font(.headline)
                .fontWeight(.semibold)
                .foregroundColor(Color("positive"))
        } else if case .borrowed(let amount) = involvement {
            Text(Money.formatted(amount: amount, currency: currency))
                .font(.headline)
                .fontWeight(.semibold)
                .foregroundColor(Color("negative"))
        }
    }
}

#Preview {
    NavigationStack {
        GroupView(session: GroupSessionStore().open(1))
    }
    .environmentObject(AppState())
}
