import CryptoKit
import Foundation

/// A non-secret identity for the installation and effective API environment.
public struct MealPlanCacheScope: Equatable, Sendable {
    public let identifier: String

    public init?(installationIdentifier: String, apiBaseURL: URL) {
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

        var normalized = components
        normalized.scheme = scheme
        normalized.host = host
        normalized.percentEncodedPath = Self.normalizedPath(components.percentEncodedPath)
        guard let environment = normalized.string else { return nil }

        let input = "\(installationID.uuidString.lowercased())\n\(environment)"
        let digest = SHA256.hash(data: Data(input.utf8))
        identifier = digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func normalizedPath(_ path: String) -> String {
        guard path.count > 1 else { return path }
        return String(path.reversed().drop(while: { $0 == "/" }).reversed())
    }
}

/// Stable date-only metadata for a Monday-through-Sunday meal plan week.
public enum MealPlanWeekDate {
    public static func currentWeekStart(for instant: Date, calendar: Calendar) -> String? {
        weekStart(for: instant, calendar: calendar)
    }

    /// The Monday date for the local calendar day containing `instant`.
    public static func weekStart(for instant: Date, calendar: Calendar) -> String? {
        guard let date = localDate(for: instant, calendar: calendar) else { return nil }
        return VacationDates.weekStart(for: date)
    }

    public static func isCurrentWeek(_ weekStartDate: String, at instant: Date, calendar: Calendar) -> Bool {
        isValidMonday(weekStartDate) && currentWeekStart(for: instant, calendar: calendar) == weekStartDate
    }

    public static func isValidMonday(_ date: String) -> Bool {
        let parts = date.split(separator: "-", omittingEmptySubsequences: false)
        guard
            parts.count == 3,
            parts[0].count == 4,
            parts[1].count == 2,
            parts[2].count == 2,
            let year = Int(parts[0]),
            let month = Int(parts[1]),
            let day = Int(parts[2]),
            (1...9999).contains(year),
            let utc = TimeZone(secondsFromGMT: 0)
        else {
            return false
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        guard
            let parsed = calendar.date(from: components),
            calendar.component(.year, from: parsed) == year,
            calendar.component(.month, from: parsed) == month,
            calendar.component(.day, from: parsed) == day,
            calendar.component(.weekday, from: parsed) == 2,
            String(format: "%04d-%02d-%02d", year, month, day) == date
        else {
            return false
        }
        return true
    }

    public static func localDate(for instant: Date, calendar: Calendar) -> String? {
        let components = calendar.dateComponents([.year, .month, .day], from: instant)
        guard
            let year = components.year,
            let month = components.month,
            let day = components.day,
            (1...9999).contains(year)
        else {
            return nil
        }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }
}

public struct MealPlanCacheSnapshot: Equatable, Sendable {
    public let session: MealPlanSession
    public let verifiedAt: Date
    public let weekStartDate: String?
    public let generationToken: String?

    public init(
        session: MealPlanSession,
        verifiedAt: Date,
        weekStartDate: String?,
        generationToken: String?
    ) {
        self.session = session
        self.verifiedAt = verifiedAt
        self.weekStartDate = weekStartDate
        self.generationToken = generationToken
    }

    /// The week this snapshot belongs to. Server metadata wins, then the week
    /// captured with the cache envelope, then the session's own update date.
    public func resolvedWeekStart(calendar: Calendar = .current) -> String? {
        session.resolvedWeekStart(cachedWeekStart: weekStartDate, calendar: calendar)
    }
}

/// Protocol for meal plan cache operations (for testability).
public protocol MealPlanCacheServiceProtocol: Sendable {
    func getCachedSession() -> MealPlanSession?
    func cache(_ session: MealPlanSession)
    func invalidate()
    func isCached(sessionId: String) -> Bool
    func getCachedScreenSession() -> MealPlanSession?
    func cacheForScreen(_ session: MealPlanSession)
    func invalidateScreenCache()
    func activate(scope: MealPlanCacheScope) -> Bool
    func deactivateScope() -> Bool
    func currentScopeToken() -> String?
    func isCurrentScope(token: String?) -> Bool
    func getCachedSnapshot() -> MealPlanCacheSnapshot?
    func getCachedScreenSnapshot() -> MealPlanCacheSnapshot?
    func cache(_ session: MealPlanSession, verifiedAt: Date, weekStartDate: String?)
    func cacheForScreen(_ session: MealPlanSession, verifiedAt: Date, weekStartDate: String?)
}

public extension MealPlanCacheServiceProtocol {
    func getCachedScreenSession() -> MealPlanSession? { nil }
    func cacheForScreen(_: MealPlanSession) {}
    func invalidateScreenCache() {}
    func activate(scope _: MealPlanCacheScope) -> Bool { false }
    func deactivateScope() -> Bool { false }
    func currentScopeToken() -> String? { nil }
    func isCurrentScope(token: String?) -> Bool { token == currentScopeToken() }

    func getCachedSnapshot() -> MealPlanCacheSnapshot? {
        getCachedSession().map {
            MealPlanCacheSnapshot(
                session: $0,
                verifiedAt: $0.updatedAt,
                weekStartDate: $0.weekStart,
                generationToken: currentScopeToken()
            )
        }
    }

    func getCachedScreenSnapshot() -> MealPlanCacheSnapshot? {
        getCachedScreenSession().map {
            MealPlanCacheSnapshot(
                session: $0,
                verifiedAt: $0.updatedAt,
                weekStartDate: $0.weekStart,
                generationToken: currentScopeToken()
            )
        }
    }

    func cache(_ session: MealPlanSession, verifiedAt _: Date, weekStartDate _: String?) {
        cache(session)
    }
    func cacheForScreen(_ session: MealPlanSession, verifiedAt _: Date, weekStartDate _: String?) {
        cacheForScreen(session)
    }
}

/// Scoped disk snapshots shared with the widget for finalized meal plans.
public final class MealPlanCacheService: MealPlanCacheServiceProtocol, @unchecked Sendable {
    public static let shared = MealPlanCacheService()

    /// Posted whenever a cache file is written or invalidated.
    public static let cacheDidChangeNotification = Notification.Name("MealPlanCacheDidChange")
    /// Posted after the old installation/environment generation is retired.
    public static let scopeDidChangeNotification = Notification.Name("MealPlanCacheScopeDidChange")

    private let cacheDirectory: URL
    private let screenCacheDirectory: URL
    private let fileManager: FileManager
    private let lock = NSRecursiveLock()
    private let fileName = "latest-session.json"
    private let screenFileName = "latest-screen-session.json"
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

    public init(
        containerURL: URL? = nil,
        screenContainerURL: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        let cachesURL = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let cacheContainerURL = containerURL
            ?? fileManager.containerURL(forSecurityApplicationGroupIdentifier: "group.com.bradcarter.brad-os")
            ?? cachesURL
        let screenContainer = screenContainerURL
            ?? (containerURL == nil ? cachesURL : cacheContainerURL)
        cacheDirectory = cacheContainerURL.appendingPathComponent("meal-plan-cache", isDirectory: true)
        screenCacheDirectory = screenContainer.appendingPathComponent("meal-plan-cache", isDirectory: true)

        try? fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: screenCacheDirectory, withIntermediateDirectories: true)
        secureFile(at: cacheDirectory)
        secureFile(at: screenCacheDirectory)
    }

    private var cacheFileURL: URL { cacheDirectory.appendingPathComponent(fileName) }
    private var screenCacheFileURL: URL { screenCacheDirectory.appendingPathComponent(screenFileName) }
    private var scopeFileURL: URL { cacheDirectory.appendingPathComponent(scopeFileName) }

    /// Activates this environment. A changed or unverifiable scope retires both snapshots.
    @discardableResult
    public func activate(scope: MealPlanCacheScope) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let previous = readActiveScope()
        guard previous?.identifier != scope.identifier else { return false }

        removeCacheFiles()
        try? fileManager.removeItem(at: scopeFileURL)
        let active = ActiveScope(identifier: scope.identifier, generationToken: UUID().uuidString.lowercased())
        guard write(active, to: scopeFileURL) else {
            try? fileManager.removeItem(at: scopeFileURL)
            NotificationCenter.default.post(name: Self.scopeDidChangeNotification, object: self)
            NotificationCenter.default.post(name: Self.cacheDidChangeNotification, object: self)
            return true
        }
        NotificationCenter.default.post(name: Self.scopeDidChangeNotification, object: self)
        NotificationCenter.default.post(name: Self.cacheDidChangeNotification, object: self)
        return true
    }

    /// Removes the active scope and snapshots when configuration cannot be validated.
    @discardableResult
    public func deactivateScope() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let hadScopeFile = fileManager.fileExists(atPath: scopeFileURL.path)
        let previous = readActiveScope()
        let changed = hadScopeFile
            || previous != nil
            || fileManager.fileExists(atPath: cacheFileURL.path)
            || fileManager.fileExists(atPath: screenCacheFileURL.path)
        guard changed else { return false }
        removeCacheFiles()
        try? fileManager.removeItem(at: scopeFileURL)
        NotificationCenter.default.post(name: Self.scopeDidChangeNotification, object: self)
        NotificationCenter.default.post(name: Self.cacheDidChangeNotification, object: self)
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

    public func getCachedSession() -> MealPlanSession? {
        getCachedSnapshot()?.session
    }

    public func getCachedScreenSession() -> MealPlanSession? {
        getCachedScreenSnapshot()?.session
    }

    public func getCachedSnapshot() -> MealPlanCacheSnapshot? {
        readSnapshot(from: cacheFileURL, finalizedOnly: true)
    }

    public func getCachedScreenSnapshot() -> MealPlanCacheSnapshot? {
        readSnapshot(from: screenCacheFileURL, finalizedOnly: false)
    }

    public func cache(_ session: MealPlanSession) {
        cache(session, verifiedAt: Date(), weekStartDate: session.weekStart)
    }

    public func cacheForScreen(_ session: MealPlanSession) {
        cacheForScreen(session, verifiedAt: Date(), weekStartDate: session.weekStart)
    }

    public func cache(_ session: MealPlanSession, verifiedAt: Date, weekStartDate: String?) {
        guard session.isFinalized else { return }
        writeSnapshot(session, verifiedAt: verifiedAt, weekStartDate: weekStartDate, to: cacheFileURL)
    }

    public func cacheForScreen(_ session: MealPlanSession, verifiedAt: Date, weekStartDate: String?) {
        writeSnapshot(session, verifiedAt: verifiedAt, weekStartDate: weekStartDate, to: screenCacheFileURL)
    }

    public func invalidate() {
        lock.lock()
        try? fileManager.removeItem(at: cacheFileURL)
        lock.unlock()
        NotificationCenter.default.post(name: Self.cacheDidChangeNotification, object: self)
    }

    public func invalidateScreenCache() {
        lock.lock()
        try? fileManager.removeItem(at: screenCacheFileURL)
        lock.unlock()
        NotificationCenter.default.post(name: Self.cacheDidChangeNotification, object: self)
    }

    public func isCached(sessionId: String) -> Bool {
        getCachedSession()?.id == sessionId
    }

    private func writeSnapshot(
        _ session: MealPlanSession,
        verifiedAt: Date,
        weekStartDate: String?,
        to url: URL
    ) {
        let resolvedWeekStart = weekStartDate ?? session.weekStart
        if let resolvedWeekStart, !MealPlanWeekDate.isValidMonday(resolvedWeekStart) { return }
        lock.lock()
        defer { lock.unlock() }
        guard let active = readActiveScope() else { return }
        let envelope = CacheEnvelope(
            version: 1,
            scopeIdentifier: active.identifier,
            generationToken: active.generationToken,
            verifiedAt: verifiedAt,
            weekStartDate: resolvedWeekStart,
            session: session
        )
        guard write(envelope, to: url) else { return }
        NotificationCenter.default.post(name: Self.cacheDidChangeNotification, object: self)
    }

    private func readSnapshot(from url: URL, finalizedOnly: Bool) -> MealPlanCacheSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        guard let active = readActiveScope() else {
            try? fileManager.removeItem(at: url)
            return nil
        }
        do {
            let data = try Data(contentsOf: url)
            let envelope = try decoder.decode(CacheEnvelope.self, from: data)
            guard
                envelope.version == 1,
                envelope.scopeIdentifier == active.identifier,
                envelope.generationToken == active.generationToken,
                envelope.weekStartDate == nil || MealPlanWeekDate.isValidMonday(envelope.weekStartDate ?? ""),
                !finalizedOnly || envelope.session.isFinalized
            else {
                try? fileManager.removeItem(at: url)
                return nil
            }
            return MealPlanCacheSnapshot(
                session: envelope.session,
                verifiedAt: envelope.verifiedAt,
                weekStartDate: envelope.weekStartDate ?? envelope.session.weekStart,
                generationToken: envelope.generationToken
            )
        } catch {
            #if DEBUG
            print("[MealPlanCacheService] Discarding unscoped or invalid cache")
            #endif
            try? fileManager.removeItem(at: url)
            return nil
        }
    }

    private func readActiveScope() -> ActiveScope? {
        guard fileManager.fileExists(atPath: scopeFileURL.path) else { return nil }
        do {
            let active = try decoder.decode(ActiveScope.self, from: Data(contentsOf: scopeFileURL))
            guard
                active.identifier.count == 64,
                active.identifier.allSatisfy(\.isHexDigit),
                UUID(uuidString: active.generationToken) != nil
            else {
                try? fileManager.removeItem(at: scopeFileURL)
                return nil
            }
            return active
        } catch {
            try? fileManager.removeItem(at: scopeFileURL)
            return nil
        }
    }

    private func removeCacheFiles() {
        try? fileManager.removeItem(at: cacheFileURL)
        try? fileManager.removeItem(at: screenCacheFileURL)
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
            let nsError = error as NSError
            NSLog("[MealPlanCacheService] Snapshot write failed (\(nsError.domain), \(nsError.code))")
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
            // The simulator accepts setAttributes but does not expose .protectionKey on readback.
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
    let verifiedAt: Date
    let weekStartDate: String?
    let session: MealPlanSession
}
