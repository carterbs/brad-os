import Foundation

enum OfflineWorkoutServerWireCoding {
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        return encoder
    }
}

struct ServerOfflineWorkoutScope: Codable, Equatable, Sendable {
    let installationId: String
    let environment: String
    let pairingId: String?
}

struct ServerOfflineWorkoutWarmup: Codable, Equatable, Sendable {
    let warmupNumber: Int
    let targetWeight: Double
    let targetReps: Int
}

struct ServerOfflineWorkoutSet: Codable, Equatable, Sendable {
    let setId: String
    let setNumber: Int
    let targetWeight: Double
    let targetReps: Int
    let status: String
    let actualWeight: Double?
    let actualReps: Int?

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(setId, forKey: .setId)
        try values.encode(setNumber, forKey: .setNumber)
        try values.encode(targetWeight, forKey: .targetWeight)
        try values.encode(targetReps, forKey: .targetReps)
        try values.encode(status, forKey: .status)
        if let actualWeight {
            try values.encode(actualWeight, forKey: .actualWeight)
        } else {
            try values.encodeNil(forKey: .actualWeight)
        }
        if let actualReps {
            try values.encode(actualReps, forKey: .actualReps)
        } else {
            try values.encodeNil(forKey: .actualReps)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case setId
        case setNumber
        case targetWeight
        case targetReps
        case status
        case actualWeight
        case actualReps
    }
}

struct ServerOfflineWorkoutExercise: Codable, Equatable, Sendable {
    let exerciseId: String
    let exerciseName: String
    let order: Int
    let restSeconds: Int
    let warmupSets: [ServerOfflineWorkoutWarmup]
    let sets: [ServerOfflineWorkoutSet]
}

struct ServerOfflineWorkoutPackage: Codable, Equatable, Sendable {
    let protocolVersion: Int
    let schemaVersion: Int
    let packageId: String
    let sourceRevision: String
    let generatedAt: Date
    let expiresAt: Date
    let revision: Int
    let workoutId: String
    let status: String
    let mesocycleId: String
    let planDayId: String
    let weekNumber: Int
    let durationWeeks: Int?
    let scheduledDate: String
    let timeZone: String?
    let planDayName: String
    let exercises: [ServerOfflineWorkoutExercise]

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(protocolVersion, forKey: .protocolVersion)
        try values.encode(schemaVersion, forKey: .schemaVersion)
        try values.encode(packageId, forKey: .packageId)
        try values.encode(sourceRevision, forKey: .sourceRevision)
        try values.encode(generatedAt, forKey: .generatedAt)
        try values.encode(expiresAt, forKey: .expiresAt)
        try values.encode(revision, forKey: .revision)
        try values.encode(workoutId, forKey: .workoutId)
        try values.encode(status, forKey: .status)
        try values.encode(mesocycleId, forKey: .mesocycleId)
        try values.encode(planDayId, forKey: .planDayId)
        try values.encode(weekNumber, forKey: .weekNumber)
        if let durationWeeks {
            try values.encode(durationWeeks, forKey: .durationWeeks)
        } else {
            try values.encodeNil(forKey: .durationWeeks)
        }
        try values.encode(scheduledDate, forKey: .scheduledDate)
        if let timeZone {
            try values.encode(timeZone, forKey: .timeZone)
        } else {
            try values.encodeNil(forKey: .timeZone)
        }
        try values.encode(planDayName, forKey: .planDayName)
        try values.encode(exercises, forKey: .exercises)
    }

    private enum CodingKeys: String, CodingKey {
        case protocolVersion
        case schemaVersion
        case packageId
        case sourceRevision
        case generatedAt
        case expiresAt
        case revision
        case workoutId
        case status
        case mesocycleId
        case planDayId
        case weekNumber
        case durationWeeks
        case scheduledDate
        case timeZone
        case planDayName
        case exercises
    }
}

struct ServerOfflineWorkoutPrepareRequest: Encodable, Equatable, Sendable {
    let protocolVersion: Int
    let timeZone: String
}

struct ServerOfflineWorkoutPrepareResponse: Decodable, Equatable, Sendable {
    let package: ServerOfflineWorkoutPackage

    init(package: ServerOfflineWorkoutPackage) {
        self.package = package
    }

    init(from decoder: Decoder) throws {
        if let direct = try? ServerOfflineWorkoutPackage(from: decoder) {
            package = direct
            return
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let wrapped = try values.decodeIfPresent(ServerOfflineWorkoutPackage.self, forKey: .package) {
            package = wrapped
            return
        }
        if let wrapped = try values.decodeIfPresent(ServerOfflineWorkoutPackage.self, forKey: .data) {
            package = wrapped
            return
        }
        throw OfflineWorkoutAPIError.invalidPrepareResponse
    }

    private enum CodingKeys: String, CodingKey {
        case package
        case data
    }
}

struct ServerOfflineWorkoutOperationsRequest: Encodable, Equatable, Sendable {
    let protocolVersion: Int
    let operations: [ServerOfflineWorkoutOperation]
}

struct ServerOfflineWorkoutOperation: Encodable, Equatable, Sendable {
    let protocolVersion: Int
    let operationId: String
    let workoutId: String
    let attemptId: String
    let scope: ServerOfflineWorkoutScope
    let writerId: String
    let writerGeneration: Int
    let localSequence: Int
    let expectedRevision: Int
    let causalParentIds: [String]?
    let occurredAt: Date?
    let kind: String
    let payload: ServerOfflineWorkoutOperationPayload
}

struct ServerOfflineWorkoutOperationPayload: Encodable, Equatable, Sendable {
    enum Content: Equatable, Sendable {
        case start(package: ServerOfflineWorkoutPackage, startedAt: Date, confirmedVacationRevision: Int?)
        case logSet(setId: String, actualReps: Int, actualWeight: Double, recordedAt: Date?)
        case skipSet(setId: String)
        case correctSet(setId: String, actualReps: Int, actualWeight: Double, recordedAt: Date?)
        case unlogSet(setId: String)
        case addSet(
            clientSetId: String,
            exerciseId: String,
            setNumber: Int?,
            targetReps: Int,
            targetWeight: Double
        )
        case removeSet(setId: String)
        case reorderExercises(exerciseOrder: [String])
        case complete(completedAt: Date, confirmedRemainingSets: Bool)
    }

    let content: Content

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch content {
        case .start(let package, let startedAt, let revision):
            try values.encodeIfPresent(revision, forKey: .confirmedVacationRevision)
            try values.encode(package, forKey: .package)
            try values.encode(startedAt, forKey: .startedAt)
        case .logSet(let setId, let actualReps, let actualWeight, let recordedAt):
            try values.encode(setId, forKey: .setId)
            try values.encode(actualReps, forKey: .actualReps)
            try values.encode(actualWeight, forKey: .actualWeight)
            try values.encodeIfPresent(recordedAt, forKey: .recordedAt)
        case .skipSet(let setId), .unlogSet(let setId), .removeSet(let setId):
            try values.encode(setId, forKey: .setId)
        case .correctSet(let setId, let actualReps, let actualWeight, let recordedAt):
            try values.encode(setId, forKey: .setId)
            try values.encode(actualReps, forKey: .actualReps)
            try values.encode(actualWeight, forKey: .actualWeight)
            try values.encodeIfPresent(recordedAt, forKey: .recordedAt)
        case .addSet(let clientSetId, let exerciseId, let setNumber, let targetReps, let targetWeight):
            try values.encode(clientSetId, forKey: .clientSetId)
            try values.encode(exerciseId, forKey: .exerciseId)
            try values.encodeIfPresent(setNumber, forKey: .setNumber)
            try values.encode(targetReps, forKey: .targetReps)
            try values.encode(targetWeight, forKey: .targetWeight)
        case .reorderExercises(let exerciseOrder):
            try values.encode(exerciseOrder, forKey: .exerciseOrder)
        case .complete(let completedAt, let confirmedRemainingSets):
            try values.encode(completedAt, forKey: .completedAt)
            if confirmedRemainingSets {
                try values.encode(true, forKey: .confirmedRemainingSets)
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case package
        case confirmedVacationRevision
        case startedAt
        case setId
        case actualReps
        case actualWeight
        case recordedAt
        case clientSetId
        case exerciseId
        case setNumber
        case targetReps
        case targetWeight
        case exerciseOrder
        case completedAt
        case confirmedRemainingSets
    }
}

struct ServerOfflineWorkoutOperationsResponse: Decodable, Equatable, Sendable {
    let protocolVersion: Int
    let workoutId: String
    let attemptId: String?
    let serverRevision: Int
    let results: [ServerOfflineWorkoutOperationResult]
}

struct ServerOfflineWorkoutConflictResponse: Decodable, Equatable, Sendable {
    struct ErrorBody: Decodable, Equatable, Sendable {
        let code: String
        let message: String
        let details: ServerOfflineWorkoutOperationsResponse?
    }

    let error: ErrorBody
}

struct ServerOfflineWorkoutOperationResult: Decodable, Equatable, Sendable {
    let operationId: String
    let status: String
    let receipt: ServerOfflineWorkoutReceipt?
    let error: ServerOfflineWorkoutOperationError?
}

struct ServerOfflineWorkoutOperationError: Decodable, Equatable, Sendable {
    let code: String
    let message: String
    let reason: String?
}

struct ServerOfflineWorkoutReceipt: Decodable, Equatable, Sendable {
    let protocolVersion: Int
    let operationId: String
    let workoutId: String
    let attemptId: String
    let kind: String
    let status: String
    let revision: Int
    let serverReceivedAt: Date
    let writerId: String
    let writerGeneration: Int
    let scope: ServerOfflineWorkoutScope
    let payloadHash: String
    let workoutStatus: String
    let mapping: ServerOfflineWorkoutSetMapping?
    let removedSetId: String?
    let completedAt: Date?
    let effects: [ServerOfflineWorkoutEffect]?
    let remainingPendingSetIds: [String]?
}

struct ServerOfflineWorkoutSetMapping: Decodable, Equatable, Sendable {
    let clientSetId: String
    let setId: String
    let setNumber: Int
    let exerciseId: String
}

struct ServerOfflineWorkoutEffect: Decodable, Equatable, Sendable {
    let effectId: String
    let kind: String
    let status: String
}

struct ServerOfflineWorkoutReceiptResponse: Decodable, Equatable, Sendable {
    let receipt: ServerOfflineWorkoutReceipt

    init(receipt: ServerOfflineWorkoutReceipt) {
        self.receipt = receipt
    }

    init(from decoder: Decoder) throws {
        if let direct = try? ServerOfflineWorkoutReceipt(from: decoder) {
            receipt = direct
            return
        }
        if let result = try? ServerOfflineWorkoutOperationResult(from: decoder),
           let nested = result.receipt {
            receipt = nested
            return
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let wrapped = try values.decodeIfPresent(ServerOfflineWorkoutReceipt.self, forKey: .receipt) {
            receipt = wrapped
            return
        }
        throw OfflineWorkoutAPIError.invalidReceiptResponse
    }

    private enum CodingKeys: String, CodingKey {
        case receipt
    }
}
