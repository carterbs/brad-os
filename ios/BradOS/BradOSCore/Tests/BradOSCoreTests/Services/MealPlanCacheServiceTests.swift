import Foundation
import Testing
@testable import BradOSCore

@Suite("MealPlanCacheService")
struct MealPlanCacheServiceTests {

    // MARK: - Helpers

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeScope(_ url: String) throws -> MealPlanCacheScope {
        let apiBaseURL = try #require(URL(string: url))
        return try #require(MealPlanCacheScope(
            installationIdentifier: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
            apiBaseURL: apiBaseURL
        ))
    }

    private func makeScopedService(_ dir: URL) throws -> MealPlanCacheService {
        let service = MealPlanCacheService(containerURL: dir)
        #expect(service.activate(scope: try makeScope("https://api.example.test/api/dev")))
        return service
    }

    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar
    }

    private func makeSession(id: String = "test-session", isFinalized: Bool = true) -> MealPlanSession {
        MealPlanSession(
            id: id,
            plan: [
                MealPlanEntry(dayIndex: 0, mealType: .breakfast, mealId: "m1", mealName: "Eggs"),
                MealPlanEntry(dayIndex: 0, mealTrack: .adult, mealType: .breakfast, mealId: "m4", mealName: "Protein Oats"),
                MealPlanEntry(dayIndex: 0, mealType: .lunch, mealId: "m2", mealName: "Salad"),
                MealPlanEntry(dayIndex: 0, mealType: .dinner, mealId: "m3", mealName: "Salmon"),
            ],
            mealsSnapshot: [],
            history: [],
            isFinalized: isFinalized,
            createdAt: Date(),
            updatedAt: Date()
        )
    }

    // MARK: - Tests

    @Test("write and read a finalized session roundtrips correctly")
    func writeAndReadRoundtrip() throws {
        let dir = makeTempDir()
        let service = try makeScopedService(dir)
        let session = makeSession()

        service.cache(session)
        let loaded = service.getCachedSession()

        #expect(loaded != nil)
        #expect(loaded?.id == session.id)
        #expect(loaded?.isFinalized == true)
        #expect(loaded?.plan.count == 4)
        #expect(loaded?.plan[0].mealName == "Eggs")
        #expect(loaded?.plan[1].mealTrack == .adult)
        #expect(loaded?.plan[1].mealName == "Protein Oats")
        #expect(loaded?.plan[2].mealName == "Salad")
        #expect(loaded?.plan[3].mealName == "Salmon")
    }

    @Test("reading when no file exists returns nil")
    func readWhenNoFileReturnsNil() {
        let dir = makeTempDir()
        let service = MealPlanCacheService(containerURL: dir)

        let result = service.getCachedSession()

        #expect(result == nil)
    }

    @Test("scoped cache preserves verified metadata and retires data on environment change")
    func scopedCacheRetiresOldEnvironmentImmediately() throws {
        let dir = makeTempDir()
        let service = MealPlanCacheService(containerURL: dir)
        let production = try makeScope("https://api.example.test/api/prod")
        let development = try makeScope("https://api.example.test/api/dev")
        let savedAt = Date(timeIntervalSince1970: 1_800_000_000)

        #expect(service.activate(scope: production))
        let firstGeneration = try #require(service.currentScopeToken())
        service.cache(makeSession(id: "same-id"), verifiedAt: savedAt, weekStartDate: "2026-07-06")
        service.cacheForScreen(makeSession(id: "draft", isFinalized: false), verifiedAt: savedAt, weekStartDate: "2026-07-06")

        let cached = try #require(service.getCachedSnapshot())
        let cachedScreen = try #require(service.getCachedScreenSnapshot())
        #expect(cached.session.id == "same-id")
        #expect(cached.verifiedAt == savedAt)
        #expect(cached.weekStartDate == "2026-07-06")
        #expect(cached.resolvedWeekStart(calendar: utcCalendar()) == "2026-07-06")
        #expect(cached.generationToken == firstGeneration)
        #expect(cachedScreen.session.id == "draft")
        #expect(cachedScreen.weekStartDate == "2026-07-06")

        #expect(!service.activate(scope: production))
        #expect(service.currentScopeToken() == firstGeneration)
        #expect(service.getCachedSnapshot()?.session.id == "same-id")

        #expect(service.activate(scope: development))
        let replacementGeneration = try #require(service.currentScopeToken())
        #expect(replacementGeneration != firstGeneration)
        #expect(service.getCachedSnapshot() == nil)
        #expect(service.getCachedScreenSnapshot() == nil)
        let replacementTimeline = MealPlanWidgetSnapshot(
            session: service.getCachedSnapshot()?.session,
            at: Date(),
            calendar: .current,
            locale: .current,
            scopeToken: replacementGeneration
        )
        #expect(replacementTimeline.isEmpty)
        #expect(replacementTimeline.meals.isEmpty)
        #expect(replacementTimeline.route == nil)

        service.cache(makeSession(id: "same-id"), verifiedAt: savedAt, weekStartDate: "2026-07-13")
        #expect(service.getCachedSnapshot()?.session.id == "same-id")
        #expect(service.getCachedSnapshot()?.generationToken == replacementGeneration)
    }

    @Test("cache envelope persists the session week when no explicit week is supplied")
    func cacheEnvelopeFallsBackToSessionWeek() throws {
        let dir = makeTempDir()
        let service = try makeScopedService(dir)
        let dated = makeSession(id: "dated-session").withWeekMetadata(weekStart: "2026-07-06")

        service.cache(dated)
        let cached = try #require(service.getCachedSnapshot())

        #expect(cached.weekStartDate == "2026-07-06")
        #expect(cached.resolvedWeekStart(calendar: utcCalendar()) == "2026-07-06")
    }

    @Test("cached snapshot resolves legacy sessions from its captured week")
    func cachedSnapshotResolvesLegacyWeek() throws {
        let dir = makeTempDir()
        let service = try makeScopedService(dir)
        let legacyUpdated = try #require(ISO8601DateFormatter().date(from: "2026-07-15T15:00:00Z"))
        let legacy = MealPlanSession(
            id: "legacy-session",
            plan: [],
            mealsSnapshot: [],
            history: [],
            isFinalized: true,
            createdAt: legacyUpdated,
            updatedAt: legacyUpdated
        )

        service.cache(legacy, verifiedAt: legacyUpdated, weekStartDate: "2026-07-06")
        let cached = try #require(service.getCachedSnapshot())

        #expect(cached.session.weekStart == nil)
        #expect(cached.weekStartDate == "2026-07-06")
        #expect(cached.resolvedWeekStart(calendar: utcCalendar()) == "2026-07-06")
    }

    @Test("screen snapshots stay private while finalized snapshots stay in the App Group")
    func screenAndWidgetSnapshotsUseSeparateContainers() throws {
        let root = makeTempDir()
        let groupContainer = root.appendingPathComponent("app-group", isDirectory: true)
        let privateContainer = root.appendingPathComponent("app-private", isDirectory: true)
        let widgetPrivateContainer = root.appendingPathComponent("widget-private", isDirectory: true)
        let appService = MealPlanCacheService(
            containerURL: groupContainer,
            screenContainerURL: privateContainer
        )
        let widgetService = MealPlanCacheService(
            containerURL: groupContainer,
            screenContainerURL: widgetPrivateContainer
        )
        let production = try makeScope("https://api.example.test/api/prod")
        let development = try makeScope("https://api.example.test/api/dev")
        #expect(appService.activate(scope: production))

        appService.cache(makeSession(id: "production-final"), verifiedAt: Date(), weekStartDate: "2026-07-06")
        appService.cacheForScreen(
            makeSession(id: "production-draft", isFinalized: false),
            verifiedAt: Date(),
            weekStartDate: "2026-07-06"
        )

        let groupCache = groupContainer.appendingPathComponent("meal-plan-cache", isDirectory: true)
        let privateCache = privateContainer.appendingPathComponent("meal-plan-cache", isDirectory: true)
        let finalizedURL = groupCache.appendingPathComponent("latest-session.json")
        let screenURL = privateCache.appendingPathComponent("latest-screen-session.json")
        #expect(FileManager.default.fileExists(atPath: finalizedURL.path))
        #expect(FileManager.default.fileExists(atPath: screenURL.path))
        #expect(!FileManager.default.fileExists(atPath: groupCache.appendingPathComponent("latest-screen-session.json").path))
        #expect(!FileManager.default.fileExists(atPath: privateCache.appendingPathComponent("latest-session.json").path))
        #expect(widgetService.getCachedSession()?.id == "production-final")
        #expect(widgetService.getCachedScreenSession() == nil)

        for url in [finalizedURL, screenURL] {
            let values = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
            #expect(values.isExcludedFromBackup == true)
            #if os(iOS)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            #expect(attributes[.protectionKey] as? FileProtectionType == .completeUntilFirstUserAuthentication)
            #endif
        }

        #expect(appService.activate(scope: development))
        #expect(!FileManager.default.fileExists(atPath: finalizedURL.path))
        #expect(!FileManager.default.fileExists(atPath: screenURL.path))
        #expect(widgetService.getCachedSnapshot() == nil)
    }

    @Test("scope activation discards legacy unscoped snapshots")
    func scopeActivationDiscardsLegacyFiles() throws {
        let dir = makeTempDir()
        let service = MealPlanCacheService(containerURL: dir)
        let cacheDir = dir.appendingPathComponent("meal-plan-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let finalizedURL = cacheDir.appendingPathComponent("latest-session.json")
        let screenURL = cacheDir.appendingPathComponent("latest-screen-session.json")
        let legacy = try JSONEncoder().encode(makeSession())
        try legacy.write(to: finalizedURL)
        try legacy.write(to: screenURL)
        let recorder = ScopeChangeRecorder()
        let observer = NotificationCenter.default.addObserver(
            forName: MealPlanCacheService.scopeDidChangeNotification,
            object: service,
            queue: nil
        ) { _ in
            recorder.recordChange()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        #expect(service.activate(scope: try makeScope("https://api.example.test/api/dev")))
        #expect(service.getCachedSnapshot() == nil)
        #expect(service.getCachedScreenSnapshot() == nil)
        #expect(!FileManager.default.fileExists(atPath: finalizedURL.path))
        #expect(!FileManager.default.fileExists(atPath: screenURL.path))
        #expect(recorder.changeCount == 1)
    }

    @Test("backup exclusion is restored after atomic cache replacement")
    func cacheReplacementIsExcludedFromBackup() throws {
        let dir = makeTempDir()
        let service = try makeScopedService(dir)
        service.cache(makeSession(id: "first"), verifiedAt: Date(), weekStartDate: "2026-07-06")
        service.cache(makeSession(id: "second"), verifiedAt: Date(), weekStartDate: "2026-07-06")
        service.cacheForScreen(makeSession(id: "draft", isFinalized: false), verifiedAt: Date(), weekStartDate: "2026-07-06")

        let cacheDir = dir.appendingPathComponent("meal-plan-cache", isDirectory: true)
        for name in ["scope.json", "latest-session.json", "latest-screen-session.json"] {
            let url = cacheDir.appendingPathComponent(name)
            let values = try url.resourceValues(forKeys: [.isExcludedFromBackupKey])
            #expect(values.isExcludedFromBackup == true)
            #if os(iOS)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            #expect(attributes[.protectionKey] as? FileProtectionType == .completeUntilFirstUserAuthentication)
            #endif
        }
    }

    @Test("reading corrupt JSON returns nil")
    func readCorruptJSONReturnsNil() throws {
        let dir = makeTempDir()
        let service = try makeScopedService(dir)

        // Write corrupt data to the cache file location
        let cacheDir = dir.appendingPathComponent("meal-plan-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let cacheFile = cacheDir.appendingPathComponent("latest-session.json")
        try? Data("{ not valid json ~~~".utf8).write(to: cacheFile)

        let result = service.getCachedSession()

        #expect(result == nil)
    }

    @Test("invalidation deletes the file so getCachedSession returns nil")
    func invalidationDeletesFile() throws {
        let dir = makeTempDir()
        let service = try makeScopedService(dir)
        let session = makeSession()

        service.cache(session)
        #expect(service.getCachedSession() != nil)

        service.invalidate()
        #expect(service.getCachedSession() == nil)
    }

    @Test("isCached returns true for matching session, false for different ID")
    func isCachedMatchesSessionId() throws {
        let dir = makeTempDir()
        let service = try makeScopedService(dir)
        let session = makeSession(id: "session-abc")

        service.cache(session)

        #expect(service.isCached(sessionId: "session-abc") == true)
        #expect(service.isCached(sessionId: "session-xyz") == false)
    }

    @Test("non-finalized sessions are not cached")
    func nonFinalizedSessionsSkipped() throws {
        let dir = makeTempDir()
        let service = try makeScopedService(dir)
        let session = makeSession(isFinalized: false)

        service.cache(session)

        #expect(service.getCachedSession() == nil)
    }

    @Test("screen cache roundtrips a draft session without affecting finalized cache")
    func screenCacheRoundtripsDraftSession() throws {
        let dir = makeTempDir()
        let service = try makeScopedService(dir)
        let draft = makeSession(id: "draft-session", isFinalized: false)

        service.cacheForScreen(draft)

        #expect(service.getCachedScreenSession()?.id == "draft-session")
        #expect(service.getCachedScreenSession()?.isFinalized == false)
        #expect(service.getCachedSession() == nil)
    }

    @Test("screen cache invalidation does not delete finalized widget cache")
    func screenCacheInvalidationPreservesFinalizedCache() throws {
        let dir = makeTempDir()
        let service = try makeScopedService(dir)
        let finalized = makeSession(id: "finalized-session")
        let draft = makeSession(id: "draft-session", isFinalized: false)
        service.cache(finalized)
        service.cacheForScreen(draft)

        service.invalidateScreenCache()

        #expect(service.getCachedScreenSession() == nil)
        #expect(service.getCachedSession()?.id == "finalized-session")
    }

    @Test("caching overwrites previous session")
    func cachingOverwritesPreviousSession() throws {
        let dir = makeTempDir()
        let service = try makeScopedService(dir)

        let first = makeSession(id: "first-session")
        let second = makeSession(id: "second-session")

        service.cache(first)
        #expect(service.getCachedSession()?.id == "first-session")

        service.cache(second)
        #expect(service.getCachedSession()?.id == "second-session")
        #expect(service.isCached(sessionId: "first-session") == false)
    }

    @Test("legacy unscoped cache is discarded without provenance")
    func legacyUnscopedCacheIsDiscardedWithoutProvenance() throws {
        let dir = makeTempDir()
        _ = MealPlanCacheService(containerURL: dir)
        let cacheDir = dir.appendingPathComponent("meal-plan-cache", isDirectory: true)
        let cacheFile = cacheDir.appendingPathComponent("latest-session.json")
        let json = """
        {
            "id": "legacy-session",
            "plan": [
                {"day_index": 0, "meal_type": "breakfast", "meal_id": "m1", "meal_name": "Eggs"}
            ],
            "meals_snapshot": [],
            "history": [],
            "is_finalized": true,
            "created_at": "2026-01-01T00:00:00Z",
            "updated_at": "2026-01-01T00:00:00Z"
        }
        """
        try? Data(json.utf8).write(to: cacheFile)

        let service = try makeScopedService(dir)
        let loaded = service.getCachedSession()

        #expect(loaded == nil)
    }
}

private final class ScopeChangeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var changeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func recordChange() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}
