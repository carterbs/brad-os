import SwiftUI

struct WatchRootView: View {
    @EnvironmentObject private var workoutManager: WorkoutManager
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var checkIn = WatchMorningCheckIn.shared
    @StateObject private var navigation = WatchNavigationModel()
    @State private var showingPace = false

    var body: some View {
        Group {
            if workoutManager.hasActiveWorkoutPresentation {
                WorkoutView()
            } else if let planState = workoutManager.watchPlanState {
                WatchPlanRootView(navigation: navigation, state: planState)
            } else {
                WatchPlanLoadingView()
            }
        }
        .sheet(isPresented: $checkIn.presented) {
            WatchMorningRatingView(checkIn: checkIn)
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await checkIn.activate() }
        }
        .onOpenURL { url in
            showingPace = url == WatchComplicationEntry.paceURL && !workoutManager.hasActiveWorkoutPresentation
            if !showingPace { navigation.open(url) }
        }
        .sheet(isPresented: $showingPace) {
            WatchPaceDetailView()
        }
        .task {
            configureNavigation()
            restoreState()
            navigation.restore()
            if workoutManager.hasActiveWorkoutPresentation {
                navigation.showOverview()
            }
            workoutManager.requestRestTimerSnapshot()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            restoreState()
            workoutManager.requestRestTimerSnapshot()
        }
        .onChange(of: workoutManager.hasActiveWorkoutPresentation) { _, _ in
            showingPace = false
            navigation.showOverview()
        }
    }

    private func configureNavigation() {
        navigation.configure { url in
            workoutManager.resolveWatchRoute(url)
        }
    }

    private func restoreState() {
        workoutManager.refreshOfflineWorkout()
        workoutManager.reconcilePresentation()
        workoutManager.reconcileRestTimer()
        workoutManager.reconcileWorkoutElapsedState()
    }
}

private struct WatchPlanLoadingView: View {
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "dumbbell.fill")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.secondary)
            Text("Open to sync")
                .font(.headline.weight(.semibold))
            Text("Open BradOS on your iPhone to load your schedule.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            WatchMorningRatingButton()
        }
        .padding()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("watch-plan-loading")
    }
}
