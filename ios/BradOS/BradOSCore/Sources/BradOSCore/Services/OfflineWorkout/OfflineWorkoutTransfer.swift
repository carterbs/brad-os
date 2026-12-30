import Foundation

public struct OfflineWorkoutHandoffTransfer: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let handoff: OfflineWorkoutHandoff
    public let snapshot: OfflineWorkoutAttemptSnapshot
    public let package: OfflineWorkoutPackage?

    public init(
        schemaVersion: Int = 1,
        handoff: OfflineWorkoutHandoff,
        snapshot: OfflineWorkoutAttemptSnapshot,
        package: OfflineWorkoutPackage? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.handoff = handoff
        self.snapshot = snapshot
        self.package = package
    }

    public func computeSnapshotDigest() throws -> String {
        var normalizedSnapshot = snapshot
        normalizedSnapshot.handoffs = []
        let body = OfflineWorkoutHandoffDigestBody(
            handoffId: handoff.handoffId,
            scope: handoff.scope,
            workoutId: handoff.workoutId,
            attemptId: handoff.attemptId,
            fromDeviceId: handoff.fromDeviceId,
            toDeviceId: handoff.toDeviceId,
            fromGeneration: handoff.fromGeneration,
            toGeneration: handoff.toGeneration,
            highWaterSequence: handoff.highWaterSequence,
            snapshot: normalizedSnapshot,
            package: package
        )
        return try OfflineWorkoutDigest.sha256Hex(OfflineWorkoutDigest.canonicalJSONData(body))
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case handoff
        case snapshot
        case package
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        handoff = try values.decode(OfflineWorkoutHandoff.self, forKey: .handoff)
        snapshot = try values.decode(OfflineWorkoutAttemptSnapshot.self, forKey: .snapshot)
        package = try values.decodeIfPresent(OfflineWorkoutPackage.self, forKey: .package)
    }
}

public struct OfflineWorkoutCustodyAcknowledgement: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let acknowledgementId: String
    public let handoffId: String
    public let scope: OfflineWorkoutScope
    public let workoutId: String
    public let attemptId: String
    public let ownerDeviceId: String
    public let writerGeneration: Int
    public let highWaterSequence: Int
    public let acceptedAt: Date
    public let snapshotDigest: String

    public init(
        schemaVersion: Int = 1,
        acknowledgementId: String = UUID().uuidString.lowercased(),
        handoffId: String,
        scope: OfflineWorkoutScope,
        workoutId: String,
        attemptId: String,
        ownerDeviceId: String,
        writerGeneration: Int,
        highWaterSequence: Int,
        acceptedAt: Date,
        snapshotDigest: String
    ) {
        self.schemaVersion = schemaVersion
        self.acknowledgementId = acknowledgementId
        self.handoffId = handoffId
        self.scope = scope
        self.workoutId = workoutId
        self.attemptId = attemptId
        self.ownerDeviceId = ownerDeviceId
        self.writerGeneration = writerGeneration
        self.highWaterSequence = highWaterSequence
        self.acceptedAt = acceptedAt
        self.snapshotDigest = snapshotDigest
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case acknowledgementId
        case handoffId
        case scope
        case workoutId
        case attemptId
        case ownerDeviceId
        case writerGeneration
        case highWaterSequence
        case acceptedAt
        case snapshotDigest
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        acknowledgementId = try values.decode(String.self, forKey: .acknowledgementId)
        handoffId = try values.decode(String.self, forKey: .handoffId)
        scope = try values.decode(OfflineWorkoutScope.self, forKey: .scope)
        workoutId = try values.decode(String.self, forKey: .workoutId)
        attemptId = try values.decode(String.self, forKey: .attemptId)
        ownerDeviceId = try values.decode(String.self, forKey: .ownerDeviceId)
        writerGeneration = try values.decode(Int.self, forKey: .writerGeneration)
        highWaterSequence = try values.decode(Int.self, forKey: .highWaterSequence)
        acceptedAt = try values.decode(Date.self, forKey: .acceptedAt)
        snapshotDigest = try values.decode(String.self, forKey: .snapshotDigest)
    }
}

public struct OfflineWorkoutArchive: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let exportedAt: Date
    public let scope: OfflineWorkoutScope
    public let wasQuarantined: Bool
    public let packages: [OfflineWorkoutCachedPackage]
    public let attempts: [OfflineWorkoutAttemptSnapshot]
    public let legacyDrafts: [OfflineWorkoutLegacyDraft]
    public let peerCustodies: [OfflineWorkoutCustody]
    public let integrityDigest: String

    public init(
        schemaVersion: Int = 1,
        exportedAt: Date,
        scope: OfflineWorkoutScope,
        wasQuarantined: Bool,
        packages: [OfflineWorkoutCachedPackage],
        attempts: [OfflineWorkoutAttemptSnapshot],
        legacyDrafts: [OfflineWorkoutLegacyDraft],
        peerCustodies: [OfflineWorkoutCustody]
    ) throws {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.scope = scope
        self.wasQuarantined = wasQuarantined
        self.packages = packages
        self.attempts = attempts
        self.legacyDrafts = legacyDrafts
        self.peerCustodies = peerCustodies
        let content = OfflineWorkoutArchiveContent(
            schemaVersion: schemaVersion,
            exportedAt: exportedAt,
            scope: scope,
            wasQuarantined: wasQuarantined,
            packages: packages,
            attempts: attempts,
            legacyDrafts: legacyDrafts,
            peerCustodies: peerCustodies
        )
        self.integrityDigest = try OfflineWorkoutDigest.sha256Hex(
            OfflineWorkoutDigest.canonicalJSONData(content)
        )
    }

    public func validateIntegrity() throws {
        guard schemaVersion == 1 else {
            throw OfflineWorkoutStoreError.unsupportedSchemaVersion(schemaVersion)
        }
        let content = OfflineWorkoutArchiveContent(
            schemaVersion: schemaVersion,
            exportedAt: exportedAt,
            scope: scope,
            wasQuarantined: wasQuarantined,
            packages: packages,
            attempts: attempts,
            legacyDrafts: legacyDrafts,
            peerCustodies: peerCustodies
        )
        let digest = try OfflineWorkoutDigest.sha256Hex(OfflineWorkoutDigest.canonicalJSONData(content))
        guard digest == integrityDigest else {
            throw OfflineWorkoutStoreError.archiveIntegrityFailed
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case exportedAt
        case scope
        case wasQuarantined
        case packages
        case attempts
        case legacyDrafts
        case peerCustodies
        case integrityDigest
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        exportedAt = try values.decode(Date.self, forKey: .exportedAt)
        scope = try values.decode(OfflineWorkoutScope.self, forKey: .scope)
        wasQuarantined = try values.decodeIfPresent(Bool.self, forKey: .wasQuarantined) ?? false
        packages = try values.decodeIfPresent([OfflineWorkoutCachedPackage].self, forKey: .packages) ?? []
        attempts = try values.decodeIfPresent([OfflineWorkoutAttemptSnapshot].self, forKey: .attempts) ?? []
        legacyDrafts = try values.decodeIfPresent([OfflineWorkoutLegacyDraft].self, forKey: .legacyDrafts) ?? []
        peerCustodies = try values.decodeIfPresent([OfflineWorkoutCustody].self, forKey: .peerCustodies) ?? []
        integrityDigest = try values.decode(String.self, forKey: .integrityDigest)
    }
}

public struct OfflineWorkoutRestoreResult: Codable, Hashable, Sendable {
    public let scope: OfflineWorkoutScope
    public let restoredPackageCount: Int
    public let restoredAttemptCount: Int
    public let mergedOperationCount: Int
    public let conflictCount: Int

    public init(
        scope: OfflineWorkoutScope,
        restoredPackageCount: Int,
        restoredAttemptCount: Int,
        mergedOperationCount: Int,
        conflictCount: Int
    ) {
        self.scope = scope
        self.restoredPackageCount = restoredPackageCount
        self.restoredAttemptCount = restoredAttemptCount
        self.mergedOperationCount = mergedOperationCount
        self.conflictCount = conflictCount
    }
}

public struct OfflineWorkoutOperationAcceptance: Codable, Hashable, Sendable {
    public let operation: OfflineWorkoutOperation
    public let wasDuplicate: Bool
    public let snapshot: OfflineWorkoutAttemptSnapshot

    public init(
        operation: OfflineWorkoutOperation,
        wasDuplicate: Bool,
        snapshot: OfflineWorkoutAttemptSnapshot
    ) {
        self.operation = operation
        self.wasDuplicate = wasDuplicate
        self.snapshot = snapshot
    }
}

public struct OfflineWorkoutAttemptStartResult: Codable, Hashable, Sendable {
    public let snapshot: OfflineWorkoutAttemptSnapshot
    public let packageFreshness: OfflineWorkoutPackageFreshness

    public init(
        snapshot: OfflineWorkoutAttemptSnapshot,
        packageFreshness: OfflineWorkoutPackageFreshness
    ) {
        self.snapshot = snapshot
        self.packageFreshness = packageFreshness
    }
}

public struct OfflineWorkoutScopeActivationResult: Codable, Hashable, Sendable {
    public let activeScope: OfflineWorkoutScope
    public let previousScope: OfflineWorkoutScope?
    public let quarantinedPreviousScope: Bool
    public let clearedPackageCount: Int

    public init(
        activeScope: OfflineWorkoutScope,
        previousScope: OfflineWorkoutScope?,
        quarantinedPreviousScope: Bool,
        clearedPackageCount: Int
    ) {
        self.activeScope = activeScope
        self.previousScope = previousScope
        self.quarantinedPreviousScope = quarantinedPreviousScope
        self.clearedPackageCount = clearedPackageCount
    }
}

public enum OfflineWorkoutCustodyUpdateResult: Hashable, Sendable {
    case recordedRemoteCustody
    case updated
    case unchanged
    case conflict(OfflineWorkoutConflict)
}

public enum OfflineWorkoutMergeResult: Hashable, Sendable {
    case merged(operationCount: Int)
    case duplicate
    case divergent(OfflineWorkoutConflict)
    case conflict(OfflineWorkoutConflict)
}

public struct OfflineWorkoutReplayBatch: Codable, Hashable, Sendable {
    public let leaseId: String
    public let scope: OfflineWorkoutScope
    public let workoutId: String
    public let attemptId: String
    public let operations: [OfflineWorkoutOperation]
    public let issuedAt: Date
    public let expiresAt: Date

    public init(
        leaseId: String,
        scope: OfflineWorkoutScope,
        workoutId: String,
        attemptId: String,
        operations: [OfflineWorkoutOperation],
        issuedAt: Date,
        expiresAt: Date
    ) {
        self.leaseId = leaseId
        self.scope = scope
        self.workoutId = workoutId
        self.attemptId = attemptId
        self.operations = operations
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
    }
}

private struct OfflineWorkoutHandoffDigestBody: Codable {
    let handoffId: String
    let scope: OfflineWorkoutScope
    let workoutId: String
    let attemptId: String
    let fromDeviceId: String
    let toDeviceId: String
    let fromGeneration: Int
    let toGeneration: Int
    let highWaterSequence: Int
    let snapshot: OfflineWorkoutAttemptSnapshot
    let package: OfflineWorkoutPackage?
}

private struct OfflineWorkoutArchiveContent: Codable {
    let schemaVersion: Int
    let exportedAt: Date
    let scope: OfflineWorkoutScope
    let wasQuarantined: Bool
    let packages: [OfflineWorkoutCachedPackage]
    let attempts: [OfflineWorkoutAttemptSnapshot]
    let legacyDrafts: [OfflineWorkoutLegacyDraft]
    let peerCustodies: [OfflineWorkoutCustody]
}
