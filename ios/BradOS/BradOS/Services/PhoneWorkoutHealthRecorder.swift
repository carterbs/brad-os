import CryptoKit
import Foundation
import HealthKit

enum PhoneWorkoutHealthAuthorization: Equatable, Sendable {
    case unavailable
    case notDetermined
    case authorized
    case denied
}

enum PhoneWorkoutHealthRecorderError: Error, LocalizedError, Equatable {
    case unavailable
    case authorizationDenied
    case authorizationRequestFailed
    case invalidInterval
    case saveFailed

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Apple Health is unavailable on this device."
        case .authorizationDenied:
            return "Apple Health permission is off. The workout is still saved in Brad OS."
        case .authorizationRequestFailed:
            return "Brad OS could not request Apple Health access. The workout is still saved locally."
        case .invalidInterval:
            return "The workout end time is earlier than its start time."
        case .saveFailed:
            return "Apple Health could not save the workout. Brad OS will keep it for retry."
        }
    }
}

@MainActor
protocol PhoneWorkoutHealthStoring: AnyObject {
    var isAvailable: Bool { get }
    func authorizationStatus() -> PhoneWorkoutHealthAuthorization
    func requestAuthorization() async throws
    func hasWorkout(externalUUID: String) async throws -> Bool
    func saveWorkout(externalUUID: String, startedAt: Date, endedAt: Date) async throws
}

@MainActor
protocol PhoneWorkoutHealthRecording: AnyObject {
    var isAvailable: Bool { get }
    func authorizationStatus() -> PhoneWorkoutHealthAuthorization
    func requestAuthorization() async throws
    func recordWorkout(workoutId: String, startedAt: Date, endedAt: Date) async throws
}

@MainActor
final class PhoneWorkoutHealthRecorder: PhoneWorkoutHealthRecording {
    private let store: any PhoneWorkoutHealthStoring

    init(store: (any PhoneWorkoutHealthStoring)? = nil) {
        self.store = store ?? HealthKitPhoneWorkoutStore()
    }

    var isAvailable: Bool { store.isAvailable }

    func authorizationStatus() -> PhoneWorkoutHealthAuthorization {
        store.isAvailable ? store.authorizationStatus() : .unavailable
    }

    func requestAuthorization() async throws {
        guard store.isAvailable else { throw PhoneWorkoutHealthRecorderError.unavailable }
        do {
            try await store.requestAuthorization()
        } catch {
            throw PhoneWorkoutHealthRecorderError.authorizationRequestFailed
        }
    }

    func recordWorkout(workoutId: String, startedAt: Date, endedAt: Date) async throws {
        guard store.isAvailable else { throw PhoneWorkoutHealthRecorderError.unavailable }
        guard endedAt >= startedAt else { throw PhoneWorkoutHealthRecorderError.invalidInterval }
        if store.authorizationStatus() == .notDetermined {
            try await requestAuthorization()
        }
        guard store.authorizationStatus() == .authorized else {
            throw PhoneWorkoutHealthRecorderError.authorizationDenied
        }

        let externalUUID = Self.externalUUID(for: workoutId).uuidString.lowercased()
        do {
            guard try await store.hasWorkout(externalUUID: externalUUID) == false else { return }
            try await store.saveWorkout(
                externalUUID: externalUUID,
                startedAt: startedAt,
                endedAt: endedAt
            )
        } catch {
            throw PhoneWorkoutHealthRecorderError.saveFailed
        }
    }

    /// HealthKit's external UUID must stay stable across retries, even when a server ID is not a UUID.
    static func externalUUID(for workoutId: String) -> UUID {
        if let existing = UUID(uuidString: workoutId) {
            return existing
        }
        let digest = Array(SHA256.hash(data: Data(workoutId.utf8)).prefix(16))
        return UUID(uuid: (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        ))
    }
}

@MainActor
final class HealthKitPhoneWorkoutStore: PhoneWorkoutHealthStoring {
    private let healthStore: HKHealthStore

    init(healthStore: HKHealthStore = HKHealthStore()) {
        self.healthStore = healthStore
    }

    var isAvailable: Bool {
        !SyntheticQAConfiguration.isEnabled && HKHealthStore.isHealthDataAvailable()
    }

    func authorizationStatus() -> PhoneWorkoutHealthAuthorization {
        guard isAvailable else { return .unavailable }
        switch healthStore.authorizationStatus(for: .workoutType()) {
        case .sharingAuthorized:
            return .authorized
        case .sharingDenied:
            return .denied
        case .notDetermined:
            return .notDetermined
        @unknown default:
            return .denied
        }
    }

    func requestAuthorization() async throws {
        guard isAvailable else { throw PhoneWorkoutHealthRecorderError.unavailable }
        try await healthStore.requestAuthorization(
            toShare: Set<HKSampleType>([HKObjectType.workoutType()]),
            read: []
        )
    }

    func hasWorkout(externalUUID: String) async throws -> Bool {
        let predicate = HKQuery.predicateForObjects(
            withMetadataKey: HKMetadataKeyExternalUUID,
            allowedValues: [externalUUID]
        )
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: .workoutType(),
                predicate: predicate,
                limit: 1,
                sortDescriptors: nil
            ) { _, samples, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                continuation.resume(returning: samples?.isEmpty == false)
            }
            healthStore.execute(query)
        }
    }

    func saveWorkout(externalUUID: String, startedAt: Date, endedAt: Date) async throws {
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .traditionalStrengthTraining
        configuration.locationType = .indoor
        let builder = HKWorkoutBuilder(
            healthStore: healthStore,
            configuration: configuration,
            device: nil
        )
        try await builder.beginCollection(at: startedAt)
        try await builder.addMetadata([HKMetadataKeyExternalUUID: externalUUID])
        try await builder.endCollection(at: endedAt)
        _ = try await finish(builder)
    }

    private func finish(_ builder: HKWorkoutBuilder) async throws -> HKWorkout? {
        try await withCheckedThrowingContinuation { continuation in
            builder.finishWorkout { workout, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: workout)
                }
            }
        }
    }
}
