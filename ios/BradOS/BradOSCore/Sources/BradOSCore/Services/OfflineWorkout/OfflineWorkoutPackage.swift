import Foundation

public enum OfflineWorkoutPackageValidationError: Error, Equatable, Sendable, LocalizedError {
    case unsupportedSchemaVersion(Int)
    case missingField(String)
    case invalidLocalDate
    case invalidTimeZone
    case noExercises
    case invalidExerciseName
    case duplicateExerciseId(String)
    case invalidExerciseOrder
    case duplicateSetId(String)
    case setExerciseMismatch(String)
    case invalidSetNumber(String)
    case invalidTarget(String)
    case invalidRest(String)
    case invalidWarmup(String)
    case invalidExpiry
    case invalidPackageHash

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let version): return "Unsupported package schema version \(version)"
        case .missingField(let field): return "Missing package field: \(field)"
        case .invalidLocalDate: return "Package scheduled date is invalid"
        case .invalidTimeZone: return "Package time zone is invalid"
        case .noExercises: return "Package has no exercises"
        case .invalidExerciseName: return "Package exercise name is invalid"
        case .duplicateExerciseId(let id): return "Duplicate package exercise ID: \(id)"
        case .invalidExerciseOrder: return "Package exercise order is invalid"
        case .duplicateSetId(let id): return "Duplicate package set ID: \(id)"
        case .setExerciseMismatch(let id): return "Package set belongs to another exercise: \(id)"
        case .invalidSetNumber(let id): return "Package set number is invalid: \(id)"
        case .invalidTarget(let id): return "Package target is invalid: \(id)"
        case .invalidRest(let id): return "Package rest is invalid: \(id)"
        case .invalidWarmup(let id): return "Package warmup is invalid: \(id)"
        case .invalidExpiry: return "Package expiry precedes generation time"
        case .invalidPackageHash: return "Package hash is invalid"
        }
    }
}

/// Optional frozen progression inputs supplied with a prepared package.
public struct OfflineWorkoutProgressionInputs: Codable, Hashable, Sendable {
    public let previousWeight: Double?
    public let previousReps: Int?
    public let weightIncrement: Double?
    public let baselineWeight: Double?
    public let baselineReps: Int?
    public let weightUnit: String?

    public init(
        previousWeight: Double? = nil,
        previousReps: Int? = nil,
        weightIncrement: Double? = nil,
        baselineWeight: Double? = nil,
        baselineReps: Int? = nil,
        weightUnit: String? = nil
    ) {
        self.previousWeight = previousWeight
        self.previousReps = previousReps
        self.weightIncrement = weightIncrement
        self.baselineWeight = baselineWeight
        self.baselineReps = baselineReps
        self.weightUnit = weightUnit
    }
}

public struct OfflineWorkoutWarmupSet: Codable, Hashable, Sendable {
    public let warmupNumber: Int
    public let targetReps: Int
    public let targetWeight: Double

    public init(warmupNumber: Int, targetReps: Int, targetWeight: Double) {
        self.warmupNumber = warmupNumber
        self.targetReps = targetReps
        self.targetWeight = targetWeight
    }
}

public struct OfflineWorkoutPackageSet: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let exerciseId: String
    public let setNumber: Int
    public let targetReps: Int
    public let targetWeight: Double
    public let weightUnit: String?

    public init(
        id: String,
        exerciseId: String,
        setNumber: Int,
        targetReps: Int,
        targetWeight: Double,
        weightUnit: String? = nil
    ) {
        self.id = id
        self.exerciseId = exerciseId
        self.setNumber = setNumber
        self.targetReps = targetReps
        self.targetWeight = targetWeight
        self.weightUnit = weightUnit
    }
}

public struct OfflineWorkoutPackageExercise: Codable, Hashable, Sendable, Identifiable {
    public var id: String { exerciseId }
    public let exerciseId: String
    public let name: String
    public let order: Int
    public let restSeconds: Int
    public let weightIncrement: Double?
    public let weightUnit: String?
    public let warmupSets: [OfflineWorkoutWarmupSet]
    public let sets: [OfflineWorkoutPackageSet]

    public init(
        exerciseId: String,
        name: String,
        order: Int,
        restSeconds: Int,
        weightIncrement: Double? = nil,
        weightUnit: String? = nil,
        warmupSets: [OfflineWorkoutWarmupSet] = [],
        sets: [OfflineWorkoutPackageSet] = []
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
}

/// Immutable server-prepared workout package consumed by an offline attempt.
public struct OfflineWorkoutPackage: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let packageId: String
    public let workoutId: String
    public let mesocycleId: String
    public let planDayId: String
    public let planRevision: Int
    public let weekNumber: Int
    public let scheduledLocalDate: String
    public let scheduledTimeZone: String
    public let generatedAt: Date
    public let expiresAt: Date?
    public let sourceScope: OfflineWorkoutScope
    public let exercises: [OfflineWorkoutPackageExercise]
    public let progressionInputs: OfflineWorkoutProgressionInputs?
    public let packageHash: String?

    public init(
        schemaVersion: Int = 1,
        packageId: String,
        workoutId: String,
        mesocycleId: String,
        planDayId: String,
        planRevision: Int,
        weekNumber: Int,
        scheduledLocalDate: String,
        scheduledTimeZone: String,
        generatedAt: Date,
        expiresAt: Date? = nil,
        sourceScope: OfflineWorkoutScope,
        exercises: [OfflineWorkoutPackageExercise],
        progressionInputs: OfflineWorkoutProgressionInputs? = nil,
        packageHash: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.packageId = packageId
        self.workoutId = workoutId
        self.mesocycleId = mesocycleId
        self.planDayId = planDayId
        self.planRevision = planRevision
        self.weekNumber = weekNumber
        self.scheduledLocalDate = scheduledLocalDate
        self.scheduledTimeZone = scheduledTimeZone
        self.generatedAt = generatedAt
        self.expiresAt = expiresAt
        self.sourceScope = sourceScope
        self.exercises = exercises
        self.progressionInputs = progressionInputs
        self.packageHash = packageHash
    }

    public func computeContentDigest() throws -> String {
        try OfflineWorkoutDigest.sha256Hex(OfflineWorkoutDigest.canonicalJSONData(self))
    }

    public func validate() throws {
        guard schemaVersion == 1 else {
            throw OfflineWorkoutPackageValidationError.unsupportedSchemaVersion(schemaVersion)
        }
        try validateMetadata()
        try validateExercises()
        try validateGlobalSetIDs()
    }

    private func validateMetadata() throws {
        try requireText(packageId, field: "packageId")
        try requireText(workoutId, field: "workoutId")
        try requireText(mesocycleId, field: "mesocycleId")
        try requireText(planDayId, field: "planDayId")
        guard planRevision >= 0 else { throw OfflineWorkoutPackageValidationError.missingField("planRevision") }
        guard weekNumber >= 1 else { throw OfflineWorkoutPackageValidationError.missingField("weekNumber") }
        guard Self.isValidLocalDate(scheduledLocalDate) else {
            throw OfflineWorkoutPackageValidationError.invalidLocalDate
        }
        guard TimeZone(identifier: scheduledTimeZone) != nil else {
            throw OfflineWorkoutPackageValidationError.invalidTimeZone
        }
        if let expiresAt, expiresAt < generatedAt {
            throw OfflineWorkoutPackageValidationError.invalidExpiry
        }
        if let packageHash, packageHash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw OfflineWorkoutPackageValidationError.invalidPackageHash
        }
    }

    private func validateExercises() throws {
        guard !exercises.isEmpty else { throw OfflineWorkoutPackageValidationError.noExercises }
        var exerciseIds = Set<String>()
        var orders = Set<Int>()
        for exercise in exercises {
            guard exerciseIds.insert(exercise.exerciseId).inserted else {
                throw OfflineWorkoutPackageValidationError.duplicateExerciseId(exercise.exerciseId)
            }
            guard orders.insert(exercise.order).inserted, exercise.order >= 0 else {
                throw OfflineWorkoutPackageValidationError.invalidExerciseOrder
            }
            try validateExercise(exercise)
        }
    }

    private func validateExercise(_ exercise: OfflineWorkoutPackageExercise) throws {
        let trimmedName = exercise.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, trimmedName.count <= 200 else {
            throw OfflineWorkoutPackageValidationError.invalidExerciseName
        }
        guard exercise.restSeconds >= 0 else {
            throw OfflineWorkoutPackageValidationError.invalidRest(exercise.exerciseId)
        }
        guard !exercise.sets.isEmpty else {
            throw OfflineWorkoutPackageValidationError.invalidTarget(exercise.exerciseId)
        }
        if let increment = exercise.weightIncrement, !increment.isFinite || increment < 0 {
            throw OfflineWorkoutPackageValidationError.invalidTarget(exercise.exerciseId)
        }
        try validateWarmups(exercise.warmupSets, exerciseId: exercise.exerciseId)
        var setNumbers = Set<Int>()
        for set in exercise.sets {
            guard set.exerciseId == exercise.exerciseId else {
                throw OfflineWorkoutPackageValidationError.setExerciseMismatch(set.id)
            }
            guard set.setNumber >= 1, setNumbers.insert(set.setNumber).inserted else {
                throw OfflineWorkoutPackageValidationError.invalidSetNumber(set.id)
            }
            guard set.targetReps >= 1, set.targetWeight.isFinite, set.targetWeight >= 0 else {
                throw OfflineWorkoutPackageValidationError.invalidTarget(set.id)
            }
        }
    }

    private func validateWarmups(_ warmups: [OfflineWorkoutWarmupSet], exerciseId: String) throws {
        var numbers = Set<Int>()
        for warmup in warmups {
            guard
                warmup.warmupNumber >= 1,
                numbers.insert(warmup.warmupNumber).inserted,
                warmup.targetReps >= 1,
                warmup.targetWeight.isFinite,
                warmup.targetWeight >= 0
            else {
                throw OfflineWorkoutPackageValidationError.invalidWarmup(exerciseId)
            }
        }
    }

    private func validateGlobalSetIDs() throws {
        var setIds = Set<String>()
        for exercise in exercises {
            for set in exercise.sets {
                guard !set.id.isEmpty else {
                    throw OfflineWorkoutPackageValidationError.missingField("setId")
                }
                guard setIds.insert(set.id).inserted else {
                    throw OfflineWorkoutPackageValidationError.duplicateSetId(set.id)
                }
            }
        }
    }

    private func requireText(_ value: String, field: String) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OfflineWorkoutPackageValidationError.missingField(field)
        }
    }

    private static func isValidLocalDate(_ value: String) -> Bool {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard
            parts.count == 3,
            parts[0].count == 4,
            parts[1].count == 2,
            parts[2].count == 2,
            let year = Int(parts[0]),
            let month = Int(parts[1]),
            let day = Int(parts[2]),
            (1...9999).contains(year),
            let utc = TimeZone(secondsFromGMT: 0)
        else {
            return false
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        guard let date = calendar.date(from: components) else { return false }
        return calendar.component(.year, from: date) == year
            && calendar.component(.month, from: date) == month
            && calendar.component(.day, from: date) == day
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case packageId
        case workoutId
        case mesocycleId
        case planDayId
        case planRevision
        case weekNumber
        case scheduledLocalDate
        case scheduledTimeZone
        case generatedAt
        case expiresAt
        case sourceScope
        case exercises
        case progressionInputs
        case packageHash
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        packageId = try values.decode(String.self, forKey: .packageId)
        workoutId = try values.decode(String.self, forKey: .workoutId)
        mesocycleId = try values.decode(String.self, forKey: .mesocycleId)
        planDayId = try values.decode(String.self, forKey: .planDayId)
        planRevision = try values.decode(Int.self, forKey: .planRevision)
        weekNumber = try values.decode(Int.self, forKey: .weekNumber)
        scheduledLocalDate = try values.decode(String.self, forKey: .scheduledLocalDate)
        scheduledTimeZone = try values.decode(String.self, forKey: .scheduledTimeZone)
        generatedAt = try values.decode(Date.self, forKey: .generatedAt)
        expiresAt = try values.decodeIfPresent(Date.self, forKey: .expiresAt)
        sourceScope = try values.decode(OfflineWorkoutScope.self, forKey: .sourceScope)
        exercises = try values.decodeIfPresent([OfflineWorkoutPackageExercise].self, forKey: .exercises) ?? []
        progressionInputs = try values.decodeIfPresent(OfflineWorkoutProgressionInputs.self, forKey: .progressionInputs)
        packageHash = try values.decodeIfPresent(String.self, forKey: .packageHash)
    }
}
