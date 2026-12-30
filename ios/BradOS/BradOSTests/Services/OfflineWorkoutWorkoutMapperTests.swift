import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@Suite("Offline workout Workout mapper")
struct OfflineWorkoutWorkoutMapperTests {
    @Test("pending package maps frozen targets, warmups and exercise order")
    func mapsPendingPackage() throws {
        let package = try makePackage()

        let workout = OfflineWorkoutWorkoutMapper.pendingWorkout(
            from: package,
            planDayName: "Lower A"
        )

        #expect(workout.id == "workout-a")
        #expect(workout.status == .pending)
        #expect(workout.planDayName == "Lower A")
        #expect(workout.weekNumber == 2)
        #expect(workout.exercises?.map(\.exerciseId) == ["bench", "row"])
        let bench = try #require(workout.exercises?.first)
        #expect(bench.sets.map(\.id) == ["bench-1", "bench-2"])
        #expect(bench.sets.first?.targetWeight == 100)
        #expect(bench.sets.first?.targetReps == 8)
        #expect(bench.warmupSets.count == 2)
        #expect(bench.restSeconds == 120)
        #expect(bench.totalSets == 2)
        #expect(bench.completedSets == 0)
    }

    @Test("attempt projection maps actuals, skips, removed sets and session order")
    func mapsAttemptProjection() throws {
        let package = try makePackage()
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let endedAt = startedAt.addingTimeInterval(1_200)
        let projection = OfflineWorkoutAttemptProjection(
            attemptId: "attempt-a",
            workoutId: "workout-a",
            status: .completedLocally,
            exerciseOrder: ["row", "bench"],
            exercises: [
                OfflineWorkoutProjectedExercise(
                    exerciseId: "row",
                    name: "Row",
                    order: 0,
                    restSeconds: 90,
                    sets: [
                        OfflineWorkoutProjectedSet(
                            id: "row-1", exerciseId: "row", setNumber: 1,
                            targetReps: 10, targetWeight: 80, status: .skipped
                        )
                    ]
                ),
                OfflineWorkoutProjectedExercise(
                    exerciseId: "bench",
                    name: "Bench Press",
                    order: 1,
                    restSeconds: 120,
                    warmupSets: [
                        OfflineWorkoutWarmupSet(warmupNumber: 1, targetReps: 8, targetWeight: 40)
                    ],
                    sets: [
                        OfflineWorkoutProjectedSet(
                            id: "bench-1", exerciseId: "bench", setNumber: 1,
                            targetReps: 8, targetWeight: 100, actualReps: 9,
                            actualWeight: 107.5, status: .completed,
                            completedAt: endedAt
                        ),
                        OfflineWorkoutProjectedSet(
                            id: "bench-removed", exerciseId: "bench", setNumber: 2,
                            targetReps: 8, targetWeight: 100, isRemoved: true
                        ),
                        OfflineWorkoutProjectedSet(
                            id: "bench-extra", exerciseId: "bench", setNumber: 3,
                            targetReps: 8, targetWeight: 100, isSessionOnly: true,
                            status: .completed
                        )
                    ]
                )
            ],
            currentExerciseId: "bench",
            startedAt: startedAt,
            endedAt: endedAt,
            localDurationSeconds: 1_200,
            completedSetCount: 2,
            skippedSetCount: 1,
            pendingSetCount: 0,
            lastOperationSequence: 6,
            updatedAt: endedAt
        )
        let snapshot = try makeSnapshot(projection: projection, startedAt: startedAt, endedAt: endedAt)

        let workout = OfflineWorkoutWorkoutMapper.workout(
            from: snapshot,
            package: package,
            planDayName: "Lower A"
        )

        #expect(workout.status == .completed)
        #expect(workout.startedAt == startedAt)
        #expect(workout.completedAt == endedAt)
        #expect(workout.exercises?.map(\.exerciseId) == ["row", "bench"])
        let row = try #require(workout.exercises?.first)
        #expect(row.sets.first?.status == .skipped)
        #expect(row.sets.first?.actualReps == nil)
        let bench = try #require(workout.exercises?.last)
        #expect(bench.sets.map(\.id) == ["bench-1", "bench-extra"])
        #expect(bench.sets.first?.status == .completed)
        #expect(bench.sets.first?.actualReps == 9)
        #expect(bench.sets.first?.actualWeight == 107.5)
        #expect(bench.sets.last?.status == .completed)
        #expect(bench.completedSets == 2)
        #expect(bench.totalSets == 2)
        #expect(bench.warmupSets.first?.targetWeight == 40)
    }

    @Test("active local attempt maps to in-progress workout")
    func mapsActiveAttempt() throws {
        let package = try makePackage()
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let projection = OfflineWorkoutAttemptProjection(
            attemptId: "attempt-a",
            workoutId: "workout-a",
            status: .active,
            exerciseOrder: ["bench", "row"],
            exercises: [
                OfflineWorkoutProjectedExercise(
                    exerciseId: "bench",
                    name: "Bench Press",
                    order: 0,
                    restSeconds: 120,
                    sets: [
                        OfflineWorkoutProjectedSet(
                            id: "bench-1", exerciseId: "bench", setNumber: 1,
                            targetReps: 8, targetWeight: 100, status: .pending
                        )
                    ]
                )
            ],
            startedAt: startedAt,
            completedSetCount: 0,
            skippedSetCount: 0,
            pendingSetCount: 1,
            lastOperationSequence: 1,
            updatedAt: startedAt
        )
        let snapshot = try makeSnapshot(projection: projection, startedAt: startedAt, endedAt: nil)

        let workout = OfflineWorkoutWorkoutMapper.workout(from: snapshot, package: package)

        #expect(workout.status == .inProgress)
        #expect(workout.startedAt == startedAt)
        #expect(workout.completedAt == nil)
    }

    private func makeSnapshot(
        projection: OfflineWorkoutAttemptProjection,
        startedAt: Date,
        endedAt: Date?
    ) throws -> OfflineWorkoutAttemptSnapshot {
        let scope = try makeScope()
        let attempt = OfflineWorkoutAttempt(
            attemptId: projection.attemptId,
            workoutId: projection.workoutId,
            packageId: "package-a-1234",
            packageHash: "hash",
            planRevision: 2,
            scope: scope,
            startedByDeviceId: "phone",
            startedAt: startedAt,
            endedAt: endedAt,
            status: projection.status
        )
        let custody = OfflineWorkoutCustody(
            scope: scope,
            workoutId: projection.workoutId,
            attemptId: projection.attemptId,
            ownerDeviceId: "phone",
            writerGeneration: 1,
            updatedAt: projection.updatedAt
        )
        return OfflineWorkoutAttemptSnapshot(
            attempt: attempt,
            custody: custody,
            projection: projection
        )
    }

    private func makePackage() throws -> OfflineWorkoutPackage {
        let scope = try makeScope()
        return OfflineWorkoutPackage(
            packageId: "package-a-1234",
            workoutId: "workout-a",
            mesocycleId: "meso-a",
            planDayId: "day-a",
            planRevision: 2,
            weekNumber: 2,
            scheduledLocalDate: "2026-12-29",
            scheduledTimeZone: "America/New_York",
            generatedAt: Date(timeIntervalSince1970: 1_799_990_000),
            sourceScope: scope,
            exercises: [
                OfflineWorkoutPackageExercise(
                    exerciseId: "bench",
                    name: "Bench Press",
                    order: 0,
                    restSeconds: 120,
                    warmupSets: [
                        OfflineWorkoutWarmupSet(warmupNumber: 1, targetReps: 8, targetWeight: 40),
                        OfflineWorkoutWarmupSet(warmupNumber: 2, targetReps: 8, targetWeight: 60)
                    ],
                    sets: [
                        OfflineWorkoutPackageSet(
                            id: "bench-1", exerciseId: "bench", setNumber: 1,
                            targetReps: 8, targetWeight: 100
                        ),
                        OfflineWorkoutPackageSet(
                            id: "bench-2", exerciseId: "bench", setNumber: 2,
                            targetReps: 8, targetWeight: 100
                        )
                    ]
                ),
                OfflineWorkoutPackageExercise(
                    exerciseId: "row",
                    name: "Row",
                    order: 1,
                    restSeconds: 90,
                    sets: [
                        OfflineWorkoutPackageSet(
                            id: "row-1", exerciseId: "row", setNumber: 1,
                            targetReps: 10, targetWeight: 80
                        )
                    ]
                )
            ]
        )
    }

    private func makeScope() throws -> OfflineWorkoutScope {
        try #require(OfflineWorkoutScope(
            installationId: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
            environment: "https://api.example.test/api/dev",
            pairingEpoch: "pairing-a"
        ))
    }
}
