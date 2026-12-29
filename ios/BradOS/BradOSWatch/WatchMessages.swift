import Foundation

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
}

// MARK: - iPhone → Watch: Full Workout Context

/// Complete workout snapshot sent when a workout starts on iPhone
struct WatchWorkoutContext: Codable, Equatable {
    var workoutId: String?
    let dayName: String
    var exercises: [WatchExerciseInfo]
    var elapsedState: WorkoutElapsedState?

    init(
        workoutId: String? = nil,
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
struct WatchExerciseInfo: Codable, Identifiable, Equatable {
    let exerciseId: String
    let name: String
    let totalSets: Int
    var completedSets: Int
    var sets: [WatchSetInfo]

    var id: String { exerciseId }
}

/// Individual set info for Watch display
struct WatchSetInfo: Codable, Identifiable, Equatable {
    let setId: String
    let targetReps: Int
    let targetWeight: Double
    var status: String // "pending", "completed", "skipped"

    var id: String { setId }
}

// MARK: - iPhone → Watch: Exercise Update

/// Sent when a set is logged/skipped on iPhone
struct WatchExerciseUpdate: Codable {
    let exerciseId: String
    let setId: String
    let newStatus: String // "completed", "skipped", "pending"
    let completedSets: Int
}

// MARK: - Watch → iPhone: Set Log Request

/// Sent when user taps "Log Set" on Watch
struct WatchSetLogRequest: Codable {
    let workoutId: String?
    let setId: String
    let exerciseId: String
}
