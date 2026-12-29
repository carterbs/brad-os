import SwiftUI

/// Tab selection within lifting context
enum LiftingTab: String, CaseIterable, Hashable, Identifiable {
    case meso
    case plans
    case exercises

    var id: String { rawValue }

    var title: String {
        switch self {
        case .meso: return "Meso"
        case .plans: return "Plans"
        case .exercises: return "Exercises"
        }
    }
}

/// Tab navigation for lifting context (Meso, Plans, Exercises)
struct LiftingTabView: View {
    @EnvironmentObject var appState: AppState
    @State private var selectedTab: LiftingTab = .meso

    var body: some View {
        NavigationStack(path: $appState.liftingNavigationPath) {
            VStack(spacing: 0) {
                liftingTabBar

                TabView(selection: $selectedTab) {
                    MesoView(navigationPath: $appState.liftingNavigationPath)
                        .toolbar(.hidden, for: .tabBar)
                        .tabItem { Text("Meso") }
                        .tag(LiftingTab.meso)

                    PlansView(navigationPath: $appState.liftingNavigationPath)
                        .toolbar(.hidden, for: .tabBar)
                        .tabItem { Text("Plans") }
                        .tag(LiftingTab.plans)

                    ExercisesView()
                        .toolbar(.hidden, for: .tabBar)
                        .tabItem { Text("Exercises") }
                        .tag(LiftingTab.exercises)
                }
                .toolbar(.hidden, for: .tabBar)
            }
            .tint(Theme.interactivePrimary)
            .background(AppBackground().ignoresSafeArea())
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationDestination(for: WorkoutDestination.self) { destination in
                WorkoutView(workoutId: destination.workoutId)
            }
            .navigationDestination(for: PlanDestination.self) { destination in
                PlanDetailView(planId: destination.planId)
            }
            .navigationDestination(for: ExerciseHistoryDestination.self) { destination in
                ExerciseHistoryView(exerciseId: destination.exerciseId, exerciseName: destination.exerciseName)
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(
                        action: {
                            appState.closeLiftingContext()
                        },
                        label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.left")
                                Text("Back")
                            }
                            .foregroundColor(Theme.interactivePrimary)
                        }
                    )
                }
            }
        }
    }

    private var liftingTabBar: some View {
        HStack(spacing: 0) {
            ForEach(LiftingTab.allCases) { tab in
                StereoTextTabButton(title: tab.title, isSelected: selectedTab == tab) {
                    withAnimation(Theme.Motion.standardSpring) {
                        selectedTab = tab
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 48)
        .background(Theme.Background.base)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Theme.divider)
                .frame(height: 1)
        }
    }
}

// MARK: - Navigation Destinations

struct WorkoutDestination: Hashable {
    let workoutId: String
    let routeRevision: UInt64

    init(workoutId: String, routeRevision: UInt64 = 0) {
        self.workoutId = workoutId
        self.routeRevision = routeRevision
    }
}

struct PlanDestination: Hashable {
    let planId: String
}

struct ExerciseHistoryDestination: Hashable {
    let exerciseId: String
    let exerciseName: String
}

#Preview {
    LiftingTabView()
        .environmentObject(AppState())
        .preferredColorScheme(.light)
        .background(AppBackground().ignoresSafeArea())
}
