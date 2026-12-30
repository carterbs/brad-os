import Foundation
import BradOSCore

/// Durable pairing boundary for phone offline workout journals.
final class OfflineWorkoutPairingEpochStore: @unchecked Sendable {
    static let shared = OfflineWorkoutPairingEpochStore()

    private let directoryURL: URL?
    private let fileManager: FileManager
    private let lock = NSLock()
    private var cachedEpoch: String?

    init(containerURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        if let containerURL {
            directoryURL = containerURL
        } else {
            directoryURL = fileManager.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first?.appendingPathComponent("offline-workout", isDirectory: true)
        }
    }

    func currentEpoch() -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let cachedEpoch {
            return cachedEpoch
        }
        guard let directoryURL else { return nil }
        let fileURL = directoryURL.appendingPathComponent(Self.fileName)
        if fileManager.fileExists(atPath: fileURL.path) {
            guard let data = try? Data(contentsOf: fileURL),
                  let rawValue = String(data: data, encoding: .utf8),
                  let uuid = UUID(uuidString: rawValue.trimmingCharacters(in: .whitespacesAndNewlines)),
                  secureFile(fileURL) else {
                return nil
            }
            let normalized = uuid.uuidString.lowercased()
            cachedEpoch = normalized
            return normalized
        }
        return writeNewEpoch(in: directoryURL)
    }

    @discardableResult
    func rotateEpoch() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let directoryURL else { return nil }
        return writeNewEpoch(in: directoryURL)
    }

    private func writeNewEpoch(in directoryURL: URL) -> String? {
        let epoch = UUID().uuidString.lowercased()
        let fileURL = directoryURL.appendingPathComponent(Self.fileName)
        do {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try Data(epoch.utf8).write(
                to: fileURL,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            guard secureFile(fileURL) else { return nil }
            cachedEpoch = epoch
            return epoch
        } catch {
            return nil
        }
    }

    private func secureFile(_ fileURL: URL) -> Bool {
        #if os(iOS)
        do {
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: fileURL.path
            )
            let attributes = try fileManager.attributesOfItem(atPath: fileURL.path)
            let protection = attributes[.protectionKey]
            let hasExpectedProtection = (protection as? FileProtectionType) == .completeUntilFirstUserAuthentication
                || (protection as? String) == FileProtectionType.completeUntilFirstUserAuthentication.rawValue
            #if targetEnvironment(simulator)
            guard protection == nil || hasExpectedProtection else { return false }
            #else
            guard hasExpectedProtection else { return false }
            #endif
        } catch {
            return false
        }
        #endif
        var mutableURL = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try mutableURL.setResourceValues(values)
            let isExcluded = try mutableURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
                .isExcludedFromBackup
            return isExcluded == true
        } catch {
            return false
        }
    }

    private static let fileName = "pairing-epoch"
}

enum OfflineWorkoutPhoneScopeFactory {
    static func makeScope(
        apiBaseURL: URL,
        installationIdentifier: String? = MealPlanInstallationIdentifier.currentIdentifier(),
        pairingEpoch: String? = OfflineWorkoutPairingEpochStore.shared.currentEpoch(),
        accountId: String? = nil
    ) -> OfflineWorkoutScope? {
        guard let installationIdentifier, let pairingEpoch else { return nil }
        return OfflineWorkoutScope(
            installationId: installationIdentifier,
            apiBaseURL: apiBaseURL,
            pairingEpoch: pairingEpoch,
            accountId: accountId
        )
    }
}

/// Fail-closed storage used when the protected journal file cannot be created.
struct FailingOfflineWorkoutStorage: OfflineWorkoutStorage {
    func load() throws -> Data? {
        throw OfflineWorkoutStorageError.readFailed
    }

    func save(_ data: Data) throws {
        throw OfflineWorkoutStorageError.writeFailed
    }

    func delete() throws {
        throw OfflineWorkoutStorageError.writeFailed
    }
}
