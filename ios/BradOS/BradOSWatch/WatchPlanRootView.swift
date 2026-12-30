import SwiftUI

struct WatchPlanRootView: View {
    @EnvironmentObject private var workoutManager: WorkoutManager
    @ObservedObject var navigation: WatchNavigationModel
    let state: WatchPlanRootState

    var body: some View {
        NavigationStack(path: $navigation.path) {
            overviewView
                .navigationTitle("BradOS")
                .navigationDestination(for: WatchAppDestination.self) { destination in
                    destinationView(for: destination)
                }
        }
        .accessibilityIdentifier("watch-plan-root")
    }

    private var overviewView: some View {
        WatchPlanOverviewView(
            content: state.overview,
            notice: navigation.routeNotice,
            onPrimaryAction: { destination in
                navigation.push(destination)
            }
        )
    }

    @ViewBuilder
    private func destinationView(for destination: WatchAppDestination) -> some View {
        switch destination {
        case .overview, .activeWorkout:
            overviewView
        case .day(let localDate):
            dayChooserView(for: localDate)
        case .lift:
            liftPreviewView(for: destination)
        case .ride:
            ridePreviewView(for: destination)
        case .scheduleStatus:
            WatchScheduleStatusView(
                content: state.status,
                notice: navigation.routeNotice,
                onPrimaryAction: { destination in
                    navigation.push(destination)
                }
            )
        }
    }

    @ViewBuilder
    private func dayChooserView(for localDate: String) -> some View {
        if let content = state.dayChoosers[localDate] {
            WatchDayChooserView(content: content, notice: navigation.routeNotice) { item in
                navigation.push(item.destination)
            }
        } else {
            WatchUnavailableView(
                symbolName: "calendar.badge.exclamationmark",
                title: "That day is no longer available",
                detail: "Open BradOS to see the current schedule."
            )
        }
    }

    @ViewBuilder
    private func liftPreviewView(for destination: WatchAppDestination) -> some View {
        if case .lift(_, let workoutId, let date) = destination,
           state.liftPreviews[destination] != nil,
           let entry = workoutManager.offlineState.schedule.first(where: {
               $0.id == workoutId && $0.cached.package.scheduledLocalDate == date
           }) {
            WatchOfflinePackageDetailView(entry: entry)
        } else if let content = state.liftPreviews[destination] {
            WatchLiftPreviewView(content: content, notice: navigation.routeNotice)
        } else {
            WatchUnavailableView(
                symbolName: "dumbbell.fill",
                title: "Lift no longer scheduled",
                detail: "Open BradOS to see what's next."
            )
        }
    }

    @ViewBuilder
    private func ridePreviewView(for destination: WatchAppDestination) -> some View {
        if let content = state.ridePreviews[destination] {
            WatchRidePreviewView(content: content, notice: navigation.routeNotice)
        } else {
            WatchUnavailableView(
                symbolName: "bicycle",
                title: "Ride no longer scheduled",
                detail: "Open BradOS to see what's next."
            )
        }
    }
}

private struct WatchUnavailableView: View {
    let symbolName: String
    let title: String
    let detail: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: symbolName)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.headline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("BradOS")
        .accessibilityIdentifier("watch-unavailable")
    }
}
