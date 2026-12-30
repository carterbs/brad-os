import Foundation

public enum OfflineWorkoutOperationValidationError: Error, Equatable, Sendable, LocalizedError {
    case unsupportedSchemaVersion(Int)
    case missingField(String)
    case invalidValue(String)
    case duplicatePrerequisite(String)
    case selfPrerequisite

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let version): return "Unsupported operation schema version \(version)"
        case .missingField(let field): return "Missing operation field: \(field)"
        case .invalidValue(let field): return "Invalid operation value: \(field)"
        case .duplicatePrerequisite(let id): return "Duplicate operation prerequisite: \(id)"
        case .selfPrerequisite: return "An operation cannot depend on itself"
        }
    }
}

public enum OfflineWorkoutSetStatus: String, Codable, Hashable, Sendable {
    case pending
    case completed
    case skipped
}

public enum OfflineWorkoutOperationKind: String, Codable, Hashable, Sendable, CaseIterable {
    case start
    case logSet
    case skipSet
    case correctSet
    case unlogSet
    case undoSkipSet
    case reorderExercises
    case addSet
    case removeSet
    case complete
}

public struct OfflineWorkoutOperationPayload: Codable, Hashable, Sendable {
    public let exerciseId: String?
    public let setId: String?
    public let actualReps: Int?
    public let actualWeight: Double?
    public let status: OfflineWorkoutSetStatus?
    public let exerciseOrder: [String]?
    public let newSetId: String?
    public let newSetNumber: Int?
    public let targetReps: Int?
    public let targetWeight: Double?
    public let weightUnit: String?
    public let sourceSetId: String?
    public let confirmedRemainingSets: Bool
    public let confirmedVacationRevision: Int?
    public let startedAt: Date?
    public let completedAt: Date?

    public init(
        exerciseId: String? = nil,
        setId: String? = nil,
        actualReps: Int? = nil,
        actualWeight: Double? = nil,
        status: OfflineWorkoutSetStatus? = nil,
        exerciseOrder: [String]? = nil,
        newSetId: String? = nil,
        newSetNumber: Int? = nil,
        targetReps: Int? = nil,
        targetWeight: Double? = nil,
        weightUnit: String? = nil,
        sourceSetId: String? = nil,
        confirmedRemainingSets: Bool = false,
        confirmedVacationRevision: Int? = nil,
        startedAt: Date? = nil,
        completedAt: Date? = nil
    ) {
        self.exerciseId = exerciseId
        self.setId = setId
        self.actualReps = actualReps
        self.actualWeight = actualWeight
        self.status = status
        self.exerciseOrder = exerciseOrder
        self.newSetId = newSetId
        self.newSetNumber = newSetNumber
        self.targetReps = targetReps
        self.targetWeight = targetWeight
        self.weightUnit = weightUnit
        self.sourceSetId = sourceSetId
        self.confirmedRemainingSets = confirmedRemainingSets
        self.confirmedVacationRevision = confirmedVacationRevision
        self.startedAt = startedAt
        self.completedAt = completedAt
    }

    public func validate(for kind: OfflineWorkoutOperationKind) throws {
        switch kind {
        case .start:
            return
        case .logSet:
            try validateSetActuals(requireExercise: true)
            try validateStatus(expected: .completed)
        case .skipSet:
            try requireText(setId, field: "setId")
            try requireText(exerciseId, field: "exerciseId")
            try validateStatus(expected: .skipped)
        case .correctSet:
            try validateSetActuals(requireExercise: true)
        case .unlogSet, .undoSkipSet, .removeSet:
            try requireText(setId, field: "setId")
            try requireText(exerciseId, field: "exerciseId")
        case .reorderExercises:
            guard let order = exerciseOrder, !order.isEmpty else {
                throw OfflineWorkoutOperationValidationError.missingField("exerciseOrder")
            }
            guard order.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw OfflineWorkoutOperationValidationError.invalidValue("exerciseOrder")
            }
            guard Set(order).count == order.count else {
                throw OfflineWorkoutOperationValidationError.invalidValue("exerciseOrder")
            }
        case .addSet:
            try requireText(exerciseId, field: "exerciseId")
            try requireText(newSetId, field: "newSetId")
            guard let number = newSetNumber, number >= 1 else {
                throw OfflineWorkoutOperationValidationError.invalidValue("newSetNumber")
            }
            guard let reps = targetReps, reps >= 1 else {
                throw OfflineWorkoutOperationValidationError.invalidValue("targetReps")
            }
            guard let weight = targetWeight, weight.isFinite, weight >= 0 else {
                throw OfflineWorkoutOperationValidationError.invalidValue("targetWeight")
            }
            if let sourceSetId {
                try requireText(sourceSetId, field: "sourceSetId")
            }
        case .complete:
            return
        }
    }

    private func validateSetActuals(requireExercise: Bool) throws {
        if requireExercise {
            try requireText(exerciseId, field: "exerciseId")
        }
        try requireText(setId, field: "setId")
        guard let reps = actualReps, reps >= 0 else {
            throw OfflineWorkoutOperationValidationError.invalidValue("actualReps")
        }
        guard let weight = actualWeight, weight.isFinite, weight >= 0 else {
            throw OfflineWorkoutOperationValidationError.invalidValue("actualWeight")
        }
    }

    private func validateStatus(expected: OfflineWorkoutSetStatus) throws {
        if let status, status != expected {
            throw OfflineWorkoutOperationValidationError.invalidValue("status")
        }
    }

    private func requireText(_ value: String?, field: String) throws {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OfflineWorkoutOperationValidationError.missingField(field)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case exerciseId
        case setId
        case actualReps
        case actualWeight
        case status
        case exerciseOrder
        case newSetId
        case newSetNumber
        case targetReps
        case targetWeight
        case weightUnit
        case sourceSetId
        case confirmedRemainingSets
        case confirmedVacationRevision
        case startedAt
        case completedAt
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        exerciseId = try values.decodeIfPresent(String.self, forKey: .exerciseId)
        setId = try values.decodeIfPresent(String.self, forKey: .setId)
        actualReps = try values.decodeIfPresent(Int.self, forKey: .actualReps)
        actualWeight = try values.decodeIfPresent(Double.self, forKey: .actualWeight)
        status = try values.decodeIfPresent(OfflineWorkoutSetStatus.self, forKey: .status)
        exerciseOrder = try values.decodeIfPresent([String].self, forKey: .exerciseOrder)
        newSetId = try values.decodeIfPresent(String.self, forKey: .newSetId)
        newSetNumber = try values.decodeIfPresent(Int.self, forKey: .newSetNumber)
        targetReps = try values.decodeIfPresent(Int.self, forKey: .targetReps)
        targetWeight = try values.decodeIfPresent(Double.self, forKey: .targetWeight)
        weightUnit = try values.decodeIfPresent(String.self, forKey: .weightUnit)
        sourceSetId = try values.decodeIfPresent(String.self, forKey: .sourceSetId)
        confirmedRemainingSets = try values.decodeIfPresent(Bool.self, forKey: .confirmedRemainingSets) ?? false
        confirmedVacationRevision = try values.decodeIfPresent(Int.self, forKey: .confirmedVacationRevision)
        startedAt = try values.decodeIfPresent(Date.self, forKey: .startedAt)
        completedAt = try values.decodeIfPresent(Date.self, forKey: .completedAt)
    }
}

/// Append-only logical command carrying stable identity and causal ordering.
public struct OfflineWorkoutOperation: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let operationId: String
    public let workoutId: String
    public let attemptId: String
    public let writerDeviceId: String
    public let writerGeneration: Int
    public let localSequence: Int
    public let causalParentId: String?
    public let expectedRevision: Int?
    public let kind: OfflineWorkoutOperationKind
    public let payload: OfflineWorkoutOperationPayload
    public let clientTimestamp: Date
    public let prerequisites: [String]
    public let originDeviceId: String?

    public init(
        schemaVersion: Int = 1,
        operationId: String,
        workoutId: String,
        attemptId: String,
        writerDeviceId: String,
        writerGeneration: Int,
        localSequence: Int,
        causalParentId: String? = nil,
        expectedRevision: Int? = nil,
        kind: OfflineWorkoutOperationKind,
        payload: OfflineWorkoutOperationPayload,
        clientTimestamp: Date,
        prerequisites: [String] = [],
        originDeviceId: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.operationId = operationId
        self.workoutId = workoutId
        self.attemptId = attemptId
        self.writerDeviceId = writerDeviceId
        self.writerGeneration = writerGeneration
        self.localSequence = localSequence
        self.causalParentId = causalParentId
        self.expectedRevision = expectedRevision
        self.kind = kind
        self.payload = payload
        self.clientTimestamp = clientTimestamp
        self.prerequisites = prerequisites
        self.originDeviceId = originDeviceId
    }

    public func validate() throws {
        guard schemaVersion == 1 else {
            throw OfflineWorkoutOperationValidationError.unsupportedSchemaVersion(schemaVersion)
        }
        try requireText(operationId, field: "operationId")
        try requireText(workoutId, field: "workoutId")
        try requireText(attemptId, field: "attemptId")
        try requireText(writerDeviceId, field: "writerDeviceId")
        guard writerGeneration >= 1 else {
            throw OfflineWorkoutOperationValidationError.invalidValue("writerGeneration")
        }
        guard localSequence >= 1 else {
            throw OfflineWorkoutOperationValidationError.invalidValue("localSequence")
        }
        if let expectedRevision, expectedRevision < 0 {
            throw OfflineWorkoutOperationValidationError.invalidValue("expectedRevision")
        }
        try validateParentAndPrerequisites()
        try payload.validate(for: kind)
    }

    public func computeFingerprint() throws -> String {
        try OfflineWorkoutDigest.sha256Hex(
            OfflineWorkoutDigest.canonicalJSONData(OfflineWorkoutOperationFingerprintBody(operation: self))
        )
    }

    private func validateParentAndPrerequisites() throws {
        if let causalParentId {
            try requireText(causalParentId, field: "causalParentId")
            guard causalParentId != operationId else {
                throw OfflineWorkoutOperationValidationError.selfPrerequisite
            }
        }
        var seen = Set<String>()
        for prerequisite in prerequisites {
            try requireText(prerequisite, field: "prerequisite")
            guard prerequisite != operationId else {
                throw OfflineWorkoutOperationValidationError.selfPrerequisite
            }
            guard seen.insert(prerequisite).inserted else {
                throw OfflineWorkoutOperationValidationError.duplicatePrerequisite(prerequisite)
            }
        }
        if let originDeviceId {
            try requireText(originDeviceId, field: "originDeviceId")
        }
    }

    private func requireText(_ value: String, field: String) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OfflineWorkoutOperationValidationError.missingField(field)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case operationId
        case workoutId
        case attemptId
        case writerDeviceId
        case writerGeneration
        case localSequence
        case causalParentId
        case expectedRevision
        case kind
        case payload
        case clientTimestamp
        case prerequisites
        case originDeviceId
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        operationId = try values.decode(String.self, forKey: .operationId)
        workoutId = try values.decode(String.self, forKey: .workoutId)
        attemptId = try values.decode(String.self, forKey: .attemptId)
        writerDeviceId = try values.decode(String.self, forKey: .writerDeviceId)
        writerGeneration = try values.decode(Int.self, forKey: .writerGeneration)
        localSequence = try values.decode(Int.self, forKey: .localSequence)
        causalParentId = try values.decodeIfPresent(String.self, forKey: .causalParentId)
        expectedRevision = try values.decodeIfPresent(Int.self, forKey: .expectedRevision)
        kind = try values.decode(OfflineWorkoutOperationKind.self, forKey: .kind)
        payload = try values.decode(OfflineWorkoutOperationPayload.self, forKey: .payload)
        clientTimestamp = try values.decode(Date.self, forKey: .clientTimestamp)
        prerequisites = try values.decodeIfPresent([String].self, forKey: .prerequisites) ?? []
        originDeviceId = try values.decodeIfPresent(String.self, forKey: .originDeviceId)
    }
}

/// Input for creating a local operation; the store assigns identity and sequence.
public struct OfflineWorkoutOperationDraft: Hashable, Sendable {
    public let operationId: String
    public let kind: OfflineWorkoutOperationKind
    public let payload: OfflineWorkoutOperationPayload
    public let causalParentId: String?
    public let expectedRevision: Int?
    public let prerequisites: [String]
    public let clientTimestamp: Date?
    public let originDeviceId: String?

    public init(
        operationId: String = UUID().uuidString.lowercased(),
        kind: OfflineWorkoutOperationKind,
        payload: OfflineWorkoutOperationPayload,
        causalParentId: String? = nil,
        expectedRevision: Int? = nil,
        prerequisites: [String] = [],
        clientTimestamp: Date? = nil,
        originDeviceId: String? = nil
    ) {
        self.operationId = operationId
        self.kind = kind
        self.payload = payload
        self.causalParentId = causalParentId
        self.expectedRevision = expectedRevision
        self.prerequisites = prerequisites
        self.clientTimestamp = clientTimestamp
        self.originDeviceId = originDeviceId
    }
}

private struct OfflineWorkoutOperationFingerprintBody: Encodable {
    let schemaVersion: Int
    let operationId: String
    let workoutId: String
    let attemptId: String
    let writerDeviceId: String
    let writerGeneration: Int
    let localSequence: Int
    let causalParentId: String?
    let expectedRevision: Int?
    let kind: OfflineWorkoutOperationKind
    let payload: OfflineWorkoutOperationPayload
    let clientTimestamp: Date
    let prerequisites: [String]

    init(operation: OfflineWorkoutOperation) {
        schemaVersion = operation.schemaVersion
        operationId = operation.operationId
        workoutId = operation.workoutId
        attemptId = operation.attemptId
        writerDeviceId = operation.writerDeviceId
        writerGeneration = operation.writerGeneration
        localSequence = operation.localSequence
        causalParentId = operation.causalParentId
        expectedRevision = operation.expectedRevision
        kind = operation.kind
        payload = operation.payload
        clientTimestamp = operation.clientTimestamp
        prerequisites = operation.prerequisites
    }
}
