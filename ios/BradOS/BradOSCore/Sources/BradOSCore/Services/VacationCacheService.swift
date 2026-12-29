import Foundation

/// A confirmed vacation policy snapshot plus the installation/environment token it belongs to.
public struct VacationCacheSnapshot: Equatable, Sendable {
    public let snapshot: VacationSnapshot
    public let generationToken: String?

    public init(snapshot: VacationSnapshot, generationToken: String?) {
        self.snapshot = snapshot
        self.generationToken = generationToken
    }
}

/// Scoped cache for the last verified vacation policy.
public protocol VacationCacheServiceProtocol: Sendable {
    func getCachedSnapshot() -> VacationCacheSnapshot?
    func cache(_ snapshot: VacationSnapshot)
    func invalidate()
    func activate(scope: MealPlanCacheScope) -> Bool
    func deactivateScope() -> Bool
    func currentScopeToken() -> String?
    func isCurrentScope(token: String?) -> Bool
}

public extension VacationCacheServiceProtocol {
    func getCachedSnapshot() -> VacationCacheSnapshot? { nil }
    func cache(_: VacationSnapshot) {}
    func invalidate() {}
    func activate(scope _: MealPlanCacheScope) -> Bool { false }
    func deactivateScope() -> Bool { false }
    func currentScopeToken() -> String? { nil }
    func isCurrentScope(token: String?) -> Bool { token == currentScopeToken() }
}

/// Disk-backed vacation snapshot cache, partitioned by installation and API environment.
///
/// Files use complete-until-first-user-authentication protection and are excluded from
/// backups. A changed or unverifiable scope retires the snapshot immediately.
public final class VacationCacheService: VacationCacheServiceProtocol, @unchecked Sendable {
    public static let shared = VacationCacheService()

    public static let cacheDidChangeNotification = Notification.Name("VacationCacheDidChange")
    public static let scopeDidChangeNotification = Notification.Name("VacationCacheScopeDidChange")

    private let cacheDirectory: URL
    private let fileManager: FileManager
    private let lock = NSRecursiveLock()
    private let fileName = "vacation-snapshot.json"
    private let scopeFileName = "scope.json"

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

    public init(containerURL: URL? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        let cachesURL = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let container = containerURL
            ?? fileManager.containerURL(forSecurityApplicationGroupIdentifier: "group.com.bradcarter.brad-os")
            ?? cachesURL
        cacheDirectory = container.appendingPathComponent("vacation-cache", isDirectory: true)
        try? fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        secureFile(at: cacheDirectory)
    }

    private var cacheFileURL: URL { cacheDirectory.appendingPathComponent(fileName) }
    private var scopeFileURL: URL { cacheDirectory.appendingPathComponent(scopeFileName) }

    @discardableResult
    public func activate(scope: MealPlanCacheScope) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let previous = readActiveScope()
        if let previous, previous.identifier == scope.identifier, !previous.generationToken.isEmpty {
            return false
        }

        removeFiles()
        try? fileManager.removeItem(at: scopeFileURL)
        let active = ActiveScope(identifier: scope.identifier, generationToken: UUID().uuidString.lowercased())
        guard write(active, to: scopeFileURL) else {
            removeFiles()
            try? fileManager.removeItem(at: scopeFileURL)
            postScopeChange()
            return true
        }
        postScopeChange()
        return true
    }

    @discardableResult
    public func deactivateScope() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let hadFiles = fileManager.fileExists(atPath: scopeFileURL.path)
            || fileManager.fileExists(atPath: cacheFileURL.path)
        guard hadFiles else { return false }
        removeFiles()
        try? fileManager.removeItem(at: scopeFileURL)
        postScopeChange()
        return true
    }

    public func currentScopeToken() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return readActiveScope()?.generationToken
    }

    public func isCurrentScope(token: String?) -> Bool {
        currentScopeToken() == token
    }

    public func getCachedSnapshot() -> VacationCacheSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard fileManager.fileExists(atPath: cacheFileURL.path) else { return nil }
        guard let active = readActiveScope() else {
            removeFiles()
            return nil
        }
        do {
            let data = try Data(contentsOf: cacheFileURL)
            let envelope = try decoder.decode(CacheEnvelope.self, from: data)
            guard envelope.version == 1,
                  envelope.scopeIdentifier == active.identifier,
                  envelope.generationToken == active.generationToken,
                  envelope.snapshot.isValid else {
                removeFiles()
                return nil
            }
            return VacationCacheSnapshot(snapshot: envelope.snapshot, generationToken: envelope.generationToken)
        } catch {
            removeFiles()
            return nil
        }
    }

    public func cache(_ snapshot: VacationSnapshot) {
        lock.lock()
        defer { lock.unlock() }
        guard snapshot.isValid, let active = readActiveScope() else { return }
        let envelope = CacheEnvelope(
            version: 1,
            scopeIdentifier: active.identifier,
            generationToken: active.generationToken,
            snapshot: snapshot
        )
        if write(envelope, to: cacheFileURL) {
            NotificationCenter.default.post(name: Self.cacheDidChangeNotification, object: self)
        }
    }

    public func invalidate() {
        lock.lock()
        try? fileManager.removeItem(at: cacheFileURL)
        lock.unlock()
        NotificationCenter.default.post(name: Self.cacheDidChangeNotification, object: self)
    }

    private func readActiveScope() -> ActiveScope? {
        guard fileManager.fileExists(atPath: scopeFileURL.path),
              let data = try? Data(contentsOf: scopeFileURL),
              let scope = try? decoder.decode(ActiveScope.self, from: data),
              !scope.identifier.isEmpty,
              !scope.generationToken.isEmpty else {
            return nil
        }
        return scope
    }

    private func removeFiles() {
        try? fileManager.removeItem(at: cacheFileURL)
    }

    private func postScopeChange() {
        NotificationCenter.default.post(name: Self.scopeDidChangeNotification, object: self)
        NotificationCenter.default.post(name: Self.cacheDidChangeNotification, object: self)
    }

    private func write<Value: Encodable>(_ value: Value, to url: URL) -> Bool {
        do {
            let directory = url.deletingLastPathComponent()
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            secureFile(at: directory)
            try encoder.encode(value).write(
                to: url,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            guard secureFile(at: url) else {
                try? fileManager.removeItem(at: url)
                return false
            }
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    private func secureFile(at url: URL) -> Bool {
        #if os(iOS)
        do {
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
            let attributes = try fileManager.attributesOfItem(atPath: url.path)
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
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try mutableURL.setResourceValues(values)
            let isExcluded = try mutableURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            return isExcluded == true
        } catch {
            return false
        }
    }
}

private struct ActiveScope: Codable {
    let identifier: String
    let generationToken: String
}

private struct CacheEnvelope: Codable {
    let version: Int
    let scopeIdentifier: String
    let generationToken: String
    let snapshot: VacationSnapshot
}
