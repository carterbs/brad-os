import Foundation

@MainActor
extension WatchPresentationController {
    var activeWorkoutAuthority: WatchWorkoutAuthority? {
        guard let snapshot else { return nil }
        switch resolvePresentation(at: clock()).state {
        case .resting(let active), .active(let active), .completeWorkout(let active):
            return .confirmed(active)
        case .uncertainActive(let uncertain):
            return .uncertain(uncertain)
        case .redacted, .nextSingle, .nextTied, .empty, .partial:
            if let active = snapshot.active, active.status == .ended {
                return .ended(workoutId: active.workoutId)
            }
            if let elapsed = snapshot.elapsed, elapsed.status == .ended {
                return .ended(workoutId: elapsed.workoutId)
            }
            return .inactive
        }
    }
}
