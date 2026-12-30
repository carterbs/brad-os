import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@Suite("Phone workout HealthKit effect store")
struct PhoneWorkoutHealthEffectStoreTests {
    @Test("round-trips a pending effect within its scope")
    func roundTripsEffect() throws {
        let storage = OfflineWorkoutMemoryStorage()
        let store = PhoneWorkoutHealthEffectStore(storage: storage)
        let effect = makeEffect()

        try store.save(effect)

        #expect(try store.effect(attemptId: effect.attemptId, scopeId: effect.scopeId) == effect)
    }

    @Test("corrupt storage fails closed without erasing bytes")
    func corruptStorageFailsClosed() throws {
        let raw = Data("corrupt".utf8)
        let storage = OfflineWorkoutMemoryStorage(data: raw)
        let store = PhoneWorkoutHealthEffectStore(storage: storage)

        #expect(throws: Error.self) {
            _ = try store.allEffects()
        }
        #expect(storage.rawData() == raw)
    }

    private func makeEffect() -> PhoneWorkoutHealthEffect {
        PhoneWorkoutHealthEffect(
            effectId: "healthKit:attempt-a",
            scopeId: "scope-a",
            workoutId: "workout-a",
            attemptId: "attempt-a",
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            endedAt: nil,
            state: .pending,
            errorCategory: nil,
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }
}
