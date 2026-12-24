import SwiftUI

/// Main content view that manages navigation between different contexts
struct ContentView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        ZStack {
            // Aurora Glass Level 0 background
            AuroraBackground()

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
}
