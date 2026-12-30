import Foundation
import Testing
@testable import BradOSCore

@Suite("Equipment setup cache")
struct EquipmentSetupCacheServiceTests {
    private let installationID = "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b"

    private func makeScope(
        url: String = "https://api.example.test/api/dev",
        installation: String? = nil,
        pairing: String? = "pairing-1"
    ) throws -> EquipmentSetupCacheScope {
        let baseURL = try #require(URL(string: url))
        return try #require(EquipmentSetupCacheScope(
            installationIdentifier: installation ?? installationID,
            apiBaseURL: baseURL,
            pairingIdentifier: pairing
        ))
    }

    private func makeTempDir() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeExercise(
        id: String,
        name: String = "Cable Row",
        setup: EquipmentSetup?
    ) -> Exercise {
        Exercise(
            id: id,
            name: name,
            weightIncrement: 5,
            isCustom: true,
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 200),
            equipmentSetup: setup
        )
    }

    private func makeSetup(revision: Int = 1) -> EquipmentSetup {
        EquipmentSetup(
            schemaVersion: 1,
            revision: revision,
            equipmentLabel: "Arcadia",
            cues: [EquipmentSetupCue(id: "cue-1", label: "Pulley", value: "low mark")],
            updatedAt: Date(timeIntervalSince1970: 300)
        )
    }

    @Test("scope separates installation, environment, and pairing and rejects invalid inputs")
    func scopeBoundaries() throws {
        let base = try #require(URL(string: "https://API.example.test/api/dev/"))
        let equivalent = try #require(URL(string: "https://api.example.test/api/dev"))
        let production = try #require(URL(string: "https://api.example.test/api/prod"))
        let userInfo = try #require(URL(string: "https://user:pass@api.example.test/api/dev"))
        let query = try #require(URL(string: "https://api.example.test/api/dev?token=secret"))

        let first = try #require(EquipmentSetupCacheScope(
            installationIdentifier: installationID,
            apiBaseURL: base,
            pairingIdentifier: "pairing-1"
        ))
        let same = try #require(EquipmentSetupCacheScope(
            installationIdentifier: installationID.uppercased(),
            apiBaseURL: equivalent,
            pairingIdentifier: "pairing-1"
        ))
        let otherEnvironment = try #require(EquipmentSetupCacheScope(
            installationIdentifier: installationID,
            apiBaseURL: production,
            pairingIdentifier: "pairing-1"
        ))
        let otherInstallation = try #require(EquipmentSetupCacheScope(
            installationIdentifier: "d476fc9b-2c9e-46a4-bb73-90806b9256d4",
            apiBaseURL: equivalent,
            pairingIdentifier: "pairing-1"
        ))
        let otherPairing = try #require(EquipmentSetupCacheScope(
            installationIdentifier: installationID,
            apiBaseURL: equivalent,
            pairingIdentifier: "pairing-2"
        ))

        #expect(first == same)
        #expect(first.identifier != otherEnvironment.identifier)
        #expect(first.identifier != otherInstallation.identifier)
        #expect(first.identifier != otherPairing.identifier)
        #expect(EquipmentSetupCacheScope(
            installationIdentifier: "not-a-uuid",
            apiBaseURL: equivalent,
            pairingIdentifier: "pairing-1"
        ) == nil)
        #expect(EquipmentSetupCacheScope(
            installationIdentifier: installationID,
            apiBaseURL: userInfo,
            pairingIdentifier: "pairing-1"
        ) == nil)
        #expect(EquipmentSetupCacheScope(
            installationIdentifier: installationID,
            apiBaseURL: query,
            pairingIdentifier: "pairing-1"
        ) == nil)
        #expect(EquipmentSetupCacheScope(
            installationIdentifier: installationID,
            apiBaseURL: equivalent,
            pairingIdentifier: "pairing\u{0000}id"
        ) == nil)
    }

    @Test("persists only scoped setup text and distinguishes no setup from never cached")
    func persistsScopedTextProjection() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let scope = try makeScope()
        let verifiedAt = Date(timeIntervalSince1970: 1_000)
        let service = EquipmentSetupCacheService(containerURL: dir, scope: scope)
        let cableRow = makeExercise(id: "exercise-cable", name: "Secret Exercise Name", setup: makeSetup())
        let bench = makeExercise(id: "exercise-bench", name: "Secret Bench", setup: nil)

        service.cache([cableRow, bench], verifiedAt: verifiedAt)

        let reloaded = EquipmentSetupCacheService(containerURL: dir, scope: scope)
        let cableRecord = try #require(reloaded.cachedRecord(for: "exercise-cable"))
        let benchRecord = try #require(reloaded.cachedRecord(for: "exercise-bench"))
        #expect(cableRecord.setup == makeSetup())
        #expect(cableRecord.verifiedAt == verifiedAt)
        #expect(benchRecord.setup == nil)
        #expect(benchRecord.verifiedAt == verifiedAt)
        #expect(reloaded.cachedRecord(for: "exercise-never-cached") == nil)

        let differentScope = EquipmentSetupCacheService(
            containerURL: dir,
            scope: try makeScope(url: "https://api.example.test/api/prod")
        )
        #expect(differentScope.cachedRecord(for: "exercise-cable") == nil)

        let cacheJSON = try allCacheFiles(in: dir)
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            .joined()
        #expect(cacheJSON.contains("Arcadia"))
        #expect(!cacheJSON.contains("Secret Exercise Name"))
        #expect(!cacheJSON.contains("Secret Bench"))
    }

    @Test("single exercise cache updates preserve other records and removal deletes recordings")
    func updatesAndRemoval() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = EquipmentSetupCacheService(containerURL: dir, scope: try makeScope())
        service.cache(makeExercise(id: "exercise-a", setup: makeSetup(revision: 1)), verifiedAt: Date(timeIntervalSince1970: 1))
        service.cache(makeExercise(id: "exercise-b", setup: makeSetup(revision: 2)), verifiedAt: Date(timeIntervalSince1970: 2))
        service.cache(makeExercise(id: "exercise-a", setup: nil), verifiedAt: Date(timeIntervalSince1970: 3))

        #expect(service.cachedRecord(for: "exercise-a")?.setup == nil)
        #expect(service.cachedRecord(for: "exercise-a")?.verifiedAt == Date(timeIntervalSince1970: 3))
        #expect(service.cachedRecord(for: "exercise-b")?.setup?.revision == 2)

        service.remove(exerciseId: "exercise-b")
        #expect(service.cachedRecord(for: "exercise-b") == nil)
        #expect(service.cachedRecord(for: "exercise-a") != nil)
    }

    @Test("corrupt cache data fails closed and is discarded")
    func corruptCacheIsDiscarded() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = EquipmentSetupCacheService(containerURL: dir, scope: try makeScope())
        service.cache(makeExercise(id: "exercise-a", setup: makeSetup()), verifiedAt: Date())
        let cacheFile = try #require(try allCacheFiles(in: dir).first)
        try Data("not-json".utf8).write(to: cacheFile)

        let reloaded = EquipmentSetupCacheService(containerURL: dir, scope: try makeScope())

        #expect(reloaded.cachedRecord(for: "exercise-a") == nil)
        #expect(!FileManager.default.fileExists(atPath: cacheFile.path))
    }

    @Test("cache files are excluded from backups and use file protection")
    func cacheFilesArePrivate() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = EquipmentSetupCacheService(containerURL: dir, scope: try makeScope())
        service.cache(makeExercise(id: "exercise-a", setup: makeSetup()), verifiedAt: Date())
        let cacheFile = try #require(try allCacheFiles(in: dir).first)
        let values = try cacheFile.resourceValues(forKeys: [.isExcludedFromBackupKey])

        #expect(values.isExcludedFromBackup == true)
        #if os(iOS)
        let attributes = try FileManager.default.attributesOfItem(atPath: cacheFile.path)
        let protection = attributes[.protectionKey] as? String
        #if targetEnvironment(simulator)
        #expect(protection == FileProtectionType.completeUntilFirstUserAuthentication.rawValue || protection == nil)
        #else
        #expect(protection == FileProtectionType.completeUntilFirstUserAuthentication.rawValue)
        #endif
        #endif
    }

    @Test("a missing scope never reads or writes disk cache")
    func missingScopeIsNoop() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = EquipmentSetupCacheService(containerURL: dir, scope: nil)
        service.cache(makeExercise(id: "exercise-a", setup: makeSetup()), verifiedAt: Date())

        #expect(service.cachedRecord(for: "exercise-a") == nil)
        #expect(try allCacheFiles(in: dir).isEmpty)
        #expect(NoopEquipmentSetupCache().cachedRecord(for: "exercise-a") == nil)
    }

    private func allCacheFiles(in directory: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "json" }
    }
}
