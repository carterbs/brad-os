import Foundation
import Testing
@testable import Brad_OS

@MainActor
@Suite("Phone workout HealthKit recorder")
struct PhoneWorkoutHealthRecorderTests {
    @Test("saves a phone-owned workout with original timestamps")
    func savesWorkoutWithOriginalTimestamps() async throws {
        let store = MockPhoneWorkoutHealthStore()
        let recorder = PhoneWorkoutHealthRecorder(store: store)
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let endedAt = startedAt.addingTimeInterval(1_800)

        try await recorder.recordWorkout(
            workoutId: "synthetic-workout-a",
            startedAt: startedAt,
            endedAt: endedAt
        )

        let saved = try #require(store.savedWorkouts.first)
        #expect(store.savedWorkouts.count == 1)
        #expect(saved.startedAt == startedAt)
        #expect(saved.endedAt == endedAt)
        #expect(UUID(uuidString: saved.externalUUID) != nil)
    }

    @Test("uses a stable external UUID across retries")
    func stableExternalUUIDForRetries() async throws {
        #expect(
            PhoneWorkoutHealthRecorder.externalUUID(for: "synthetic-workout-a")
                == PhoneWorkoutHealthRecorder.externalUUID(for: "synthetic-workout-a")
        )
        #expect(
            PhoneWorkoutHealthRecorder.externalUUID(for: "synthetic-workout-a")
                != PhoneWorkoutHealthRecorder.externalUUID(for: "synthetic-workout-b")
        )
        let store = MockPhoneWorkoutHealthStore()
        let recorder = PhoneWorkoutHealthRecorder(store: store)
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)

        try await recorder.recordWorkout(
            workoutId: "synthetic-workout-a",
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(60)
        )
        try await recorder.recordWorkout(
            workoutId: "synthetic-workout-b",
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(60)
        )

        #expect(store.savedWorkouts.count == 2)
        #expect(store.savedWorkouts[0].externalUUID != store.savedWorkouts[1].externalUUID)
    }

    @Test("skips saving when HealthKit already contains the external UUID")
    func skipsDuplicateWorkout() async throws {
        let store = MockPhoneWorkoutHealthStore()
        store.existingExternalUUIDs = ["existing"]
        let recorder = PhoneWorkoutHealthRecorder(store: store)
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
        store.alwaysReportExisting = true

        try await recorder.recordWorkout(
            workoutId: "synthetic-workout-a",
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(60)
        )

        #expect(store.savedWorkouts.isEmpty)
        #expect(store.hasWorkoutCallCount == 1)
    }

    @Test("requests authorization once before saving when undetermined")
    func requestsAuthorizationBeforeSaving() async throws {
        let store = MockPhoneWorkoutHealthStore()
        store.authorization = .notDetermined
        store.authorizationAfterRequest = .authorized
        let recorder = PhoneWorkoutHealthRecorder(store: store)
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)

        try await recorder.recordWorkout(
            workoutId: "synthetic-workout-a",
            startedAt: startedAt,
            endedAt: startedAt.addingTimeInterval(60)
        )

        #expect(store.requestAuthorizationCallCount == 1)
        #expect(store.savedWorkouts.count == 1)
    }

    @Test("denied authorization fails without saving or losing the caller's journal")
    func deniedAuthorizationFailsClosed() async throws {
        let store = MockPhoneWorkoutHealthStore()
        store.authorization = .denied
        let recorder = PhoneWorkoutHealthRecorder(store: store)
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)

        await #expect(throws: PhoneWorkoutHealthRecorderError.authorizationDenied) {
            try await recorder.recordWorkout(
                workoutId: "synthetic-workout-a",
                startedAt: startedAt,
                endedAt: startedAt.addingTimeInterval(60)
            )
        }
        #expect(store.savedWorkouts.isEmpty)
    }

    @Test("unavailable HealthKit fails without attempting a save")
    func unavailableHealthKitFailsClosed() async {
        let store = MockPhoneWorkoutHealthStore()
        store.available = false
        let recorder = PhoneWorkoutHealthRecorder(store: store)

        await #expect(throws: PhoneWorkoutHealthRecorderError.unavailable) {
            try await recorder.recordWorkout(
                workoutId: "synthetic-workout-a",
                startedAt: Date(),
                endedAt: Date()
            )
        }
        #expect(store.savedWorkouts.isEmpty)
    }

    @Test("rejects an end timestamp before the start timestamp")
    func rejectsInvalidInterval() async {
        let store = MockPhoneWorkoutHealthStore()
        let recorder = PhoneWorkoutHealthRecorder(store: store)
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)

        await #expect(throws: PhoneWorkoutHealthRecorderError.invalidInterval) {
            try await recorder.recordWorkout(
                workoutId: "synthetic-workout-a",
                startedAt: startedAt,
                endedAt: startedAt.addingTimeInterval(-1)
            )
        }
        #expect(store.savedWorkouts.isEmpty)
    }

    @Test("store save errors become a retryable recorder failure")
    func mapsSaveFailure() async {
        let store = MockPhoneWorkoutHealthStore()
        store.saveError = MockHealthStoreError.failed
        let recorder = PhoneWorkoutHealthRecorder(store: store)
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)

        await #expect(throws: PhoneWorkoutHealthRecorderError.saveFailed) {
            try await recorder.recordWorkout(
                workoutId: "synthetic-workout-a",
                startedAt: startedAt,
                endedAt: startedAt.addingTimeInterval(60)
            )
        }
    }
}

private enum MockHealthStoreError: Error {
    case failed
}

@MainActor
private final class MockPhoneWorkoutHealthStore: PhoneWorkoutHealthStoring {
    struct SavedWorkout {
        let externalUUID: String
        let startedAt: Date
        let endedAt: Date
    }

    var available = true
    var authorization: PhoneWorkoutHealthAuthorization = .authorized
    var authorizationAfterRequest: PhoneWorkoutHealthAuthorization = .authorized
    var existingExternalUUIDs: Set<String> = []
    var alwaysReportExisting = false
    var saveError: Error?
    var requestAuthorizationCallCount = 0
    var hasWorkoutCallCount = 0
    var savedWorkouts: [SavedWorkout] = []

    var isAvailable: Bool { available }

    func authorizationStatus() -> PhoneWorkoutHealthAuthorization {
        available ? authorization : .unavailable
    }

    func requestAuthorization() async throws {
        requestAuthorizationCallCount += 1
        authorization = authorizationAfterRequest
    }

    func hasWorkout(externalUUID: String) async throws -> Bool {
        hasWorkoutCallCount += 1
        return alwaysReportExisting || existingExternalUUIDs.contains(externalUUID)
    }

    func saveWorkout(externalUUID: String, startedAt: Date, endedAt: Date) async throws {
        if let saveError {
            throw saveError
        }
        savedWorkouts.append(SavedWorkout(
            externalUUID: externalUUID,
            startedAt: startedAt,
            endedAt: endedAt
        ))
    }
}
