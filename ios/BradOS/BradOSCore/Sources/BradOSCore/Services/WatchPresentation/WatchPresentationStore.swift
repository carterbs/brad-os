import Foundation

/// Explicit read state so a corrupt cache never masquerades as a valid empty schedule.
public enum WatchPresentationStoreReadResult: Equatable, Sendable {
    case empty
    case loaded(WatchPresentationSnapshot)
    case corrupt

    public var snapshot: WatchPresentationSnapshot? {
        if case .loaded(let snapshot) = self { return snapshot }
        return nil
    }
}

public protocol WatchPresentationStoring: Sendable {
    func read() -> WatchPresentationStoreReadResult
    func write(_ snapshot: WatchPresentationSnapshot) -> Bool
    func clear() -> Bool
}

/// Atomic, file-protected snapshot storage inside the Watch app group.
public final class WatchAppGroupPresentationStore: WatchPresentationStoring, @unchecked Sendable {
    public let directoryURL: URL
    public let fileURL: URL

    private let fileManager: FileManager
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init?(
        appGroupIdentifier: String = WatchPresentationPolicy.appGroupIdentifier,
        containerURL: URL? = nil,
        fileManager: FileManager = .default
    ) {
        let resolvedContainer = containerURL
            ?? fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)
        guard let resolvedContainer else { return nil }
        let directory = resolvedContainer.appendingPathComponent(
            WatchPresentationPolicy.snapshotDirectoryName,
            isDirectory: true
        )
        self.fileManager = fileManager
        self.directoryURL = directory
        self.fileURL = directory.appendingPathComponent(WatchPresentationPolicy.snapshotFileName)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = secureItem(at: directory)
    }

    public func read() -> WatchPresentationStoreReadResult {
        lock.lock()
        defer { lock.unlock() }
        guard fileManager.fileExists(atPath: fileURL.path) else { return .empty }
        do {
            let data = try Data(contentsOf: fileURL)
            let snapshot = try decoder.decode(WatchPresentationSnapshot.self, from: data)
            return .loaded(snapshot)
        } catch {
            return .corrupt
        }
    }

    public func write(_ snapshot: WatchPresentationSnapshot) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        do {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            guard secureItem(at: directoryURL) else { return false }
            let data = try encoder.encode(snapshot)
            try data.write(to: fileURL, options: writeOptions)
            guard secureItem(at: fileURL) else {
                try? fileManager.removeItem(at: fileURL)
                return false
            }
            return true
        } catch {
            return false
        }
    }

    public func clear() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard fileManager.fileExists(atPath: fileURL.path) else { return true }
        do {
            try fileManager.removeItem(at: fileURL)
            return true
        } catch {
            return false
        }
    }

    private var writeOptions: Data.WritingOptions {
        #if os(iOS) || os(watchOS)
        return [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        return [.atomic]
        #endif
    }

    @discardableResult
    private func secureItem(at url: URL) -> Bool {
        #if os(iOS) || os(watchOS)
        do {
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
            let attributes = try fileManager.attributesOfItem(atPath: url.path)
            let protection = attributes[.protectionKey]
            let expected = protection as? FileProtectionType == .completeUntilFirstUserAuthentication
                || protection as? String == FileProtectionType.completeUntilFirstUserAuthentication.rawValue
            #if targetEnvironment(simulator)
            guard protection == nil || expected else { return false }
            #else
            guard expected else { return false }
            #endif
        } catch {
            return false
        }
        #endif
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
        #if os(iOS) || os(watchOS)
        do {
            return try mutableURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
        } catch {
            return false
        }
        #else
        return true
        #endif
    }
}
