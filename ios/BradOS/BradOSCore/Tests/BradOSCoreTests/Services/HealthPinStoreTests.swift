import Foundation
import Testing
@testable import BradOSCore

@Suite("Health pin store")
@MainActor
struct HealthPinStoreTests {
    private let scope = HealthExplorerScope(
        installationIdentifier: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
        apiEnvironment: "https://example.test/api/dev"
    )

    @Test("defaults are weight, sleep, HRV, and resting heart rate in order")
    func defaults() {
        let store = HealthPinStore(scope: scope, userDefaults: MockUserDefaults())
        #expect(store.pins == [.weight, .sleep, .hrv, .restingHeartRate])
        #expect(HealthPinStore.defaultPins == [.weight, .sleep, .hrv, .restingHeartRate])
    }

    @Test("add, remove, reorder, and toggle normalize duplicates")
    func editing() {
        let store = HealthPinStore(scope: scope, userDefaults: MockUserDefaults())
        store.addPin(.steps)
        store.addPin(.steps)
        #expect(store.pins == [.weight, .sleep, .hrv, .restingHeartRate, .steps])

        store.movePin(.steps, to: 1)
        #expect(store.pins == [.weight, .steps, .sleep, .hrv, .restingHeartRate])

        store.movePin(fromOffsets: IndexSet(integer: 0), toOffset: 5)
        #expect(store.pins == [.steps, .sleep, .hrv, .restingHeartRate, .weight])

        store.removePin(.hrv)
        #expect(!store.pins.contains(.hrv))
        store.togglePin(.hrv)
        #expect(store.pins.last == .hrv)
    }

    @Test("pin preferences persist per installation and API environment")
    func persistenceAndScope() {
        let userDefaults = MockUserDefaults()
        let first = HealthPinStore(scope: scope, userDefaults: userDefaults)
        first.setPins([.steps, .weight, .sleep])

        let reloaded = HealthPinStore(scope: scope, userDefaults: userDefaults)
        #expect(reloaded.pins == [.steps, .weight, .sleep])

        let otherEnvironment = HealthPinStore(
            scope: HealthExplorerScope(
                installationIdentifier: scope.installationIdentifier,
                apiEnvironment: "https://example.test/api/prod"
            ),
            userDefaults: userDefaults
        )
        #expect(otherEnvironment.pins == HealthPinStore.defaultPins)

        let otherInstallation = HealthPinStore(
            scope: HealthExplorerScope(
                installationIdentifier: "d476fc9b-2c9e-46a4-bb73-90806b9256d4",
                apiEnvironment: scope.apiEnvironment
            ),
            userDefaults: userDefaults
        )
        #expect(otherInstallation.pins == HealthPinStore.defaultPins)
    }

    @Test("an explicit empty list persists and reset restores defaults")
    func emptyAndReset() {
        let userDefaults = MockUserDefaults()
        let store = HealthPinStore(scope: scope, userDefaults: userDefaults)
        store.setPins([])
        #expect(store.pins.isEmpty)
        #expect(HealthPinStore(scope: scope, userDefaults: userDefaults).pins.isEmpty)

        store.resetToDefaults()
        #expect(store.pins == HealthPinStore.defaultPins)
    }

    @Test("corrupt persisted preferences fall back to defaults")
    func corruptFallback() {
        let userDefaults = MockUserDefaults()
        let key = "brados.health.pins.\(scope.storageToken)"
        userDefaults.set(Data("not-json".utf8), forKey: key)
        let store = HealthPinStore(scope: scope, userDefaults: userDefaults)
        #expect(store.pins == HealthPinStore.defaultPins)
    }
}
