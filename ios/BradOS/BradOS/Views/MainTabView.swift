import SwiftUI

/// Stereo tab bar: text-only navigation with a small selected marker.
struct MainTabView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var pages = MainTabPages()

    private var usesAccessibilityLayout: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $appState.selectedTab) {
                ForEach(TabItem.allCases) { tab in
                    tabPage(tab.mainTab)
                        .tabItem { Text(tab.label) }
                        .tag(tab.mainTab)
                }
            }
            .toolbar(.hidden, for: .tabBar)
            .onChange(of: appState.selectedTab, initial: true) { _, selection in
                pages.recordVisit(selection)
            }

            tabBar
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func tabPage(_ tab: MainTab) -> some View {
        let visibility = pages.visibility(of: tab, selection: appState.selectedTab)
        let isActive = visibility == .active
        // Keep each native tab's identity stable. Its navigation and scroll positions
        // survive selection changes, while unvisited tabs have no models or tasks.
        return ZStack {
            if visibility != .unvisited {
                MainTabScreen(tab: tab)
            }
        }
        .environment(\.isTabActive, isActive)
        .allowsHitTesting(isActive)
        .accessibilityHidden(!isActive)
        .toolbar(.hidden, for: .tabBar)
    }

    @ViewBuilder
    private var tabBar: some View {
        Group {
            if usesAccessibilityLayout {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        tabButton(.today)
                        tabButton(.health)
                    }
                    HStack(spacing: 0) {
                        tabButton(.meals)
                        tabButton(.profile)
                    }
                }
            } else {
                HStack(spacing: 0) {
                    ForEach(TabItem.allCases) { tab in
                        tabButton(tab)
                    }
                }
                .frame(height: Theme.Dimensions.tabBarHeight)
            }
        }
        .frame(maxWidth: .infinity)
        .background(Theme.Background.base)
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.divider).frame(height: 1)
        }
    }

    private func tabButton(_ tab: TabItem) -> some View {
        let isActive = appState.selectedTab == tab.mainTab
        return StereoTextTabButton(
            title: tab.label,
            isSelected: isActive,
            fillsAvailableHeight: !usesAccessibilityLayout
        ) {
            guard appState.selectedTab != tab.mainTab else { return }
            #if DEBUG && targetEnvironment(simulator)
            TabUXRecorder.shared.begin(tab.label)
            #endif
            appState.selectedTab = tab.mainTab
        }
        #if DEBUG && targetEnvironment(simulator)
        .modifier(TabUXDiagnosticView())
        #endif
    }
}

private struct MainTabScreen: View {
    let tab: MainTab

    @ViewBuilder
    var body: some View {
        switch tab {
        case .today: TodayDashboardView()
        case .health: HealthView()
        case .meals: MealPlanView()
        case .profile: ProfileView()
        }
    }
}

struct StereoTextTabButton: View {
    let title: String
    let isSelected: Bool
    var fillsAvailableHeight = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: Theme.Spacing.space1) {
                Text(title)
                    .font(isSelected ? Theme.Font.tabActive : Theme.Font.tab)
                    .foregroundColor(isSelected ? Theme.textPrimary : Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                Circle()
                    .fill(Theme.marker)
                    .overlay(Circle().stroke(Theme.markerEdge, lineWidth: 1))
                    .frame(width: Theme.Dimensions.selectionDot, height: Theme.Dimensions.selectionDot)
                    .opacity(isSelected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .frame(
                maxWidth: .infinity,
                minHeight: Theme.Dimensions.tapMin,
                maxHeight: fillsAvailableHeight ? .infinity : nil
            )
            .padding(.vertical, Theme.Spacing.space2)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Tab lifetime

struct MainTabPages {
    enum Visibility {
        case unvisited, active, retained
    }

    private var visited: Set<MainTab> = []

    mutating func recordVisit(_ tab: MainTab) {
        visited.insert(tab)
    }

    func visibility(of tab: MainTab, selection: MainTab) -> Visibility {
        // The selection can change through a widget route before onChange runs.
        if selection == tab { return .active }
        return visited.contains(tab) ? .retained : .unvisited
    }
}

private struct TabActivityKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var isTabActive: Bool {
        get { self[TabActivityKey.self] }
        set { self[TabActivityKey.self] = newValue }
    }
}

// MARK: - Tab Item

enum TabItem: String, CaseIterable, Identifiable {
    case today
    case health
    case meals
    case profile

    var id: String { rawValue }

    var mainTab: MainTab {
        switch self {
        case .today: return .today
        case .health: return .health
        case .meals: return .meals
        case .profile: return .profile
        }
    }

    var label: String {
        switch self {
        case .today: return "Today"
        case .health: return "Health"
        case .meals: return "Meals"
        case .profile: return "Profile"
        }
    }
}

#Preview {
    MainTabView()
        .environmentObject(AppState())
        .environmentObject(OfflineWorkoutPreviewSupport.makeCoordinator())
        .background(AppBackground().ignoresSafeArea())
        .preferredColorScheme(.light)
}
