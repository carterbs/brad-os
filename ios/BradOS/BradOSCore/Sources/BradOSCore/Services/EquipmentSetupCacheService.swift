import CryptoKit
import Foundation

/// Installation, API environment, and optional pairing boundary for equipment cache data.
public struct EquipmentSetupCacheScope: Equatable, Sendable {
    public let identifier: String

    public init?(
        installationIdentifier: String,
        apiBaseURL: URL,
        pairingIdentifier: String? = nil
    ) {
        guard
            let installationID = UUID(uuidString: installationIdentifier),
            let components = URLComponents(url: apiBaseURL, resolvingAgainstBaseURL: false),
            let scheme = components.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = components.host?.lowercased(),
            !host.isEmpty,
            components.user == nil,
            components.password == nil,
            components.query == nil,
            components.fragment == nil
        else {
            return nil
        }

        let normalizedPairing: String?
        if let pairingIdentifier {
            let trimmed = pairingIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 128, !Self.hasControlCharacters(trimmed) else {
                return nil
            }
            normalizedPairing = trimmed
        } else {
            normalizedPairing = nil
        }

        var normalized = components
        normalized.scheme = scheme
        normalized.host = host
        normalized.percentEncodedPath = Self.normalizedPath(components.percentEncodedPath)
        guard let environment = normalized.string else { return nil }

        let installation = installationID.uuidString.lowercased()
        let pairing = normalizedPairing ?? ""
        let canonical = [
            "\(installation.count):\(installation)",
            "\(environment.count):\(environment)",
            "\(pairing.count):\(pairing)"
        ].joined(separator: "\n")
        identifier = SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func normalizedPath(_ path: String) -> String {
        guard path.count > 1 else { return path }
        return String(path.reversed().drop(while: { $0 == "/" }).reversed())
    }

    private static func hasControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}

public struct EquipmentSetupCacheRecord: Codable, Equatable, Sendable {
    public let exerciseId: String
    public let setup: EquipmentSetup?
    public let verifiedAt: Date

    public init(exerciseId: String, setup: EquipmentSetup?, verifiedAt: Date) {
        self.exerciseId = exerciseId
        self.setup = setup
        self.verifiedAt = verifiedAt
    }
}

public protocol EquipmentSetupCaching: Sendable {
    func cachedRecord(for exerciseId: String) -> EquipmentSetupCacheRecord?
    func cache(_ exercises: [Exercise], verifiedAt: Date)
    func cache(_ exercise: Exercise, verifiedAt: Date)
    func remove(exerciseId: String)
}

public struct NoopEquipmentSetupCache: EquipmentSetupCaching, Sendable {
    public init() {}

    public func cachedRecord(for _: String) -> EquipmentSetupCacheRecord? { nil }
    public func cache(_: [Exercise], verifiedAt _: Date) {}
    public func cache(_: Exercise, verifiedAt _: Date) {}
    public func remove(exerciseId _: String) {}
}

/// Protected, disposable cache of minimal equipment setup text keyed by exercise ID.
public final class EquipmentSetupCacheService: EquipmentSetupCaching, @unchecked Sendable {
    private let scope: EquipmentSetupCacheScope?
    private let fileManager: FileManager
    private let cacheDirectory: URL
    private let lock = NSRecursiveLock()
    private var loadedSnapshot: EquipmentSetupCacheEnvelope?
    private var didLoadSnapshot = false

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    public init(
        containerURL: URL? = nil,
        scope: EquipmentSetupCacheScope?,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        self.scope = scope
        let root = containerURL
            ?? fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        cacheDirectory = root.appendingPathComponent("equipment-setup-cache", isDirectory: true)
        if scope != nil {
            try? fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            _ = secureItem(at: cacheDirectory)
        }
    }

    public func cachedRecord(for exerciseId: String) -> EquipmentSetupCacheRecord? {
        lock.lock()
        defer { lock.unlock() }
        return loadSnapshotLocked()?.records[exerciseId]
    }

    public func cache(_ exercises: [Exercise], verifiedAt: Date) {
        lock.lock()
        defer { lock.unlock() }
        guard scope != nil else { return }
        let records = exercises.reduce(into: [String: EquipmentSetupCacheRecord]()) { result, exercise in
            result[exercise.id] = EquipmentSetupCacheRecord(
                exerciseId: exercise.id,
                setup: exercise.equipmentSetup,
                verifiedAt: verifiedAt
            )
        }
        writeSnapshotLocked(records: records)
    }

    public func cache(_ exercise: Exercise, verifiedAt: Date) {
        lock.lock()
        defer { lock.unlock() }
        guard scope != nil else { return }
        var records = loadSnapshotLocked()?.records ?? [:]
        records[exercise.id] = EquipmentSetupCacheRecord(
            exerciseId: exercise.id,
            setup: exercise.equipmentSetup,
            verifiedAt: verifiedAt
        )
        writeSnapshotLocked(records: records)
    }

    public func remove(exerciseId: String) {
        lock.lock()
        defer { lock.unlock() }
        guard scope != nil, var records = loadSnapshotLocked()?.records else { return }
        records.removeValue(forKey: exerciseId)
        writeSnapshotLocked(records: records)
    }

    private func loadSnapshotLocked() -> EquipmentSetupCacheEnvelope? {
        if didLoadSnapshot { return loadedSnapshot }
        didLoadSnapshot = true
        guard let scope, fileManager.fileExists(atPath: cacheFileURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: cacheFileURL)
            let envelope = try decoder.decode(EquipmentSetupCacheEnvelope.self, from: data)
            guard
                envelope.version == 1,
                envelope.scopeIdentifier == scope.identifier,
                envelope.records.allSatisfy({ $0.key == $0.value.exerciseId })
            else {
                try? fileManager.removeItem(at: cacheFileURL)
                return nil
            }
            loadedSnapshot = envelope
            return envelope
        } catch {
            try? fileManager.removeItem(at: cacheFileURL)
            return nil
        }
    }

    private func writeSnapshotLocked(records: [String: EquipmentSetupCacheRecord]) {
        guard let scope else { return }
        let envelope = EquipmentSetupCacheEnvelope(
            version: 1,
            scopeIdentifier: scope.identifier,
            records: records
        )
        do {
            try fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            _ = secureItem(at: cacheDirectory)
            let data = try encoder.encode(envelope)
            try data.write(to: cacheFileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            guard secureItem(at: cacheFileURL) else {
                try? fileManager.removeItem(at: cacheFileURL)
                return
            }
            loadedSnapshot = envelope
        } catch {
            #if DEBUG
            print("[EquipmentSetupCacheService] Cache write failed")
            #endif
        }
    }

    private var cacheFileURL: URL {
        let identifier = scope?.identifier ?? "unscoped"
        return cacheDirectory.appendingPathComponent("snapshot-\(identifier).json")
    }

    @discardableResult
    private func secureItem(at url: URL) -> Bool {
        #if os(iOS)
        do {
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
            let attributes = try fileManager.attributesOfItem(atPath: url.path)
            let protection = attributes[.protectionKey]
            let expected = FileProtectionType.completeUntilFirstUserAuthentication
            let hasExpectedProtection = (protection as? FileProtectionType) == expected
                || (protection as? String) == expected.rawValue
            #if targetEnvironment(simulator)
            guard protection == nil || hasExpectedProtection else { return false }
            #else
            guard hasExpectedProtection else { return false }
            #endif
        } catch {
            return false
        }
        #endif
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try mutableURL.setResourceValues(values)
            return try mutableURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
        } catch {
            return false
        }
    }
}

private struct EquipmentSetupCacheEnvelope: Codable {
    let version: Int
    let scopeIdentifier: String
    let records: [String: EquipmentSetupCacheRecord]
}
