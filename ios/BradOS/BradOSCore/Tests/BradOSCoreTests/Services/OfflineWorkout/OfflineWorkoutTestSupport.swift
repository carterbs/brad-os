import Foundation
import Testing
@testable import BradOSCore

final class OfflineWorkoutTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ date: Date = OfflineWorkoutTestFixtures.baseDate) {
        self.current = date
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }

    var provider: @Sendable () -> Date {
        { [self] in now() }
    }
}

enum OfflineWorkoutTestFixtures {
    static let baseDate = Date(timeIntervalSince1970: 1_800_000_000)
    static let workoutId = "workout-synthetic-001"
    static let exerciseOneId = "exercise-synthetic-bench"
    static let exerciseTwoId = "exercise-synthetic-row"
    static let setOneId = "set-synthetic-001"
    static let setTwoId = "set-synthetic-002"
    static let setThreeId = "set-synthetic-003"

    static func scope(
        installationId: String = "11111111-1111-1111-1111-111111111111",
        environment: String = "https://api.example.test/api/dev",
        pairingEpoch: String = "22222222-2222-2222-2222-222222222222",
        accountId: String? = "account-synthetic"
    ) throws -> OfflineWorkoutScope {
        try #require(OfflineWorkoutScope(
            installationId: installationId,
            environment: environment,
            pairingEpoch: pairingEpoch,
            accountId: accountId
        ))
    }

    static func package(
        scope: OfflineWorkoutScope,
        workoutId: String = workoutId,
        expiresAt: Date? = nil,
        generatedAt: Date = baseDate
    ) -> OfflineWorkoutPackage {
        OfflineWorkoutPackage(
            packageId: "package-\(workoutId)",
            workoutId: workoutId,
            mesocycleId: "meso-synthetic",
            planDayId: "plan-day-synthetic",
            planRevision: 3,
            weekNumber: 2,
            scheduledLocalDate: "2027-01-15",
            scheduledTimeZone: "America/New_York",
            generatedAt: generatedAt,
            expiresAt: expiresAt,
            sourceScope: scope,
            exercises: [
                OfflineWorkoutPackageExercise(
                    exerciseId: exerciseOneId,
                    name: "Synthetic Bench",
                    order: 0,
                    restSeconds: 90,
                    weightIncrement: 5,
                    weightUnit: "lb",
                    warmupSets: [
                        OfflineWorkoutWarmupSet(warmupNumber: 1, targetReps: 10, targetWeight: 45)
                    ],
                    sets: [
                        OfflineWorkoutPackageSet(
                            id: setOneId,
                            exerciseId: exerciseOneId,
                            setNumber: 1,
                            targetReps: 10,
                            targetWeight: 135,
                            weightUnit: "lb"
                        ),
                        OfflineWorkoutPackageSet(
                            id: setTwoId,
                            exerciseId: exerciseOneId,
                            setNumber: 2,
                            targetReps: 10,
                            targetWeight: 135,
                            weightUnit: "lb"
                        )
                    ]
                ),
                OfflineWorkoutPackageExercise(
                    exerciseId: exerciseTwoId,
                    name: "Synthetic Row",
                    order: 1,
                    restSeconds: 60,
                    weightIncrement: 5,
                    weightUnit: "lb",
                    sets: [
                        OfflineWorkoutPackageSet(
                            id: setThreeId,
                            exerciseId: exerciseTwoId,
                            setNumber: 1,
                            targetReps: 8,
                            targetWeight: 100,
                            weightUnit: "lb"
                        )
                    ]
                )
            ]
        )
    }

    static func makeStore(
        scope: OfflineWorkoutScope,
        storage: OfflineWorkoutMemoryStorage = OfflineWorkoutMemoryStorage(),
        deviceId: String = "device-phone",
        clock: OfflineWorkoutTestClock = OfflineWorkoutTestClock()
    ) -> OfflineWorkoutStore {
        OfflineWorkoutStore(
            scope: scope,
            localDeviceId: deviceId,
            storage: storage,
            replayPolicy: OfflineWorkoutReplayPolicy(
                baseDelay: 10,
                maxDelay: 60,
                jitterFraction: 0,
                maxBatchSize: 20
            ),
            nowProvider: clock.provider,
            jitterProvider: { _ in 0.5 }
        )
    }

    static func startedAttempt(
        scope: OfflineWorkoutScope,
        storage: OfflineWorkoutMemoryStorage = OfflineWorkoutMemoryStorage(),
        deviceId: String = "device-phone",
        clock: OfflineWorkoutTestClock = OfflineWorkoutTestClock()
    ) async throws -> (store: OfflineWorkoutStore, snapshot: OfflineWorkoutAttemptSnapshot) {
        let store = makeStore(scope: scope, storage: storage, deviceId: deviceId, clock: clock)
        _ = try await store.storePackage(package(scope: scope), verifiedAt: clock.now())
        let result = try await store.startAttempt(workoutId: workoutId)
        return (store, result.snapshot)
    }

    static func logDraft(
        setId: String = setOneId,
        exerciseId: String = exerciseOneId,
        reps: Int = 9,
        weight: Double = 140,
        timestamp: Date = baseDate.addingTimeInterval(60)
    ) -> OfflineWorkoutOperationDraft {
        OfflineWorkoutOperationDraft(
            operationId: UUID().uuidString.lowercased(),
            kind: .logSet,
            payload: OfflineWorkoutOperationPayload(
                exerciseId: exerciseId,
                setId: setId,
                actualReps: reps,
                actualWeight: weight,
                status: .completed
            ),
            clientTimestamp: timestamp
        )
    }

    static func completeDraft(
        confirmedRemainingSets: Bool = true,
        timestamp: Date = baseDate.addingTimeInterval(600)
    ) -> OfflineWorkoutOperationDraft {
        OfflineWorkoutOperationDraft(
            operationId: UUID().uuidString.lowercased(),
            kind: .complete,
            payload: OfflineWorkoutOperationPayload(
                confirmedRemainingSets: confirmedRemainingSets,
                completedAt: timestamp
            ),
            clientTimestamp: timestamp
        )
    }

    static func expectStoreError(
        _ expected: OfflineWorkoutStoreError,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            Issue.record("Expected \(expected) but no error was thrown")
        } catch let error as OfflineWorkoutStoreError {
            #expect(error == expected)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}
