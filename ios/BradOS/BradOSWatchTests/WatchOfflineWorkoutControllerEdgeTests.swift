import Foundation
import XCTest
@testable import Brad_OS_Watch

@MainActor
final class WatchOfflineWorkoutControllerEdgeTests: XCTestCase {
    func testScopeSwitchQuarantinesPendingWorkAndRejectsCrossScopeMessages() async throws {
        let devScope = try WatchOfflineTestFixtures.scope()
        let prodScope = try WatchOfflineTestFixtures.scope(
            environment: "https://brad-os.web.app/api/prod"
        )
        let storeStorage = OfflineWorkoutMemoryStorage()
        let h = WatchOfflineControllerHarness.make(
            scope: devScope,
            storeStorage: storeStorage
        )
        let devPackage = try WatchOfflineTestFixtures.package(scope: devScope)
        await sendPackage(devPackage, harness: h)
        let devStarted = await h.controller.startAttempt(workoutId: devPackage.workoutId)
        XCTAssertTrue(devStarted)
        let devAttemptId = try XCTUnwrap(h.controller.state.activeAttemptId)
        h.transport.durableMessages.removeAll()

        let prodPackage = try WatchOfflineTestFixtures.package(workoutId: "workout-prod", scope: prodScope)
        await sendPackage(prodPackage, harness: h)
        await h.controller.refresh()

        XCTAssertEqual(h.controller.state.scope, prodScope)
        XCTAssertEqual(h.controller.state.schedule.map(\.cached.package.workoutId), ["workout-prod"])
        XCTAssertNil(h.controller.state.activeAttemptId)
        XCTAssertTrue(h.controller.state.attempts.isEmpty)
        XCTAssertEqual(h.controller.state.scopeQuarantinedNotice != nil, true)
        let quarantined = await h.store.quarantinedScopes()
        XCTAssertEqual(quarantined, [devScope])
        XCTAssertTrue(h.transport.durableMessages.allSatisfy { message in
            guard let data = message[WCMessageKey.offlineOperations] as? Data,
                  let batch = WatchOfflineWireDecoder.operations(from: data) else { return true }
            return batch.scope != devScope
        })

        let devOperation = WatchOfflineTestFixtures.operation(
            id: "op-dev-cross-scope",
            sequence: 2,
            kind: .logSet,
            payload: .init(
                exerciseId: "bench",
                setId: "bench-1",
                actualReps: 8,
                actualWeight: 100,
                status: .completed
            ),
            attemptId: devAttemptId
        )
        let crossScopeEnvelope = WatchOfflineOperationsEnvelope(
            scope: devScope,
            senderDeviceId: "phone-device",
            workoutId: devPackage.workoutId,
            attemptId: devAttemptId,
            operations: [devOperation]
        )
        let crossScopeReply = await h.controller.handleOfflineWatchMessage([
            WCMessageKey.offlineOperations: try XCTUnwrap(WatchOfflineWireDecoder.encode(crossScopeEnvelope))
        ])
        XCTAssertEqual(crossScopeReply["received"] as? Bool, false)
        let attemptsAfterCrossScope = try await h.store.attempts()
        XCTAssertTrue(attemptsAfterCrossScope.isEmpty)

        let devReceipt = OfflineWorkoutReceipt(
            receiptId: "receipt-dev",
            operationId: "op-dev",
            workoutId: devPackage.workoutId,
            attemptId: devAttemptId,
            status: .accepted,
            serverRevision: 1,
            acceptedAt: h.clock.now()
        )
        let receiptReply = await h.controller.handleOfflineWatchMessage([
            WCMessageKey.offlineReceipts: try XCTUnwrap(WatchOfflineWireDecoder.encode([devReceipt]))
        ])
        XCTAssertEqual(receiptReply["received"] as? Bool, false)
        let attemptsAfterReceipt = try await h.store.attempts()
        XCTAssertTrue(attemptsAfterReceipt.isEmpty)

        await sendPackage(devPackage, harness: h)
        await h.controller.refresh()
        XCTAssertEqual(h.controller.state.scope, devScope)
        XCTAssertEqual(h.controller.state.activeAttemptId, devAttemptId)
        let restoredAttempts = try await h.store.attempts()
        XCTAssertEqual(restoredAttempts.count, 1)
    }

    func testDivergentAttemptsAndCompetingSetValuesRequireExplicitReview() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let h = WatchOfflineControllerHarness.make(scope: scope)
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        await sendPackage(package, harness: h)
        let started = await h.controller.startAttempt(workoutId: package.workoutId)
        XCTAssertTrue(started)
        let localAttemptId = try XCTUnwrap(h.controller.state.activeAttemptId)
        _ = await h.controller.logSet(
            attemptId: localAttemptId,
            exerciseId: "bench",
            setId: "bench-1",
            reps: 8,
            weight: 100
        )
        let localBefore = try await h.store.attemptSnapshot(attemptId: localAttemptId)

        let phone = WatchOfflineControllerHarness.make(scope: scope, deviceId: "phone-device")
        await sendPackage(package, harness: phone)
        let phoneStart = try await phone.store.startAttempt(workoutId: package.workoutId)
        let remoteSnapshot = phoneStart.snapshot
        let remoteEnvelope = WatchOfflineOperationsEnvelope(
            scope: scope,
            senderDeviceId: "phone-device",
            workoutId: package.workoutId,
            attemptId: remoteSnapshot.attempt.attemptId,
            package: package,
            snapshot: remoteSnapshot,
            operations: remoteSnapshot.operations
        )

        _ = await h.controller.handleOfflineWatchMessage([
            WCMessageKey.offlineOperations: try XCTUnwrap(WatchOfflineWireDecoder.encode(remoteEnvelope))
        ])
        await h.controller.refresh()

        let mergedAttempts = try await h.store.attempts()
        XCTAssertEqual(mergedAttempts.count, 2)
        XCTAssertTrue(h.controller.state.conflicts.contains { $0.code == .divergentAttempts })
        XCTAssertEqual(h.controller.state.activeSyncDisplay?.phase, .needsReview)
        let localAfterMerge = try await h.store.attemptSnapshot(attemptId: localAttemptId)
        XCTAssertEqual(localAfterMerge.operations.count, localBefore.operations.count)
        XCTAssertEqual(localAfterMerge.projection.set(withId: "bench-1")?.actualWeight, 100)

        let conflict = try XCTUnwrap(h.controller.state.conflicts.first { $0.code == .divergentAttempts })
        let resolved = await h.controller.resolveConflict(
            conflictId: conflict.conflictId,
            resolution: OfflineWorkoutConflictResolution(
                kind: .keepLocal,
                selectedAttemptId: localAttemptId,
                resolvedByDeviceId: "watch-device"
            )
        )
        XCTAssertTrue(resolved)
        await h.controller.refresh()
        XCTAssertTrue(h.controller.state.conflicts.isEmpty)
        let remaining = try await h.store.attempts()
        XCTAssertEqual(remaining.count, 2)
        XCTAssertEqual(remaining.first { $0.attempt.attemptId == localAttemptId }?.attempt.status, .active)
        XCTAssertEqual(remaining.first { $0.attempt.attemptId == remoteSnapshot.attempt.attemptId }?.attempt.status, .superseded)

        let competingOperation = OfflineWorkoutOperation(
            operationId: "op-competing-log",
            workoutId: package.workoutId,
            attemptId: localAttemptId,
            writerDeviceId: "watch-device",
            writerGeneration: 1,
            localSequence: 3,
            kind: .logSet,
            payload: .init(
                exerciseId: "bench",
                setId: "bench-1",
                actualReps: 4,
                actualWeight: 80,
                status: .completed
            ),
            clientTimestamp: h.clock.now().addingTimeInterval(10)
        )
        let peerBatch = WatchOfflineOperationsEnvelope(
            scope: scope,
            senderDeviceId: "phone-device",
            workoutId: package.workoutId,
            attemptId: localAttemptId,
            operations: [competingOperation]
        )
        let peerReply = await h.controller.handleOfflineWatchMessage([
            WCMessageKey.offlineOperations: try XCTUnwrap(WatchOfflineWireDecoder.encode(peerBatch))
        ])
        XCTAssertEqual(peerReply["received"] as? Bool, false)
        let afterPeerRejection = try await h.store.attemptSnapshot(attemptId: localAttemptId)
        XCTAssertEqual(afterPeerRejection.operations.count, localAfterMerge.operations.count)
        XCTAssertEqual(afterPeerRejection.projection.set(withId: "bench-1")?.actualWeight, 100)
        XCTAssertEqual(afterPeerRejection.projection.set(withId: "bench-1")?.actualReps, 8)

        var changedSnapshot = afterPeerRejection
        changedSnapshot.operations[1] = OfflineWorkoutOperation(
            operationId: afterPeerRejection.operations[1].operationId,
            workoutId: package.workoutId,
            attemptId: localAttemptId,
            writerDeviceId: "watch-device",
            writerGeneration: 1,
            localSequence: 2,
            kind: .logSet,
            payload: .init(
                exerciseId: "bench",
                setId: "bench-1",
                actualReps: 2,
                actualWeight: 50,
                status: .completed
            ),
            clientTimestamp: afterPeerRejection.operations[1].clientTimestamp
        )
        let changedEnvelope = WatchOfflineOperationsEnvelope(
            scope: scope,
            senderDeviceId: "phone-device",
            workoutId: package.workoutId,
            attemptId: localAttemptId,
            snapshot: changedSnapshot,
            operations: changedSnapshot.operations
        )
        _ = await h.controller.handleOfflineWatchMessage([
            WCMessageKey.offlineOperations: try XCTUnwrap(WatchOfflineWireDecoder.encode(changedEnvelope))
        ])
        await h.controller.refresh()
        XCTAssertTrue(h.controller.state.conflicts.contains { $0.code == .duplicateOperationMismatch })
        let conflictingSnapshot = try await h.store.attemptSnapshot(attemptId: localAttemptId)
        XCTAssertEqual(
            conflictingSnapshot.projection.set(withId: "bench-1")?.actualWeight,
            100
        )
    }

    func testMirrorForwardingPersistsBeforeSendAndAppliesOnlyAfterPeerAck() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let storeStorage = OfflineWorkoutMemoryStorage()
        let metadataStorage = OfflineWorkoutMemoryStorage()
        let clock = WatchOfflineTestClock()
        let watch = WatchOfflineControllerHarness.make(
            scope: scope,
            storeStorage: storeStorage,
            metadataStorage: metadataStorage,
            clock: clock
        )
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        await sendPackage(package, harness: watch)
        let phone = WatchOfflineControllerHarness.make(
            scope: scope,
            deviceId: "phone-device",
            clock: clock
        )
        await sendPackage(package, harness: phone)
        let phoneStart = try await phone.store.startAttempt(workoutId: package.workoutId)
        let phoneAttemptId = phoneStart.snapshot.attempt.attemptId
        _ = try await phone.store.recordLocalOperation(
            attemptId: phoneAttemptId,
            draft: OfflineWorkoutOperationDraft(
                kind: .logSet,
                payload: .init(
                    exerciseId: "bench",
                    setId: "bench-1",
                    actualReps: 8,
                    actualWeight: 100,
                    status: .completed
                ),
                clientTimestamp: clock.now()
            )
        )
        let mirrorSnapshot = try await phone.store.attemptSnapshot(attemptId: phoneAttemptId)
        let mirrorEnvelope = WatchOfflineOperationsEnvelope(
            scope: scope,
            senderDeviceId: "phone-device",
            workoutId: package.workoutId,
            attemptId: phoneAttemptId,
            package: package,
            snapshot: mirrorSnapshot,
            operations: mirrorSnapshot.operations
        )
        _ = await watch.controller.handleOfflineWatchMessage([
            WCMessageKey.offlineOperations: try XCTUnwrap(WatchOfflineWireDecoder.encode(mirrorEnvelope))
        ])
        await watch.controller.refresh()
        XCTAssertEqual(watch.controller.state.activeAttemptId, phoneAttemptId)
        XCTAssertEqual(
            watch.controller.state.activeOwnership?.ownership,
            .remoteWriter(deviceId: "phone-device")
        )
        XCTAssertEqual(watch.controller.state.activeSnapshot?.projection.set(withId: "bench-2")?.status, .pending)

        watch.transport.isPhoneReachable = true
        await watch.controller.refresh()
        watch.transport.replyProvider = { _ in nil }
        let first = await watch.controller.logSet(
            attemptId: phoneAttemptId,
            exerciseId: "bench",
            setId: "bench-2",
            reps: 7,
            weight: 102.5
        )
        XCTAssertEqual(first, .pendingForward)
        XCTAssertEqual(
            watch.controller.state.activeSnapshot?.projection.set(withId: "bench-2")?.status,
            .pending
        )
        XCTAssertEqual(
            watch.controller.state.activeSnapshot?.projection.restState?.sourceOperationId,
            mirrorSnapshot.operations.last?.operationId
        )
        let outbox = try watch.metadata.mirrorOutbox(
            scopeId: scope.identifier,
            attemptId: phoneAttemptId
        )
        XCTAssertEqual(outbox.count, 1)
        XCTAssertEqual(outbox.first?.state, .pendingTransport)
        let firstSent = try XCTUnwrap(
            watch.transport.lastData(
                forKey: WCMessageKey.offlineOperations,
                in: watch.transport.durableMessages
            )
        )
        let sentBatch = try XCTUnwrap(WatchOfflineWireDecoder.operations(from: firstSent))
        let sentOperation = try XCTUnwrap(sentBatch.operations.first)
        XCTAssertEqual(sentOperation.writerDeviceId, "phone-device")
        XCTAssertEqual(sentOperation.writerGeneration, 1)
        XCTAssertEqual(sentOperation.localSequence, 3)
        XCTAssertEqual(sentOperation.originDeviceId, "watch-device")
        XCTAssertEqual(sentOperation.payload.actualReps, 7)
        XCTAssertEqual(sentOperation.payload.actualWeight, 102.5)

        await watch.controller.syncPendingOperations()
        let afterRetryOutbox = try watch.metadata.mirrorOutbox(
            scopeId: scope.identifier,
            attemptId: phoneAttemptId
        )
        XCTAssertEqual(afterRetryOutbox.count, 1)
        XCTAssertEqual(afterRetryOutbox.first?.operation.operationId, sentOperation.operationId)
        XCTAssertEqual(
            watch.controller.state.activeSnapshot?.projection.set(withId: "bench-2")?.status,
            .pending
        )

        let ack = OfflineWorkoutPeerAcknowledgement(
            scope: scope,
            workoutId: package.workoutId,
            attemptId: phoneAttemptId,
            writerDeviceId: "phone-device",
            writerGeneration: 1,
            highWaterSequence: 3,
            acceptedAt: clock.now()
        )
        _ = await watch.controller.handleOfflineWatchMessage([
            WCMessageKey.offlineCustody: try XCTUnwrap(WatchOfflineWireDecoder.encode(ack))
        ])
        await watch.controller.refresh()
        let acceptedSet = try XCTUnwrap(
            watch.controller.state.activeSnapshot?.projection.set(withId: "bench-2")
        )
        XCTAssertEqual(acceptedSet.status, .completed)
        XCTAssertEqual(acceptedSet.actualReps, 7)
        XCTAssertEqual(acceptedSet.actualWeight, 102.5)
        XCTAssertEqual(
            watch.controller.state.activeSnapshot?.projection.restState?.sourceOperationId,
            sentOperation.operationId
        )
        let acceptedOutbox = try watch.metadata.mirrorOutbox(
            scopeId: scope.identifier,
            attemptId: phoneAttemptId
        )
        XCTAssertEqual(acceptedOutbox.first?.state, .peerAccepted)
        XCTAssertEqual(watch.controller.state.activeSyncDisplay?.isWorkoutConfirmed, false)

        let receipt = OfflineWorkoutReceipt(
            receiptId: "server-\(sentOperation.operationId)",
            operationId: sentOperation.operationId,
            workoutId: package.workoutId,
            attemptId: phoneAttemptId,
            status: .accepted,
            serverRevision: 3,
            acceptedAt: clock.now()
        )
        _ = await watch.controller.handleOfflineWatchMessage([
            WCMessageKey.offlineReceipts: try XCTUnwrap(WatchOfflineWireDecoder.encode([receipt]))
        ])
        let outboxAfterReceipt = try watch.metadata.mirrorOutbox(
            scopeId: scope.identifier,
            attemptId: phoneAttemptId
        )
        XCTAssertTrue(outboxAfterReceipt.isEmpty)

        watch.transport.isPhoneReachable = false
        await watch.controller.refresh()
        let disconnectedCorrection = await watch.controller.correctSet(
            attemptId: phoneAttemptId,
            exerciseId: "bench",
            setId: "bench-2",
            reps: 8,
            weight: 100
        )
        XCTAssertFalse(disconnectedCorrection)
        let outboxAfterDisconnected = try watch.metadata.mirrorOutbox(
            scopeId: scope.identifier,
            attemptId: phoneAttemptId
        )
        XCTAssertTrue(outboxAfterDisconnected.isEmpty)
    }

    func testRecoveryBranchPreservesPhoneAttemptAndAllowsWatchLogging() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let h = WatchOfflineControllerHarness.make(scope: scope)
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        await sendPackage(package, harness: h)
        let phoneAttempt = try WatchOfflineTestFixtures.attempt(
            package: package,
            attemptId: "attempt-phone",
            deviceId: "phone-device"
        )
        let phoneSnapshot = WatchOfflineTestFixtures.snapshot(
            package: package,
            attempt: phoneAttempt,
            custody: WatchOfflineTestFixtures.custody(
                package: package,
                attemptId: "attempt-phone",
                ownerDeviceId: "phone-device"
            ),
            operations: [
                WatchOfflineTestFixtures.operation(
                    id: "op-phone-start",
                    sequence: 1,
                    kind: .start,
                    payload: .init(),
                    attemptId: "attempt-phone",
                    deviceId: "phone-device"
                )
            ]
        )
        let mirrorEnvelope = WatchOfflineOperationsEnvelope(
            scope: scope,
            senderDeviceId: "phone-device",
            workoutId: package.workoutId,
            attemptId: "attempt-phone",
            package: package,
            snapshot: phoneSnapshot,
            operations: phoneSnapshot.operations
        )
        _ = await h.controller.handleOfflineWatchMessage([
            WCMessageKey.offlineOperations: try XCTUnwrap(WatchOfflineWireDecoder.encode(mirrorEnvelope))
        ])
        await h.controller.refresh()
        XCTAssertEqual(h.controller.state.activeAttemptId, "attempt-phone")

        let created = await h.controller.createRecoveryBranch(workoutId: package.workoutId)

        XCTAssertTrue(created)
        let attempts = try await h.store.attempts(forWorkoutId: package.workoutId)
        XCTAssertEqual(attempts.count, 2)
        let localBranch = try XCTUnwrap(
            attempts.first { $0.attempt.startedByDeviceId == "watch-device" }
        )
        XCTAssertNotEqual(localBranch.attempt.attemptId, "attempt-phone")
        XCTAssertEqual(localBranch.custody.ownerDeviceId, "watch-device")
        XCTAssertEqual(localBranch.operations.map(\.kind), [.start])
        XCTAssertEqual(
            attempts.first { $0.attempt.attemptId == "attempt-phone" }?.operations.count,
            1
        )
        XCTAssertTrue(h.controller.state.conflicts.contains { $0.code == .divergentAttempts })
        XCTAssertTrue(h.controller.state.recoveryBranchNotice?.contains("Independent branch") == true)
        XCTAssertEqual(h.health.startCalls.count, 0)

        let logged = await h.controller.logSet(
            attemptId: localBranch.attempt.attemptId,
            exerciseId: "bench",
            setId: "bench-1",
            reps: 6,
            weight: 95
        )
        XCTAssertEqual(logged, .savedLocally)
        let updatedLocal = try await h.store.attemptSnapshot(attemptId: localBranch.attempt.attemptId)
        XCTAssertEqual(updatedLocal.projection.set(withId: "bench-1")?.actualReps, 6)
        let untouchedPhone = try await h.store.attemptSnapshot(attemptId: "attempt-phone")
        XCTAssertEqual(untouchedPhone.operations.count, 1)
    }

    func testEquipmentCueCachingAndLegacyCompatibility() async throws {
        let oldExerciseJSON = Data("""
        {"exerciseId":"bench","name":"Cable Row","totalSets":2,"completedSets":0,"sets":[]}
        """.utf8)
        let oldExercise = try JSONDecoder().decode(WatchExerciseInfo.self, from: oldExerciseJSON)
        XCTAssertNil(oldExercise.equipmentCue)

        let newExercise = WatchExerciseInfo(
            exerciseId: "bench",
            name: "Cable Row",
            totalSets: 2,
            completedSets: 0,
            sets: [],
            equipmentCue: "Arcadia · low mark"
        )
        let newData = try JSONEncoder().encode(newExercise)
        let legacy = try JSONDecoder().decode(LegacyWatchExerciseInfo.self, from: newData)
        XCTAssertEqual(legacy.exerciseId, "bench")
        XCTAssertEqual(try JSONDecoder().decode(WatchExerciseInfo.self, from: newData).equipmentCue, "Arcadia · low mark")

        let scope = try WatchOfflineTestFixtures.scope()
        let storeStorage = OfflineWorkoutMemoryStorage()
        let metadataStorage = OfflineWorkoutMemoryStorage()
        let h = WatchOfflineControllerHarness.make(
            scope: scope,
            storeStorage: storeStorage,
            metadataStorage: metadataStorage
        )
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        await sendPackage(package, harness: h)
        let row = OfflineWorkoutPackageExercise(
            exerciseId: "row",
            name: "Cable Row",
            order: 1,
            restSeconds: 60,
            sets: [
                OfflineWorkoutPackageSet(
                    id: "row-1",
                    exerciseId: "row",
                    setNumber: 1,
                    targetReps: 10,
                    targetWeight: 80
                )
            ]
        )
        let context = WatchWorkoutContext(
            workoutId: package.workoutId,
            dayName: "Upper",
            exercises: [
                WatchExerciseInfo(
                    exerciseId: "bench",
                    name: "Cable Row",
                    totalSets: 2,
                    completedSets: 0,
                    sets: [],
                    equipmentCue: "  Arcadia ·  low\nmark "
                ),
                WatchExerciseInfo(
                    exerciseId: row.exerciseId,
                    name: row.name,
                    totalSets: 1,
                    completedSets: 0,
                    sets: [],
                    equipmentCue: "   "
                )
            ]
        )
        h.controller.cacheLegacyEquipmentCues(from: context)
        await h.controller.refresh()
        let cachedCues = try h.metadata.equipmentCues(
            scopeId: scope.identifier,
            workoutId: package.workoutId
        )
        XCTAssertEqual(cachedCues, ["bench": "Arcadia · low mark"])
        let started = await h.controller.startAttempt(workoutId: package.workoutId)
        XCTAssertTrue(started)
        await h.controller.refresh()
        XCTAssertEqual(h.controller.state.activeEquipmentCues["bench"], "Arcadia · low mark")
        XCTAssertEqual(
            h.controller.equipmentCue(forExerciseId: "bench"),
            "Arcadia · low mark"
        )
        XCTAssertNil(h.controller.equipmentCue(forExerciseId: "row"))

        let updatedContext = WatchWorkoutContext(
            workoutId: package.workoutId,
            dayName: "Upper",
            exercises: [
                WatchExerciseInfo(
                    exerciseId: "bench",
                    name: "Cable Row",
                    totalSets: 2,
                    completedSets: 0,
                    sets: [],
                    equipmentCue: "Nighthawk · flat"
                )
            ]
        )
        h.controller.cacheLegacyEquipmentCues(from: updatedContext)
        await h.controller.refresh()
        XCTAssertEqual(h.controller.equipmentCue(forExerciseId: "bench"), "Nighthawk · flat")

        let relaunched = WatchOfflineControllerHarness.make(
            scope: scope,
            storeStorage: storeStorage,
            metadataStorage: metadataStorage
        )
        await relaunched.controller.refresh()
        XCTAssertEqual(
            relaunched.controller.equipmentCue(forExerciseId: "bench"),
            "Nighthawk · flat"
        )
        XCTAssertNil(relaunched.controller.equipmentCue(forExerciseId: "row"))
    }

    func testOwnerAcceptsForwardedPeerOperationsWithCustodyAcknowledgement() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let h = WatchOfflineControllerHarness.make(scope: scope)
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        await sendPackage(package, harness: h)
        let started = await h.controller.startAttempt(workoutId: package.workoutId)
        XCTAssertTrue(started)
        let attemptId = try XCTUnwrap(h.controller.state.activeAttemptId)
        let forwarded = OfflineWorkoutOperation(
            operationId: "op-from-phone",
            workoutId: package.workoutId,
            attemptId: attemptId,
            writerDeviceId: "watch-device",
            writerGeneration: 1,
            localSequence: 2,
            kind: .logSet,
            payload: .init(
                exerciseId: "bench",
                setId: "bench-1",
                actualReps: 8,
                actualWeight: 103,
                status: .completed
            ),
            clientTimestamp: h.clock.now(),
            originDeviceId: "phone-device"
        )
        let envelope = WatchOfflineOperationsEnvelope(
            scope: scope,
            senderDeviceId: "phone-device",
            workoutId: package.workoutId,
            attemptId: attemptId,
            operations: [forwarded]
        )
        let data = try XCTUnwrap(WatchOfflineWireDecoder.encode(envelope))

        let reply = await h.controller.handleOfflineWatchMessage([
            WCMessageKey.offlineOperations: data
        ])

        XCTAssertEqual(reply["received"] as? Bool, true)
        let custodyData = try XCTUnwrap(reply[WCMessageKey.offlineCustody] as? Data)
        let custodyPayload = try XCTUnwrap(WatchOfflineWireDecoder.custody(from: custodyData))
        let acknowledgement = try XCTUnwrap(custodyPayload.peerAcknowledgement)
        XCTAssertEqual(acknowledgement.writerDeviceId, "watch-device")
        XCTAssertEqual(acknowledgement.writerGeneration, 1)
        XCTAssertEqual(acknowledgement.highWaterSequence, 2)
        XCTAssertEqual(
            h.controller.state.activeSnapshot?.projection.set(withId: "bench-1")?.actualWeight,
            103
        )
        let replay = await h.controller.handleOfflineWatchMessage([
            WCMessageKey.offlineOperations: data
        ])
        XCTAssertEqual(replay["received"] as? Bool, true)
        let snapshot = try await h.store.attemptSnapshot(attemptId: attemptId)
        XCTAssertEqual(snapshot.operations.count, 2)
        XCTAssertEqual(snapshot.operations.last?.operationId, "op-from-phone")
        XCTAssertEqual(snapshot.custody.lastAcceptedSequence, 2)
    }

    func testMultiplePendingWorkoutsKeepIndependentAttemptsAndSummaries() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let h = WatchOfflineControllerHarness.make(scope: scope)
        let firstPackage = try WatchOfflineTestFixtures.package(workoutId: "workout-a", scope: scope)
        let secondPackage = try WatchOfflineTestFixtures.package(
            workoutId: "workout-b",
            scheduledLocalDate: "2026-12-30",
            scope: scope
        )
        await sendPackage(firstPackage, harness: h)
        await sendPackage(secondPackage, harness: h)

        let startedFirst = await h.controller.startAttempt(workoutId: firstPackage.workoutId)
        XCTAssertTrue(startedFirst)
        let firstAttemptId = try XCTUnwrap(h.controller.state.activeAttemptId)
        let firstLog = await h.controller.logSet(
            attemptId: firstAttemptId,
            exerciseId: "bench",
            setId: "bench-1",
            reps: 7,
            weight: 95
        )
        XCTAssertEqual(firstLog, .savedLocally)
        let firstCompleted = await h.controller.completeAttempt(
            attemptId: firstAttemptId,
            confirmRemainingSets: true
        )
        XCTAssertTrue(firstCompleted)

        let startedSecond = await h.controller.startAttempt(workoutId: secondPackage.workoutId)
        XCTAssertTrue(startedSecond)
        let secondAttemptId = try XCTUnwrap(h.controller.state.activeAttemptId)
        XCTAssertNotEqual(secondAttemptId, firstAttemptId)
        let secondLog = await h.controller.logSet(
            attemptId: secondAttemptId,
            exerciseId: "bench",
            setId: "bench-1",
            reps: 6,
            weight: 85
        )
        XCTAssertEqual(secondLog, .savedLocally)
        await h.controller.refresh()

        let attempts = try await h.store.attempts()
        XCTAssertEqual(attempts.count, 2)
        let firstSnapshot = try await h.store.attemptSnapshot(attemptId: firstAttemptId)
        let secondSnapshot = try await h.store.attemptSnapshot(attemptId: secondAttemptId)
        XCTAssertEqual(firstSnapshot.attempt.status, .completedLocally)
        XCTAssertEqual(firstSnapshot.operations.count, 3)
        XCTAssertEqual(firstSnapshot.projection.set(withId: "bench-1")?.actualWeight, 95)
        XCTAssertEqual(firstSnapshot.localSummary?.completedSetCount, 1)
        XCTAssertEqual(secondSnapshot.attempt.status, .active)
        XCTAssertEqual(secondSnapshot.operations.count, 2)
        XCTAssertEqual(secondSnapshot.projection.set(withId: "bench-1")?.actualWeight, 85)
        XCTAssertEqual(h.controller.state.activeAttemptId, secondAttemptId)
        XCTAssertEqual(
            h.controller.state.schedule.first { $0.cached.package.workoutId == "workout-a" }?.action,
            WatchOfflineScheduleAction.viewPendingResult
        )
        XCTAssertEqual(
            h.controller.state.schedule.first { $0.cached.package.workoutId == "workout-b" }?.action,
            WatchOfflineScheduleAction.resume
        )
    }

    func testStalePackageRequiresExplicitConfirmationAndMissingPackageFailsClosed() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let clock = WatchOfflineTestClock()
        let h = WatchOfflineControllerHarness.make(scope: scope, clock: clock)
        let now = clock.now()
        let stalePackage = try WatchOfflineTestFixtures.package(
            packageId: "package-stale",
            generatedAt: now.addingTimeInterval(-120),
            expiresAt: now.addingTimeInterval(-60),
            scope: scope
        )
        await sendPackage(stalePackage, harness: h)

        let unavailable = await h.controller.startAttempt(workoutId: "workout-missing")
        XCTAssertFalse(unavailable)
        XCTAssertNotNil(h.controller.state.errorMessage)
        let unconfirmedStale = await h.controller.startAttempt(workoutId: stalePackage.workoutId)
        XCTAssertFalse(unconfirmedStale)
        let attemptsAfterStaleRejection = try await h.store.attempts()
        XCTAssertTrue(attemptsAfterStaleRejection.isEmpty)
        let staleEntry = try XCTUnwrap(h.controller.state.schedule.first)
        XCTAssertEqual(staleEntry.availability, .stale)
        XCTAssertEqual(staleEntry.requiresStaleConfirmation, true)
        XCTAssertEqual(staleEntry.action, WatchOfflineScheduleAction.confirmStaleStart)

        let confirmed = await h.controller.startAttempt(
            workoutId: stalePackage.workoutId,
            allowStalePackage: true
        )
        XCTAssertTrue(confirmed)
        let attemptsAfterConfirmation = try await h.store.attempts()
        XCTAssertEqual(attemptsAfterConfirmation.count, 1)
    }

    func testPlanRevisionUpdateReplacesScheduleEntryWhileActiveAttemptKeepsPreparedPackage() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let clock = WatchOfflineTestClock()
        let h = WatchOfflineControllerHarness.make(scope: scope, clock: clock)
        let firstPackage = try WatchOfflineTestFixtures.package(
            packageId: "package-v1",
            scope: scope
        )
        await sendPackage(firstPackage, harness: h)
        let started = await h.controller.startAttempt(workoutId: firstPackage.workoutId)
        XCTAssertTrue(started)
        let attemptId = try XCTUnwrap(h.controller.state.activeAttemptId)

        clock.advance(20)
        let secondPackage = try WatchOfflineTestFixtures.package(
            packageId: "package-v2",
            scope: scope
        )
        await sendPackage(secondPackage, harness: h)
        await h.controller.refresh()

        XCTAssertEqual(h.controller.state.schedule.count, 1)
        XCTAssertEqual(h.controller.state.schedule.first?.cached.package.packageId, "package-v1")
        XCTAssertEqual(h.controller.state.activePackage?.packageId, "package-v1")
        XCTAssertEqual(h.controller.state.activeAttemptId, attemptId)
        let cached = try await h.store.cachedPackages()
        XCTAssertEqual(Set(cached.map(\.package.packageId)), ["package-v1", "package-v2"])
    }

    private func sendPackage(
        _ package: OfflineWorkoutPackage,
        harness: WatchOfflineControllerHarness
    ) async {
        let envelope = WatchOfflinePackageEnvelope(
            senderDeviceId: "phone-device",
            packages: [package],
            verifiedAt: harness.clock.now()
        )
        guard let data = WatchOfflineWireDecoder.encode(envelope) else { return }
        _ = await harness.controller.handleOfflineWatchMessage([
            WCMessageKey.offlinePackage: data
        ])
        await harness.controller.refresh()
    }
}

private struct LegacyWatchExerciseInfo: Decodable {
    let exerciseId: String
    let name: String
    let totalSets: Int
    let completedSets: Int
}
