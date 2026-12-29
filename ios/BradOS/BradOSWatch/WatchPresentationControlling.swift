import Foundation

enum WatchWorkoutAuthority: Equatable, Sendable {
    case confirmed(WatchActivePresentation)
    case uncertain(WatchUncertainActivePresentation)
    case ended(workoutId: String?)
    case inactive
}

@MainActor
protocol WatchPresentationControlling: AnyObject {
    var planState: WatchPlanRootState? { get }
    var activeWorkoutAuthority: WatchWorkoutAuthority? { get }

    func restore(at now: Date) -> Bool
    func acceptApplicationContext(_ context: WorkoutApplicationContext, at now: Date) -> Bool
    func acceptWorkoutContext(_ context: WatchWorkoutContext, at now: Date) -> Bool
    func acceptRestTimerSnapshot(_ snapshot: RestTimerSnapshot, at now: Date) -> Bool
    func acceptWorkoutElapsedState(_ state: WorkoutElapsedState, at now: Date) -> Bool
    func acceptLocalActivity(isActive: Bool, workoutId: String?, startedAt: Date?, at now: Date) -> Bool
    func acceptTerminal(workoutId: String?, at now: Date) -> Bool
    func resolveRoute(_ url: URL, at now: Date) -> WatchRouteResolution?
}
