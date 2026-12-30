import Foundation
import Testing
@testable import BradOSCore

@Suite("OfflineWorkoutStore")
struct OfflineWorkoutStoreTests {
    @Test("offline start, record, correct, skip, unlog, complete, and relaunch")
    func offlineRecordingLifecycle() async throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let clock = OfflineWorkoutTestClock()
        let storage = OfflineWorkoutMemoryStorage()
        let store = OfflineWorkoutTestFixtures.makeStore(
            scope: scope,
            storage: storage,
            clock: clock
        )
        _ = try await store.storePackage(OfflineWorkoutTestFixtures.package(scope: scope), verifiedAt: clock.now())
        let start = try await store.startAttempt(workoutId: OfflineWorkoutTestFixtures.workoutId)
        let attemptId = start.snapshot.attempt.attemptId

        #expect(start.packageFreshness == .fresh)
        #expect(start.snapshot.operations.count == 1)
        #expect(start.snapshot.operations.first?.kind == .start)
        #expect(start.snapshot.projection.pendingSetCount == 3)
        #expect(start.snapshot.custody.ownerDeviceId == "device-phone")

        clock.advance(60)
        let logDraft = OfflineWorkoutTestFixtures.logDraft(timestamp: clock.now())
        let logged = try await store.recordLocalOperation(attemptId: attemptId, draft: logDraft)
        let loggedSet = try #require(logged.snapshot.projection.set(withId: OfflineWorkoutTestFixtures.setOneId))
        #expect(loggedSet.status == .completed)
        #expect(loggedSet.actualReps == 9)
        #expect(loggedSet.actualWeight == 140)
        #expect(logged.snapshot.projection.completedSetCount == 1)
        #expect(logged.snapshot.projection.restState?.targetSeconds == 90)
        #expect(logged.snapshot.projection.restState?.sourceOperationId == logDraft.operationId)

        clock.advance(30)
        let correction = OfflineWorkoutOperationDraft(
            operationId: "op-correction",
            kind: .correctSet,
            payload: OfflineWorkoutOperationPayload(
                exerciseId: OfflineWorkoutTestFixtures.exerciseOneId,
                setId: OfflineWorkoutTestFixtures.setOneId,
                actualReps: 8,
                actualWeight: 145
            ),
            clientTimestamp: clock.now()
        )
        let corrected = try await store.recordLocalOperation(attemptId: attemptId, draft: correction)
        let correctedSet = try #require(corrected.snapshot.projection.set(withId: OfflineWorkoutTestFixtures.setOneId))
        #expect(correctedSet.actualReps == 8)
        #expect(correctedSet.actualWeight == 145)
        #expect(corrected.snapshot.projection.restState?.sourceOperationId == logDraft.operationId)

        let skip = OfflineWorkoutOperationDraft(
            operationId: "op-skip",
            kind: .skipSet,
            payload: OfflineWorkoutOperationPayload(
                exerciseId: OfflineWorkoutTestFixtures.exerciseOneId,
                setId: OfflineWorkoutTestFixtures.setTwoId,
                status: .skipped
            ),
            clientTimestamp: clock.now()
        )
        let skipped = try await store.recordLocalOperation(attemptId: attemptId, draft: skip)
        #expect(skipped.snapshot.projection.set(withId: OfflineWorkoutTestFixtures.setTwoId)?.status == .skipped)

        let undoSkip = OfflineWorkoutOperationDraft(
            operationId: "op-undo-skip",
            kind: .undoSkipSet,
            payload: OfflineWorkoutOperationPayload(
                exerciseId: OfflineWorkoutTestFixtures.exerciseOneId,
                setId: OfflineWorkoutTestFixtures.setTwoId
            ),
            clientTimestamp: clock.now()
        )
        let undone = try await store.recordLocalOperation(attemptId: attemptId, draft: undoSkip)
        #expect(undone.snapshot.projection.set(withId: OfflineWorkoutTestFixtures.setTwoId)?.status == .pending)

        let addSet = OfflineWorkoutOperationDraft(
            operationId: "op-add-set",
            kind: .addSet,
            payload: OfflineWorkoutOperationPayload(
                exerciseId: OfflineWorkoutTestFixtures.exerciseTwoId,
                newSetId: "client-set-extra",
                newSetNumber: 2,
                targetReps: 8,
                targetWeight: 105,
                weightUnit: "lb"
            ),
            clientTimestamp: clock.now()
        )
        let added = try await store.recordLocalOperation(attemptId: attemptId, draft: addSet)
        #expect(added.snapshot.projection.set(withId: "client-set-extra")?.isSessionOnly == true)

        let removeSet = OfflineWorkoutOperationDraft(
            operationId: "op-remove-set",
            kind: .removeSet,
            payload: OfflineWorkoutOperationPayload(
                exerciseId: OfflineWorkoutTestFixtures.exerciseTwoId,
                setId: "client-set-extra"
            ),
            clientTimestamp: clock.now()
        )
        let removed = try await store.recordLocalOperation(attemptId: attemptId, draft: removeSet)
        #expect(removed.snapshot.projection.set(withId: "client-set-extra")?.isRemoved == true)

        let reorder = OfflineWorkoutOperationDraft(
            operationId: "op-reorder",
            kind: .reorderExercises,
            payload: OfflineWorkoutOperationPayload(
                exerciseOrder: [OfflineWorkoutTestFixtures.exerciseTwoId, OfflineWorkoutTestFixtures.exerciseOneId]
            ),
            clientTimestamp: clock.now()
        )
        let reordered = try await store.recordLocalOperation(attemptId: attemptId, draft: reorder)
        #expect(reordered.snapshot.projection.exerciseOrder == [
            OfflineWorkoutTestFixtures.exerciseTwoId,
            OfflineWorkoutTestFixtures.exerciseOneId
        ])

        await OfflineWorkoutTestFixtures.expectStoreError(.remainingSetsUnconfirmed) {
            _ = try await store.recordLocalOperation(
                attemptId: attemptId,
                draft: OfflineWorkoutTestFixtures.completeDraft(
                    confirmedRemainingSets: false,
                    timestamp: clock.now()
                )
            )
        }

        clock.advance(300)
        let complete = try await store.recordLocalOperation(
            attemptId: attemptId,
            draft: OfflineWorkoutTestFixtures.completeDraft(
                confirmedRemainingSets: true,
                timestamp: clock.now()
            )
        )
        #expect(complete.snapshot.attempt.status == .completedLocally)
        #expect(complete.snapshot.projection.status == .completedLocally)
        #expect(complete.snapshot.localSummary?.completedSetCount == 1)
        #expect(complete.snapshot.localSummary?.remainingSetCount == 2)
        #expect(complete.snapshot.localSummary?.confirmedRemainingSets == true)
        #expect(complete.snapshot.attempt.localDurationSeconds == 390)

        await OfflineWorkoutTestFixtures.expectStoreError(.attemptCompleted) {
            _ = try await store.recordLocalOperation(
                attemptId: attemptId,
                draft: OfflineWorkoutTestFixtures.logDraft(
                    setId: OfflineWorkoutTestFixtures.setTwoId,
                    timestamp: clock.now()
                )
            )
        }

        let relaunched = OfflineWorkoutTestFixtures.makeStore(
            scope: scope,
            storage: storage,
            clock: clock
        )
        let restored = try await relaunched.attemptSnapshot(attemptId: attemptId)
        #expect(restored.operations.count == complete.snapshot.operations.count)
        #expect(restored.projection.completedSetCount == 1)
        #expect(restored.projection.set(withId: OfflineWorkoutTestFixtures.setOneId)?.actualWeight == 145)
        let overlay = try await relaunched.historyOverlay(includeSynced: false)
        #expect(overlay.count == 1)
        #expect(overlay.first?.isConfirmedSynced == false)
        #expect(overlay.first?.status == .completedLocally)
        await OfflineWorkoutTestFixtures.expectStoreError(
            .activeAttemptExists(attemptId)
        ) {
            _ = try await relaunched.startAttempt(workoutId: OfflineWorkoutTestFixtures.workoutId)
        }
    }

    @Test("missing, invalid, and stale packages fail closed until explicitly confirmed")
    func packageAvailability() async throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let clock = OfflineWorkoutTestClock()
        let store = OfflineWorkoutTestFixtures.makeStore(scope: scope, clock: clock)
        await OfflineWorkoutTestFixtures.expectStoreError(.packageUnavailable) {
            _ = try await store.startAttempt(workoutId: OfflineWorkoutTestFixtures.workoutId)
        }

        let invalidPackage = OfflineWorkoutPackage(
            packageId: "invalid",
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            mesocycleId: "meso",
            planDayId: "day",
            planRevision: 1,
            weekNumber: 1,
            scheduledLocalDate: "2027-01-15",
            scheduledTimeZone: "America/New_York",
            generatedAt: clock.now(),
            sourceScope: scope,
            exercises: []
        )
        await OfflineWorkoutTestFixtures.expectStoreError(.invalidPackage("noExercises")) {
            _ = try await store.storePackage(invalidPackage, verifiedAt: clock.now())
        }

        let stalePackage = OfflineWorkoutTestFixtures.package(
            scope: scope,
            expiresAt: clock.now().addingTimeInterval(-60),
            generatedAt: clock.now().addingTimeInterval(-3_600)
        )
        _ = try await store.storePackage(stalePackage, verifiedAt: clock.now())
        await OfflineWorkoutTestFixtures.expectStoreError(.stalePackageConfirmationRequired) {
            _ = try await store.startAttempt(workoutId: OfflineWorkoutTestFixtures.workoutId)
        }
        let started = try await store.startAttempt(
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            allowStalePackage: true
        )
        #expect(started.packageFreshness == .stale)
    }

    @Test("double tap deduplicates and causal sequence, prerequisite, and revision checks hold")
    func causalValidation() async throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let clock = OfflineWorkoutTestClock()
        let started = try await OfflineWorkoutTestFixtures.startedAttempt(
            scope: scope,
            clock: clock
        )
        let attemptId = started.snapshot.attempt.attemptId
        let draft = OfflineWorkoutTestFixtures.logDraft(timestamp: clock.now())

        let first = try await started.store.recordLocalOperation(attemptId: attemptId, draft: draft)
        let second = try await started.store.recordLocalOperation(attemptId: attemptId, draft: draft)
        #expect(first.wasDuplicate == false)
        #expect(second.wasDuplicate == true)
        #expect(second.snapshot.operations.count == first.snapshot.operations.count)
        #expect(second.snapshot.projection.restState?.sourceOperationId == draft.operationId)

        await OfflineWorkoutTestFixtures.expectStoreError(
            .invalidSetState(OfflineWorkoutTestFixtures.setOneId)
        ) {
            _ = try await started.store.recordLocalOperation(
                attemptId: attemptId,
                draft: OfflineWorkoutTestFixtures.logDraft(timestamp: clock.now())
            )
        }

        await OfflineWorkoutTestFixtures.expectStoreError(.missingPrerequisite("missing-op")) {
            let badDraft = OfflineWorkoutOperationDraft(
                operationId: "op-missing-prereq",
                kind: .logSet,
                payload: OfflineWorkoutOperationPayload(
                    exerciseId: OfflineWorkoutTestFixtures.exerciseOneId,
                    setId: OfflineWorkoutTestFixtures.setTwoId,
                    actualReps: 10,
                    actualWeight: 135,
                    status: .completed
                ),
                prerequisites: ["missing-op"],
                clientTimestamp: clock.now()
            )
            _ = try await started.store.recordLocalOperation(attemptId: attemptId, draft: badDraft)
        }

        let startReceipt = OfflineWorkoutReceipt(
            receiptId: "receipt-start",
            operationId: started.snapshot.operations[0].operationId,
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            status: .accepted,
            serverRevision: 4,
            acceptedAt: clock.now()
        )
        _ = try await started.store.applyServerReceipt(startReceipt)

        await OfflineWorkoutTestFixtures.expectStoreError(
            .expectedRevisionMismatch(expected: 3, actual: 4)
        ) {
            let staleDraft = OfflineWorkoutOperationDraft(
                operationId: "op-stale-revision",
                kind: .logSet,
                payload: OfflineWorkoutOperationPayload(
                    exerciseId: OfflineWorkoutTestFixtures.exerciseOneId,
                    setId: OfflineWorkoutTestFixtures.setTwoId,
                    actualReps: 10,
                    actualWeight: 135,
                    status: .completed
                ),
                expectedRevision: 3,
                clientTimestamp: clock.now()
            )
            _ = try await started.store.recordLocalOperation(attemptId: attemptId, draft: staleDraft)
        }

        let highSequence = OfflineWorkoutOperation(
            operationId: "op-high-sequence",
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            writerDeviceId: "device-phone",
            writerGeneration: 1,
            localSequence: 3,
            expectedRevision: 4,
            kind: .logSet,
            payload: OfflineWorkoutOperationPayload(
                exerciseId: OfflineWorkoutTestFixtures.exerciseOneId,
                setId: OfflineWorkoutTestFixtures.setTwoId,
                actualReps: 10,
                actualWeight: 135,
                status: .completed
            ),
            clientTimestamp: clock.now()
        )
        _ = try await started.store.recordLocalOperation(highSequence)
        let lowSequence = OfflineWorkoutOperation(
            operationId: "op-low-sequence",
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            writerDeviceId: "device-phone",
            writerGeneration: 1,
            localSequence: 2,
            expectedRevision: 4,
            kind: .logSet,
            payload: OfflineWorkoutOperationPayload(
                exerciseId: OfflineWorkoutTestFixtures.exerciseTwoId,
                setId: OfflineWorkoutTestFixtures.setThreeId,
                actualReps: 8,
                actualWeight: 100,
                status: .completed
            ),
            clientTimestamp: clock.now()
        )
        await OfflineWorkoutTestFixtures.expectStoreError(.nonMonotonicSequence(2)) {
            _ = try await started.store.recordLocalOperation(lowSequence)
        }
    }

    @Test("storage failure leaves state unchanged and crash after commit recovers exactly once")
    func storageFaultRecovery() async throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let clock = OfflineWorkoutTestClock()
        let storage = OfflineWorkoutMemoryStorage()
        let started = try await OfflineWorkoutTestFixtures.startedAttempt(
            scope: scope,
            storage: storage,
            clock: clock
        )
        let attemptId = started.snapshot.attempt.attemptId
        let firstDraft = OfflineWorkoutTestFixtures.logDraft(timestamp: clock.now())

        storage.setFailNextSave(.beforePersisting)
        await OfflineWorkoutTestFixtures.expectStoreError(.storageFailure(.write)) {
            _ = try await started.store.recordLocalOperation(attemptId: attemptId, draft: firstDraft)
        }
        let afterFailure = try await started.store.attemptSnapshot(attemptId: attemptId)
        #expect(afterFailure.operations.count == 1)
        #expect(afterFailure.projection.set(withId: OfflineWorkoutTestFixtures.setOneId)?.status == .pending)

        _ = try await started.store.recordLocalOperation(attemptId: attemptId, draft: firstDraft)

        let secondDraft = OfflineWorkoutTestFixtures.logDraft(
            setId: OfflineWorkoutTestFixtures.setTwoId,
            timestamp: clock.now().addingTimeInterval(30)
        )
        storage.setFailNextSave(.afterPersisting)
        await OfflineWorkoutTestFixtures.expectStoreError(.storageFailure(.write)) {
            _ = try await started.store.recordLocalOperation(attemptId: attemptId, draft: secondDraft)
        }
        let beforeRelaunch = try await started.store.attemptSnapshot(attemptId: attemptId)
        #expect(beforeRelaunch.operations.count == 2)

        let relaunched = OfflineWorkoutTestFixtures.makeStore(
            scope: scope,
            storage: storage,
            clock: clock
        )
        let afterRelaunch = try await relaunched.attemptSnapshot(attemptId: attemptId)
        #expect(afterRelaunch.operations.count == 3)
        #expect(afterRelaunch.projection.set(withId: OfflineWorkoutTestFixtures.setTwoId)?.status == .completed)
        let replay = try await relaunched.recordLocalOperation(attemptId: attemptId, draft: secondDraft)
        #expect(replay.wasDuplicate == true)
        #expect(replay.snapshot.operations.count == 3)
    }

    @Test("corrupt, future-schema, and v0 documents are preserved or migrated safely")
    func documentRecoveryAndMigration() async throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let corruptData = Data("not-json".utf8)
        let corruptStorage = OfflineWorkoutMemoryStorage(data: corruptData)
        let corruptStore = OfflineWorkoutTestFixtures.makeStore(scope: scope, storage: corruptStorage)
        await OfflineWorkoutTestFixtures.expectStoreError(.corruptStorage) {
            _ = try await corruptStore.attempts()
        }
        #expect(await corruptStore.recoveryData() == corruptData)
        #expect(corruptStorage.rawData() == corruptData)

        let futureData = Data("{\"schemaVersion\":99,\"scopes\":{}}".utf8)
        let futureStorage = OfflineWorkoutMemoryStorage(data: futureData)
        let futureStore = OfflineWorkoutTestFixtures.makeStore(scope: scope, storage: futureStorage)
        await OfflineWorkoutTestFixtures.expectStoreError(.unsupportedSchemaVersion(99)) {
            _ = try await futureStore.attempts()
        }
        #expect(await futureStore.recoveryData() == futureData)
        #expect(futureStorage.rawData() == futureData)

        let legacyDocument = Data("{\"schemaVersion\":0,\"scopes\":{}}".utf8)
        let legacyStorage = OfflineWorkoutMemoryStorage(data: legacyDocument)
        let migratedStore = OfflineWorkoutTestFixtures.makeStore(scope: scope, storage: legacyStorage)
        #expect(await migratedStore.storageSchemaVersion() == 1)
        _ = try await migratedStore.storePackage(OfflineWorkoutTestFixtures.package(scope: scope), verifiedAt: OfflineWorkoutTestFixtures.baseDate)
        let savedData = try #require(legacyStorage.rawData())
        let savedDocument = try OfflineWorkoutWireCoding.decode(
            OfflineWorkoutStoreDocument.self,
            from: savedData
        )
        #expect(savedDocument.schemaVersion == 1)
    }

    @Test("scope switching quarantines pending work and evicts only disposable packages")
    func scopeQuarantine() async throws {
        let devScope = try OfflineWorkoutTestFixtures.scope()
        let prodScope = try OfflineWorkoutTestFixtures.scope(
            environment: "https://api.example.test/api/prod"
        )
        let clock = OfflineWorkoutTestClock()
        let storage = OfflineWorkoutMemoryStorage()
        let store = OfflineWorkoutTestFixtures.makeStore(
            scope: devScope,
            storage: storage,
            clock: clock
        )
        let devPackage = OfflineWorkoutTestFixtures.package(scope: devScope)
        let disposablePackage = OfflineWorkoutTestFixtures.package(
            scope: devScope,
            workoutId: "workout-disposable"
        )
        _ = try await store.storePackage(devPackage, verifiedAt: clock.now())
        _ = try await store.storePackage(disposablePackage, verifiedAt: clock.now())
        let started = try await store.startAttempt(workoutId: OfflineWorkoutTestFixtures.workoutId)
        let attemptId = started.snapshot.attempt.attemptId

        let activation = try await store.activate(scope: prodScope)
        #expect(activation.previousScope == devScope)
        #expect(activation.quarantinedPreviousScope == true)
        #expect(activation.clearedPackageCount == 1)
        #expect(try await store.cachedPackages().isEmpty)
        #expect(try await store.attempts().isEmpty)
        #expect(await store.quarantinedScopes() == [devScope])

        let reactivated = try await store.activate(scope: devScope)
        #expect(reactivated.quarantinedPreviousScope == false)
        let restored = try await store.attemptSnapshot(attemptId: attemptId)
        #expect(restored.attempt.attemptId == attemptId)
        let packages = try await store.cachedPackages()
        #expect(packages.count == 1)
        #expect(packages.first?.package.packageId == devPackage.packageId)

        await OfflineWorkoutTestFixtures.expectStoreError(.packageInUse) {
            try await store.evictPackage(packageId: devPackage.packageId)
        }
        #expect(try await store.clearDisposablePackages() == 0)
    }

    @Test("peer custody acknowledgement is not a server receipt")
    func peerAcknowledgementIsNotServerAck() async throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let clock = OfflineWorkoutTestClock()
        let started = try await OfflineWorkoutTestFixtures.startedAttempt(
            scope: scope,
            deviceId: "device-watch",
            clock: clock
        )
        let attemptId = started.snapshot.attempt.attemptId
        let forwardedOperation = OfflineWorkoutOperation(
            operationId: "op-from-phone",
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            writerDeviceId: "device-watch",
            writerGeneration: 1,
            localSequence: 2,
            kind: .logSet,
            payload: OfflineWorkoutOperationPayload(
                exerciseId: OfflineWorkoutTestFixtures.exerciseOneId,
                setId: OfflineWorkoutTestFixtures.setOneId,
                actualReps: 10,
                actualWeight: 135,
                status: .completed
            ),
            clientTimestamp: clock.now(),
            originDeviceId: "device-phone"
        )
        let acknowledgement = try await started.store.acceptPeerOperations(
            [forwardedOperation],
            fromDeviceId: "device-phone"
        )
        #expect(acknowledgement.highWaterSequence == 2)
        let peerSnapshot = try await started.store.attemptSnapshot(attemptId: attemptId)
        #expect(peerSnapshot.deliveries[forwardedOperation.operationId]?.state == .peerCustodyAccepted)
        #expect(peerSnapshot.deliveries[forwardedOperation.operationId]?.isServerConfirmed == false)
        #expect(peerSnapshot.isFullySynced == false)

        let serverReceipt = OfflineWorkoutReceipt(
            receiptId: "server-receipt-1",
            operationId: forwardedOperation.operationId,
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            status: .accepted,
            serverRevision: 2,
            acceptedAt: clock.now()
        )
        let afterReceipt = try await started.store.applyServerReceipt(serverReceipt)
        #expect(afterReceipt.deliveries[forwardedOperation.operationId]?.state == .serverAccepted)
        #expect(afterReceipt.deliveries[forwardedOperation.operationId]?.isServerConfirmed == true)
    }

    @Test("replay orders operations, backs off, stops on conflict, and requires effects")
    func replayAndReceipts() async throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let clock = OfflineWorkoutTestClock()
        let started = try await OfflineWorkoutTestFixtures.startedAttempt(scope: scope, clock: clock)
        let attemptId = started.snapshot.attempt.attemptId
        let logDraft = OfflineWorkoutTestFixtures.logDraft(timestamp: clock.now())
        _ = try await started.store.recordLocalOperation(attemptId: attemptId, draft: logDraft)
        _ = try await started.store.recordLocalOperation(
            attemptId: attemptId,
            draft: OfflineWorkoutTestFixtures.completeDraft(timestamp: clock.now())
        )

        let firstBatch = try #require(try await started.store.beginReplay(attemptId: attemptId))
        #expect(firstBatch.operations.map(\.kind) == [.start])
        await OfflineWorkoutTestFixtures.expectStoreError(.replayLeaseUnavailable) {
            _ = try await started.store.beginReplay(attemptId: attemptId)
        }
        try await started.store.endReplay(leaseId: firstBatch.leaseId)

        let startOp = firstBatch.operations[0]
        _ = try await started.store.applyServerReceipt(OfflineWorkoutReceipt(
            receiptId: "receipt-start",
            operationId: startOp.operationId,
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            status: .accepted,
            serverRevision: 1,
            acceptedAt: clock.now()
        ))

        let secondBatch = try #require(try await started.store.beginReplay(attemptId: attemptId))
        #expect(secondBatch.operations.map(\.kind) == [.logSet])
        try await started.store.endReplay(leaseId: secondBatch.leaseId)

        _ = try await started.store.recordTransportFailure(
            operationId: logDraft.operationId,
            attemptId: attemptId,
            failure: .network
        )
        let backedOff = try await started.store.attemptSnapshot(attemptId: attemptId)
        #expect(backedOff.deliveries[logDraft.operationId]?.nextRetryAt == clock.now().addingTimeInterval(10))
        #expect(backedOff.deliveries[logDraft.operationId]?.requiresManualRetry == false)
        let retriedBatch = try #require(try await started.store.beginReplay(attemptId: attemptId))
        #expect(retriedBatch.operations.map(\.kind) == [.logSet])
        try await started.store.endReplay(leaseId: retriedBatch.leaseId)

        _ = try await started.store.recordTransportFailure(
            operationId: logDraft.operationId,
            attemptId: attemptId,
            failure: .authExpired
        )
        #expect(try await started.store.beginReplay(attemptId: attemptId) == nil)
        _ = try await started.store.resetRetry(operationId: logDraft.operationId, attemptId: attemptId)
        let manualBatch = try #require(try await started.store.beginReplay(attemptId: attemptId))
        try await started.store.endReplay(leaseId: manualBatch.leaseId)

        _ = try await started.store.applyServerReceipt(OfflineWorkoutReceipt(
            receiptId: "receipt-log",
            operationId: logDraft.operationId,
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            status: .accepted,
            serverRevision: 2,
            acceptedAt: clock.now()
        ))
        let completeBatch = try #require(try await started.store.beginReplay(attemptId: attemptId))
        #expect(completeBatch.operations.map(\.kind) == [.complete])
        try await started.store.endReplay(leaseId: completeBatch.leaseId)

        let completeOp = completeBatch.operations[0]
        let pendingEffectReceipt = OfflineWorkoutReceipt(
            receiptId: "receipt-complete",
            operationId: completeOp.operationId,
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            status: .accepted,
            serverRevision: 3,
            acceptedAt: clock.now(),
            effects: [
                OfflineWorkoutEffectReceipt(
                    effectId: "effect-progression",
                    kind: .progression,
                    status: .pending,
                    mandatory: true
                )
            ],
            isTerminal: true
        )
        let effectsPending = try await started.store.applyServerReceipt(pendingEffectReceipt)
        #expect(effectsPending.deliveries[completeOp.operationId]?.state == .serverAcceptedEffectsPending)
        #expect(effectsPending.attempt.status == .completedLocally)
        #expect(effectsPending.isFullySynced == false)

        let completedReceipt = OfflineWorkoutReceipt(
            receiptId: "receipt-complete",
            operationId: completeOp.operationId,
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            status: .accepted,
            serverRevision: 3,
            acceptedAt: clock.now(),
            effects: [
                OfflineWorkoutEffectReceipt(
                    effectId: "effect-progression",
                    kind: .progression,
                    status: .completed,
                    mandatory: true,
                    completedAt: clock.now()
                )
            ],
            isTerminal: true
        )
        let synced = try await started.store.applyServerReceipt(completedReceipt)
        #expect(synced.deliveries[completeOp.operationId]?.state == .serverAccepted)
        #expect(synced.attempt.status == .completedSynced)
        #expect(synced.isFullySynced == true)
        let overlay = try await started.store.historyOverlay(includeSynced: true)
        #expect(overlay.first?.isConfirmedSynced == true)
    }

    @Test("conflict receipt stops dependent replay and preserves local data")
    func conflictReceiptStopsReplay() async throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let clock = OfflineWorkoutTestClock()
        let started = try await OfflineWorkoutTestFixtures.startedAttempt(scope: scope, clock: clock)
        let attemptId = started.snapshot.attempt.attemptId
        let logDraft = OfflineWorkoutTestFixtures.logDraft(timestamp: clock.now())
        _ = try await started.store.recordLocalOperation(attemptId: attemptId, draft: logDraft)
        _ = try await started.store.recordLocalOperation(
            attemptId: attemptId,
            draft: OfflineWorkoutTestFixtures.completeDraft(timestamp: clock.now())
        )
        let startOp = started.snapshot.operations[0]
        _ = try await started.store.applyServerReceipt(OfflineWorkoutReceipt(
            operationId: startOp.operationId,
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            status: .accepted,
            serverRevision: 1,
            acceptedAt: clock.now()
        ))
        let conflict = OfflineWorkoutConflict(
            code: .competingSetValues,
            message: "Server has a different value for this set",
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            operationId: logDraft.operationId,
            serverRevision: 5,
            detectedAt: clock.now()
        )
        let snapshot = try await started.store.applyServerReceipt(OfflineWorkoutReceipt(
            operationId: logDraft.operationId,
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            status: .conflict,
            serverRevision: 5,
            acceptedAt: clock.now(),
            conflict: conflict
        ))
        #expect(snapshot.deliveries[logDraft.operationId]?.state == .conflict)
        #expect(snapshot.unresolvedConflicts.count == 1)
        #expect(snapshot.isFullySynced == false)
        #expect(snapshot.projection.set(withId: OfflineWorkoutTestFixtures.setOneId)?.actualWeight == 140)
        #expect(try await started.store.beginReplay(attemptId: attemptId) == nil)
    }

    @Test("terminal receipt is required before an attempt is confirmed synced")
    func terminalReceiptGate() async throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let clock = OfflineWorkoutTestClock()
        let started = try await OfflineWorkoutTestFixtures.startedAttempt(scope: scope, clock: clock)
        let attemptId = started.snapshot.attempt.attemptId
        let logDraft = OfflineWorkoutTestFixtures.logDraft(timestamp: clock.now())
        _ = try await started.store.recordLocalOperation(attemptId: attemptId, draft: logDraft)
        let complete = try await started.store.recordLocalOperation(
            attemptId: attemptId,
            draft: OfflineWorkoutTestFixtures.completeDraft(timestamp: clock.now())
        )
        let completeId = complete.operation.operationId
        _ = try await started.store.applyServerReceipt(OfflineWorkoutReceipt(
            receiptId: "receipt-start",
            operationId: started.snapshot.operations[0].operationId,
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            status: .accepted,
            serverRevision: 1,
            acceptedAt: clock.now()
        ))
        _ = try await started.store.applyServerReceipt(OfflineWorkoutReceipt(
            receiptId: "receipt-log",
            operationId: logDraft.operationId,
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            status: .accepted,
            serverRevision: 2,
            acceptedAt: clock.now()
        ))
        let effect = OfflineWorkoutEffectReceipt(
            effectId: "effect-progression",
            kind: .progression,
            status: .completed,
            mandatory: true,
            completedAt: clock.now()
        )
        let nonTerminal = try await started.store.applyServerReceipt(OfflineWorkoutReceipt(
            receiptId: "receipt-complete",
            operationId: completeId,
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            status: .accepted,
            serverRevision: 3,
            acceptedAt: clock.now(),
            effects: [effect],
            isTerminal: false
        ))
        #expect(nonTerminal.isFullySynced == false)
        #expect(nonTerminal.attempt.status == .completedLocally)

        let synced = try await started.store.applyServerReceipt(OfflineWorkoutReceipt(
            receiptId: "receipt-complete",
            operationId: completeId,
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            status: .accepted,
            serverRevision: 3,
            acceptedAt: clock.now(),
            effects: [effect],
            isTerminal: true
        ))
        #expect(synced.isFullySynced == true)
        #expect(synced.attempt.status == .completedSynced)
    }

    @Test("removed set numbers can be reused and unsupported undo-skip blocks replay")
    func tombstoneSetReuseAndUnsupportedReplay() async throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let clock = OfflineWorkoutTestClock()
        let started = try await OfflineWorkoutTestFixtures.startedAttempt(scope: scope, clock: clock)
        let attemptId = started.snapshot.attempt.attemptId

        let removeSet = OfflineWorkoutOperationDraft(
            operationId: "op-remove-two",
            kind: .removeSet,
            payload: OfflineWorkoutOperationPayload(
                exerciseId: OfflineWorkoutTestFixtures.exerciseOneId,
                setId: OfflineWorkoutTestFixtures.setTwoId
            ),
            clientTimestamp: clock.now()
        )
        _ = try await started.store.recordLocalOperation(attemptId: attemptId, draft: removeSet)
        let addSet = OfflineWorkoutOperationDraft(
            operationId: "op-add-reused-two",
            kind: .addSet,
            payload: OfflineWorkoutOperationPayload(
                exerciseId: OfflineWorkoutTestFixtures.exerciseOneId,
                newSetId: "client-reused-two",
                newSetNumber: 2,
                targetReps: 10,
                targetWeight: 135
            ),
            clientTimestamp: clock.now()
        )
        let reused = try await started.store.recordLocalOperation(attemptId: attemptId, draft: addSet)
        #expect(reused.snapshot.projection.set(withId: OfflineWorkoutTestFixtures.setTwoId)?.isRemoved == true)
        #expect(reused.snapshot.projection.set(withId: "client-reused-two")?.isRemoved == false)
        #expect(reused.snapshot.projection.set(withId: "client-reused-two")?.setNumber == 2)

        let skip = OfflineWorkoutOperationDraft(
            operationId: "op-skip-for-undo",
            kind: .skipSet,
            payload: OfflineWorkoutOperationPayload(
                exerciseId: OfflineWorkoutTestFixtures.exerciseOneId,
                setId: OfflineWorkoutTestFixtures.setOneId,
                status: .skipped
            ),
            clientTimestamp: clock.now()
        )
        _ = try await started.store.recordLocalOperation(attemptId: attemptId, draft: skip)
        let undoSkip = OfflineWorkoutOperationDraft(
            operationId: "op-unsupported-undo",
            kind: .undoSkipSet,
            payload: OfflineWorkoutOperationPayload(
                exerciseId: OfflineWorkoutTestFixtures.exerciseOneId,
                setId: OfflineWorkoutTestFixtures.setOneId
            ),
            clientTimestamp: clock.now()
        )
        let undone = try await started.store.recordLocalOperation(attemptId: attemptId, draft: undoSkip)
        #expect(undone.snapshot.projection.set(withId: OfflineWorkoutTestFixtures.setOneId)?.status == .pending)

        for operation in undone.snapshot.operations.dropLast() {
            _ = try await started.store.applyServerReceipt(OfflineWorkoutReceipt(
                receiptId: "receipt-\(operation.operationId)",
                operationId: operation.operationId,
                workoutId: OfflineWorkoutTestFixtures.workoutId,
                attemptId: attemptId,
                status: .accepted,
                serverRevision: operation.localSequence,
                acceptedAt: clock.now()
            ))
        }
        #expect(try await started.store.beginReplay(attemptId: attemptId) == nil)
        let blocked = try await started.store.attemptSnapshot(attemptId: attemptId)
        #expect(blocked.deliveries[undoSkip.operationId]?.state == .blocked)
        #expect(blocked.deliveries[undoSkip.operationId]?.requiresManualRetry == true)
        #expect(blocked.unresolvedConflicts.contains { $0.code == .invalidOperation })
        let afterReset = try await started.store.resetRetry(
            operationId: undoSkip.operationId,
            attemptId: attemptId
        )
        #expect(afterReset.deliveries[undoSkip.operationId]?.state == .blocked)
    }

    @Test("server set mappings update session-only sets and current exercise state persists")
    func mappingAndUIStatePersistence() async throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let clock = OfflineWorkoutTestClock()
        let storage = OfflineWorkoutMemoryStorage()
        let started = try await OfflineWorkoutTestFixtures.startedAttempt(
            scope: scope,
            storage: storage,
            clock: clock
        )
        let attemptId = started.snapshot.attempt.attemptId
        let addDraft = OfflineWorkoutOperationDraft(
            operationId: "op-add-extra",
            kind: .addSet,
            payload: OfflineWorkoutOperationPayload(
                exerciseId: OfflineWorkoutTestFixtures.exerciseTwoId,
                newSetId: "client-extra",
                newSetNumber: 2,
                targetReps: 8,
                targetWeight: 105
            ),
            clientTimestamp: clock.now()
        )
        _ = try await started.store.recordLocalOperation(attemptId: attemptId, draft: addDraft)
        let mapped = try await started.store.applyServerReceipt(OfflineWorkoutReceipt(
            receiptId: "receipt-add-extra",
            operationId: addDraft.operationId,
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            status: .accepted,
            serverRevision: 2,
            acceptedAt: clock.now(),
            setMappings: [
                OfflineWorkoutSetMapping(
                    clientSetId: "client-extra",
                    serverSetId: "server-extra",
                    exerciseId: OfflineWorkoutTestFixtures.exerciseTwoId
                )
            ]
        ))
        #expect(mapped.projection.set(withId: "client-extra")?.serverSetId == "server-extra")

        let logDraft = OfflineWorkoutTestFixtures.logDraft(timestamp: clock.now())
        _ = try await started.store.recordLocalOperation(attemptId: attemptId, draft: logDraft)
        let selected = try await started.store.setCurrentExercise(
            attemptId: attemptId,
            exerciseId: OfflineWorkoutTestFixtures.exerciseTwoId
        )
        #expect(selected.projection.currentExerciseId == OfflineWorkoutTestFixtures.exerciseTwoId)
        #expect(selected.projection.restState != nil)
        let stale = try await started.store.dismissRest(attemptId: attemptId, sourceOperationId: "earlier-set")
        #expect(stale.projection.restState == selected.projection.restState)
        let dismissed = try await started.store.dismissRest(attemptId: attemptId, sourceOperationId: logDraft.operationId)
        #expect(dismissed.projection.restState == nil)

        let relaunched = OfflineWorkoutTestFixtures.makeStore(
            scope: scope,
            storage: storage,
            clock: clock
        )
        let restored = try await relaunched.attemptSnapshot(attemptId: attemptId)
        #expect(restored.projection.currentExerciseId == OfflineWorkoutTestFixtures.exerciseTwoId)
        #expect(restored.projection.restState == nil)
        #expect(restored.attempt.restDismissedOperationId == logDraft.operationId)
    }
}
