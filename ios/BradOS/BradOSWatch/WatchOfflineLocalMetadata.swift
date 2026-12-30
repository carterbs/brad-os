import Foundation

enum WatchHealthEffectStage: String, Codable, Equatable, Sendable {
    case startPending
    case active
    case finishPending
    case completed
    case denied
    case unavailable
    case failed
}

struct WatchHealthEffectRecord: Codable, Equatable, Sendable {
    let attemptId: String
    let workoutId: String
    var stage: WatchHealthEffectStage
    let startedAt: Date
    var endedAt: Date?
    var retryCount: Int
    var requiresManualRetry: Bool
    var lastErrorCategory: String?
    var updatedAt: Date

    init(
        attemptId: String,
        workoutId: String,
        stage: WatchHealthEffectStage,
        startedAt: Date,
        endedAt: Date? = nil,
        retryCount: Int = 0,
        requiresManualRetry: Bool = false,
        lastErrorCategory: String? = nil,
        updatedAt: Date
    ) {
        self.attemptId = attemptId
        self.workoutId = workoutId
        self.stage = stage
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.retryCount = retryCount
        self.requiresManualRetry = requiresManualRetry
        self.lastErrorCategory = lastErrorCategory
        self.updatedAt = updatedAt
    }
}

struct WatchHealthEffectDisplay: Equatable, Sendable {
    let headline: String
    let detail: String
    let isRecorded: Bool
    let isPending: Bool
    let canRetry: Bool
    let accessibilityText: String
}

enum WatchHealthEffectDisplayBuilder {
    static func make(record: WatchHealthEffectRecord?) -> WatchHealthEffectDisplay? {
        guard let record else { return nil }
        switch record.stage {
        case .completed:
            return WatchHealthEffectDisplay(
                headline: "Health saved",
                detail: "Recorded in Health",
                isRecorded: true,
                isPending: false,
                canRetry: false,
                accessibilityText: "Workout recorded in Apple Health"
            )
        case .startPending, .active:
            return WatchHealthEffectDisplay(
                headline: "Health recording pending",
                detail: "Starting Health workout",
                isRecorded: false,
                isPending: true,
                canRetry: false,
                accessibilityText: "Health recording pending"
            )
        case .finishPending:
            return WatchHealthEffectDisplay(
                headline: "Health recording pending",
                detail: "Finishing Health workout",
                isRecorded: false,
                isPending: true,
                canRetry: false,
                accessibilityText: "Health recording pending"
            )
        case .denied:
            return WatchHealthEffectDisplay(
                headline: "Health not recorded",
                detail: "Health not recorded · Permission denied",
                isRecorded: false,
                isPending: false,
                canRetry: true,
                accessibilityText: "Health not recorded. Permission denied."
            )
        case .unavailable:
            return WatchHealthEffectDisplay(
                headline: "Health not recorded",
                detail: "Health not recorded · Unavailable",
                isRecorded: false,
                isPending: false,
                canRetry: false,
                accessibilityText: "Health not recorded. Health data unavailable."
            )
        case .failed:
            return failureDisplay(record)
        }
    }

    private static func failureDisplay(_ record: WatchHealthEffectRecord) -> WatchHealthEffectDisplay {
        if record.requiresManualRetry {
            return WatchHealthEffectDisplay(
                headline: "Health recording failed",
                detail: "Health recording failed · Needs review",
                isRecorded: false,
                isPending: false,
                canRetry: true,
                accessibilityText: "Health recording failed. Needs review."
            )
        }
        return WatchHealthEffectDisplay(
            headline: "Health recording pending",
            detail: "Health recording pending · Retry",
            isRecorded: false,
            isPending: true,
            canRetry: true,
            accessibilityText: "Health recording pending. Retry available."
        )
    }
}

enum WatchEquipmentCueFormatter {
    static func normalizedCue(_ rawValue: String?) -> String? {
        guard let rawValue else { return nil }
        let collapsed = rawValue
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return collapsed
    }
}

enum WatchOfflineLocalMetadataError: Error, Equatable, LocalizedError {
    case corruptStorage
    case unsupportedSchemaVersion(Int)
    case invalidField(String)
    case writeFailed

    var errorDescription: String? {
        switch self {
        case .corruptStorage: return "Watch offline metadata is unreadable and was preserved"
        case .unsupportedSchemaVersion(let version):
            return "Unsupported Watch offline metadata version \(version)"
        case .invalidField(let field): return "Invalid Watch offline metadata field: \(field)"
        case .writeFailed: return "Watch offline metadata could not be saved"
        }
    }
}

struct WatchOfflineScopeMetadata: Codable, Equatable, Sendable {
    var healthEffects: [String: WatchHealthEffectRecord]
    var equipmentCues: [String: [String: String]]
    var standaloneRestOperationId: String?
    var dismissedRestOperationIds: [String: String]
    var peerDeviceId: String?
    var mirrorOutbox: [String: [WatchMirrorOutboxEntry]]

    init(
        healthEffects: [String: WatchHealthEffectRecord] = [:],
        equipmentCues: [String: [String: String]] = [:],
        dismissedRestOperationIds: [String: String] = [:],
        peerDeviceId: String? = nil,
        mirrorOutbox: [String: [WatchMirrorOutboxEntry]] = [:]
    ) {
        self.healthEffects = healthEffects
        self.equipmentCues = equipmentCues
        self.dismissedRestOperationIds = dismissedRestOperationIds
        self.peerDeviceId = peerDeviceId
        self.mirrorOutbox = mirrorOutbox
    }

    private enum CodingKeys: String, CodingKey {
        case healthEffects
        case equipmentCues
        case standaloneRestOperationId
        case dismissedRestOperationIds
        case peerDeviceId
        case mirrorOutbox
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        healthEffects = try values.decodeIfPresent(
            [String: WatchHealthEffectRecord].self,
            forKey: .healthEffects
        ) ?? [:]
        equipmentCues = try values.decodeIfPresent(
            [String: [String: String]].self,
            forKey: .equipmentCues
        ) ?? [:]
        standaloneRestOperationId = try values.decodeIfPresent(String.self, forKey: .standaloneRestOperationId)
        dismissedRestOperationIds = try values.decodeIfPresent(
            [String: String].self,
            forKey: .dismissedRestOperationIds
        ) ?? [:]
        peerDeviceId = try values.decodeIfPresent(String.self, forKey: .peerDeviceId)
        mirrorOutbox = try values.decodeIfPresent(
            [String: [WatchMirrorOutboxEntry]].self,
            forKey: .mirrorOutbox
        ) ?? [:]
    }
}

enum WatchMirrorOutboxState: String, Codable, Equatable, Sendable {
    case pendingTransport
    case peerAccepted
}

struct WatchMirrorOutboxEntry: Codable, Equatable, Sendable {
    let operation: OfflineWorkoutOperation
    var state: WatchMirrorOutboxState
    var acceptedAt: Date?

    init(
        operation: OfflineWorkoutOperation,
        state: WatchMirrorOutboxState = .pendingTransport,
        acceptedAt: Date? = nil
    ) {
        self.operation = operation
        self.state = state
        self.acceptedAt = acceptedAt
    }
}

struct WatchOfflineLocalMetadataDocument: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var scopes: [String: WatchOfflineScopeMetadata]

    init(
        schemaVersion: Int = WatchOfflineLocalMetadataDocument.currentSchemaVersion,
        scopes: [String: WatchOfflineScopeMetadata] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.scopes = scopes
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case scopes
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        scopes = try values.decodeIfPresent(
            [String: WatchOfflineScopeMetadata].self,
            forKey: .scopes
        ) ?? [:]
    }
}

@MainActor
final class WatchOfflineLocalMetadataStore {
    private let storage: any OfflineWorkoutStorage
    private let now: () -> Date
    private var cachedDocument: WatchOfflineLocalMetadataDocument?

    init(storage: any OfflineWorkoutStorage, now: @escaping () -> Date = Date.init) {
        self.storage = storage
        self.now = now
    }

    static func makeDefault(fileManager: FileManager = .default) -> WatchOfflineLocalMetadataStore? {
        guard let storage = try? OfflineWorkoutFileStorage(
            fileName: "watch-offline-metadata.json",
            fileManager: fileManager
        ) else { return nil }
        return WatchOfflineLocalMetadataStore(storage: storage)
    }

    func load() throws -> WatchOfflineLocalMetadataDocument {
        let document = try readDocument()
        cachedDocument = document
        return document
    }

    func healthEffect(scopeId: String, attemptId: String) throws -> WatchHealthEffectRecord? {
        let document = try currentDocument()
        return document.scopes[scopeId]?.healthEffects[attemptId]
    }

    func allHealthEffects(scopeId: String) throws -> [String: WatchHealthEffectRecord] {
        let document = try currentDocument()
        return document.scopes[scopeId]?.healthEffects ?? [:]
    }

    @discardableResult
    func saveHealthEffect(
        _ record: WatchHealthEffectRecord,
        scopeId: String
    ) throws -> WatchHealthEffectRecord {
        guard !scopeId.isEmpty else { throw WatchOfflineLocalMetadataError.invalidField("scopeId") }
        guard !record.attemptId.isEmpty else {
            throw WatchOfflineLocalMetadataError.invalidField("attemptId")
        }
        guard !record.workoutId.isEmpty else {
            throw WatchOfflineLocalMetadataError.invalidField("workoutId")
        }
        var document = try currentDocument()
        var metadata = document.scopes[scopeId] ?? WatchOfflineScopeMetadata()
        metadata.healthEffects[record.attemptId] = record
        document.scopes[scopeId] = metadata
        try persist(document)
        return record
    }

    func equipmentCues(scopeId: String, workoutId: String) throws -> [String: String] {
        let document = try currentDocument()
        return document.scopes[scopeId]?.equipmentCues[workoutId] ?? [:]
    }

    @discardableResult
    func cacheEquipmentCues(
        _ cues: [String: String],
        scopeId: String,
        workoutId: String
    ) throws -> [String: String] {
        guard !scopeId.isEmpty else { throw WatchOfflineLocalMetadataError.invalidField("scopeId") }
        guard !workoutId.isEmpty else { throw WatchOfflineLocalMetadataError.invalidField("workoutId") }
        var normalized: [String: String] = [:]
        for (key, value) in cues {
            if let cue = WatchEquipmentCueFormatter.normalizedCue(value) {
                normalized[key] = cue
            }
        }
        var document = try currentDocument()
        var metadata = document.scopes[scopeId] ?? WatchOfflineScopeMetadata()
        if normalized.isEmpty {
            metadata.equipmentCues.removeValue(forKey: workoutId)
        } else {
            metadata.equipmentCues[workoutId] = normalized
        }
        document.scopes[scopeId] = metadata
        try persist(document)
        return normalized
    }

    func standaloneRestOperationId(scopeId: String) throws -> String? {
        try currentDocument().scopes[scopeId]?.standaloneRestOperationId
    }

    func recordStandaloneRest(operationId: String, scopeId: String) throws {
        var document = try currentDocument()
        var metadata = document.scopes[scopeId] ?? WatchOfflineScopeMetadata()
        metadata.standaloneRestOperationId = operationId
        document.scopes[scopeId] = metadata
        try persist(document)
    }

    func dismissedRestOperationId(scopeId: String, attemptId: String) throws -> String? {
        let document = try currentDocument()
        return document.scopes[scopeId]?.dismissedRestOperationIds[attemptId]
    }

    func dismissRest(scopeId: String, attemptId: String, sourceOperationId: String) throws {
        guard !scopeId.isEmpty else { throw WatchOfflineLocalMetadataError.invalidField("scopeId") }
        guard !attemptId.isEmpty else { throw WatchOfflineLocalMetadataError.invalidField("attemptId") }
        guard !sourceOperationId.isEmpty else {
            throw WatchOfflineLocalMetadataError.invalidField("sourceOperationId")
        }
        var document = try currentDocument()
        var metadata = document.scopes[scopeId] ?? WatchOfflineScopeMetadata()
        metadata.dismissedRestOperationIds[attemptId] = sourceOperationId
        document.scopes[scopeId] = metadata
        try persist(document)
    }

    func peerDeviceId(scopeId: String) throws -> String? {
        let document = try currentDocument()
        return document.scopes[scopeId]?.peerDeviceId
    }

    func recordPeerDeviceId(_ deviceId: String, scopeId: String) throws {
        let normalized = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !scopeId.isEmpty else { throw WatchOfflineLocalMetadataError.invalidField("scopeId") }
        guard !normalized.isEmpty else {
            throw WatchOfflineLocalMetadataError.invalidField("peerDeviceId")
        }
        var document = try currentDocument()
        var metadata = document.scopes[scopeId] ?? WatchOfflineScopeMetadata()
        guard metadata.peerDeviceId != normalized else { return }
        metadata.peerDeviceId = normalized
        document.scopes[scopeId] = metadata
        try persist(document)
    }

    func mirrorOutbox(scopeId: String, attemptId: String) throws -> [WatchMirrorOutboxEntry] {
        let document = try currentDocument()
        return document.scopes[scopeId]?.mirrorOutbox[attemptId] ?? []
    }

    func allMirrorOutbox(scopeId: String) throws -> [String: [WatchMirrorOutboxEntry]] {
        let document = try currentDocument()
        return document.scopes[scopeId]?.mirrorOutbox ?? [:]
    }

    func enqueueMirrorOperation(
        _ operation: OfflineWorkoutOperation,
        scopeId: String
    ) throws {
        guard !scopeId.isEmpty else { throw WatchOfflineLocalMetadataError.invalidField("scopeId") }
        var document = try currentDocument()
        var metadata = document.scopes[scopeId] ?? WatchOfflineScopeMetadata()
        var entries = metadata.mirrorOutbox[operation.attemptId] ?? []
        if !entries.contains(where: { $0.operation.operationId == operation.operationId }) {
            entries.append(WatchMirrorOutboxEntry(operation: operation))
            entries.sort { lhs, rhs in
                if lhs.operation.localSequence != rhs.operation.localSequence {
                    return lhs.operation.localSequence < rhs.operation.localSequence
                }
                return lhs.operation.operationId < rhs.operation.operationId
            }
            metadata.mirrorOutbox[operation.attemptId] = entries
            document.scopes[scopeId] = metadata
            try persist(document)
        }
    }

    @discardableResult
    func markMirrorOperationAccepted(
        operationId: String,
        scopeId: String,
        attemptId: String,
        acceptedAt: Date
    ) throws -> WatchMirrorOutboxEntry? {
        var document = try currentDocument()
        guard var metadata = document.scopes[scopeId],
              var entries = metadata.mirrorOutbox[attemptId],
              let index = entries.firstIndex(where: { $0.operation.operationId == operationId }) else {
            return nil
        }
        entries[index].state = .peerAccepted
        entries[index].acceptedAt = acceptedAt
        metadata.mirrorOutbox[attemptId] = entries
        document.scopes[scopeId] = metadata
        try persist(document)
        return entries[index]
    }

    func removeMirrorOperations(operationIds: Set<String>, scopeId: String) throws {
        guard !operationIds.isEmpty else { return }
        var document = try currentDocument()
        guard var metadata = document.scopes[scopeId] else { return }
        var changed = false
        for (attemptId, entries) in metadata.mirrorOutbox {
            let remaining = entries.filter { !operationIds.contains($0.operation.operationId) }
            if remaining.count != entries.count {
                changed = true
                if remaining.isEmpty {
                    metadata.mirrorOutbox.removeValue(forKey: attemptId)
                } else {
                    metadata.mirrorOutbox[attemptId] = remaining
                }
            }
        }
        guard changed else { return }
        document.scopes[scopeId] = metadata
        try persist(document)
    }

    func removeMirrorOutbox(attemptId: String, scopeId: String) throws {
        var document = try currentDocument()
        guard var metadata = document.scopes[scopeId],
              metadata.mirrorOutbox.removeValue(forKey: attemptId) != nil else { return }
        document.scopes[scopeId] = metadata
        try persist(document)
    }

    func purgeScope(_ scopeId: String) throws {
        var document = try currentDocument()
        guard document.scopes.removeValue(forKey: scopeId) != nil else { return }
        try persist(document)
    }

    private func currentDocument() throws -> WatchOfflineLocalMetadataDocument {
        if let cachedDocument {
            return cachedDocument
        }
        return try load()
    }

    private func readDocument() throws -> WatchOfflineLocalMetadataDocument {
        guard let data = try storage.load() else {
            return WatchOfflineLocalMetadataDocument()
        }
        let decoded: WatchOfflineLocalMetadataDocument
        do {
            decoded = try OfflineWorkoutWireCoding.decode(
                WatchOfflineLocalMetadataDocument.self,
                from: data
            )
        } catch {
            throw WatchOfflineLocalMetadataError.corruptStorage
        }
        guard decoded.schemaVersion <= WatchOfflineLocalMetadataDocument.currentSchemaVersion else {
            throw WatchOfflineLocalMetadataError.unsupportedSchemaVersion(decoded.schemaVersion)
        }
        return decoded
    }

    private func persist(_ document: WatchOfflineLocalMetadataDocument) throws {
        var normalized = document
        normalized.schemaVersion = WatchOfflineLocalMetadataDocument.currentSchemaVersion
        let data: Data
        do {
            data = try OfflineWorkoutWireCoding.encode(normalized)
        } catch {
            throw WatchOfflineLocalMetadataError.writeFailed
        }
        do {
            try storage.save(data)
        } catch {
            throw WatchOfflineLocalMetadataError.writeFailed
        }
        cachedDocument = normalized
    }
}
