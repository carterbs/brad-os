import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@Suite("Offline workout phone scope")
struct OfflineWorkoutPhoneScopeTests {
    @Test("pairing epoch is stable until explicitly rotated")
    func pairingEpochIsStableUntilRotated() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-workout-scope-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OfflineWorkoutPairingEpochStore(containerURL: directory)

        let first = try #require(store.currentEpoch())
        let repeated = try #require(store.currentEpoch())
        let rotated = try #require(store.rotateEpoch())

        #expect(first == repeated)
        #expect(rotated != first)
        #expect(UUID(uuidString: first) != nil)
        #expect(UUID(uuidString: rotated) != nil)
    }

    @Test("scope changes with environment and pairing epoch")
    func scopeChangesAcrossEnvironmentAndPairing() throws {
        let installation = "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b"
        let productionURL = try #require(URL(string: "https://api.example.test/api/prod"))
        let developmentURL = try #require(URL(string: "https://api.example.test/api/dev"))
        let production = try #require(OfflineWorkoutScope(
            installationId: installation,
            apiBaseURL: productionURL,
            pairingEpoch: "pairing-a"
        ))
        let development = try #require(OfflineWorkoutScope(
            installationId: installation,
            apiBaseURL: developmentURL,
            pairingEpoch: "pairing-a"
        ))
        let repaired = try #require(OfflineWorkoutScope(
            installationId: installation,
            apiBaseURL: productionURL,
            pairingEpoch: "pairing-b"
        ))

        #expect(production.identifier != development.identifier)
        #expect(production.identifier != repaired.identifier)
        #expect(production.environment == "https://api.example.test/api/prod")
        #expect(production.pairingEpoch == "pairing-a")
    }
}
