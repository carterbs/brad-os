import Foundation
import BradOSCore

// MARK: - WatchConnectivity Message Keys

/// String constants for WatchConnectivity message dictionary keys
enum WCMessageKey {
    static let workoutContext = "workoutContext"
    static let workoutElapsedState = "workoutElapsedState"
    static let exerciseUpdate = "exerciseUpdate"
    static let restTimerEvent = "restTimerEvent"
    static let applicationState = "workoutApplicationState"
    static let setLogRequest = "setLogRequest"
    static let completeWorkoutRequest = "completeWorkoutRequest"
    static let telemetryBatch = "watchTelemetryBatch"
    static let offlinePackage = OfflineWorkoutMessageKeys.offlinePackage
    static let offlineOperations = OfflineWorkoutMessageKeys.offlineOperations
    static let offlineCustody = OfflineWorkoutMessageKeys.offlineCustody
    static let offlineReceipts = OfflineWorkoutMessageKeys.offlineReceipts
    static let offlineHandoff = OfflineWorkoutMessageKeys.offlineHandoff

    static let offlineKeys: Set<String> = [
        offlinePackage,
        offlineOperations,
        offlineCustody,
        offlineReceipts,
        offlineHandoff
    ]

    static func containsOfflinePayload(_ message: [String: Any]) -> Bool {
        message.keys.contains { offlineKeys.contains($0) }
    }
}

@MainActor
protocol WatchOfflineWorkoutMessageHandling: AnyObject {
    func handleOfflineWatchMessage(_ message: [String: Any]) async -> [String: Any]
}

// MARK: - iPhone → Watch: Full Workout Context

/// Complete workout snapshot sent when a workout starts on iPhone
struct WatchWorkoutContext: Codable {
    let workoutId: String
    let dayName: String
    var exercises: [WatchExerciseInfo]
    let elapsedState: WorkoutElapsedState?

    init(
        workoutId: String,
        dayName: String,
        exercises: [WatchExerciseInfo],
        elapsedState: WorkoutElapsedState? = nil
    ) {
        self.workoutId = workoutId
        self.dayName = dayName
        self.exercises = exercises
        self.elapsedState = elapsedState
    }
}

/// Exercise info for Watch display
struct WatchExerciseInfo: Codable, Identifiable {
    let exerciseId: String
    let name: String
    let totalSets: Int
    var completedSets: Int
    var sets: [WatchSetInfo]
    var equipmentCue: String?

    init(
        exerciseId: String,
        name: String,
        totalSets: Int,
        completedSets: Int,
        sets: [WatchSetInfo],
        equipmentCue: String? = nil
    ) {
        self.exerciseId = exerciseId
        self.name = name
        self.totalSets = totalSets
        self.completedSets = completedSets
        self.sets = sets
        self.equipmentCue = equipmentCue
    }

    var id: String { exerciseId }
}

/// Individual set info for Watch display
struct WatchSetInfo: Codable, Identifiable {
    let setId: String
    let targetReps: Int
    let targetWeight: Double
    var status: String

    var id: String { setId }
}

// MARK: - iPhone → Watch: Exercise Update

/// Sent when a set is logged/skipped on iPhone
struct WatchExerciseUpdate: Codable {
    let exerciseId: String
    let setId: String
    let newStatus: String
    let completedSets: Int
}

// MARK: - Watch → iPhone: Set Log Request

/// Sent when user taps "Log Set" on Watch
struct WatchSetLogRequest: Codable {
    let workoutId: String?
    let setId: String
    let exerciseId: String

    func matchesWorkout(_ workoutId: String) -> Bool {
        self.workoutId == workoutId
    }
}

// MARK: - Notification Names

extension Notification.Name {
    /// Posted when Watch requests a set to be logged
    static let watchSetLogRequested = Notification.Name("watchSetLogRequested")
}
