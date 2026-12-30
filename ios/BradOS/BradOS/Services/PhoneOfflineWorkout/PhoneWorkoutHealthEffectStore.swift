import Foundation
import BradOSCore

struct PhoneWorkoutHealthEffect: Codable, Equatable, Sendable {
    enum State: String, Codable, Equatable, Sendable {
        case pending
        case completed
        case failed
        case delegatedToWatch
    }

    let effectId: String
    let scopeId: String
    let workoutId: String
    let attemptId: String
    let startedAt: Date
    var endedAt: Date?
    var state: State
    var errorCategory: String?
    var updatedAt: Date
}

/// Protected phone-side ledger for the HealthKit effect of locally recorded workouts.
final class PhoneWorkoutHealthEffectStore: @unchecked Sendable {
    private let storage: OfflineWorkoutStorage?
    private let lock = NSLock()

    init(storage: OfflineWorkoutStorage? = nil) {
        if let storage {
            self.storage = storage
        } else {
            self.storage = try? OfflineWorkoutFileStorage(fileName: "phone-health-effects.json")
        }
    }

    func save(_ effect: PhoneWorkoutHealthEffect) throws {
        lock.lock()
        defer { lock.unlock() }
        var effects = try loadEffects()
        effects[key(attemptId: effect.attemptId, scopeId: effect.scopeId)] = effect
        try persist(effects)
    }

    func effect(attemptId: String, scopeId: String) throws -> PhoneWorkoutHealthEffect? {
        lock.lock()
        defer { lock.unlock() }
        return try loadEffects()[key(attemptId: attemptId, scopeId: scopeId)]
    }

    func allEffects() throws -> [PhoneWorkoutHealthEffect] {
        lock.lock()
        defer { lock.unlock() }
        return try loadEffects().values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
            return lhs.effectId < rhs.effectId
        }
    }

    func remove(attemptId: String, scopeId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var effects = try loadEffects()
        guard effects.removeValue(forKey: key(attemptId: attemptId, scopeId: scopeId)) != nil else {
            return
        }
        try persist(effects)
    }

    private func loadEffects() throws -> [String: PhoneWorkoutHealthEffect] {
        guard let storage else { throw OfflineWorkoutStorageError.readFailed }
        guard let data = try storage.load() else { return [:] }
        do {
            return try OfflineWorkoutWireCoding.decode(
                [String: PhoneWorkoutHealthEffect].self,
                from: data
            )
        } catch {
            throw OfflineWorkoutStorageError.readFailed
        }
    }

    private func persist(_ effects: [String: PhoneWorkoutHealthEffect]) throws {
        guard let storage else { throw OfflineWorkoutStorageError.writeFailed }
        try storage.save(OfflineWorkoutWireCoding.encode(effects))
    }

    private func key(attemptId: String, scopeId: String) -> String {
        "\(scopeId):\(attemptId)"
    }
}
