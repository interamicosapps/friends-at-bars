import SwiftUI

private enum AppTab: Hashable {
    case activities
    case deals
    case chat
    case map
    case games
    case log

    var title: String {
        switch self {
        case .activities: return "Activity"
        case .deals: return "Deals"
        case .chat: return "Chat"
        case .map: return "Map"
        case .games: return "Games"
        case .log: return "Log"
        }
    }

    var systemImage: String {
        switch self {
        case .activities: return "bolt.fill"
        case .deals: return "tag.fill"
        case .chat: return "bubble.left.and.bubble.right.fill"
        case .map: return "map.fill"
        case .games: return "gamecontroller.fill"
        case .log: return "doc.text"
        }
    }
}

struct RootTabView: View {
    @EnvironmentObject private var appModel: AppModel
    @ObservedObject private var testMode = TestModeStore.shared
    @ObservedObject private var locationAuth = LocationAuthorizationStore.shared
    @ObservedObject private var keyboard = KeyboardObserver.shared
    @ObservedObject private var tonightDeals = TonightDealsNotifier.shared
    @State private var selectedTab: AppTab = .activities
    @State private var shakeTriggers: [AppTab: Int] = [:]
    @State private var dealsSearchFocused = false
    /// Cold-start tab pick runs once after splash (and bootstrap when needed).
    @State private var didApplyLaunchTab = false
    /// Empty Activity → Deals at launch; upgrade to Activity if a venue is detected before the user picks a tab.
    @State private var launchChoseDealsForEmpty = false
    @State private var userPickedTab = false

    private static let firstOpenKey = "barfest_has_completed_first_open"

    private var visibleTabs: [AppTab] {
        var tabs: [AppTab] = [.activities, .deals, .chat, .map, .games]
        if testMode.uiEnabled {
            tabs.append(.log)
        }
        return tabs
    }

    /// Same gate Activity uses for showing the bar list.
    private var canUseAttendance: Bool {
        if testMode.uiEnabled && testMode.useMockCheckIns {
            return testMode.simulateLocationAllowed
        }
        return locationAuth.canUseLocation
    }

    private var asksPresenceConfirm: Bool {
        locationAuth.canUseLocation && !(testMode.uiEnabled && testMode.useMockCheckIns)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            mainStack
                // Hide tabs until launch tab is chosen so splash never reveals Activity then Deals.
                .opacity(didApplyLaunchTab ? 1 : 0)
                .accessibilityHidden(!didApplyLaunchTab)
            if testMode.uiEnabled && testMode.useMockCheckIns && testMode.showMockWaitReport {
                MockWaitReportOverlay(isPresented: $testMode.showMockWaitReport)
                    .zIndex(3)
            }
        }
        .onAppear {
            locationAuth.refresh()
            syncPresencePrompts()
            applyLaunchTabIfNeeded()
        }
        .onChange(of: testMode.useMockCheckIns) { _, _ in
            syncPresencePrompts()
            applyLaunchTabIfNeeded()
        }
        .onChange(of: locationAuth.canUseLocation) { _, _ in
            syncPresencePrompts()
            applyLaunchTabIfNeeded()
        }
        .onChange(of: locationAuth.status) { _, _ in applyLaunchTabIfNeeded() }
        .onChange(of: appModel.splashDidDismiss) { _, _ in applyLaunchTabIfNeeded() }
        .onChange(of: appModel.initialBootstrapFinished) { _, _ in applyLaunchTabIfNeeded() }
        .onChange(of: appModel.venueCounts) { _, _ in applyLaunchTabIfNeeded() }
        .onChange(of: appModel.recentWhileUsingCounts) { _, _ in applyLaunchTabIfNeeded() }
        .onChange(of: appModel.insideVenueNames) { _, names in
            applyLaunchTabIfNeeded()
            promoteToActivityIfDetectedAtVenue(names)
        }
        .onChange(of: tonightDeals.openDealsRequest) { _, request in
            guard request != nil else { return }
            if !self.didApplyLaunchTab {
                self.applyLaunchTabIfNeeded()
            } else if let request = self.tonightDeals.consumeOpenDealsRequest() {
                self.openDealsFromNotification(request)
            }
        }
    }

    /// A Tonight's deals tap beats every launch-tab rule and counts as the user picking a tab.
    private func openDealsFromNotification(_ request: TonightDealsNotifier.OpenDealsRequest) {
        KeyboardObserver.dismiss()
        userPickedTab = true
        launchChoseDealsForEmpty = false
        selectedTab = .deals
        didApplyLaunchTab = true
        if request.coldLaunch {
            DiagnosticLog.shared.append(
                category: "system",
                message: "Launch tab=Deals reason=tonight-notification"
            )
        }
    }

    private func syncPresencePrompts() {
        VenueLiveLocationEngine.shared.setPresencePromptsEnabled(asksPresenceConfirm)
    }

    /// First open → Activity. Later: no location → Deals; location allowed → Activity
    /// (including quiet state). Runs under the splash when possible.
    private func applyLaunchTabIfNeeded() {
        guard !didApplyLaunchTab else { return }

        if let request = tonightDeals.consumeOpenDealsRequest() {
            UserDefaults.standard.set(true, forKey: Self.firstOpenKey)
            openDealsFromNotification(request)
            return
        }

        let firstOpen = !UserDefaults.standard.bool(forKey: Self.firstOpenKey)
        if firstOpen {
            UserDefaults.standard.set(true, forKey: Self.firstOpenKey)
            selectedTab = .activities
            didApplyLaunchTab = true
            DiagnosticLog.shared.append(
                category: "system",
                message: "Launch tab=Activity reason=first-open"
            )
            return
        }

        if !canUseAttendance {
            selectedTab = .deals
            didApplyLaunchTab = true
            DiagnosticLog.shared.append(
                category: "system",
                message: "Launch tab=Deals reason=no-location"
            )
            return
        }

        selectedTab = .activities
        didApplyLaunchTab = true
        DiagnosticLog.shared.append(
            category: "system",
            message: "Launch tab=Activity reason=quiet-state"
        )
    }

    /// GPS may confirm a venue after the empty → Deals decision; move to Activity once.
    private func promoteToActivityIfDetectedAtVenue(_ names: [String]) {
        guard launchChoseDealsForEmpty, !userPickedTab else { return }
        guard canUseAttendance, !names.isEmpty else { return }
        launchChoseDealsForEmpty = false
        selectedTab = .activities
        DiagnosticLog.shared.append(
            category: "system",
            message: "Launch tab=Activity reason=at-venue-after-empty-deals"
        )
    }

    private var mainStack: some View {
        VStack(spacing: 0) {
            TestModeChrome()
            if selectedTab == .activities || selectedTab == .deals || selectedTab == .chat {
                GeographyBanner(
                    suppressMenuWhileKeyboard: selectedTab == .deals && dealsSearchFocused,
                    onSuppressTap: { dealsSearchFocused = false }
                )
            }
            // Custom tabs only — no system TabView/UITabBar (avoids iOS liquid-glass remnant).
            ZStack {
                tabPage(.activities) {
                    ActivitiesView(onOpenChat: {
                        self.select(.chat)
                    })
                }
                tabPage(.deals) {
                    DealsView(searchFocusedForChrome: $dealsSearchFocused)
                }
                tabPage(.chat) { ChatView() }
                tabPage(.map) { MapScreen() }
                tabPage(.games) { GamesHubView() }
                if testMode.uiEnabled {
                    tabPage(.log) { LogView() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !keyboard.isVisible {
                customTabBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: keyboard.isVisible)
        .preferredColorScheme(.dark)
        .onChange(of: testMode.useMockCheckIns) { _, enabled in
            if !enabled { testMode.showMockWaitReport = false }
        }
        .onChange(of: testMode.uiEnabled) { _, enabled in
            if !enabled {
                testMode.showMockWaitReport = false
            }
            if !enabled, selectedTab == .log {
                selectedTab = .activities
            }
        }
    }

    @ViewBuilder
    private func tabPage<Content: View>(
        _ tab: AppTab,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .opacity(selectedTab == tab ? 1 : 0)
            .allowsHitTesting(selectedTab == tab)
            .accessibilityHidden(selectedTab != tab)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var customTabBar: some View {
        HStack(spacing: 0) {
            ForEach(visibleTabs, id: \.self) { tab in
                Button {
                    select(tab)
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 18, weight: .semibold))
                        Text(tab.title)
                            .font(.caption2)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .foregroundStyle(selectedTab == tab ? Color.accentColor : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 8)
                    .padding(.bottom, 6)
                    .modifier(TabShakeModifier(trigger: shakeTriggers[tab, default: 0]))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(selectedTab == tab ? .isSelected : [])
            }
        }
        .background(
            Color(uiColor: .secondarySystemGroupedBackground)
                .ignoresSafeArea(edges: .bottom)
        )
        .overlay(alignment: .top) {
            Divider().opacity(0.5)
        }
    }

    private func select(_ tab: AppTab) {
        KeyboardObserver.dismiss()
        userPickedTab = true
        launchChoseDealsForEmpty = false
        selectedTab = tab
        shakeTriggers[tab, default: 0] += 1
    }
}

/// Quick left-right rotation shake for tab icon + label.
private struct TabShakeModifier: ViewModifier {
    let trigger: Int
    @State private var angle: Double = 0

    func body(content: Content) -> some View {
        content
            .rotationEffect(.degrees(angle))
            .onChange(of: trigger) { _, _ in
                Task { @MainActor in
                    let kicks: [Double] = [12, -12, 9, -9, 5, -5, 0]
                    for kick in kicks {
                        withAnimation(.easeInOut(duration: 0.045)) {
                            angle = kick
                        }
                        try? await Task.sleep(nanoseconds: 45_000_000)
                    }
                }
            }
    }
}
