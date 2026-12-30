import SwiftUI

/// Main content view that manages navigation between different contexts
struct ContentView: View {
    @EnvironmentObject var appState: AppState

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
    }
}

#Preview {
    ContentView()
        .environmentObject(AppState())
        .environmentObject(OfflineWorkoutPreviewSupport.makeCoordinator())
}
