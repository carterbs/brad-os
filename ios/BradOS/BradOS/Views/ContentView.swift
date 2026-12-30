import SwiftUI

/// Main content view that manages navigation between different contexts
struct ContentView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.launchUXRecorder) private var launchUXRecorder

    var body: some View {
        ZStack {
            AppBackground()

            switch appState.rootDestination {
            case .stretch:
                StretchView()
            case .meditation:
                MeditationView()
            case .mealPlan:
                MealPlanView()
            case .lifting:
                LiftingTabView()
            case .mainTabs:
                MainTabView()
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            guard phase == .active else { return }
            let hasMainTabs = appState.rootDestination == .mainTabs
            launchUXRecorder?.markUsable(hasMainTabs: hasMainTabs)
            if !hasMainTabs || appState.selectedTab != .today {
                launchUXRecorder?.skipToday()
            }
        }
    }
}

#Preview {
    ContentView()
        .environmentObject(AppState())
        .environmentObject(OfflineWorkoutPreviewSupport.makeCoordinator())
}
