import Foundation

struct WatchOfflinePackageEnvelope: Codable, Hashable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let senderDeviceId: String
    let verifiedAt: Date?
    let packages: [OfflineWorkoutPackage]

    init(
        senderDeviceId: String,
        packages: [OfflineWorkoutPackage],
        verifiedAt: Date? = nil,
        schemaVersion: Int = WatchOfflinePackageEnvelope.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.senderDeviceId = senderDeviceId
        self.verifiedAt = verifiedAt
        self.packages = packages
    }
}

struct WatchOfflineOperationsEnvelope: Codable, Hashable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let scope: OfflineWorkoutScope
    let senderDeviceId: String
    let workoutId: String?
    let attemptId: String?
    let package: OfflineWorkoutPackage?
    let snapshot: OfflineWorkoutAttemptSnapshot?
    let operations: [OfflineWorkoutOperation]
    let requestsPackageSync: Bool
    let handoffId: String?
    let dismissedRestOperationId: String?

    init(
        scope: OfflineWorkoutScope,
        senderDeviceId: String,
        workoutId: String? = nil,
        attemptId: String? = nil,
        package: OfflineWorkoutPackage? = nil,
        snapshot: OfflineWorkoutAttemptSnapshot? = nil,
        operations: [OfflineWorkoutOperation] = [],
        requestsPackageSync: Bool = false,
        dismissedRestOperationId: String? = nil,
        handoffId: String? = nil,
        schemaVersion: Int = WatchOfflineOperationsEnvelope.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.scope = scope
        self.senderDeviceId = senderDeviceId
        self.workoutId = workoutId
        self.attemptId = attemptId
        self.package = package
        self.snapshot = snapshot
        self.operations = operations
        self.requestsPackageSync = requestsPackageSync
        self.dismissedRestOperationId = dismissedRestOperationId
        self.handoffId = handoffId
    }
}

struct WatchOfflineCustodyEnvelope: Codable, Hashable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let scope: OfflineWorkoutScope
    let senderDeviceId: String
    let custody: OfflineWorkoutCustody?
    let peerAcknowledgement: OfflineWorkoutPeerAcknowledgement?
    let handoffAcknowledgement: OfflineWorkoutCustodyAcknowledgement?
    let snapshot: OfflineWorkoutAttemptSnapshot?
    let conflict: OfflineWorkoutConflict?
    let rejectedOperationIds: [String]
    let errorMessage: String?

    init(
        scope: OfflineWorkoutScope,
        senderDeviceId: String,
        custody: OfflineWorkoutCustody? = nil,
        peerAcknowledgement: OfflineWorkoutPeerAcknowledgement? = nil,
        handoffAcknowledgement: OfflineWorkoutCustodyAcknowledgement? = nil,
        snapshot: OfflineWorkoutAttemptSnapshot? = nil,
        conflict: OfflineWorkoutConflict? = nil,
        rejectedOperationIds: [String] = [],
        errorMessage: String? = nil,
        schemaVersion: Int = WatchOfflineCustodyEnvelope.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.scope = scope
        self.senderDeviceId = senderDeviceId
        self.custody = custody
        self.peerAcknowledgement = peerAcknowledgement
        self.handoffAcknowledgement = handoffAcknowledgement
        self.snapshot = snapshot
        self.conflict = conflict
        self.rejectedOperationIds = rejectedOperationIds
        self.errorMessage = errorMessage
    }
}

struct WatchOfflineReceiptsEnvelope: Codable, Hashable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let scope: OfflineWorkoutScope?
    let receipts: [OfflineWorkoutReceipt]

    init(
        scope: OfflineWorkoutScope? = nil,
        receipts: [OfflineWorkoutReceipt],
        schemaVersion: Int = WatchOfflineReceiptsEnvelope.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.scope = scope
        self.receipts = receipts
    }
}

struct WatchOfflinePackageBatch: Equatable, Sendable {
    let senderDeviceId: String?
    let verifiedAt: Date?
    let packages: [OfflineWorkoutPackage]
}

struct WatchOfflineOperationBatch: Equatable, Sendable {
    let scope: OfflineWorkoutScope?
    let senderDeviceId: String?
    let workoutId: String?
    let attemptId: String?
    let package: OfflineWorkoutPackage?
    let snapshot: OfflineWorkoutAttemptSnapshot?
    let operations: [OfflineWorkoutOperation]
    let requestsPackageSync: Bool
    let handoffId: String?
}

struct WatchOfflineCustodyPayload: Equatable, Sendable {
    let scope: OfflineWorkoutScope?
    let senderDeviceId: String?
    let custody: OfflineWorkoutCustody?
    let peerAcknowledgement: OfflineWorkoutPeerAcknowledgement?
    let handoffAcknowledgement: OfflineWorkoutCustodyAcknowledgement?
    let snapshot: OfflineWorkoutAttemptSnapshot?
    let conflict: OfflineWorkoutConflict?
    let rejectedOperationIds: [String]
    let errorMessage: String?
}

struct WatchOfflineHandoffPayload: Equatable, Sendable {
    let transfer: OfflineWorkoutHandoffTransfer?
    let handoff: OfflineWorkoutHandoff?
    let acknowledgement: OfflineWorkoutCustodyAcknowledgement?
}

struct WatchOfflineReceiptsPayload: Equatable, Sendable {
    let scope: OfflineWorkoutScope?
    let receipts: [OfflineWorkoutReceipt]
}

enum WatchOfflineWireDecoder {
    static func packages(from data: Data) -> WatchOfflinePackageBatch? {
        if let envelope = decode(WatchOfflinePackageEnvelope.self, from: data) {
            return WatchOfflinePackageBatch(
                senderDeviceId: envelope.senderDeviceId,
                verifiedAt: envelope.verifiedAt,
                packages: envelope.packages
            )
        }
        if let packages = decode([OfflineWorkoutPackage].self, from: data) {
            return WatchOfflinePackageBatch(senderDeviceId: nil, verifiedAt: nil, packages: packages)
        }
        if let package = decode(OfflineWorkoutPackage.self, from: data) {
            return WatchOfflinePackageBatch(senderDeviceId: nil, verifiedAt: nil, packages: [package])
        }
        if let cached = decode(OfflineWorkoutCachedPackage.self, from: data) {
            return WatchOfflinePackageBatch(
                senderDeviceId: nil,
                verifiedAt: cached.verifiedAt,
                packages: [cached.package]
            )
        }
        if let cached = decode([OfflineWorkoutCachedPackage].self, from: data) {
            return WatchOfflinePackageBatch(
                senderDeviceId: nil,
                verifiedAt: cached.map(\.verifiedAt).max(),
                packages: cached.map(\.package)
            )
        }
        return nil
    }

    static func operations(from data: Data) -> WatchOfflineOperationBatch? {
        if let envelope = decode(WatchOfflineOperationsEnvelope.self, from: data) {
            return WatchOfflineOperationBatch(
                scope: envelope.scope,
                senderDeviceId: envelope.senderDeviceId,
                workoutId: envelope.workoutId,
                attemptId: envelope.attemptId,
                package: envelope.package,
                snapshot: envelope.snapshot,
                operations: envelope.operations,
                requestsPackageSync: envelope.requestsPackageSync,
                handoffId: envelope.handoffId
            )
        }
        if let operations = decode([OfflineWorkoutOperation].self, from: data),
           let first = operations.first {
            let senderHint = first.originDeviceId
            return WatchOfflineOperationBatch(
                scope: nil,
                senderDeviceId: senderHint,
                workoutId: first.workoutId,
                attemptId: first.attemptId,
                package: nil,
                snapshot: nil,
                operations: operations,
                requestsPackageSync: false,
                handoffId: nil
            )
        }
        if let snapshot = decode(OfflineWorkoutAttemptSnapshot.self, from: data) {
            return WatchOfflineOperationBatch(
                scope: snapshot.attempt.scope,
                senderDeviceId: snapshot.attempt.startedByDeviceId,
                workoutId: snapshot.attempt.workoutId,
                attemptId: snapshot.attempt.attemptId,
                package: nil,
                snapshot: snapshot,
                operations: snapshot.operations,
                requestsPackageSync: false,
                handoffId: nil
            )
        }
        if let batch = decode(OfflineWorkoutReplayBatch.self, from: data) {
            return WatchOfflineOperationBatch(
                scope: batch.scope,
                senderDeviceId: nil,
                workoutId: batch.workoutId,
                attemptId: batch.attemptId,
                package: nil,
                snapshot: nil,
                operations: batch.operations,
                requestsPackageSync: false,
                handoffId: nil
            )
        }
        return nil
    }

    private static func custody(from envelope: WatchOfflineCustodyEnvelope) -> WatchOfflineCustodyPayload {
        return WatchOfflineCustodyPayload(
            scope: envelope.scope,
            senderDeviceId: envelope.senderDeviceId,
            custody: envelope.custody,
            peerAcknowledgement: envelope.peerAcknowledgement,
            handoffAcknowledgement: envelope.handoffAcknowledgement,
            snapshot: envelope.snapshot,
            conflict: envelope.conflict,
            rejectedOperationIds: envelope.rejectedOperationIds,
            errorMessage: envelope.errorMessage
        )
    }

    static func custody(from data: Data) -> WatchOfflineCustodyPayload? {
        if let envelope = decode(WatchOfflineCustodyEnvelope.self, from: data) {
            return custody(from: envelope)
        }
        if let acknowledgement = decode(OfflineWorkoutPeerAcknowledgement.self, from: data) {
            return WatchOfflineCustodyPayload(
                scope: acknowledgement.scope,
                senderDeviceId: nil,
                custody: nil,
                peerAcknowledgement: acknowledgement,
                handoffAcknowledgement: nil,
                snapshot: nil,
                conflict: nil,
                rejectedOperationIds: [],
                errorMessage: nil
            )
        }
        if let acknowledgement = decode(OfflineWorkoutCustodyAcknowledgement.self, from: data) {
            return WatchOfflineCustodyPayload(
                scope: acknowledgement.scope,
                senderDeviceId: nil,
                custody: nil,
                peerAcknowledgement: nil,
                handoffAcknowledgement: acknowledgement,
                snapshot: nil,
                conflict: nil,
                rejectedOperationIds: [],
                errorMessage: nil
            )
        }
        if let custody = decode(OfflineWorkoutCustody.self, from: data) {
            return WatchOfflineCustodyPayload(
                scope: custody.scope,
                senderDeviceId: custody.ownerDeviceId,
                custody: custody,
                peerAcknowledgement: nil,
                handoffAcknowledgement: nil,
                snapshot: nil,
                conflict: nil,
                rejectedOperationIds: [],
                errorMessage: nil
            )
        }
        if let conflict = decode(OfflineWorkoutConflict.self, from: data) {
            return WatchOfflineCustodyPayload(
                scope: nil,
                senderDeviceId: nil,
                custody: nil,
                peerAcknowledgement: nil,
                handoffAcknowledgement: nil,
                snapshot: nil,
                conflict: conflict,
                rejectedOperationIds: [],
                errorMessage: conflict.message
            )
        }
        return nil
    }

    static func handoff(from data: Data) -> WatchOfflineHandoffPayload? {
        if let transfer = decode(OfflineWorkoutHandoffTransfer.self, from: data) {
            return WatchOfflineHandoffPayload(
                transfer: transfer,
                handoff: transfer.handoff,
                acknowledgement: nil
            )
        }
        if let acknowledgement = decode(OfflineWorkoutCustodyAcknowledgement.self, from: data) {
            return WatchOfflineHandoffPayload(
                transfer: nil,
                handoff: nil,
                acknowledgement: acknowledgement
            )
        }
        if let handoff = decode(OfflineWorkoutHandoff.self, from: data) {
            return WatchOfflineHandoffPayload(
                transfer: nil,
                handoff: handoff,
                acknowledgement: nil
            )
        }
        return nil
    }

    static func receipts(from data: Data) -> WatchOfflineReceiptsPayload? {
        if let envelope = decode(WatchOfflineReceiptsEnvelope.self, from: data) {
            return WatchOfflineReceiptsPayload(scope: envelope.scope, receipts: envelope.receipts)
        }
        if let receipts = decode([OfflineWorkoutReceipt].self, from: data) {
            return WatchOfflineReceiptsPayload(scope: nil, receipts: receipts)
        }
        if let receipt = decode(OfflineWorkoutReceipt.self, from: data) {
            return WatchOfflineReceiptsPayload(scope: nil, receipts: [receipt])
        }
        return nil
    }

    static func encode<T: Encodable>(_ value: T) -> Data? {
        try? OfflineWorkoutWireCoding.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
        try? OfflineWorkoutWireCoding.decode(type, from: data)
    }
}

@MainActor
protocol WatchOfflineTransport: AnyObject {
    var isPhoneReachable: Bool { get }
    func sendDurable(_ message: [String: Any]) async -> [String: Any]?
    func sendUpdate(_ message: [String: Any])
}
