import Foundation

public enum OfflineWorkoutAttemptStatus: String, Codable, Hashable, Sendable {
    case active
    case completedLocally
    case completedSynced
    case needsReview
    case superseded

    public var isCompleted: Bool {
        self == .completedLocally || self == .completedSynced || self == .superseded
    }
}

public enum OfflineWorkoutCustodyState: String, Codable, Hashable, Sendable {
    case active
    case frozen
    case transferred
    case recoveryBranch
    case released
}

public struct OfflineWorkoutCustody: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let scope: OfflineWorkoutScope
    public let workoutId: String
    public let attemptId: String
    public let ownerDeviceId: String
    public let writerGeneration: Int
    public let state: OfflineWorkoutCustodyState
    public let lastAcceptedSequence: Int
    public let handoffId: String?
    public let updatedAt: Date

    public init(
        schemaVersion: Int = 1,
        scope: OfflineWorkoutScope,
        workoutId: String,
        attemptId: String,
        ownerDeviceId: String,
        writerGeneration: Int,
        state: OfflineWorkoutCustodyState = .active,
        lastAcceptedSequence: Int = 0,
        handoffId: String? = nil,
        updatedAt: Date
    ) {
        self.schemaVersion = schemaVersion
        self.scope = scope
        self.workoutId = workoutId
        self.attemptId = attemptId
        self.ownerDeviceId = ownerDeviceId
        self.writerGeneration = writerGeneration
        self.state = state
        self.lastAcceptedSequence = lastAcceptedSequence
        self.handoffId = handoffId
        self.updatedAt = updatedAt
    }

    public func isWriter(deviceId: String, generation: Int) -> Bool {
        state == .active && ownerDeviceId == deviceId && writerGeneration == generation
    }

    public func updatingLastAcceptedSequence(
        _ sequence: Int,
        updatedAt: Date? = nil
    ) -> OfflineWorkoutCustody {
        OfflineWorkoutCustody(
            schemaVersion: schemaVersion,
            scope: scope,
            workoutId: workoutId,
            attemptId: attemptId,
            ownerDeviceId: ownerDeviceId,
            writerGeneration: writerGeneration,
            state: state,
            lastAcceptedSequence: max(lastAcceptedSequence, sequence),
            handoffId: handoffId,
            updatedAt: updatedAt ?? self.updatedAt
        )
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case scope
        case workoutId
        case attemptId
        case ownerDeviceId
        case writerGeneration
        case state
        case lastAcceptedSequence
        case handoffId
        case updatedAt
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        scope = try values.decode(OfflineWorkoutScope.self, forKey: .scope)
        workoutId = try values.decode(String.self, forKey: .workoutId)
        attemptId = try values.decode(String.self, forKey: .attemptId)
        ownerDeviceId = try values.decode(String.self, forKey: .ownerDeviceId)
        writerGeneration = try values.decode(Int.self, forKey: .writerGeneration)
        state = try values.decodeIfPresent(OfflineWorkoutCustodyState.self, forKey: .state) ?? .active
        lastAcceptedSequence = try values.decodeIfPresent(Int.self, forKey: .lastAcceptedSequence) ?? 0
        handoffId = try values.decodeIfPresent(String.self, forKey: .handoffId)
        updatedAt = try values.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date(timeIntervalSince1970: 0)
    }
}

public enum OfflineWorkoutHandoffStage: String, Codable, Hashable, Sendable {
    case requested
    case sourceFrozen
    case snapshotSent
    case acknowledged
    case completed
    case conflict
    case aborted
}

public struct OfflineWorkoutHandoff: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let handoffId: String
    public let scope: OfflineWorkoutScope
    public let workoutId: String
    public let attemptId: String
    public let fromDeviceId: String
    public let toDeviceId: String
    public let fromGeneration: Int
    public let toGeneration: Int
    public var stage: OfflineWorkoutHandoffStage
    public let highWaterSequence: Int
    public var snapshotDigest: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        schemaVersion: Int = 1,
        handoffId: String = UUID().uuidString.lowercased(),
        scope: OfflineWorkoutScope,
        workoutId: String,
        attemptId: String,
        fromDeviceId: String,
        toDeviceId: String,
        fromGeneration: Int,
        toGeneration: Int,
        stage: OfflineWorkoutHandoffStage = .requested,
        highWaterSequence: Int,
        snapshotDigest: String? = nil,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.schemaVersion = schemaVersion
        self.handoffId = handoffId
        self.scope = scope
        self.workoutId = workoutId
        self.attemptId = attemptId
        self.fromDeviceId = fromDeviceId
        self.toDeviceId = toDeviceId
        self.fromGeneration = fromGeneration
        self.toGeneration = toGeneration
        self.stage = stage
        self.highWaterSequence = highWaterSequence
        self.snapshotDigest = snapshotDigest
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var isValidTransition: Bool {
        fromDeviceId != toDeviceId
            && fromGeneration >= 1
            && toGeneration == fromGeneration + 1
            && highWaterSequence >= 0
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case handoffId
        case scope
        case workoutId
        case attemptId
        case fromDeviceId
        case toDeviceId
        case fromGeneration
        case toGeneration
        case stage
        case highWaterSequence
        case snapshotDigest
        case createdAt
        case updatedAt
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        handoffId = try values.decode(String.self, forKey: .handoffId)
        scope = try values.decode(OfflineWorkoutScope.self, forKey: .scope)
        workoutId = try values.decode(String.self, forKey: .workoutId)
        attemptId = try values.decode(String.self, forKey: .attemptId)
        fromDeviceId = try values.decode(String.self, forKey: .fromDeviceId)
        toDeviceId = try values.decode(String.self, forKey: .toDeviceId)
        fromGeneration = try values.decode(Int.self, forKey: .fromGeneration)
        toGeneration = try values.decode(Int.self, forKey: .toGeneration)
        stage = try values.decodeIfPresent(OfflineWorkoutHandoffStage.self, forKey: .stage) ?? .requested
        highWaterSequence = try values.decode(Int.self, forKey: .highWaterSequence)
        snapshotDigest = try values.decodeIfPresent(String.self, forKey: .snapshotDigest)
        createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
        updatedAt = try values.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
    }
}

public struct OfflineWorkoutAttempt: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let attemptId: String
    public let workoutId: String
    public let packageId: String
    public let packageHash: String
    public let planRevision: Int
    public let scope: OfflineWorkoutScope
    public let startedByDeviceId: String
    public let startedAt: Date
    public var endedAt: Date?
    public var localDurationSeconds: Double?
    public var status: OfflineWorkoutAttemptStatus
    public var writerGeneration: Int
    public var serverRevision: Int?
    public var lastAcceptedSequence: Int
    public var currentExerciseId: String?
    public var restDismissedOperationId: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        schemaVersion: Int = 1,
        attemptId: String = UUID().uuidString.lowercased(),
        workoutId: String,
        packageId: String,
        packageHash: String,
        planRevision: Int,
        scope: OfflineWorkoutScope,
        startedByDeviceId: String,
        startedAt: Date,
        endedAt: Date? = nil,
        localDurationSeconds: Double? = nil,
        status: OfflineWorkoutAttemptStatus = .active,
        writerGeneration: Int = 1,
        serverRevision: Int? = nil,
        lastAcceptedSequence: Int = 0,
        currentExerciseId: String? = nil,
        restDismissedOperationId: String? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.attemptId = attemptId
        self.workoutId = workoutId
        self.packageId = packageId
        self.packageHash = packageHash
        self.planRevision = planRevision
        self.scope = scope
        self.startedByDeviceId = startedByDeviceId
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.localDurationSeconds = localDurationSeconds
        self.status = status
        self.writerGeneration = writerGeneration
        self.serverRevision = serverRevision
        self.lastAcceptedSequence = lastAcceptedSequence
        self.currentExerciseId = currentExerciseId
        self.restDismissedOperationId = restDismissedOperationId
        self.createdAt = createdAt ?? startedAt
        self.updatedAt = updatedAt ?? startedAt
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case attemptId
        case workoutId
        case packageId
        case packageHash
        case planRevision
        case scope
        case startedByDeviceId
        case startedAt
        case endedAt
        case localDurationSeconds
        case status
        case writerGeneration
        case serverRevision
        case lastAcceptedSequence
        case currentExerciseId
        case restDismissedOperationId
        case createdAt
        case updatedAt
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        attemptId = try values.decode(String.self, forKey: .attemptId)
        workoutId = try values.decode(String.self, forKey: .workoutId)
        packageId = try values.decode(String.self, forKey: .packageId)
        packageHash = try values.decode(String.self, forKey: .packageHash)
        planRevision = try values.decode(Int.self, forKey: .planRevision)
        scope = try values.decode(OfflineWorkoutScope.self, forKey: .scope)
        startedByDeviceId = try values.decode(String.self, forKey: .startedByDeviceId)
        startedAt = try values.decode(Date.self, forKey: .startedAt)
        endedAt = try values.decodeIfPresent(Date.self, forKey: .endedAt)
        localDurationSeconds = try values.decodeIfPresent(Double.self, forKey: .localDurationSeconds)
        status = try values.decodeIfPresent(OfflineWorkoutAttemptStatus.self, forKey: .status) ?? .active
        writerGeneration = try values.decodeIfPresent(Int.self, forKey: .writerGeneration) ?? 1
        serverRevision = try values.decodeIfPresent(Int.self, forKey: .serverRevision)
        lastAcceptedSequence = try values.decodeIfPresent(Int.self, forKey: .lastAcceptedSequence) ?? 0
        currentExerciseId = try values.decodeIfPresent(String.self, forKey: .currentExerciseId)
        restDismissedOperationId = try values.decodeIfPresent(String.self, forKey: .restDismissedOperationId)
        createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt) ?? startedAt
        updatedAt = try values.decodeIfPresent(Date.self, forKey: .updatedAt) ?? startedAt
    }
}

public struct OfflineWorkoutLocalSummary: Codable, Hashable, Sendable {
    public let attemptId: String
    public let workoutId: String
    public let startedAt: Date
    public let endedAt: Date
    public let durationSeconds: Double
    public let exerciseOrder: [String]
    public let exercises: [OfflineWorkoutProjectedExercise]
    public let completedSetCount: Int
    public let skippedSetCount: Int
    public let remainingSetCount: Int
    public let confirmedRemainingSets: Bool

    public init(
        attemptId: String,
        workoutId: String,
        startedAt: Date,
        endedAt: Date,
        durationSeconds: Double,
        exerciseOrder: [String],
        exercises: [OfflineWorkoutProjectedExercise],
        completedSetCount: Int,
        skippedSetCount: Int,
        remainingSetCount: Int,
        confirmedRemainingSets: Bool
    ) {
        self.attemptId = attemptId
        self.workoutId = workoutId
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.exerciseOrder = exerciseOrder
        self.exercises = exercises
        self.completedSetCount = completedSetCount
        self.skippedSetCount = skippedSetCount
        self.remainingSetCount = remainingSetCount
        self.confirmedRemainingSets = confirmedRemainingSets
    }

    private enum CodingKeys: String, CodingKey {
        case attemptId
        case workoutId
        case startedAt
        case endedAt
        case durationSeconds
        case exerciseOrder
        case exercises
        case completedSetCount
        case skippedSetCount
        case remainingSetCount
        case confirmedRemainingSets
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        attemptId = try values.decode(String.self, forKey: .attemptId)
        workoutId = try values.decode(String.self, forKey: .workoutId)
        startedAt = try values.decode(Date.self, forKey: .startedAt)
        endedAt = try values.decode(Date.self, forKey: .endedAt)
        durationSeconds = try values.decodeIfPresent(Double.self, forKey: .durationSeconds) ?? 0
        exerciseOrder = try values.decodeIfPresent([String].self, forKey: .exerciseOrder) ?? []
        exercises = try values.decodeIfPresent([OfflineWorkoutProjectedExercise].self, forKey: .exercises) ?? []
        completedSetCount = try values.decodeIfPresent(Int.self, forKey: .completedSetCount) ?? 0
        skippedSetCount = try values.decodeIfPresent(Int.self, forKey: .skippedSetCount) ?? 0
        remainingSetCount = try values.decodeIfPresent(Int.self, forKey: .remainingSetCount) ?? 0
        confirmedRemainingSets = try values.decodeIfPresent(Bool.self, forKey: .confirmedRemainingSets) ?? false
    }
}

public struct OfflineWorkoutAttemptSnapshot: Codable, Hashable, Sendable {
    public var attempt: OfflineWorkoutAttempt
    public var custody: OfflineWorkoutCustody
    public var operations: [OfflineWorkoutOperation]
    public var receipts: [OfflineWorkoutReceipt]
    public var deliveries: [String: OfflineWorkoutDeliveryRecord]
    public var conflicts: [OfflineWorkoutConflict]
    public var projection: OfflineWorkoutAttemptProjection
    public var localSummary: OfflineWorkoutLocalSummary?
    public var handoffs: [OfflineWorkoutHandoff]

    public init(
        attempt: OfflineWorkoutAttempt,
        custody: OfflineWorkoutCustody,
        operations: [OfflineWorkoutOperation] = [],
        receipts: [OfflineWorkoutReceipt] = [],
        deliveries: [String: OfflineWorkoutDeliveryRecord] = [:],
        conflicts: [OfflineWorkoutConflict] = [],
        projection: OfflineWorkoutAttemptProjection,
        localSummary: OfflineWorkoutLocalSummary? = nil,
        handoffs: [OfflineWorkoutHandoff] = []
    ) {
        self.attempt = attempt
        self.custody = custody
        self.operations = operations
        self.receipts = receipts
        self.deliveries = deliveries
        self.conflicts = conflicts
        self.projection = projection
        self.localSummary = localSummary
        self.handoffs = handoffs
    }

    public var unresolvedConflicts: [OfflineWorkoutConflict] {
        conflicts.filter { $0.resolvedAt == nil }
    }

    public var pendingServerOperationIds: [String] {
        operations.compactMap { operation in
            deliveries[operation.operationId]?.isServerConfirmed == true ? nil : operation.operationId
        }
    }

    public var isFullySynced: Bool {
        guard !operations.isEmpty else { return false }
        guard unresolvedConflicts.isEmpty else { return false }
        let allConfirmed = operations.allSatisfy { operation in
            deliveries[operation.operationId]?.isServerConfirmed == true
        }
        guard allConfirmed else { return false }
        let completeIds = Set(operations.filter { $0.kind == .complete }.map(\.operationId))
        return receipts.contains { receipt in
            receipt.status == .accepted
                && receipt.hasCompletedMandatoryEffects
                && receipt.isTerminal
                && completeIds.contains(receipt.operationId)
        }
    }

    public func receipt(for operationId: String) -> OfflineWorkoutReceipt? {
        receipts.last { $0.operationId == operationId }
    }

    private enum CodingKeys: String, CodingKey {
        case attempt
        case custody
        case operations
        case receipts
        case deliveries
        case conflicts
        case projection
        case localSummary
        case handoffs
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        attempt = try values.decode(OfflineWorkoutAttempt.self, forKey: .attempt)
        custody = try values.decode(OfflineWorkoutCustody.self, forKey: .custody)
        operations = try values.decodeIfPresent([OfflineWorkoutOperation].self, forKey: .operations) ?? []
        receipts = try values.decodeIfPresent([OfflineWorkoutReceipt].self, forKey: .receipts) ?? []
        deliveries = try values.decodeIfPresent([String: OfflineWorkoutDeliveryRecord].self, forKey: .deliveries) ?? [:]
        conflicts = try values.decodeIfPresent([OfflineWorkoutConflict].self, forKey: .conflicts) ?? []
        projection = try values.decode(OfflineWorkoutAttemptProjection.self, forKey: .projection)
        localSummary = try values.decodeIfPresent(OfflineWorkoutLocalSummary.self, forKey: .localSummary)
        handoffs = try values.decodeIfPresent([OfflineWorkoutHandoff].self, forKey: .handoffs) ?? []
    }
}

public enum OfflineWorkoutPackageFreshness: String, Codable, Hashable, Sendable {
    case fresh
    case stale
}

public struct OfflineWorkoutCachedPackage: Codable, Hashable, Sendable {
    public let package: OfflineWorkoutPackage
    public let verifiedAt: Date
    public let storedAt: Date
    public let contentDigest: String

    public init(package: OfflineWorkoutPackage, verifiedAt: Date, storedAt: Date) throws {
        self.package = package
        self.verifiedAt = verifiedAt
        self.storedAt = storedAt
        self.contentDigest = try package.computeContentDigest()
    }

    public func freshness(at instant: Date) -> OfflineWorkoutPackageFreshness {
        guard let expiresAt = package.expiresAt else { return .fresh }
        return instant > expiresAt ? .stale : .fresh
    }

    private enum CodingKeys: String, CodingKey {
        case package
        case verifiedAt
        case storedAt
        case contentDigest
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        package = try values.decode(OfflineWorkoutPackage.self, forKey: .package)
        verifiedAt = try values.decode(Date.self, forKey: .verifiedAt)
        storedAt = try values.decode(Date.self, forKey: .storedAt)
        if let digest = try values.decodeIfPresent(String.self, forKey: .contentDigest) {
            contentDigest = digest
        } else {
            contentDigest = try package.computeContentDigest()
        }
    }
}

public struct OfflineWorkoutHistoryOverlayEntry: Codable, Hashable, Sendable {
    public let workoutId: String
    public let attemptId: String
    public let status: OfflineWorkoutAttemptStatus
    public let isConfirmedSynced: Bool
    public let startedAt: Date
    public let endedAt: Date?
    public let localSummary: OfflineWorkoutLocalSummary?
    public let serverRevision: Int?
    public let hasUnresolvedConflict: Bool

    public init(
        workoutId: String,
        attemptId: String,
        status: OfflineWorkoutAttemptStatus,
        isConfirmedSynced: Bool,
        startedAt: Date,
        endedAt: Date?,
        localSummary: OfflineWorkoutLocalSummary?,
        serverRevision: Int?,
        hasUnresolvedConflict: Bool
    ) {
        self.workoutId = workoutId
        self.attemptId = attemptId
        self.status = status
        self.isConfirmedSynced = isConfirmedSynced
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.localSummary = localSummary
        self.serverRevision = serverRevision
        self.hasUnresolvedConflict = hasUnresolvedConflict
    }
}
