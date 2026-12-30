import Foundation

public enum OfflineWorkoutStorageFailure: String, Codable, Hashable, Sendable {
    case read
    case write
    case protection
    case unavailable
}

public enum OfflineWorkoutStorageError: Error, Equatable, Sendable, LocalizedError {
    case readFailed
    case writeFailed
    case protectionFailed

    public var errorDescription: String? {
        switch self {
        case .readFailed: return "Offline workout storage could not be read"
        case .writeFailed: return "Offline workout storage could not be written"
        case .protectionFailed: return "Offline workout storage protection could not be verified"
        }
    }
}

public enum OfflineWorkoutStoreError: Error, Equatable, Sendable, LocalizedError {
    case scopeUnavailable
    case invalidScope
    case scopeMismatch
    case corruptStorage
    case storageFailure(OfflineWorkoutStorageFailure)
    case unsupportedSchemaVersion(Int)
    case packageUnavailable
    case stalePackageConfirmationRequired
    case invalidPackage(String)
    case invalidOperation(String)
    case operationConflict(String)
    case nonMonotonicSequence(Int)
    case missingPrerequisite(String)
    case expectedRevisionMismatch(expected: Int, actual: Int)
    case notWriter
    case activeAttemptExists(String)
    case attemptCompleted
    case attemptNotFound(String)
    case unknownExercise(String)
    case unknownSet(String)
    case invalidSetState(String)
    case cannotRemovePerformedSet(String)
    case duplicateSet(String)
    case remainingSetsUnconfirmed
    case receiptOperationNotFound(String)
    case receiptMismatch(String)
    case custodyConflict
    case handoffNotFound(String)
    case invalidHandoff
    case handoffConflict
    case conflictNotFound(String)
    case invalidResolution
    case archiveIntegrityFailed
    case archiveScopeMismatch
    case archiveVersionUnsupported(Int)
    case packageInUse
    case legacyDraftInvalid
    case replayLeaseUnavailable
    case invalidReplayLease
    case invalidState(String)

    public var errorDescription: String? {
        switch self {
        case .scopeUnavailable: return "No offline workout scope is active"
        case .invalidScope: return "The offline workout scope is invalid"
        case .scopeMismatch: return "The offline workout belongs to another installation or environment"
        case .corruptStorage: return "Offline workout storage is unreadable and was preserved"
        case .storageFailure(let failure): return "Offline workout storage failed: \(failure.rawValue)"
        case .unsupportedSchemaVersion(let version): return "Unsupported offline workout schema version \(version)"
        case .packageUnavailable: return "No complete prepared workout package is available"
        case .stalePackageConfirmationRequired: return "The saved package is stale and requires confirmation"
        case .invalidPackage(let detail): return "Invalid prepared workout package: \(detail)"
        case .invalidOperation(let detail): return "Invalid offline workout operation: \(detail)"
        case .operationConflict(let detail): return "Operation identity conflict: \(detail)"
        case .nonMonotonicSequence(let sequence): return "Operation sequence is not monotonic: \(sequence)"
        case .missingPrerequisite(let id): return "Missing operation prerequisite: \(id)"
        case .expectedRevisionMismatch(let expected, let actual): return "Expected revision \(expected), found \(actual)"
        case .notWriter: return "This device is not the active writer for the attempt"
        case .activeAttemptExists(let id): return "An attempt already exists for this workout: \(id)"
        case .attemptCompleted: return "The attempt is completed and locked"
        case .attemptNotFound(let id): return "Attempt not found: \(id)"
        case .unknownExercise(let id): return "Unknown exercise: \(id)"
        case .unknownSet(let id): return "Unknown set: \(id)"
        case .invalidSetState(let id): return "Invalid set state: \(id)"
        case .cannotRemovePerformedSet(let id): return "Cannot remove a performed set: \(id)"
        case .duplicateSet(let id): return "Duplicate set: \(id)"
        case .remainingSetsUnconfirmed: return "Remaining sets must be confirmed before completion"
        case .receiptOperationNotFound(let id): return "Receipt references an unknown operation: \(id)"
        case .receiptMismatch(let id): return "Receipt conflicts with an earlier receipt: \(id)"
        case .custodyConflict: return "The attempt has conflicting writer custody"
        case .handoffNotFound(let id): return "Handoff not found: \(id)"
        case .invalidHandoff: return "The handoff is invalid or in the wrong stage"
        case .handoffConflict: return "The handoff conflicts with local custody"
        case .conflictNotFound(let id): return "Conflict not found: \(id)"
        case .invalidResolution: return "The conflict resolution is not valid for this conflict"
        case .archiveIntegrityFailed: return "Offline workout archive integrity verification failed"
        case .archiveScopeMismatch: return "Offline workout archive belongs to another scope"
        case .archiveVersionUnsupported(let version): return "Unsupported archive schema version \(version)"
        case .packageInUse: return "The package is backing an unconfirmed attempt"
        case .legacyDraftInvalid: return "The legacy workout draft is invalid"
        case .replayLeaseUnavailable: return "A replay is already in flight for this attempt"
        case .invalidReplayLease: return "The replay lease is invalid or expired"
        case .invalidState(let detail): return "Invalid offline workout state: \(detail)"
        }
    }
}

public protocol OfflineWorkoutStorage: Sendable {
    func load() throws -> Data?
    func save(_ data: Data) throws
    func delete() throws
}

public enum OfflineWorkoutMemoryStorageFailure: Equatable, Sendable {
    case beforePersisting
    case afterPersisting
}

/// Thread-safe in-memory storage with deterministic fault injection for tests.
public final class OfflineWorkoutMemoryStorage: OfflineWorkoutStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private var failLoad = false
    private var failNextSave: OfflineWorkoutMemoryStorageFailure?

    public init(data: Data? = nil) {
        self.data = data
    }

    public func setFailLoad(_ shouldFail: Bool) {
        lock.lock()
        failLoad = shouldFail
        lock.unlock()
    }

    public func setFailNextSave(_ failure: OfflineWorkoutMemoryStorageFailure?) {
        lock.lock()
        failNextSave = failure
        lock.unlock()
    }

    public func rawData() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return data
    }

    public func replaceData(_ replacement: Data?) {
        lock.lock()
        data = replacement
        lock.unlock()
    }

    public func load() throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if failLoad {
            throw OfflineWorkoutStorageError.readFailed
        }
        return data
    }

    public func save(_ newData: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        let failure = failNextSave
        failNextSave = nil
        if failure == .beforePersisting {
            throw OfflineWorkoutStorageError.writeFailed
        }
        data = newData
        if failure == .afterPersisting {
            throw OfflineWorkoutStorageError.writeFailed
        }
    }

    public func delete() throws {
        lock.lock()
        data = nil
        lock.unlock()
    }
}

/// App-private atomic file storage using platform file protection and backup exclusion.
public final class OfflineWorkoutFileStorage: OfflineWorkoutStorage, @unchecked Sendable {
    public let directoryURL: URL
    public let fileURL: URL
    private let fileManager: FileManager
    private let lock = NSLock()

    public init(
        directoryURL: URL? = nil,
        fileName: String = "offline-workouts.json",
        fileManager: FileManager = .default
    ) throws {
        self.fileManager = fileManager
        self.directoryURL = directoryURL ?? Self.defaultDirectory(fileManager: fileManager)
        self.fileURL = self.directoryURL.appendingPathComponent(fileName, isDirectory: false)
        do {
            try fileManager.createDirectory(
                at: self.directoryURL,
                withIntermediateDirectories: true,
                attributes: nil
            )
            try secureItem(at: self.directoryURL, requireProtection: false)
        } catch let error as OfflineWorkoutStorageError {
            throw error
        } catch {
            throw OfflineWorkoutStorageError.protectionFailed
        }
    }

    public static func defaultDirectory(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("BradOS", isDirectory: true)
            .appendingPathComponent("OfflineWorkout", isDirectory: true)
    }

    public func load() throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard fileManager.fileExists(atPath: fileURL.path) else { return nil }
        do {
            return try Data(contentsOf: fileURL)
        } catch {
            throw OfflineWorkoutStorageError.readFailed
        }
    }

    public func save(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        let tempURL = directoryURL.appendingPathComponent(
            ".\(fileURL.lastPathComponent).\(UUID().uuidString.lowercased()).tmp"
        )
        do {
            try fileManager.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: nil
            )
            try writeProtected(data, to: tempURL)
            if fileManager.fileExists(atPath: fileURL.path) {
                _ = try fileManager.replaceItemAt(fileURL, withItemAt: tempURL)
            } else {
                try fileManager.moveItem(at: tempURL, to: fileURL)
            }
            try secureItem(at: fileURL, requireProtection: true)
            syncDirectory()
        } catch let error as OfflineWorkoutStorageError {
            try? fileManager.removeItem(at: tempURL)
            throw error
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw OfflineWorkoutStorageError.writeFailed
        }
    }

    public func delete() throws {
        lock.lock()
        defer { lock.unlock() }
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        do {
            try fileManager.removeItem(at: fileURL)
        } catch {
            throw OfflineWorkoutStorageError.writeFailed
        }
    }

    private func writeProtected(_ data: Data, to url: URL) throws {
        var attributes: [FileAttributeKey: Any] = [:]
        #if os(iOS) || os(watchOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        guard fileManager.createFile(atPath: url.path, contents: nil, attributes: attributes) else {
            throw OfflineWorkoutStorageError.writeFailed
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try secureItem(at: url, requireProtection: true)
    }

    private func secureItem(at url: URL, requireProtection: Bool) throws {
        #if os(iOS) || os(watchOS)
        let expected = FileProtectionType.completeUntilFirstUserAuthentication
        if requireProtection {
            do {
                try fileManager.setAttributes([.protectionKey: expected], ofItemAtPath: url.path)
                let attributes = try fileManager.attributesOfItem(atPath: url.path)
                let protection = attributes[.protectionKey]
                let matches = (protection as? FileProtectionType) == expected
                    || (protection as? String) == expected.rawValue
                #if targetEnvironment(simulator)
                guard protection == nil || matches else {
                    throw OfflineWorkoutStorageError.protectionFailed
                }
                #else
                guard matches else {
                    throw OfflineWorkoutStorageError.protectionFailed
                }
                #endif
            } catch let error as OfflineWorkoutStorageError {
                throw error
            } catch {
                throw OfflineWorkoutStorageError.protectionFailed
            }
        } else {
            try? fileManager.setAttributes([.protectionKey: expected], ofItemAtPath: url.path)
        }
        #endif
        try excludeFromBackup(url)
    }

    private func excludeFromBackup(_ url: URL) throws {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try mutableURL.setResourceValues(values)
        } catch {
            throw OfflineWorkoutStorageError.protectionFailed
        }
    }

    private func syncDirectory() {
        guard let handle = try? FileHandle(forWritingTo: directoryURL) else { return }
        defer { try? handle.close() }
        try? handle.synchronize()
    }
}
