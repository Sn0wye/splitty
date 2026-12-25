//
//  GroupsView.swift
//  Splitty
//
//  Created by Snowye on 06/02/25.
//

import SwiftUI

struct GroupsView: View {
    /// The add button on a group pushed from the list: that group is the one in view.
    var onAddGroupExpense: () -> Void = {}
    var isReview = false
    var onReviewDone: (() -> Void)?

    @StateObject private var viewModel = GroupsViewModel()
    @StateObject private var authManager = AuthenticationManager.shared
    @EnvironmentObject private var appState: AppState
    @State private var showingCreateSheet = false
    @State private var showingJoinSheet = false
    @State private var isTitleCollapsed = false
    @State private var showsOtherCurrencies = false
    @State private var showingUnsentChanges = false

    /// Roughly the height of the in-list title, as on a group's screen.
    private let titleCollapseOffset: CGFloat = 52

    var body: some View {
        NavigationStack(path: $appState.groupsPath) {
            ScrollView(.vertical) {
                // Lazy: a card is built when it scrolls into view. Eager, every card was
                // rebuilt on each push, pop and tab switch, and every one of them took part
                // in each frame of a scroll.
                LazyVStack(spacing: 10) {
                    header

                    if let groupNotice = appState.groupNotice {
                        ErrorNotice(message: groupNotice)
                            .padding(.horizontal, 20)
                    }

                    syncStatus

                    if let failure = viewModel.failure, viewModel.groups.isEmpty {
                        LoadFailureView(failure: failure, title: L10n.Groups.loadFailed) {
                            await reloadGroups()
                        }
                        // A group can be made without a network, so not reaching the list is
                        // no reason to have none.
                        groupActions
                    } else if !viewModel.isLoading && viewModel.groups.isEmpty {
                        GroupsEmptyState(
                            onCreate: { showingCreateSheet = true },
                            onJoin: { showingJoinSheet = true }
                        )
                    } else {
                        ForEach(viewModel.groups) { group in
                            GroupCard(group: group, liveBalance: appState.groupSessions.liveBalance(for: group.id)) {
                                // As the server lists it: the session adds the unsent changes itself.
                                appState.openGroup(group.id, seed: viewModel.group(group.id) ?? group)
                            }
                        }

                        groupActions
                    }
                }
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .accessibilityIdentifier("groups.scroll")
            .performanceScrollSignpost(.groupsScroll)
            .refreshable {
                if !isReview {
                    appState.groupSessions.outbox?.resume()
                    await reloadGroups()
                }
            }
            // Same as a group's screen: the title scrolls with the list, and the bar picks
            // it up as it leaves.
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top > titleCollapseOffset
            } action: { _, collapsed in
                guard collapsed != isTitleCollapsed else { return }
                withAnimation(.easeInOut(duration: 0.2)) { isTitleCollapsed = collapsed }
            }
            .background(Color("background").ignoresSafeArea())
            // Drawn by the principal item below; set so the pushed group's back button
            // and its long-press menu say where they go.
            .navigationTitle(Text(L10n.Groups.title))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color("background"), for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(L10n.Groups.title)
                        .font(.headline)
                        .foregroundColor(Color("foreground"))
                        .opacity(isTitleCollapsed ? 1 : 0)
                }

                if isReview {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.Common.done) { onReviewDone?() }
                    }
                } else {
                    // An avatar in the corner reads as "your account" everywhere else on
                    // the phone, so it goes there rather than sitting inert.
                    if let user = authManager.currentUser {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button {
                                appState.selectedTab = .settings
                            } label: {
                                MemberAvatar(display: MemberDisplay(user), size: 32)
                            }
                            .buttonStyle(.pressable(scale: 0.92))
                            .accessibilityLabel(L10n.Settings.account)
                        }
                        .hidingSharedBackground()
                    }
                }
            }
            .navigationDestination(for: Int.self) { groupId in
                PushedGroupView(
                    session: appState.groupSessions.session(for: groupId),
                    onAddExpense: onAddGroupExpense
                )
                .id(groupId)
            }
            .task {
                if !isReview { await reloadGroups() }
            }
            .onAppear {
                removeExitedGroup()
            }
            .onChange(of: appState.exitedGroupId) { _, _ in
                removeExitedGroup()
            }
            .onChange(of: appState.groupsPath.isEmpty) { _, isEmpty in
                // Coming back from a group picks up any edit made in there.
                if isEmpty && !isReview {
                    Task { await reloadGroups() }
                }
            }
            // Everything made here has landed, so the server's figures are the ones to show.
            .onChange(of: appState.groupSessions.outbox?.writes.isEmpty) { _, isEmpty in
                if isEmpty == true && !isReview {
                    Task { await reloadGroups() }
                }
            }
            .onChange(of: appState.selectedTab) { _, newTab in
                if newTab == .groups && appState.groupsPath.isEmpty && !isReview {
                    Task { await reloadGroups() }
                }
            }
            .sheet(isPresented: $showingUnsentChanges) {
                if let outbox = appState.groupSessions.outbox {
                    PendingChangesSheet(outbox: outbox) { id in
                        outbox.unsentGroup(id) ?? viewModel.group(id) ?? outbox.cache?.group(id)
                    } report: { write, groupId in
                        appState.groupSessions.report(write, groupId: groupId)
                    }
                }
            }
            .sheet(isPresented: $showingCreateSheet) {
                GroupFormSheet(outbox: isReview ? nil : appState.groupSessions.outbox, isReview: isReview) { groupId in
                    // Everything there is to a new group is on this device already.
                    appState.openGroup(groupId)
                    Task { await reloadGroups() }
                }
            }
            .sheet(isPresented: $showingJoinSheet) {
                JoinGroupSheet(isReview: isReview) { group in
                    Task {
                        await reloadGroups()
                        appState.openGroup(group.id, seed: group)
                    }
                }
            }
        }
    }

    /// Offline, an old copy, or anything not sent yet, wherever it was made: a group that is
    /// hidden while a leave waits has no screen of its own, and neither has the profile.
    @ViewBuilder
    private var syncStatus: some View {
        let outbox = appState.groupSessions.outbox
        let unsent = outbox?.writes ?? []
        ForEach(unsent.filter { $0.isLeave && $0.problem != nil }) { write in
            RefusedMembershipNotice(write: write) { showingUnsentChanges = true }
                .padding(.horizontal, 20)
        }
        let others = unsent.filter { !($0.isLeave && $0.problem != nil) }
        SyncStatusBanner(
            isOffline: outbox.map { !$0.isOnline } ?? false,
            savedAt: viewModel.savedAt,
            waitingCount: others.filter { $0.problem == nil }.count,
            attentionCount: others.filter { $0.problem != nil }.count,
            onOpen: { showingUnsentChanges = true }
        )
        .padding(.horizontal, 20)
    }

    private func reloadGroups() async {
        viewModel.follow(appState.groupSessions.outbox)
        await viewModel.loadGroups(
            recentlyOpened: appState.groupSessions.recentlyOpenedGroupIds,
            cache: appState.groupSessions.outbox?.cache
        )
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.Groups.title)
                .font(.largeTitle)
                .fontWeight(.bold)
                .foregroundColor(Color("foreground"))

            if let balances = viewModel.overallBalances {
                if balances.isEmpty {
                    Text(L10n.Balances.allSettled)
                        .foregroundColor(Color("muted-foreground"))
                } else if let summary = viewModel.overallSummary {
                    overallLine(summary.primary)

                    // Nets in other currencies are never added into the primary one (ADR 0007).
                    // One line per currency read as a wall of red and green, so the rest fold
                    // behind a count until asked for.
                    if !summary.others.isEmpty {
                        otherCurrenciesToggle(count: summary.others.count)

                        if showsOtherCurrencies {
                            ForEach(summary.others, id: \.currency) { balance in
                                Text(BalanceCopy.overall(cents: balance.cents, currency: balance.currency))
                                    .font(.subheadline)
                                    .foregroundColor(Color("muted-foreground"))
                            }
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 10)
    }

    private func overallLine(_ balance: CurrencyBalance) -> some View {
        Text(BalanceCopy.overall(cents: balance.cents, currency: balance.currency))
            .foregroundColor(Color(balance.cents > 0 ? "positive" : "negative"))
    }

    private func otherCurrenciesToggle(count: Int) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.25)) { showsOtherCurrencies.toggle() }
        } label: {
            HStack(spacing: 4) {
                Text(L10n.Groups.moreCurrencies(count))
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .rotationEffect(.degrees(showsOtherCurrencies ? 180 : 0))
            }
            .font(.subheadline)
            .foregroundStyle(Color("muted-foreground"))
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(L10n.Groups.moreCurrenciesHint)
        .accessibilityAddTraits(showsOtherCurrencies ? [.isSelected] : [])
        .accessibilityIdentifier("groups.moreCurrencies")
    }

    /// Where a new group comes from, at the end of the list rather than as a second "+"
    /// in the bar: the coral one already means "add an expense". Drawn as empty slots in
    /// the cards' own shape, so they read as the next card rather than as a pitch.
    private var groupActions: some View {
        HStack(spacing: 10) {
            NewGroupSlot(symbol: "plus", title: L10n.Groups.newGroup) { showingCreateSheet = true }
            NewGroupSlot(symbol: "ticket", title: L10n.Groups.joinWithCode) { showingJoinSheet = true }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }

    private func removeExitedGroup() {
        guard let exitedGroupId = appState.exitedGroupId else { return }
        viewModel.removeGroup(id: exitedGroupId)
    }

}

/// A group pushed from the list. Holds on to its session, so a group that is left or
/// lost keeps its content while it slides away rather than blanking mid-pop.
private struct PushedGroupView: View {
    @State private var session: GroupSession?
    let onAddExpense: () -> Void

    init(session: GroupSession?, onAddExpense: @escaping () -> Void) {
        _session = State(initialValue: session)
        self.onAddExpense = onAddExpense
    }

    var body: some View {
        if let session {
            GroupView(session: session, onAddExpense: onAddExpense)
        } else {
            Color("background").ignoresSafeArea()
        }
    }
}

/// An empty card: dashed where a group card is filled, with the face row's circle
/// holding the action instead.
private struct NewGroupSlot: View {
    let symbol: String
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color("foreground"))
                    .frame(width: 40, height: 40)
                    .background(Color("muted"), in: Circle())

                Text(title)
                    .fontWeight(.semibold)
                    .foregroundStyle(Color("foreground"))
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding()
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color("border"), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            }
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.pressable(scale: 0.96))
    }
}

struct GroupsEmptyState: View {
    let onCreate: () -> Void
    let onJoin: () -> Void

    var body: some View {
        EmptyStateView(
            symbol: "person.2",
            title: L10n.Onboarding.emptyGroupsTitle,
            detail: L10n.Onboarding.emptyGroupsDetail
        ) {
            PrimaryButton(title: L10n.Onboarding.createGroup, action: onCreate)
            OnboardingSecondaryButton(title: L10n.Groups.joinWithCode, action: onJoin)
        }
    }
}

private extension ToolbarContent {
    /// The avatar is its own circle; the bar's glass capsule around it would be a second one.
    @ToolbarContentBuilder
    func hidingSharedBackground() -> some ToolbarContent {
        if #available(iOS 26.0, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}

#Preview {
    GroupsView()
        .environmentObject(AppState())
}
