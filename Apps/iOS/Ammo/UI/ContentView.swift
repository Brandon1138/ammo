import SwiftUI
import UsageKit

enum AppTab: Hashable {
    case usage
    case onDemand
    case history
}

/// Synchronous navigation state for the root tab bar.
///
/// Ammo intentionally does not persist a user's last-selected tab. Every normal
/// foreground is prepared as Usage while the scene is hidden, so SwiftUI never
/// needs to correct a stale History selection after drawing the active scene.
/// Explicit History links update the selection before activation and take
/// priority over that normal reset.
struct TabSelectionState {
    private(set) var selectedTab: AppTab
    private var hasActivated = false
    private var hasPendingHistoryLink = false

    init(initialTab: AppTab) {
        selectedTab = initialTab
    }

    mutating func select(_ tab: AppTab) {
        selectedTab = tab
    }

    mutating func sceneDidBecomeActive() {
        hasActivated = true
        if hasPendingHistoryLink {
            selectedTab = .history
            hasPendingHistoryLink = false
        }
    }

    mutating func sceneDidEnterBackground() {
        guard hasActivated, !hasPendingHistoryLink else { return }
        selectedTab = .usage
    }

    mutating func scenePhaseChanged(to phase: ScenePhase) {
        switch phase {
        case .active:
            sceneDidBecomeActive()
        case .background:
            sceneDidEnterBackground()
        case .inactive:
            // Short interruptions such as Control Center can leave the app
            // visible. Preserve the selected tab until the scene is hidden.
            break
        @unknown default:
            break
        }
    }

    mutating func openHistory(isSceneActive: Bool) {
        selectedTab = .history
        hasPendingHistoryLink = !isSceneActive
    }
}

struct ContentView: View {
    @Environment(AccountStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var tabSelection: TabSelectionState
    @State private var historySelection = HistorySelection()

    init() {
#if targetEnvironment(simulator)
        let arguments = ProcessInfo.processInfo.arguments
        let environment = ProcessInfo.processInfo.environment
        let initialTab: AppTab
        if arguments.contains("--ammo-on-demand-preview")
            || environment["AMMO_ON_DEMAND_PREVIEW"] == "1" {
            initialTab = .onDemand
        } else if arguments.contains("--ammo-history-preview")
            || environment["AMMO_HISTORY_PREVIEW"] == "1" {
            initialTab = .history
        } else {
            initialTab = .usage
        }
#else
        let initialTab: AppTab = .usage
#endif
        _tabSelection = State(initialValue: TabSelectionState(initialTab: initialTab))
    }

    var body: some View {
        TabView(selection: Binding(
            get: { tabSelection.selectedTab },
            set: { tabSelection.select($0) }
        )) {
            Tab("Usage", systemImage: "gauge.with.dots.needle.50percent", value: .usage) {
                UsageView(
                    openOnDemand: { tabSelection.select(.onDemand) },
                    openHistory: { accountID, windowID in
                        historySelection = HistorySelection(accountID: accountID, windowID: windowID)
                        tabSelection.select(.history)
                    }
                )
            }
            Tab("On-demand", systemImage: "bolt.fill", value: .onDemand) {
                OnDemandView()
            }
            Tab("History", systemImage: "chart.xyaxis.line", value: .history) {
                HistoryView(selection: $historySelection)
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            tabSelection.scenePhaseChanged(to: phase)
        }
        .onOpenURL { url in
#if targetEnvironment(simulator)
            if url.scheme == HistoryLink.scheme, url.host == "preview-history" {
                store.installHistoryPreview()
                return
            }
#endif
            guard let link = HistoryLink(url: url) else { return }
            historySelection = HistorySelection(accountID: link.accountID, windowID: link.windowID)
            tabSelection.openHistory(isSceneActive: scenePhase == .active)
        }
    }
}

private struct UsageView: View {
    @Environment(AccountStore.self) private var store
    @State private var presentedSheet: AmmoTabSheet?
    let openOnDemand: () -> Void
    let openHistory: (UUID, String) -> Void

    var body: some View {
        NavigationStack {
            Group {
                if store.states.isEmpty {
                    emptyState
                } else {
                    accountList
                }
            }
            .ammoTabHeader(sheet: $presentedSheet)
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No accounts yet", systemImage: "battery.0percent")
        } description: {
            Text("Add a Claude, Codex, Cursor, OpenRouter, or Antigravity account to see how much ammo you have left.")
        } actions: {
            ForEach(ProviderID.supported) { provider in
                Button("Add \(provider.displayName)") {
                    presentedSheet = .addProvider(provider)
                }
            }
            Button("See a demo") { store.enableDemoMode() }
        }
    }

    private var accountList: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            List {
                if let notice = store.signInNotice {
                    Section {
                        Label(notice, systemImage: "checkmark.circle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .task(id: notice) {
                                try? await Task.sleep(for: .seconds(6))
                                store.clearSignInNotice()
                            }
                    }
                }
                ForEach(store.states) { state in
                    AccountSection(state: state,
                                   referenceDate: context.date,
                                   openOnDemand: openOnDemand,
                                   openHistory: openHistory,
                                   reconnect: { presentedSheet = .reconnect($0) },
                                   openReorder: { presentedSheet = .reorder })
                }
            }
            .refreshable {
                await store.refreshAll(reason: .manual)
            }
            .listSectionSpacing(.custom(10))
        }
    }
}

private struct AccountSection: View {
    @Environment(AccountStore.self) private var store
    @State private var isConfirmingRemoval = false
    let state: AccountState
    let referenceDate: Date
    let openOnDemand: () -> Void
    let openHistory: (UUID, String) -> Void
    let reconnect: (StoredAccount) -> Void
    let openReorder: () -> Void

    var body: some View {
        Group {
            Section {
                if let snapshot = state.snapshot {
                    ForEach(snapshot.windowGroups, id: \.first!.id) { group in
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(group) { window in
                                Button {
                                    openHistory(state.id, window.id)
                                } label: {
                                    if window.isBlockedByParentWindow == true {
                                        BlockedUsageWindowRow(window: window,
                                                              font: .subheadline,
                                                              barHeight: 8)
                                    } else {
                                        UsageWindowRow(window: window,
                                                       font: .subheadline,
                                                       barHeight: 8)
                                    }
                                }
                                .buttonStyle(.plain)
                                .accessibilityHint("Shows usage history")
                            }
                            ResetStatusLine(snapshot: snapshot,
                                            group: group,
                                            referenceDate: referenceDate,
                                            font: .footnote)
                        }
                        .padding(.vertical, 4)
                    }
                    if let banked = snapshot.bankedResets, banked.count > 0 {
                        Label("\(banked.count) reset\(banked.count == 1 ? "" : "s") banked"
                              + (banked.usableNow ? "" : " · usable at limit")
                              + (banked.expiresAt.map { expiry in
                                  let format = Date.FormatStyle.dateTime.month(.abbreviated).day().hour().minute()
                                  let expiryFormat = Calendar.current.isDate(expiry, equalTo: Date(), toGranularity: .year)
                                      ? format : format.year()
                                  return ", use by \(expiry.formatted(expiryFormat))"
                              } ?? ""),
                              systemImage: "arrow.clockwise.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if snapshot.onDemand?.isEmpty == false {
                        OnDemandSummaryButton(snapshot: snapshot, action: openOnDemand)
                    }
                } else if state.activeFailure == nil {
                    HStack {
                        ProgressView()
                        Text("Fetching…").foregroundStyle(.secondary)
                    }
                }
            } header: {
                HStack(spacing: 7) {
                    ProviderLogo(provider: state.account.provider, size: 20)
                    Text(state.account.label)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .textCase(nil)
                    if store.isDemoMode {
                        Text("Sample data")
                            .font(.caption)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                            .textCase(nil)
                    }
                    if let plan = state.snapshot?.displayPlan {
                        Text(plan)
                            .font(.caption)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                            .textCase(nil)
                    }
                    Spacer()
                    if !store.isDemoMode {
                        Menu {
                            if state.account.provider == .antigravity {
                                Button("Companion Setup", systemImage: "laptopcomputer") {
                                    reconnect(state.account)
                                }
                            } else {
                                // Repairs an expired provider session under the same
                                // account id, so history and widgets stay attached.
                                Button("Sign In Again", systemImage: "person.badge.key") {
                                    reconnect(state.account)
                                }
                            }
                            if store.canReorderAccounts {
                                Button("Reorder Accounts", systemImage: "arrow.up.arrow.down",
                                       action: openReorder)
                            }
                            Button("Remove Account", systemImage: "trash", role: .destructive) {
                                isConfirmingRemoval = true
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
                .padding(.bottom, 2)
            } footer: {
                if state.activeFailure == nil {
                    updatedFooter
                }
            }

            if let failure = state.activeFailure {
                Section {
                    if state.account.provider == .antigravity,
                       let notice = AntigravityCopy.refreshNotice(for: failure,
                                                                  diagnostic: state.lastError) {
                        InlineStatusNotice(
                            title: notice.title,
                            message: notice.message,
                            systemImage: notice.systemImage,
                            actionTitle: notice.canRetry ? "Try Again" : nil,
                            action: notice.canRetry ? {
                                Task {
                                    await store.refresh(ids: [state.id], reason: .manual)
                                }
                            } : nil)
                            .listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    } else {
                        RefreshIssueNotice(
                            providerName: state.account.provider.displayName,
                            failure: failure,
                            hasCachedSnapshot: state.snapshot != nil,
                            retryState: store.retryState(for: state.id,
                                                         at: referenceDate),
                            retry: {
                                Task {
                                    await store.refresh(ids: [state.id], reason: .manual)
                                }
                            },
                            reconnect: state.account.provider == .antigravity
                                ? nil
                                : { reconnect(state.account) })
                            .listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                } footer: {
                    updatedFooter
                }
            }
        }
        .alert(AccountRemovalCopy.title(for: state.account),
               isPresented: $isConfirmingRemoval) {
            Button(AccountRemovalCopy.action, role: .destructive) {
                store.remove(state.account)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(AccountRemovalCopy.message(for: state.account))
        }
    }

    @ViewBuilder
    private var updatedFooter: some View {
        if let updatedAt = state.updatedAt {
            Text("Updated \(Text(updatedAt, style: .relative)) ago")
                .textCase(nil)
        }
    }
}

private struct BlockedUsageWindowRow: View {
    let window: LimitWindow
    var font: Font = .footnote
    var barHeight: CGFloat = 7
    var spacing: CGFloat = 4

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(window.label)
                    .font(font)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Label(AntigravityCopy.blockedCompact, systemImage: "pause.circle.fill")
                    .font(font.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            CapsuleBar(fraction: window.remainingPercent / 100,
                       color: .secondary.opacity(0.45),
                       height: barHeight)
            Text(AntigravityCopy.blockedByWeeklyLimit)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(window.label), \(AntigravityCopy.blockedByWeeklyLimit)")
    }
}
