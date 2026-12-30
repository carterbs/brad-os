import Foundation

public struct OfflineWorkoutProjectedSet: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let exerciseId: String
    public let setNumber: Int
    public let targetReps: Int
    public let targetWeight: Double
    public let weightUnit: String?
    public let isSessionOnly: Bool
    public var serverSetId: String?
    public var actualReps: Int?
    public var actualWeight: Double?
    public var status: OfflineWorkoutSetStatus
    public var isRemoved: Bool
    public var lastOperationId: String?
    public var completedAt: Date?

    public init(
        id: String,
        exerciseId: String,
        setNumber: Int,
        targetReps: Int,
        targetWeight: Double,
        weightUnit: String? = nil,
        isSessionOnly: Bool = false,
        serverSetId: String? = nil,
        actualReps: Int? = nil,
        actualWeight: Double? = nil,
        status: OfflineWorkoutSetStatus = .pending,
        isRemoved: Bool = false,
        lastOperationId: String? = nil,
        completedAt: Date? = nil
    ) {
        self.id = id
        self.exerciseId = exerciseId
        self.setNumber = setNumber
        self.targetReps = targetReps
        self.targetWeight = targetWeight
        self.weightUnit = weightUnit
        self.isSessionOnly = isSessionOnly
        self.serverSetId = serverSetId
        self.actualReps = actualReps
        self.actualWeight = actualWeight
        self.status = status
        self.isRemoved = isRemoved
        self.lastOperationId = lastOperationId
        self.completedAt = completedAt
    }

    public var isPerformed: Bool {
        !isRemoved && status != .pending
    }

    public var isPending: Bool {
        !isRemoved && status == .pending
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case exerciseId
        case setNumber
        case targetReps
        case targetWeight
        case weightUnit
        case isSessionOnly
        case serverSetId
        case actualReps
        case actualWeight
        case status
        case isRemoved
        case lastOperationId
        case completedAt
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        exerciseId = try values.decode(String.self, forKey: .exerciseId)
        setNumber = try values.decode(Int.self, forKey: .setNumber)
        targetReps = try values.decode(Int.self, forKey: .targetReps)
        targetWeight = try values.decode(Double.self, forKey: .targetWeight)
        weightUnit = try values.decodeIfPresent(String.self, forKey: .weightUnit)
        isSessionOnly = try values.decodeIfPresent(Bool.self, forKey: .isSessionOnly) ?? false
        serverSetId = try values.decodeIfPresent(String.self, forKey: .serverSetId)
        actualReps = try values.decodeIfPresent(Int.self, forKey: .actualReps)
        actualWeight = try values.decodeIfPresent(Double.self, forKey: .actualWeight)
        status = try values.decodeIfPresent(OfflineWorkoutSetStatus.self, forKey: .status) ?? .pending
        isRemoved = try values.decodeIfPresent(Bool.self, forKey: .isRemoved) ?? false
        lastOperationId = try values.decodeIfPresent(String.self, forKey: .lastOperationId)
        completedAt = try values.decodeIfPresent(Date.self, forKey: .completedAt)
    }
}

public struct OfflineWorkoutProjectedExercise: Codable, Hashable, Sendable, Identifiable {
    public var id: String { exerciseId }
    public let exerciseId: String
    public let name: String
    public var order: Int
    public let restSeconds: Int
    public let weightIncrement: Double?
    public let weightUnit: String?
    public let warmupSets: [OfflineWorkoutWarmupSet]
    public var sets: [OfflineWorkoutProjectedSet]

    public init(
        exerciseId: String,
        name: String,
        order: Int,
        restSeconds: Int,
        weightIncrement: Double? = nil,
        weightUnit: String? = nil,
        warmupSets: [OfflineWorkoutWarmupSet] = [],
        sets: [OfflineWorkoutProjectedSet] = []
    ) {
        self.exerciseId = exerciseId
        self.name = name
        self.order = order
        self.restSeconds = restSeconds
        self.weightIncrement = weightIncrement
        self.weightUnit = weightUnit
        self.warmupSets = warmupSets
        self.sets = sets
    }

    public var activeSets: [OfflineWorkoutProjectedSet] {
        sets.filter { !$0.isRemoved }
    }

    public var completedSetCount: Int {
        activeSets.filter { $0.status == .completed }.count
    }

    public var skippedSetCount: Int {
        activeSets.filter { $0.status == .skipped }.count
    }

    public var pendingSetCount: Int {
        activeSets.filter { $0.status == .pending }.count
    }

    private enum CodingKeys: String, CodingKey {
        case exerciseId
        case name
        case order
        case restSeconds
        case weightIncrement
        case weightUnit
        case warmupSets
        case sets
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        exerciseId = try values.decode(String.self, forKey: .exerciseId)
        name = try values.decode(String.self, forKey: .name)
        order = try values.decodeIfPresent(Int.self, forKey: .order) ?? 0
        restSeconds = try values.decodeIfPresent(Int.self, forKey: .restSeconds) ?? 0
        weightIncrement = try values.decodeIfPresent(Double.self, forKey: .weightIncrement)
        weightUnit = try values.decodeIfPresent(String.self, forKey: .weightUnit)
        warmupSets = try values.decodeIfPresent([OfflineWorkoutWarmupSet].self, forKey: .warmupSets) ?? []
        sets = try values.decodeIfPresent([OfflineWorkoutProjectedSet].self, forKey: .sets) ?? []
    }
}

public struct OfflineWorkoutRestState: Codable, Hashable, Sendable {
    public let startedAt: Date
    public let deadline: Date
    public let targetSeconds: Int
    public let exerciseId: String
    public let exerciseName: String?
    public let setNumber: Int
    public let sourceOperationId: String

    public init(
        startedAt: Date,
        deadline: Date,
        targetSeconds: Int,
        exerciseId: String,
        exerciseName: String? = nil,
        setNumber: Int,
        sourceOperationId: String
    ) {
        self.startedAt = startedAt
        self.deadline = deadline
        self.targetSeconds = targetSeconds
        self.exerciseId = exerciseId
        self.exerciseName = exerciseName
        self.setNumber = setNumber
        self.sourceOperationId = sourceOperationId
    }

    public func remainingSeconds(at instant: Date) -> Int {
        max(0, Int(ceil(deadline.timeIntervalSince(instant))))
    }

    public func isExpired(at instant: Date) -> Bool {
        instant >= deadline
    }
}

public struct OfflineWorkoutAttemptProjection: Codable, Hashable, Sendable {
    public let attemptId: String
    public let workoutId: String
    public let status: OfflineWorkoutAttemptStatus
    public let exerciseOrder: [String]
    public let exercises: [OfflineWorkoutProjectedExercise]
    public let currentExerciseId: String?
    public let restState: OfflineWorkoutRestState?
    public let startedAt: Date
    public let endedAt: Date?
    public let localDurationSeconds: Double?
    public let completedSetCount: Int
    public let skippedSetCount: Int
    public let pendingSetCount: Int
    public let lastOperationSequence: Int
    public let updatedAt: Date

    public init(
        attemptId: String,
        workoutId: String,
        status: OfflineWorkoutAttemptStatus,
        exerciseOrder: [String],
        exercises: [OfflineWorkoutProjectedExercise],
        currentExerciseId: String? = nil,
        restState: OfflineWorkoutRestState? = nil,
        startedAt: Date,
        endedAt: Date? = nil,
        localDurationSeconds: Double? = nil,
        completedSetCount: Int = 0,
        skippedSetCount: Int = 0,
        pendingSetCount: Int = 0,
        lastOperationSequence: Int = 0,
        updatedAt: Date
    ) {
        self.attemptId = attemptId
        self.workoutId = workoutId
        self.status = status
        self.exerciseOrder = exerciseOrder
        self.exercises = exercises
        self.currentExerciseId = currentExerciseId
        self.restState = restState
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.localDurationSeconds = localDurationSeconds
        self.completedSetCount = completedSetCount
        self.skippedSetCount = skippedSetCount
        self.pendingSetCount = pendingSetCount
        self.lastOperationSequence = lastOperationSequence
        self.updatedAt = updatedAt
    }

    public var totalSetCount: Int {
        completedSetCount + skippedSetCount + pendingSetCount
    }

    public func exercise(withId exerciseId: String) -> OfflineWorkoutProjectedExercise? {
        exercises.first { $0.exerciseId == exerciseId }
    }

    public func set(withId setId: String) -> OfflineWorkoutProjectedSet? {
        for exercise in exercises {
            if let set = exercise.sets.first(where: { $0.id == setId }) {
                return set
            }
        }
        return nil
    }

    private enum CodingKeys: String, CodingKey {
        case attemptId
        case workoutId
        case status
        case exerciseOrder
        case exercises
        case currentExerciseId
        case restState
        case startedAt
        case endedAt
        case localDurationSeconds
        case completedSetCount
        case skippedSetCount
        case pendingSetCount
        case lastOperationSequence
        case updatedAt
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        attemptId = try values.decode(String.self, forKey: .attemptId)
        workoutId = try values.decode(String.self, forKey: .workoutId)
        status = try values.decodeIfPresent(OfflineWorkoutAttemptStatus.self, forKey: .status) ?? .active
        exerciseOrder = try values.decodeIfPresent([String].self, forKey: .exerciseOrder) ?? []
        exercises = try values.decodeIfPresent([OfflineWorkoutProjectedExercise].self, forKey: .exercises) ?? []
        currentExerciseId = try values.decodeIfPresent(String.self, forKey: .currentExerciseId)
        restState = try values.decodeIfPresent(OfflineWorkoutRestState.self, forKey: .restState)
        startedAt = try values.decode(Date.self, forKey: .startedAt)
        endedAt = try values.decodeIfPresent(Date.self, forKey: .endedAt)
        localDurationSeconds = try values.decodeIfPresent(Double.self, forKey: .localDurationSeconds)
        completedSetCount = try values.decodeIfPresent(Int.self, forKey: .completedSetCount) ?? 0
        skippedSetCount = try values.decodeIfPresent(Int.self, forKey: .skippedSetCount) ?? 0
        pendingSetCount = try values.decodeIfPresent(Int.self, forKey: .pendingSetCount) ?? 0
        lastOperationSequence = try values.decodeIfPresent(Int.self, forKey: .lastOperationSequence) ?? 0
        updatedAt = try values.decodeIfPresent(Date.self, forKey: .updatedAt) ?? startedAt
    }
}
