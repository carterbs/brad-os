import Foundation
@testable import Brad_OS_Watch

enum WatchOfflineTestFixtures {
    static let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

    static func scope(
        installationId: String = "11111111-1111-1111-1111-111111111111",
        environment: String = "https://brad-os.web.app/api/dev",
        pairingEpoch: String = "22222222-2222-2222-2222-222222222222"
    ) throws -> OfflineWorkoutScope {
        try require(OfflineWorkoutScope(
            installationId: installationId,
            environment: environment,
            pairingEpoch: pairingEpoch
        ))
    }

    static func package(
        workoutId: String = "workout-1",
        packageId: String? = nil,
        scheduledLocalDate: String = "2026-12-29",
        scheduledTimeZone: String = "America/New_York",
        generatedAt: Date = baseDate,
        expiresAt: Date? = nil,
        scope: OfflineWorkoutScope,
        exercises: [OfflineWorkoutPackageExercise]? = nil
    ) throws -> OfflineWorkoutPackage {
        OfflineWorkoutPackage(
            packageId: packageId ?? "package-\(workoutId)",
            workoutId: workoutId,
            mesocycleId: "meso-1",
            planDayId: "day-1",
            planRevision: 3,
            weekNumber: 2,
            scheduledLocalDate: scheduledLocalDate,
            scheduledTimeZone: scheduledTimeZone,
            generatedAt: generatedAt,
            expiresAt: expiresAt,
            sourceScope: scope,
            exercises: exercises ?? [exercise12()]
        )
    }

    static func exercise12() -> OfflineWorkoutPackageExercise {
        OfflineWorkoutPackageExercise(
            exerciseId: "bench",
            name: "Cable Row",
            order: 0,
            restSeconds: 90,
            weightIncrement: 5,
            weightUnit: "lbs",
            warmupSets: [
                OfflineWorkoutWarmupSet(warmupNumber: 1, targetReps: 10, targetWeight: 50)
            ],
            sets: [
                OfflineWorkoutPackageSet(
                    id: "bench-1",
                    exerciseId: "bench",
                    setNumber: 1,
                    targetReps: 8,
                    targetWeight: 100,
                    weightUnit: "lbs"
                ),
                OfflineWorkoutPackageSet(
                    id: "bench-2",
                    exerciseId: "bench",
                    setNumber: 2,
                    targetReps: 8,
                    targetWeight: 100,
                    weightUnit: "lbs"
                )
            ]
        )
    }

    static func cachedPackage(
        _ package: OfflineWorkoutPackage,
        verifiedAt: Date = baseDate,
        storedAt: Date = baseDate
    ) throws -> OfflineWorkoutCachedPackage {
        try OfflineWorkoutCachedPackage(
            package: package,
            verifiedAt: verifiedAt,
            storedAt: storedAt
        )
    }

    static func operation(
        id: String,
        sequence: Int,
        kind: OfflineWorkoutOperationKind,
        payload: OfflineWorkoutOperationPayload,
        workoutId: String = "workout-1",
        attemptId: String = "attempt-1",
        deviceId: String = "watch-device",
        generation: Int = 1,
        timestamp: Date = baseDate
    ) -> OfflineWorkoutOperation {
        OfflineWorkoutOperation(
            operationId: id,
            workoutId: workoutId,
            attemptId: attemptId,
            writerDeviceId: deviceId,
            writerGeneration: generation,
            localSequence: sequence,
            kind: kind,
            payload: payload,
            clientTimestamp: timestamp
        )
    }

    static func projection(
        package: OfflineWorkoutPackage,
        attempt: OfflineWorkoutAttempt,
        operations: [OfflineWorkoutOperation],
        receipts: [OfflineWorkoutReceipt] = []
    ) throws -> OfflineWorkoutAttemptProjection {
        try OfflineWorkoutProjectionBuilder.build(
            package: package,
            attempt: attempt,
            operations: operations,
            receipts: receipts
        )
    }

    static func attempt(
        package: OfflineWorkoutPackage,
        attemptId: String = "attempt-1",
        deviceId: String = "watch-device",
        status: OfflineWorkoutAttemptStatus = .active,
        generation: Int = 1,
        startedAt: Date = baseDate,
        endedAt: Date? = nil,
        currentExerciseId: String? = nil
    ) throws -> OfflineWorkoutAttempt {
        OfflineWorkoutAttempt(
            attemptId: attemptId,
            workoutId: package.workoutId,
            packageId: package.packageId,
            packageHash: try package.computeContentDigest(),
            planRevision: package.planRevision,
            scope: package.sourceScope,
            startedByDeviceId: deviceId,
            startedAt: startedAt,
            endedAt: endedAt,
            status: status,
            writerGeneration: generation,
            currentExerciseId: currentExerciseId
        )
    }

    static func custody(
        package: OfflineWorkoutPackage,
        attemptId: String = "attempt-1",
        ownerDeviceId: String = "watch-device",
        generation: Int = 1,
        state: OfflineWorkoutCustodyState = .active,
        lastAcceptedSequence: Int = 0,
        handoffId: String? = nil
    ) -> OfflineWorkoutCustody {
        OfflineWorkoutCustody(
            scope: package.sourceScope,
            workoutId: package.workoutId,
            attemptId: attemptId,
            ownerDeviceId: ownerDeviceId,
            writerGeneration: generation,
            state: state,
            lastAcceptedSequence: lastAcceptedSequence,
            handoffId: handoffId,
            updatedAt: baseDate
        )
    }

    static func emptyProjection(
        attemptId: String = "attempt-1",
        workoutId: String = "workout-1",
        status: OfflineWorkoutAttemptStatus = .active,
        startedAt: Date = baseDate,
        endedAt: Date? = nil,
        pendingSetCount: Int = 0,
        completedSetCount: Int = 0,
        skippedSetCount: Int = 0
    ) -> OfflineWorkoutAttemptProjection {
        OfflineWorkoutAttemptProjection(
            attemptId: attemptId,
            workoutId: workoutId,
            status: status,
            exerciseOrder: [],
            exercises: [],
            startedAt: startedAt,
            endedAt: endedAt,
            completedSetCount: completedSetCount,
            skippedSetCount: skippedSetCount,
            pendingSetCount: pendingSetCount,
            lastOperationSequence: 0,
            updatedAt: startedAt
        )
    }

    static func snapshot(
        package: OfflineWorkoutPackage,
        attempt: OfflineWorkoutAttempt,
        custody: OfflineWorkoutCustody? = nil,
        operations: [OfflineWorkoutOperation] = [],
        receipts: [OfflineWorkoutReceipt] = [],
        deliveries: [String: OfflineWorkoutDeliveryRecord] = [:],
        conflicts: [OfflineWorkoutConflict] = [],
        projection: OfflineWorkoutAttemptProjection? = nil,
        handoffs: [OfflineWorkoutHandoff] = []
    ) -> OfflineWorkoutAttemptSnapshot {
        OfflineWorkoutAttemptSnapshot(
            attempt: attempt,
            custody: custody ?? WatchOfflineTestFixtures.custody(
                package: package,
                attemptId: attempt.attemptId,
                ownerDeviceId: attempt.startedByDeviceId,
                generation: attempt.writerGeneration
            ),
            operations: operations,
            receipts: receipts,
            deliveries: deliveries,
            conflicts: conflicts,
            projection: projection ?? emptyProjection(
                attemptId: attempt.attemptId,
                workoutId: attempt.workoutId,
                status: attempt.status,
                startedAt: attempt.startedAt,
                endedAt: attempt.endedAt
            ),
            handoffs: handoffs
        )
    }

    static func delivery(
        operationId: String,
        state: OfflineWorkoutDeliveryState,
        peerAcknowledgement: OfflineWorkoutPeerAcknowledgement? = nil,
        lastFailure: OfflineWorkoutTransportFailure? = nil,
        requiresManualRetry: Bool = false
    ) -> OfflineWorkoutDeliveryRecord {
        OfflineWorkoutDeliveryRecord(
            operationId: operationId,
            state: state,
            peerAcknowledgement: peerAcknowledgement,
            requiresManualRetry: requiresManualRetry,
            lastFailure: lastFailure
        )
    }

    static func peerAck(
        package: OfflineWorkoutPackage,
        attemptId: String = "attempt-1",
        ownerDeviceId: String = "phone-device",
        generation: Int = 1,
        highWaterSequence: Int = 1
    ) -> OfflineWorkoutPeerAcknowledgement {
        OfflineWorkoutPeerAcknowledgement(
            scope: package.sourceScope,
            workoutId: package.workoutId,
            attemptId: attemptId,
            writerDeviceId: ownerDeviceId,
            writerGeneration: generation,
            highWaterSequence: highWaterSequence,
            acceptedAt: baseDate
        )
    }

    static func acceptedReceipt(
        operationId: String,
        isTerminal: Bool = false,
        effects: [OfflineWorkoutEffectReceipt] = [],
        serverRevision: Int = 1,
        workoutId: String = "workout-1",
        attemptId: String = "attempt-1"
    ) -> OfflineWorkoutReceipt {
        OfflineWorkoutReceipt(
            receiptId: "receipt-\(operationId)",
            operationId: operationId,
            workoutId: workoutId,
            attemptId: attemptId,
            status: .accepted,
            serverRevision: serverRevision,
            acceptedAt: baseDate,
            effects: effects,
            isTerminal: isTerminal
        )
    }

    static func require<T>(_ value: T?) throws -> T {
        guard let value else {
            throw FixtureError.missingValue
        }
        return value
    }

    enum FixtureError: Error {
        case missingValue
    }
}
