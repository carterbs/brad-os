import Foundation

enum WatchHealthAuthorization: Equatable, Sendable {
    case authorized
    case denied
    case notDetermined
    case unavailable
}

enum WatchHealthEffectExecutionError: Error, Equatable, Sendable {
    case denied
    case unavailable
    case failed(category: String)

    var safeCategory: String {
        switch self {
        case .denied: return "denied"
        case .unavailable: return "unavailable"
        case .failed(let category): return category
        }
    }
}

@MainActor
protocol WatchHealthEffectExecuting: AnyObject {
    func authorizationStatus() -> WatchHealthAuthorization
    func requestAuthorization() async -> WatchHealthAuthorization
    func isSessionActive(workoutId: String) -> Bool
    func hasRecordedWorkout(workoutId: String) async -> Bool
    func startWorkout(workoutId: String, startedAt: Date) async throws
    func finishWorkout(workoutId: String, startedAt: Date, endedAt: Date) async throws
}
