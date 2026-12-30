import SwiftUI

/// Stereo tab bar: text-only navigation with a small selected marker.
struct MainTabView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var tabBarHeight: CGFloat = Theme.Dimensions.tabBarHeight

    private var usesAccessibilityLayout: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            // Content area
            Group {
                switch appState.selectedTab {
                case .today:
                    TodayDashboardView()
                case .health:
                    HealthView()
                case .meals:
                    MealPlanView()
                case .profile:
                    ProfileView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, tabBarHeight)

            tabBar
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: TabBarHeightPreferenceKey.self,
                            value: proxy.size.height
                        )
                    }
                )
                .onPreferenceChange(TabBarHeightPreferenceKey.self) { height in
                    if height > 0 {
                        tabBarHeight = height
                    }
                }
        }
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
            withAnimation(Theme.Motion.standardSpring) {
                appState.selectedTab = tab.mainTab
            }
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

// MARK: - Tab Bar Height Preference

private struct TabBarHeightPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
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
