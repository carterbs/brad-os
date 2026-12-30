import Foundation

// MARK: - Stored State Types

/// Persisted workout state for crash recovery
public struct StoredWorkoutState: Codable, Sendable {
    public let workoutId: String
    public var sets: [String: StoredSetState]  // setId -> state
    public var pendingEdits: [String: PendingEdit]  // setId -> uncommitted edits
    public var lastUpdated: Date
    public var activeTimer: StoredTimerState?
    public var currentExerciseId: String?
    public var exerciseOrder: [String]?

    public init(
        workoutId: String,
        sets: [String: StoredSetState] = [:],
        pendingEdits: [String: PendingEdit] = [:],
        lastUpdated: Date = Date(),
        activeTimer: StoredTimerState? = nil,
        currentExerciseId: String? = nil,
        exerciseOrder: [String]? = nil
    ) {
        self.workoutId = workoutId
        self.sets = sets
        self.pendingEdits = pendingEdits
        self.lastUpdated = lastUpdated
        self.activeTimer = activeTimer
        self.currentExerciseId = currentExerciseId
        self.exerciseOrder = exerciseOrder
    }
}

/// Persisted state for a logged set
public struct StoredSetState: Codable, Sendable {
    public let actualReps: Int
    public let actualWeight: Double
    public let status: SetStatus

    public init(actualReps: Int, actualWeight: Double, status: SetStatus) {
        self.actualReps = actualReps
        self.actualWeight = actualWeight
        self.status = status
    }
}

/// Uncommitted edits to a set (before logging)
public struct PendingEdit: Codable, Sendable {
    public var weight: Double?
    public var reps: Int?

    public init(weight: Double? = nil, reps: Int? = nil) {
        self.weight = weight
        self.reps = reps
    }
}

/// Persisted rest timer state for recovery
public struct StoredTimerState: Codable, Sendable {
    public let id: UUID
    public let startedAt: Date
    public let deadline: Date
    public let targetSeconds: Int
    public let exerciseId: String
    public let exerciseName: String?
    public let setNumber: Int

    public init(
        id: UUID = UUID(),
        startedAt: Date,
        deadline: Date? = nil,
        targetSeconds: Int,
        exerciseId: String,
        exerciseName: String? = nil,
        setNumber: Int
    ) {
        let safeTarget = max(0, targetSeconds)
        self.id = id
        self.startedAt = startedAt
        self.deadline = deadline ?? startedAt.addingTimeInterval(TimeInterval(safeTarget))
        self.targetSeconds = safeTarget
        self.exerciseId = exerciseId
        self.exerciseName = exerciseName
        self.setNumber = setNumber
    }

    public func restTimerState(workoutId: String) -> RestTimerState {
        RestTimerState(
            id: id,
            workoutId: workoutId,
            startedAt: startedAt,
            deadline: deadline,
            targetSeconds: targetSeconds,
            exerciseId: exerciseId,
            exerciseName: exerciseName,
            setNumber: setNumber
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case startedAt
        case deadline
        case targetSeconds
        case exerciseId
        case exerciseName
        case setNumber
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let startedAt = try values.decode(Date.self, forKey: .startedAt)
        let targetSeconds = try values.decode(Int.self, forKey: .targetSeconds)
        self.init(
            id: try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(),
            startedAt: startedAt,
            deadline: try values.decodeIfPresent(Date.self, forKey: .deadline),
            targetSeconds: targetSeconds,
            exerciseId: try values.decode(String.self, forKey: .exerciseId),
            exerciseName: try values.decodeIfPresent(String.self, forKey: .exerciseName),
            setNumber: try values.decode(Int.self, forKey: .setNumber)
        )
    }
}

// MARK: - Workout State Manager

/// Manages in-progress workout state persistence using UserDefaults
/// Enables crash recovery and state synchronization
public final class WorkoutStateManager: ObservableObject {
    // MARK: - Published State

    @Published public private(set) var currentState: StoredWorkoutState?

    // MARK: - Constants

    private let storageKey = "brad_os_workout_state"
    private let activeWorkoutIdKey = "brad_os_active_workout_id"
    private let userDefaults: UserDefaultsProtocol

    // MARK: - Initialization

    public init(userDefaults: UserDefaultsProtocol = UserDefaults.standard) {
        self.userDefaults = userDefaults
        self.currentState = loadState()
    }

    // MARK: - State Management

    /// Save the entire workout state
    @discardableResult
    public func saveState(_ state: StoredWorkoutState) -> Bool {
        guard persistState(state) else { return false }
        currentState = state
        userDefaults.set(state.workoutId, forKey: activeWorkoutIdKey)
        removeLegacyState(for: state.workoutId)
        return true
    }

    /// Load the stored workout state (nil if none exists)
    public func loadState() -> StoredWorkoutState? {
        if let workoutId = userDefaults.string(forKey: activeWorkoutIdKey) {
            if let state = loadPersistedState(for: workoutId) {
                currentState = state
                return state
            }
            userDefaults.removeObject(forKey: activeWorkoutIdKey)
        }

        guard let state = decodeState(forKey: storageKey) else {
            currentState = nil
            userDefaults.removeObject(forKey: storageKey)
            return nil
        }

        saveState(state)
        return state
    }

    /// Load one workout's draft without exposing a draft belonging to another workout.
    @discardableResult
    public func loadState(for workoutId: String) -> StoredWorkoutState? {
        let state = loadPersistedState(for: workoutId) ?? loadLegacyState(for: workoutId)
        currentState = state
        if let state {
            userDefaults.set(state.workoutId, forKey: activeWorkoutIdKey)
        }
        return state
    }

    /// Clear the currently loaded workout state.
    public func clearState() {
        let workoutId = currentState?.workoutId ?? userDefaults.string(forKey: activeWorkoutIdKey)
        if let workoutId {
            clearState(for: workoutId)
        } else {
            currentState = nil
            userDefaults.removeObject(forKey: storageKey)
            userDefaults.removeObject(forKey: activeWorkoutIdKey)
        }
    }

    /// Clear only the draft for a workout that the server confirmed has ended.
    public func clearState(for workoutId: String) {
        userDefaults.removeObject(forKey: stateStorageKey(for: workoutId))
        removeLegacyState(for: workoutId)
        if userDefaults.string(forKey: activeWorkoutIdKey) == workoutId {
            userDefaults.removeObject(forKey: activeWorkoutIdKey)
        }
        if currentState?.workoutId == workoutId {
            currentState = nil
        }
    }

    // MARK: - Set State Updates

    /// Update the state for a specific set
    public func updateSet(setId: String, reps: Int, weight: Double, status: SetStatus) {
        guard var state = currentState else { return }

        state.sets[setId] = StoredSetState(
            actualReps: reps,
            actualWeight: weight,
            status: status
        )
        state.lastUpdated = Date()

        saveState(state)
    }

    /// Update pending edits for a set (before logging)
    public func updatePendingEdit(setId: String, weight: Double?, reps: Int?) {
        guard var state = currentState else { return }

        if weight == nil && reps == nil {
            state.pendingEdits.removeValue(forKey: setId)
        } else {
            state.pendingEdits[setId] = PendingEdit(weight: weight, reps: reps)
        }
        state.lastUpdated = Date()

        saveState(state)
    }

    /// Get pending edits for a specific set
    public func getPendingEdit(setId: String) -> PendingEdit? {
        currentState?.pendingEdits[setId]
    }

    /// Remove a pending edit
    public func removePendingEdit(setId: String) {
        guard var state = currentState else { return }
        state.pendingEdits.removeValue(forKey: setId)
        state.lastUpdated = Date()
        saveState(state)
    }

    // MARK: - Timer State

    /// Save active rest timer state
    public func saveTimerState(_ timer: StoredTimerState) {
        guard var state = currentState else { return }
        state.activeTimer = timer
        state.lastUpdated = Date()
        saveState(state)
    }

    /// Clear the active timer state
    public func clearTimerState(forWorkoutId workoutId: String? = nil) {
        guard var state = currentState else { return }
        if let workoutId, state.workoutId != workoutId { return }
        state.activeTimer = nil
        state.lastUpdated = Date()
        saveState(state)
    }

    /// Get the active timer state if any
    public func getTimerState() -> StoredTimerState? {
        currentState?.activeTimer
    }

    /// Return a timer only when it belongs to the requested workout.
    public func getTimerState(forWorkoutId workoutId: String) -> StoredTimerState? {
        guard currentState?.workoutId == workoutId else { return nil }
        return currentState?.activeTimer
    }

    /// Persist a timer only when the current workout still matches its owner.
    @discardableResult
    public func saveTimerState(_ timer: StoredTimerState, forWorkoutId workoutId: String) -> Bool {
        guard currentState?.workoutId == workoutId else { return false }
        saveTimerState(timer)
        return true
    }

    /// Remember which exercise the lifter was using most recently.
    public func updateCurrentExercise(exerciseId: String) {
        guard var state = currentState else { return }
        state.currentExerciseId = exerciseId
        state.lastUpdated = Date()
        saveState(state)
    }

    /// Persist the order chosen for one active workout without replacing its other recovery data.
    @discardableResult
    public func updateExerciseOrder(_ exerciseIds: [String], forWorkoutId workoutId: String) -> Bool {
        guard var state = currentState,
              state.workoutId == workoutId,
              !exerciseIds.isEmpty,
              Set(exerciseIds).count == exerciseIds.count else {
            return false
        }
        state.exerciseOrder = exerciseIds
        state.lastUpdated = Date()
        return saveState(state)
    }

    // MARK: - Initialization for New Workout

    /// Initialize state for a new workout
    public func initializeForWorkout(workoutId: String) {
        let state = StoredWorkoutState(
            workoutId: workoutId,
            sets: [:],
            pendingEdits: [:],
            lastUpdated: Date(),
            activeTimer: nil
        )
        saveState(state)
    }

    /// Check if stored state matches a workout ID
    public func hasStateForWorkout(workoutId: String) -> Bool {
        if currentState?.workoutId == workoutId {
            return true
        }
        return loadPersistedState(for: workoutId) != nil
            || decodeState(forKey: storageKey)?.workoutId == workoutId
    }

    // MARK: - Private Helpers

    private func persistState(_ state: StoredWorkoutState) -> Bool {
        do {
            // Match RestTimerSnapshot. Whole-second ISO strings shorten a running rest on relaunch.
            let data = try JSONEncoder().encode(state)
            userDefaults.set(data, forKey: stateStorageKey(for: state.workoutId))
            return true
        } catch {
            #if DEBUG
            print("[WorkoutStateManager] Failed to encode state: \(error)")
            #endif
            return false
        }
    }

    private func stateStorageKey(for workoutId: String) -> String {
        "\(storageKey).\(workoutId)"
    }

    private func loadPersistedState(for workoutId: String) -> StoredWorkoutState? {
        guard let state = decodeState(forKey: stateStorageKey(for: workoutId)) else {
            return nil
        }
        guard state.workoutId == workoutId else {
            userDefaults.removeObject(forKey: stateStorageKey(for: workoutId))
            return nil
        }
        return state
    }

    private func loadLegacyState(for workoutId: String) -> StoredWorkoutState? {
        guard let state = decodeState(forKey: storageKey), state.workoutId == workoutId else {
            return nil
        }
        saveState(state)
        return state
    }

    private func removeLegacyState(for workoutId: String) {
        guard let state = decodeState(forKey: storageKey), state.workoutId == workoutId else {
            return
        }
        userDefaults.removeObject(forKey: storageKey)
    }

    private func decodeState(forKey key: String) -> StoredWorkoutState? {
        guard let data = userDefaults.data(forKey: key) else { return nil }
        do {
            let decoder = JSONDecoder()
            if let state = try? decoder.decode(StoredWorkoutState.self, from: data) {
                return state
            }
            // Earlier workout drafts stored dates as ISO 8601 strings.
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(StoredWorkoutState.self, from: data)
        } catch {
            #if DEBUG
            print("[WorkoutStateManager] Failed to decode state: \(error)")
            #endif
            userDefaults.removeObject(forKey: key)
            return nil
        }
    }
}

// MARK: - Result Types for API Responses

/// Result from adding or removing sets
/// Note: Server returns camelCase JSON, so no CodingKeys needed (Swift uses property names)
public struct ModifySetCountResult: Codable, Sendable {
    public let currentWorkoutSet: WorkoutSet?
    public let futureWorkoutsAffected: Int
    public let futureSetsModified: Int

    public init(currentWorkoutSet: WorkoutSet?, futureWorkoutsAffected: Int, futureSetsModified: Int) {
        self.currentWorkoutSet = currentWorkoutSet
        self.futureWorkoutsAffected = futureWorkoutsAffected
        self.futureSetsModified = futureSetsModified
    }
}
