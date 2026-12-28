import Foundation
import BradOSCore

/// File-backed coordinator state with app data protection and no iCloud backup.
final class HealthHistoryFileStateStore: HealthHistoryStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    private let fileURL: URL
    private let directoryURL: URL

    init(fileManager: FileManager = .default) {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        directoryURL = base.appendingPathComponent("BradOS", isDirectory: true)
        fileURL = directoryURL.appendingPathComponent("health-history-sync-v1.json", isDirectory: false)
    }

    func load() throws -> HealthHistorySyncState? {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(HealthHistorySyncState.self, from: data)
    }

    func save(_ state: HealthHistorySyncState) throws {
        lock.lock()
        defer { lock.unlock() }
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete]
        )
        excludeFromBackup(directoryURL)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(state)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
        excludeFromBackup(fileURL)
    }

    func clear() throws {
        lock.lock()
        defer { lock.unlock() }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }

    private func excludeFromBackup(_ url: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = url
        try? mutable.setResourceValues(values)
    }
}

final class InMemoryHealthHistoryStateStoreForQA: HealthHistoryStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var state: HealthHistorySyncState?

    func load() throws -> HealthHistorySyncState? {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    func save(_ state: HealthHistorySyncState) throws {
        lock.lock()
        defer { lock.unlock() }
        self.state = state
    }

    func clear() throws {
        lock.lock()
        defer { lock.unlock() }
        state = nil
    }
}
