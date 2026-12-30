import Foundation

public enum OfflineWorkoutReceiptStatus: String, Codable, Hashable, Sendable {
    case accepted
    case rejected
    case conflict
}

public struct OfflineWorkoutSetMapping: Codable, Hashable, Sendable {
    public let clientSetId: String
    public let serverSetId: String
    public let exerciseId: String?

    public init(clientSetId: String, serverSetId: String, exerciseId: String? = nil) {
        self.clientSetId = clientSetId
        self.serverSetId = serverSetId
        self.exerciseId = exerciseId
    }
}

public enum OfflineWorkoutEffectKind: String, Codable, Hashable, Sendable {
    case progression
    case history
    case streaks
    case notifications
    case healthKit
    case other
}

public enum OfflineWorkoutEffectStatus: String, Codable, Hashable, Sendable {
    case pending
    case completed
    case failed
    case skipped
}

public struct OfflineWorkoutEffectReceipt: Codable, Hashable, Sendable {
    public let effectId: String
    public let kind: OfflineWorkoutEffectKind
    public let status: OfflineWorkoutEffectStatus
    public let mandatory: Bool
    public let completedAt: Date?
    public let safeErrorCategory: String?

    public init(
        effectId: String,
        kind: OfflineWorkoutEffectKind,
        status: OfflineWorkoutEffectStatus,
        mandatory: Bool = true,
        completedAt: Date? = nil,
        safeErrorCategory: String? = nil
    ) {
        self.effectId = effectId
        self.kind = kind
        self.status = status
        self.mandatory = mandatory
        self.completedAt = completedAt
        self.safeErrorCategory = safeErrorCategory
    }

    private enum CodingKeys: String, CodingKey {
        case effectId
        case kind
        case status
        case mandatory
        case completedAt
        case safeErrorCategory
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        effectId = try values.decode(String.self, forKey: .effectId)
        kind = try values.decode(OfflineWorkoutEffectKind.self, forKey: .kind)
        status = try values.decode(OfflineWorkoutEffectStatus.self, forKey: .status)
        mandatory = try values.decodeIfPresent(Bool.self, forKey: .mandatory) ?? true
        completedAt = try values.decodeIfPresent(Date.self, forKey: .completedAt)
        safeErrorCategory = try values.decodeIfPresent(String.self, forKey: .safeErrorCategory)
    }
}

public enum OfflineWorkoutConflictCode: String, Codable, Hashable, Sendable {
    case staleRevision
    case duplicateOperationMismatch
    case invalidOperation
    case unauthorizedScope
    case notWriter
    case missingPrerequisite
    case nonMonotonicSequence
    case attemptCompleted
    case remainingSetsUnconfirmed
    case cannotRemovePerformedSet
    case unknownSet
    case invalidSetState
    case duplicateSet
    case divergentAttempts
    case competingSetValues
    case completionAfterLog
    case custodyConflict
    case unexpectedCustodyTakeover
    case receiptMismatch
    case packageUnavailable
    case stalePackage
    case invalidPackage
    case schemaUnsupported
    case permanentValidation
    case other
}

public enum OfflineWorkoutConflictResolutionKind: String, Codable, Hashable, Sendable {
    case keepLocal
    case useRemote
    case merge
    case markReviewed
}

public struct OfflineWorkoutConflictResolution: Codable, Hashable, Sendable {
    public let kind: OfflineWorkoutConflictResolutionKind
    public let selectedAttemptId: String?
    public let selectedOperationIds: [String]
    public let resolvedByDeviceId: String?

    public init(
        kind: OfflineWorkoutConflictResolutionKind,
        selectedAttemptId: String? = nil,
        selectedOperationIds: [String] = [],
        resolvedByDeviceId: String? = nil
    ) {
        self.kind = kind
        self.selectedAttemptId = selectedAttemptId
        self.selectedOperationIds = selectedOperationIds
        self.resolvedByDeviceId = resolvedByDeviceId
    }
}

public struct OfflineWorkoutConflict: Codable, Hashable, Sendable {
    public let conflictId: String
    public let code: OfflineWorkoutConflictCode
    public let message: String
    public let workoutId: String?
    public let attemptId: String?
    public let operationId: String?
    public let competingAttemptId: String?
    public let competingOperationId: String?
    public let serverRevision: Int?
    public let localRevision: Int?
    public let detectedAt: Date
    public let evidenceOperationIds: [String]
    public var resolvedAt: Date?
    public var resolution: OfflineWorkoutConflictResolution?

    public init(
        conflictId: String = UUID().uuidString.lowercased(),
        code: OfflineWorkoutConflictCode,
        message: String,
        workoutId: String? = nil,
        attemptId: String? = nil,
        operationId: String? = nil,
        competingAttemptId: String? = nil,
        competingOperationId: String? = nil,
        serverRevision: Int? = nil,
        localRevision: Int? = nil,
        detectedAt: Date,
        evidenceOperationIds: [String] = [],
        resolvedAt: Date? = nil,
        resolution: OfflineWorkoutConflictResolution? = nil
    ) {
        self.conflictId = conflictId
        self.code = code
        self.message = message
        self.workoutId = workoutId
        self.attemptId = attemptId
        self.operationId = operationId
        self.competingAttemptId = competingAttemptId
        self.competingOperationId = competingOperationId
        self.serverRevision = serverRevision
        self.localRevision = localRevision
        self.detectedAt = detectedAt
        self.evidenceOperationIds = evidenceOperationIds
        self.resolvedAt = resolvedAt
        self.resolution = resolution
    }

    private enum CodingKeys: String, CodingKey {
        case conflictId
        case code
        case message
        case workoutId
        case attemptId
        case operationId
        case competingAttemptId
        case competingOperationId
        case serverRevision
        case localRevision
        case detectedAt
        case evidenceOperationIds
        case resolvedAt
        case resolution
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let code = try values.decode(OfflineWorkoutConflictCode.self, forKey: .code)
        let operationId = try values.decodeIfPresent(String.self, forKey: .operationId)
        conflictId = try values.decodeIfPresent(String.self, forKey: .conflictId)
            ?? "\(code.rawValue)-\(operationId ?? UUID().uuidString.lowercased())"
        self.code = code
        message = try values.decodeIfPresent(String.self, forKey: .message) ?? code.rawValue
        workoutId = try values.decodeIfPresent(String.self, forKey: .workoutId)
        attemptId = try values.decodeIfPresent(String.self, forKey: .attemptId)
        self.operationId = operationId
        competingAttemptId = try values.decodeIfPresent(String.self, forKey: .competingAttemptId)
        competingOperationId = try values.decodeIfPresent(String.self, forKey: .competingOperationId)
        serverRevision = try values.decodeIfPresent(Int.self, forKey: .serverRevision)
        localRevision = try values.decodeIfPresent(Int.self, forKey: .localRevision)
        detectedAt = try values.decodeIfPresent(Date.self, forKey: .detectedAt) ?? Date(timeIntervalSince1970: 0)
        evidenceOperationIds = try values.decodeIfPresent([String].self, forKey: .evidenceOperationIds) ?? []
        resolvedAt = try values.decodeIfPresent(Date.self, forKey: .resolvedAt)
        resolution = try values.decodeIfPresent(OfflineWorkoutConflictResolution.self, forKey: .resolution)
    }
}

/// Authoritative server receipt. Peer custody acknowledgements are separate and never satisfy this.
public struct OfflineWorkoutReceipt: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let receiptId: String?
    public let operationId: String
    public let workoutId: String?
    public let attemptId: String?
    public let status: OfflineWorkoutReceiptStatus
    public let serverRevision: Int?
    public let acceptedAt: Date?
    public let setMappings: [OfflineWorkoutSetMapping]
    public let conflict: OfflineWorkoutConflict?
    public let effects: [OfflineWorkoutEffectReceipt]
    public let isTerminal: Bool
    public let safeErrorCategory: String?

    public init(
        schemaVersion: Int = 1,
        receiptId: String? = nil,
        operationId: String,
        workoutId: String? = nil,
        attemptId: String? = nil,
        status: OfflineWorkoutReceiptStatus,
        serverRevision: Int? = nil,
        acceptedAt: Date? = nil,
        setMappings: [OfflineWorkoutSetMapping] = [],
        conflict: OfflineWorkoutConflict? = nil,
        effects: [OfflineWorkoutEffectReceipt] = [],
        isTerminal: Bool = false,
        safeErrorCategory: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.receiptId = receiptId
        self.operationId = operationId
        self.workoutId = workoutId
        self.attemptId = attemptId
        self.status = status
        self.serverRevision = serverRevision
        self.acceptedAt = acceptedAt
        self.setMappings = setMappings
        self.conflict = conflict
        self.effects = effects
        self.isTerminal = isTerminal
        self.safeErrorCategory = safeErrorCategory
    }

    public var stableReceiptId: String {
        receiptId ?? "\(operationId):\(serverRevision ?? 0)"
    }

    public var hasCompletedMandatoryEffects: Bool {
        effects.filter(\.mandatory).allSatisfy { $0.status == .completed }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case receiptId
        case operationId
        case workoutId
        case attemptId
        case status
        case serverRevision
        case acceptedAt
        case receivedAt
        case setMappings
        case conflict
        case effects
        case isTerminal
        case terminal
        case safeErrorCategory
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        receiptId = try values.decodeIfPresent(String.self, forKey: .receiptId)
        operationId = try values.decode(String.self, forKey: .operationId)
        workoutId = try values.decodeIfPresent(String.self, forKey: .workoutId)
        attemptId = try values.decodeIfPresent(String.self, forKey: .attemptId)
        status = try values.decode(OfflineWorkoutReceiptStatus.self, forKey: .status)
        serverRevision = try values.decodeIfPresent(Int.self, forKey: .serverRevision)
        let acceptedValue = try values.decodeIfPresent(Date.self, forKey: .acceptedAt)
        let receivedValue = try values.decodeIfPresent(Date.self, forKey: .receivedAt)
        acceptedAt = acceptedValue ?? receivedValue
        setMappings = try values.decodeIfPresent([OfflineWorkoutSetMapping].self, forKey: .setMappings) ?? []
        conflict = try values.decodeIfPresent(OfflineWorkoutConflict.self, forKey: .conflict)
        effects = try values.decodeIfPresent([OfflineWorkoutEffectReceipt].self, forKey: .effects) ?? []
        let terminalValue = try values.decodeIfPresent(Bool.self, forKey: .isTerminal)
        let legacyTerminalValue = try values.decodeIfPresent(Bool.self, forKey: .terminal)
        isTerminal = terminalValue ?? legacyTerminalValue ?? false
        safeErrorCategory = try values.decodeIfPresent(String.self, forKey: .safeErrorCategory)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(schemaVersion, forKey: .schemaVersion)
        try values.encodeIfPresent(receiptId, forKey: .receiptId)
        try values.encode(operationId, forKey: .operationId)
        try values.encodeIfPresent(workoutId, forKey: .workoutId)
        try values.encodeIfPresent(attemptId, forKey: .attemptId)
        try values.encode(status, forKey: .status)
        try values.encodeIfPresent(serverRevision, forKey: .serverRevision)
        try values.encodeIfPresent(acceptedAt, forKey: .acceptedAt)
        try values.encode(setMappings, forKey: .setMappings)
        try values.encodeIfPresent(conflict, forKey: .conflict)
        try values.encode(effects, forKey: .effects)
        try values.encode(isTerminal, forKey: .isTerminal)
        try values.encodeIfPresent(safeErrorCategory, forKey: .safeErrorCategory)
    }
}

/// Durable acknowledgement from a peer that it stored operations; not a server receipt.
public struct OfflineWorkoutPeerAcknowledgement: Codable, Hashable, Sendable {
    public let acknowledgementId: String
    public let scope: OfflineWorkoutScope
    public let workoutId: String
    public let attemptId: String
    public let writerDeviceId: String
    public let writerGeneration: Int
    public let highWaterSequence: Int
    public let acceptedAt: Date
    public let payloadDigest: String?

    public init(
        acknowledgementId: String = UUID().uuidString.lowercased(),
        scope: OfflineWorkoutScope,
        workoutId: String,
        attemptId: String,
        writerDeviceId: String,
        writerGeneration: Int,
        highWaterSequence: Int,
        acceptedAt: Date,
        payloadDigest: String? = nil
    ) {
        self.acknowledgementId = acknowledgementId
        self.scope = scope
        self.workoutId = workoutId
        self.attemptId = attemptId
        self.writerDeviceId = writerDeviceId
        self.writerGeneration = writerGeneration
        self.highWaterSequence = highWaterSequence
        self.acceptedAt = acceptedAt
        self.payloadDigest = payloadDigest
    }
}

public enum OfflineWorkoutTransportFailure: String, Codable, Hashable, Sendable {
    case network
    case timeout
    case rateLimited
    case serverUnavailable
    case authExpired
    case permanentValidation
    case conflict
    case storage
    case peerUnavailable
    case unknown

    public var isTransient: Bool {
        switch self {
        case .network, .timeout, .rateLimited, .serverUnavailable, .authExpired,
             .peerUnavailable, .storage, .unknown:
            return true
        case .permanentValidation, .conflict:
            return false
        }
    }

    public var requiresManualRetry: Bool {
        switch self {
        case .authExpired, .permanentValidation, .conflict, .storage:
            return true
        case .network, .timeout, .rateLimited, .serverUnavailable, .peerUnavailable, .unknown:
            return false
        }
    }
}

public enum OfflineWorkoutDeliveryState: String, Codable, Hashable, Sendable {
    case pendingTransport
    case peerCustodyAccepted
    case serverAccepted
    case serverAcceptedEffectsPending
    case rejected
    case conflict
    case blocked
}

public struct OfflineWorkoutDeliveryRecord: Codable, Hashable, Sendable {
    public let operationId: String
    public var state: OfflineWorkoutDeliveryState
    public var peerAcknowledgement: OfflineWorkoutPeerAcknowledgement?
    public var serverReceiptId: String?
    public var attempts: Int
    public var lastAttemptAt: Date?
    public var nextRetryAt: Date?
    public var requiresManualRetry: Bool
    public var lastFailure: OfflineWorkoutTransportFailure?

    public init(
        operationId: String,
        state: OfflineWorkoutDeliveryState = .pendingTransport,
        peerAcknowledgement: OfflineWorkoutPeerAcknowledgement? = nil,
        serverReceiptId: String? = nil,
        attempts: Int = 0,
        lastAttemptAt: Date? = nil,
        nextRetryAt: Date? = nil,
        requiresManualRetry: Bool = false,
        lastFailure: OfflineWorkoutTransportFailure? = nil
    ) {
        self.operationId = operationId
        self.state = state
        self.peerAcknowledgement = peerAcknowledgement
        self.serverReceiptId = serverReceiptId
        self.attempts = attempts
        self.lastAttemptAt = lastAttemptAt
        self.nextRetryAt = nextRetryAt
        self.requiresManualRetry = requiresManualRetry
        self.lastFailure = lastFailure
    }

    public var isServerConfirmed: Bool {
        state == .serverAccepted || state == .serverAcceptedEffectsPending
    }

    private enum CodingKeys: String, CodingKey {
        case operationId
        case state
        case peerAcknowledgement
        case serverReceiptId
        case attempts
        case lastAttemptAt
        case nextRetryAt
        case requiresManualRetry
        case lastFailure
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        operationId = try values.decode(String.self, forKey: .operationId)
        state = try values.decodeIfPresent(OfflineWorkoutDeliveryState.self, forKey: .state) ?? .pendingTransport
        peerAcknowledgement = try values.decodeIfPresent(
            OfflineWorkoutPeerAcknowledgement.self,
            forKey: .peerAcknowledgement
        )
        serverReceiptId = try values.decodeIfPresent(String.self, forKey: .serverReceiptId)
        attempts = try values.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
        lastAttemptAt = try values.decodeIfPresent(Date.self, forKey: .lastAttemptAt)
        nextRetryAt = try values.decodeIfPresent(Date.self, forKey: .nextRetryAt)
        requiresManualRetry = try values.decodeIfPresent(Bool.self, forKey: .requiresManualRetry) ?? false
        lastFailure = try values.decodeIfPresent(OfflineWorkoutTransportFailure.self, forKey: .lastFailure)
    }
}
