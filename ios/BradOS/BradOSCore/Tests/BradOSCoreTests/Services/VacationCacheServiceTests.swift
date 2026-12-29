import Foundation
import Testing
@testable import BradOSCore

@Suite("VacationCacheService")
struct VacationCacheServiceTests {
    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeScope(_ url: String) throws -> MealPlanCacheScope {
        let baseURL = try #require(URL(string: url))
        return try #require(MealPlanCacheScope(
            installationIdentifier: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
            apiBaseURL: baseURL
        ))
    }

    private func makeSnapshot(revision: Int = 3) -> VacationSnapshot {
        VacationSnapshot(
            revision: revision,
            planningDate: "2027-01-20",
            planningTimeZone: "America/New_York",
            verifiedAt: Date(timeIntervalSince1970: 1_800_000_000),
            windows: [
                VacationWindow(
                    id: "window-1",
                    startDate: "2027-01-16",
                    lastAwayDate: "2027-01-24",
                    scopes: [.training, .meals]
                )
            ]
        )
    }

    @Test("confirmed snapshot roundtrips within the active scope and survives restart")
    func snapshotRoundtripsAndSurvivesRestart() throws {
        let dir = makeTempDir()
        let service = VacationCacheService(containerURL: dir)
        #expect(service.activate(scope: try makeScope("https://api.example.test/api/prod")))
        let generation = try #require(service.currentScopeToken())
        let snapshot = makeSnapshot()

        service.cache(snapshot)

        let cached = try #require(service.getCachedSnapshot())
        #expect(cached.snapshot == snapshot)
        #expect(cached.generationToken == generation)

        let restarted = VacationCacheService(containerURL: dir)
        #expect(!restarted.activate(scope: try makeScope("https://api.example.test/api/prod")))
        #expect(restarted.currentScopeToken() == generation)
        #expect(restarted.getCachedSnapshot()?.snapshot == snapshot)
    }

    @Test("environment change retires the snapshot and late old-scope tokens stay invalid")
    func environmentChangeRetiresSnapshot() throws {
        let dir = makeTempDir()
        let service = VacationCacheService(containerURL: dir)
        let production = try makeScope("https://api.example.test/api/prod")
        let development = try makeScope("https://api.example.test/api/dev")
        #expect(service.activate(scope: production))
        let productionToken = try #require(service.currentScopeToken())
        service.cache(makeSnapshot())
        #expect(service.isCurrentScope(token: productionToken))

        #expect(service.activate(scope: development))
        let developmentToken = try #require(service.currentScopeToken())
        #expect(developmentToken != productionToken)
        #expect(!service.isCurrentScope(token: productionToken))
        #expect(service.isCurrentScope(token: developmentToken))
        #expect(service.getCachedSnapshot() == nil)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("vacation-cache/vacation-snapshot.json").path))
    }

    @Test("deactivated scopes discard cached policy and unscoped legacy files are rejected")
    func deactivationAndLegacyFiles() throws {
        let dir = makeTempDir()
        let cacheDir = dir.appendingPathComponent("vacation-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let legacyFile = cacheDir.appendingPathComponent("vacation-snapshot.json")
        try makeEncoder().encode(makeSnapshot()).write(to: legacyFile)
        let service = VacationCacheService(containerURL: dir)

        #expect(service.getCachedSnapshot() == nil)
        #expect(!FileManager.default.fileExists(atPath: legacyFile.path))

        #expect(service.activate(scope: try makeScope("https://api.example.test/api/dev")))
        service.cache(makeSnapshot())
        #expect(service.deactivateScope())
        #expect(service.getCachedSnapshot() == nil)
        #expect(service.currentScopeToken() == nil)
        #expect(!service.deactivateScope())
    }

    @Test("invalid snapshots and corrupt JSON are never cached or returned")
    func invalidSnapshotsRejected() throws {
        let dir = makeTempDir()
        let service = VacationCacheService(containerURL: dir)
        #expect(service.activate(scope: try makeScope("https://api.example.test/api/prod")))
        let invalid = VacationSnapshot(
            revision: 1,
            planningDate: "2027-01-20",
            planningTimeZone: "America/New_York",
            verifiedAt: Date(),
            windows: [VacationWindow(id: "bad", startDate: "2027-01-24", lastAwayDate: "2027-01-16", scopes: [.training])]
        )

        service.cache(invalid)
        #expect(service.getCachedSnapshot() == nil)

        let cacheDir = dir.appendingPathComponent("vacation-cache", isDirectory: true)
        try Data("{ corrupt".utf8).write(to: cacheDir.appendingPathComponent("vacation-snapshot.json"))
        #expect(service.getCachedSnapshot() == nil)
    }

    @Test("cached file is excluded from backups and uses file protection")
    func cacheFileProtectionAndBackupExclusion() throws {
        let dir = makeTempDir()
        let service = VacationCacheService(containerURL: dir)
        #expect(service.activate(scope: try makeScope("https://api.example.test/api/prod")))
        service.cache(makeSnapshot())

        let cacheDir = dir.appendingPathComponent("vacation-cache", isDirectory: true)
        let fileURL = cacheDir.appendingPathComponent("vacation-snapshot.json")
        let values = try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
        #if os(iOS)
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        #expect(attributes[.protectionKey] as? FileProtectionType == .completeUntilFirstUserAuthentication)
        #endif
    }
}
