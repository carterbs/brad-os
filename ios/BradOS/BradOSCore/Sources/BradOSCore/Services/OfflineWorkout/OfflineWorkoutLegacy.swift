import Foundation

public struct OfflineWorkoutLegacySetState: Codable, Hashable, Sendable {
    public let actualReps: Int
    public let actualWeight: Double
    public let status: OfflineWorkoutSetStatus

    public init(actualReps: Int, actualWeight: Double, status: OfflineWorkoutSetStatus) {
        self.actualReps = actualReps
        self.actualWeight = actualWeight
        self.status = status
    }
}

public struct OfflineWorkoutLegacyPendingEdit: Codable, Hashable, Sendable {
    public let weight: Double?
    public let reps: Int?

    public init(weight: Double? = nil, reps: Int? = nil) {
        self.weight = weight
        self.reps = reps
    }
}

public struct OfflineWorkoutLegacyTimer: Codable, Hashable, Sendable {
    public let id: UUID?
    public let startedAt: Date
    public let deadline: Date
    public let targetSeconds: Int
    public let exerciseId: String
    public let exerciseName: String?
    public let setNumber: Int

    public init(
        id: UUID? = nil,
        startedAt: Date,
        deadline: Date,
        targetSeconds: Int,
        exerciseId: String,
        exerciseName: String? = nil,
        setNumber: Int
    ) {
        self.id = id
        self.startedAt = startedAt
        self.deadline = deadline
        self.targetSeconds = targetSeconds
        self.exerciseId = exerciseId
        self.exerciseName = exerciseName
        self.setNumber = setNumber
    }
}

/// Conservative migration input from legacy UserDefaults workout drafts.
public struct OfflineWorkoutLegacyDraft: Codable, Hashable, Sendable {
    public let workoutId: String
    public let sets: [String: OfflineWorkoutLegacySetState]
    public let pendingEdits: [String: OfflineWorkoutLegacyPendingEdit]
    public let lastUpdated: Date
    public let activeTimer: OfflineWorkoutLegacyTimer?
    public let currentExerciseId: String?
    public let exerciseOrder: [String]?
    public let sourceIdentifier: String?
    public var migratedAt: Date?
    public var resolvedAt: Date?

    public init(
        workoutId: String,
        sets: [String: OfflineWorkoutLegacySetState] = [:],
        pendingEdits: [String: OfflineWorkoutLegacyPendingEdit] = [:],
        lastUpdated: Date,
        activeTimer: OfflineWorkoutLegacyTimer? = nil,
        currentExerciseId: String? = nil,
        exerciseOrder: [String]? = nil,
        sourceIdentifier: String? = nil,
        migratedAt: Date? = nil,
        resolvedAt: Date? = nil
    ) {
        self.workoutId = workoutId
        self.sets = sets
        self.pendingEdits = pendingEdits
        self.lastUpdated = lastUpdated
        self.activeTimer = activeTimer
        self.currentExerciseId = currentExerciseId
        self.exerciseOrder = exerciseOrder
        self.sourceIdentifier = sourceIdentifier
        self.migratedAt = migratedAt
        self.resolvedAt = resolvedAt
    }

    private enum CodingKeys: String, CodingKey {
        case workoutId
        case sets
        case pendingEdits
        case lastUpdated
        case activeTimer
        case currentExerciseId
        case exerciseOrder
        case sourceIdentifier
        case migratedAt
        case resolvedAt
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        workoutId = try values.decode(String.self, forKey: .workoutId)
        sets = try values.decodeIfPresent([String: OfflineWorkoutLegacySetState].self, forKey: .sets) ?? [:]
        pendingEdits = try values.decodeIfPresent(
            [String: OfflineWorkoutLegacyPendingEdit].self,
            forKey: .pendingEdits
        ) ?? [:]
        lastUpdated = try values.decodeIfPresent(Date.self, forKey: .lastUpdated) ?? Date(timeIntervalSince1970: 0)
        activeTimer = try values.decodeIfPresent(OfflineWorkoutLegacyTimer.self, forKey: .activeTimer)
        currentExerciseId = try values.decodeIfPresent(String.self, forKey: .currentExerciseId)
        exerciseOrder = try values.decodeIfPresent([String].self, forKey: .exerciseOrder)
        sourceIdentifier = try values.decodeIfPresent(String.self, forKey: .sourceIdentifier)
        migratedAt = try values.decodeIfPresent(Date.self, forKey: .migratedAt)
        resolvedAt = try values.decodeIfPresent(Date.self, forKey: .resolvedAt)
    }
}

public struct OfflineWorkoutReplayPolicy: Hashable, Sendable {
    public let baseDelay: TimeInterval
    public let maxDelay: TimeInterval
    public let jitterFraction: Double
    public let maxBatchSize: Int
    public let maxAttempts: Int?

    public init(
        baseDelay: TimeInterval = 2,
        maxDelay: TimeInterval = 300,
        jitterFraction: Double = 0.2,
        maxBatchSize: Int = 50,
        maxAttempts: Int? = nil
    ) {
        self.baseDelay = max(0, baseDelay)
        self.maxDelay = max(self.baseDelay, maxDelay)
        self.jitterFraction = min(max(0, jitterFraction), 1)
        self.maxBatchSize = max(1, maxBatchSize)
        self.maxAttempts = maxAttempts.map { max(1, $0) }
    }

    public static let standard = OfflineWorkoutReplayPolicy()

    public func delay(forAttempt attempt: Int, jitterValue: Double) -> TimeInterval {
        let exponent = min(max(0, attempt - 1), 20)
        let base = min(maxDelay, baseDelay * pow(2, Double(exponent)))
        let clampedJitter = min(max(0, jitterValue), 1)
        let multiplier = 1 + jitterFraction * (clampedJitter * 2 - 1)
        return max(0, min(maxDelay, base * multiplier))
    }

    public func canRetry(attemptCount: Int) -> Bool {
        guard let maxAttempts else { return true }
        return attemptCount < maxAttempts
    }
}
