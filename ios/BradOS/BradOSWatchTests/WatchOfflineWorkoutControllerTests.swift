import Foundation
import XCTest
@testable import Brad_OS_Watch

@MainActor
final class WatchOfflineWorkoutControllerTests: XCTestCase {
    func testDismissRestSendsTheExactSetAndRetriesOnReconnect() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let h = WatchOfflineControllerHarness.make(scope: scope)
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        _ = try await h.store.storePackage(package)
        _ = await h.controller.startAttempt(workoutId: package.workoutId)
        let attemptId = try XCTUnwrap(h.controller.state.activeAttemptId)
        _ = await h.controller.logSet(
            attemptId: attemptId, exerciseId: "bench", setId: "bench-1", reps: 8, weight: 100
        )
        let rest = try XCTUnwrap(h.controller.state.activeProjection?.restState)
        h.transport.durableMessages.removeAll()
        await h.controller.dismissRest(attemptId: attemptId, sourceOperationId: rest.sourceOperationId)
        XCTAssertNil(h.controller.state.activeProjection?.restState)
        let sent = try XCTUnwrap(h.transport.durableMessages.first?[WCMessageKey.offlineOperations] as? Data)
        let message = try XCTUnwrap(JSONSerialization.jsonObject(with: sent) as? [String: Any])
        XCTAssertEqual(message["attemptId"] as? String, attemptId)
        XCTAssertEqual(message["dismissedRestOperationId"] as? String, rest.sourceOperationId)

        let resumed = WatchOfflineControllerHarness.make(
            scope: scope, storeStorage: h.storeStorage, metadataStorage: h.metadataStorage, clock: h.clock
        )
        resumed.transport.isPhoneReachable = true
        await resumed.controller.onConnectivityChanged()
        XCTAssertNil(resumed.controller.state.activeProjection?.restState)
        let retry = try XCTUnwrap(resumed.transport.durableMessages.last?[WCMessageKey.offlineOperations] as? Data)
        let sync = try XCTUnwrap(JSONSerialization.jsonObject(with: retry) as? [String: Any])
        XCTAssertEqual(sync["dismissedRestOperationId"] as? String, rest.sourceOperationId)
    }

    func testConnectedSetWaitsForPhoneEvenIfConnectionDrops() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let h = WatchOfflineControllerHarness.make(scope: scope)
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        _ = try await h.store.storePackage(package)
        h.transport.isPhoneReachable = true
        _ = await h.controller.startAttempt(workoutId: package.workoutId)
        let attemptId = try XCTUnwrap(h.controller.state.activeAttemptId)
        _ = await h.controller.logSet(
            attemptId: attemptId, exerciseId: "bench", setId: "bench-1", reps: 8, weight: 100
        )
        XCTAssertNil(h.controller.state.restPresentation(at: h.clock.now()))
        h.transport.isPhoneReachable = false
        await h.controller.refresh()
        XCTAssertNil(h.controller.state.restPresentation(at: h.clock.now()))
        let rest = try XCTUnwrap(h.controller.state.activeProjection?.restState)
        let timer = RestTimerState(
            workoutId: package.workoutId, startedAt: h.clock.now().addingTimeInterval(-10),
            targetSeconds: 90, exerciseId: "bench", setNumber: 1
        )
        let stale = RestTimerSnapshot(revision: 2, timer: timer, sourceOperationId: "old")
        let confirmed = RestTimerSnapshot(revision: 3, timer: timer, sourceOperationId: rest.sourceOperationId)
        let clear = RestTimerSnapshot(revision: 4, timer: nil, sourceOperationId: rest.sourceOperationId)
        let state = h.controller.state
        XCTAssertTrue(state.waitingForRest(stale))
        XCTAssertNil(state.restPresentation(at: h.clock.now(), phone: stale))
        XCTAssertFalse(state.waitingForRest(confirmed))
        let first = try XCTUnwrap(state.restPresentation(at: h.clock.now(), phone: confirmed))
        XCTAssertEqual(first.remainingSeconds, 80)
        h.clock.advance(12)
        XCTAssertEqual(state.restPresentation(at: h.clock.now(), phone: confirmed)?.remainingSeconds, 68)
        let changed = RestTimerState(
            workoutId: package.workoutId, startedAt: timer.startedAt,
            targetSeconds: 15, exerciseId: "bench", setNumber: 1
        )
        let update = RestTimerSnapshot(revision: 4, timer: changed, sourceOperationId: rest.sourceOperationId)
        let expired = try XCTUnwrap(state.restPresentation(at: h.clock.now(), phone: update))
        XCTAssertTrue(expired.isExpired)
        XCTAssertFalse(expired.shouldNotify(after: first))
        XCTAssertFalse(state.waitingForRest(clear))
        XCTAssertNil(state.restPresentation(at: h.clock.now(), phone: clear))
    }

    func testStandaloneRestSurvivesRelaunchAndReconnectWithoutRestart() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let h = WatchOfflineControllerHarness.make(scope: scope)
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        _ = try await h.store.storePackage(package)
        _ = await h.controller.startAttempt(workoutId: package.workoutId)
        let attemptId = try XCTUnwrap(h.controller.state.activeAttemptId)
        _ = await h.controller.logSet(
            attemptId: attemptId, exerciseId: "bench", setId: "bench-1", reps: 8, weight: 100
        )
        let before = try XCTUnwrap(h.controller.state.restPresentation(at: h.clock.now()))
        XCTAssertEqual(before.remainingSeconds, 90)
        h.clock.advance(35)
        let relaunched = WatchOfflineControllerHarness.make(
            scope: scope, storeStorage: h.storeStorage, metadataStorage: h.metadataStorage, clock: h.clock
        )
        relaunched.transport.isPhoneReachable = true
        await relaunched.controller.onConnectivityChanged()
        let first = try XCTUnwrap(relaunched.transport.durableMessages.first?[WCMessageKey.offlineOperations] as? Data)
        let batch = try XCTUnwrap(WatchOfflineWireDecoder.operations(from: first))
        XCTAssertEqual(batch.operations.last?.operationId, before.sourceOperationId)
        let state = relaunched.controller.state
        XCTAssertEqual(state.restPresentation(at: h.clock.now())?.remainingSeconds, 55)
        let timer = RestTimerState(
            workoutId: package.workoutId, startedAt: h.clock.now().addingTimeInterval(-35),
            targetSeconds: 90, exerciseId: "bench", setNumber: 1
        )
        let reply = RestTimerSnapshot(revision: 2, timer: timer, sourceOperationId: before.sourceOperationId)
        let after = try XCTUnwrap(state.restPresentation(at: h.clock.now(), phone: reply))
        XCTAssertEqual(after.remainingSeconds, 55)
        XCTAssertFalse(after.shouldNotify(after: before))
        h.clock.advance(55)
        let end = try XCTUnwrap(state.restPresentation(at: h.clock.now(), phone: reply))
        XCTAssertTrue(end.shouldNotify(after: after))
        XCTAssertFalse(end.shouldNotify(after: end))
    }

    func testPackagePrefetchPersistsOnlyCompleteValidPackages() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let h = WatchOfflineControllerHarness.make(scope: nil)
        let today = try WatchOfflineTestFixtures.package(workoutId: "workout-a", scope: scope)
        let future = try WatchOfflineTestFixtures.package(
            workoutId: "workout-b",
            scheduledLocalDate: "2026-12-31",
            scope: scope
        )
        let envelope = WatchOfflinePackageEnvelope(
            senderDeviceId: "phone-device",
            packages: [today, future],
            verifiedAt: h.clock.now()
        )

        let reply = await h.controller.handleOfflineWatchMessage([
            WCMessageKey.offlinePackage: try XCTUnwrap(WatchOfflineWireDecoder.encode(envelope))
        ])

        XCTAssertEqual(reply["received"] as? Bool, true)
        await h.controller.refresh()
        XCTAssertEqual(h.controller.state.schedule.count, 2)
        XCTAssertEqual(h.controller.state.phoneDeviceId, "phone-device")
        XCTAssertEqual(h.controller.state.schedule.first?.availability, .available)
        XCTAssertEqual(h.controller.state.scope, scope)
        XCTAssertEqual(h.controller.state.lastSyncedAt, h.clock.now())

        let invalid = try WatchOfflineTestFixtures.package(
            workoutId: "workout-invalid",
            scope: scope,
            exercises: []
        )
        let invalidEnvelope = WatchOfflinePackageEnvelope(
            senderDeviceId: "phone-device",
            packages: [invalid],
            verifiedAt: h.clock.now()
        )
        let invalidReply = await h.controller.handleOfflineWatchMessage([
            WCMessageKey.offlinePackage: try XCTUnwrap(WatchOfflineWireDecoder.encode(invalidEnvelope))
        ])

        XCTAssertEqual(invalidReply["received"] as? Bool, false)
        await h.controller.refresh()
        XCTAssertEqual(h.controller.state.schedule.map(\.cached.package.workoutId), ["workout-a", "workout-b"])
        XCTAssertNotNil(h.controller.state.errorMessage)

        h.transport.durableMessages.removeAll()
        await h.controller.requestPackagePrefetch()
        let requestData = try XCTUnwrap(
            h.transport.lastData(forKey: WCMessageKey.offlineOperations, in: h.transport.durableMessages)
        )
        let request = try XCTUnwrap(
            WatchOfflineWireDecoder.operations(from: requestData)
        )
        XCTAssertTrue(request.requestsPackageSync)
        XCTAssertEqual(request.scope, scope)
        XCTAssertTrue(request.operations.isEmpty)
    }

    func testWatchLocalLifecyclePersistsActualsRestCompletionAndRelaunch() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let storeStorage = OfflineWorkoutMemoryStorage()
        let metadataStorage = OfflineWorkoutMemoryStorage()
        let clock = WatchOfflineTestClock()
        let h = WatchOfflineControllerHarness.make(
            scope: scope,
            storeStorage: storeStorage,
            metadataStorage: metadataStorage,
            clock: clock
        )
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        _ = await h.controller.handleOfflineWatchMessage([
            WCMessageKey.offlinePackage: try packageEnvelopeData(
                packages: [package],
                verifiedAt: clock.now()
            )
        ])
        await h.controller.refresh()

        let started = await h.controller.startAttempt(workoutId: package.workoutId)
        XCTAssertTrue(started)
        let attemptId = try XCTUnwrap(h.controller.state.activeAttemptId)
        XCTAssertEqual(h.controller.state.activeSnapshot?.operations.map(\.kind), [.start])
        XCTAssertEqual(h.controller.state.activeHealthEffect?.stage, .active)
        XCTAssertEqual(h.health.startCalls.count, 1)
        XCTAssertEqual(h.transport.durableMessages.count, 1)
        XCTAssertEqual(h.controller.state.activeSyncDisplay?.isWorkoutConfirmed, false)

        clock.advance(60)
        let firstOutcome = await h.controller.logSet(
            attemptId: attemptId,
            exerciseId: "bench",
            setId: "bench-1",
            reps: 7,
            weight: 112.5
        )
        XCTAssertEqual(firstOutcome, .savedLocally)
        let logged = try XCTUnwrap(h.controller.state.activeSnapshot?.projection.set(withId: "bench-1"))
        XCTAssertEqual(logged.status, .completed)
        XCTAssertEqual(logged.actualReps, 7)
        XCTAssertEqual(logged.actualWeight, 112.5)
        XCTAssertEqual(h.controller.state.activeSnapshot?.projection.restState?.targetSeconds, 90)
        XCTAssertEqual(
            h.controller.state.activeSnapshot?.projection.restState?.sourceOperationId,
            logged.lastOperationId
        )

        let restSourceId = try XCTUnwrap(h.controller.state.activeSnapshot?.projection.restState?.sourceOperationId)
        clock.advance(30)
        let corrected = await h.controller.correctSet(
            attemptId: attemptId,
            exerciseId: "bench",
            setId: "bench-1",
            reps: 9,
            weight: 107.5
        )
        XCTAssertTrue(corrected)
        let correctedSet = try XCTUnwrap(h.controller.state.activeSnapshot?.projection.set(withId: "bench-1"))
        XCTAssertEqual(correctedSet.actualReps, 9)
        XCTAssertEqual(correctedSet.actualWeight, 107.5)
        XCTAssertEqual(
            h.controller.state.activeSnapshot?.projection.restState?.sourceOperationId,
            restSourceId
        )

        let skipped = await h.controller.skipSet(attemptId: attemptId, exerciseId: "bench", setId: "bench-2")
        XCTAssertTrue(skipped)
        XCTAssertEqual(
            h.controller.state.activeSnapshot?.projection.set(withId: "bench-2")?.status,
            .skipped
        )
        let undoSkipped = await h.controller.undoSkipSet(attemptId: attemptId, exerciseId: "bench", setId: "bench-2")
        XCTAssertTrue(undoSkipped)
        let unlogged = await h.controller.unlogSet(attemptId: attemptId, exerciseId: "bench", setId: "bench-1")
        XCTAssertTrue(unlogged)
        XCTAssertEqual(h.controller.state.activeSnapshot?.projection.set(withId: "bench-1")?.status, .pending)
        let relogged = await h.controller.logSet(
            attemptId: attemptId,
            exerciseId: "bench",
            setId: "bench-1",
            reps: 8,
            weight: 100
        )
        XCTAssertEqual(relogged, .savedLocally)

        let unconfirmed = await h.controller.completeAttempt(
            attemptId: attemptId,
            confirmRemainingSets: false
        )
        XCTAssertFalse(unconfirmed)
        XCTAssertNotNil(h.controller.state.saveError)
        XCTAssertEqual(h.controller.state.activeAttemptId, attemptId)

        clock.advance(300)
        let completed = await h.controller.completeAttempt(
            attemptId: attemptId,
            confirmRemainingSets: true
        )
        XCTAssertTrue(completed)
        XCTAssertNil(h.controller.state.activeAttemptId)
        XCTAssertEqual(h.controller.state.lastCompletedAttemptId, attemptId)
        XCTAssertEqual(h.controller.state.attempts.first?.attempt.status, .completedLocally)
        XCTAssertEqual(h.controller.state.lastCompletedSyncDisplay?.headline, "Workout finished")
        XCTAssertTrue(h.controller.state.lastCompletedSyncDisplay?.detail.contains("Sync pending") == true)
        XCTAssertEqual(h.controller.state.lastCompletedSyncDisplay?.isWorkoutConfirmed, false)
        XCTAssertEqual(h.health.finishCalls.count, 1)
        XCTAssertEqual(h.controller.state.attempts.first?.localSummary?.completedSetCount, 1)
        XCTAssertEqual(h.controller.state.attempts.first?.localSummary?.remainingSetCount, 1)
        XCTAssertEqual(h.controller.state.attempts.first?.localSummary?.confirmedRemainingSets, true)
        XCTAssertEqual(h.controller.state.schedule.first?.action, .viewPendingResult)

        let relaunched = WatchOfflineControllerHarness.make(
            scope: scope,
            storeStorage: storeStorage,
            metadataStorage: metadataStorage,
            health: h.health,
            clock: clock
        )
        await relaunched.controller.refresh()
        XCTAssertNil(relaunched.controller.state.activeAttemptId)
        XCTAssertEqual(relaunched.controller.state.schedule.first?.action, .viewPendingResult)
        XCTAssertEqual(relaunched.controller.state.attempts.first?.attempt.attemptId, attemptId)
        XCTAssertEqual(
            relaunched.controller.state.attempts.first?.projection.set(withId: "bench-1")?.actualReps,
            8
        )
        XCTAssertEqual(h.health.startCalls.count, 1)

        let lateLog = await relaunched.controller.logSet(
            attemptId: attemptId,
            exerciseId: "bench",
            setId: "bench-2",
            reps: 8,
            weight: 100
        )
        guard case .failed = lateLog else {
            XCTFail("Expected completed attempt to reject late log")
            return
        }
        let relaunchedAttempt = try await relaunched.store.attemptSnapshot(attemptId: attemptId)
        XCTAssertEqual(relaunchedAttempt.operations.count, 8)
    }

    func testPeerCustodyIsNotServerAckAndTerminalReceiptsConfirmOnce() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let h = WatchOfflineControllerHarness.make(scope: scope)
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        await storePackageAndRefresh(package, harness: h)
        let attemptId = try await startLogAndComplete(harness: h)
        let beforeReceipts = try await h.store.attemptSnapshot(attemptId: attemptId)

        h.transport.isPhoneReachable = true
        h.transport.replyProvider = { message in
            guard let data = message[WCMessageKey.offlineOperations] as? Data,
                  let batch = WatchOfflineWireDecoder.operations(from: data),
                  let last = batch.operations.last else { return nil }
            let ack = OfflineWorkoutPeerAcknowledgement(
                scope: scope,
                workoutId: batch.workoutId ?? package.workoutId,
                attemptId: batch.attemptId ?? attemptId,
                writerDeviceId: last.writerDeviceId,
                writerGeneration: last.writerGeneration,
                highWaterSequence: last.localSequence,
                acceptedAt: h.clock.now()
            )
            guard let ackData = WatchOfflineWireDecoder.encode(ack) else { return nil }
            return [
                "received": true,
                WCMessageKey.offlineCustody: ackData
            ]
        }
        await h.controller.syncPendingOperations()

        let afterPeerAck = try await h.store.attemptSnapshot(attemptId: attemptId)
        XCTAssertEqual(
            afterPeerAck.operations.count,
            beforeReceipts.operations.count
        )
        XCTAssertFalse(afterPeerAck.isFullySynced)
        XCTAssertEqual(h.controller.state.lastCompletedSyncDisplay?.isWorkoutConfirmed, false)
        XCTAssertNotEqual(h.controller.state.lastCompletedSyncDisplay?.phase, .synced)

        let receipts = makeAcceptedReceipts(for: beforeReceipts, package: package)
        let receiptReply = await h.controller.handleOfflineWatchMessage([
            WCMessageKey.offlineReceipts: try XCTUnwrap(WatchOfflineWireDecoder.encode(receipts))
        ])
        XCTAssertEqual(receiptReply["received"] as? Bool, true)
        await h.controller.refresh()

        let synced = try await h.store.attemptSnapshot(attemptId: attemptId)
        XCTAssertEqual(synced.attempt.status, .completedSynced)
        XCTAssertTrue(synced.isFullySynced)
        XCTAssertEqual(h.controller.state.lastCompletedSyncDisplay?.phase, .synced)
        XCTAssertEqual(h.controller.state.lastCompletedSyncDisplay?.headline, "Synced")
        XCTAssertEqual(h.controller.state.lastCompletedSyncDisplay?.pendingOperationCount, 0)
        XCTAssertEqual(h.controller.state.schedule.first?.action, .viewSynced)

        _ = await h.controller.handleOfflineWatchMessage([
            WCMessageKey.offlineReceipts: try XCTUnwrap(WatchOfflineWireDecoder.encode(receipts))
        ])
        let replayed = try await h.store.attemptSnapshot(attemptId: attemptId)
        XCTAssertEqual(replayed.receipts.count, synced.receipts.count)
        XCTAssertTrue(replayed.isFullySynced)

        let unknown = OfflineWorkoutReceipt(
            receiptId: "unknown",
            operationId: "missing-operation",
            workoutId: package.workoutId,
            attemptId: "missing-attempt",
            status: .accepted,
            serverRevision: 99,
            acceptedAt: h.clock.now()
        )
        let unknownReply = await h.controller.handleOfflineWatchMessage([
            WCMessageKey.offlineReceipts: try XCTUnwrap(WatchOfflineWireDecoder.encode([unknown]))
        ])
        XCTAssertEqual(unknownReply["received"] as? Bool, false)
        let afterUnknown = try await h.store.attemptSnapshot(attemptId: attemptId)
        XCTAssertEqual(afterUnknown.receipts.count, synced.receipts.count)
    }

    func testHandoffToPhoneFreezesAndFencesLateWrites() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let storeStorage = OfflineWorkoutMemoryStorage()
        let metadataStorage = OfflineWorkoutMemoryStorage()
        let clock = WatchOfflineTestClock()
        let h = WatchOfflineControllerHarness.make(
            scope: scope,
            storeStorage: storeStorage,
            metadataStorage: metadataStorage,
            clock: clock
        )
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        await storePackageAndRefresh(package, harness: h)
        let started = await h.controller.startAttempt(workoutId: package.workoutId)
        XCTAssertTrue(started)
        let attemptId = try XCTUnwrap(h.controller.state.activeAttemptId)
        _ = await h.controller.logSet(
            attemptId: attemptId,
            exerciseId: "bench",
            setId: "bench-1",
            reps: 8,
            weight: 105
        )
        h.transport.isPhoneReachable = true
        h.transport.replyProvider = { message in
            guard let handoffData = message[WCMessageKey.offlineHandoff] as? Data,
                  let transfer = WatchOfflineWireDecoder.decode(
                      OfflineWorkoutHandoffTransfer.self,
                      from: handoffData
                  ),
                  let digest = try? transfer.computeSnapshotDigest() else { return nil }
            let acknowledgement = OfflineWorkoutCustodyAcknowledgement(
                handoffId: transfer.handoff.handoffId,
                scope: transfer.handoff.scope,
                workoutId: transfer.handoff.workoutId,
                attemptId: transfer.handoff.attemptId,
                ownerDeviceId: "phone-device",
                writerGeneration: transfer.handoff.toGeneration,
                highWaterSequence: transfer.handoff.highWaterSequence,
                acceptedAt: clock.now(),
                snapshotDigest: digest
            )
            guard let ackData = WatchOfflineWireDecoder.encode(acknowledgement) else { return nil }
            return [
                "received": true,
                WCMessageKey.offlineCustody: ackData
            ]
        }

        let handedOff = await h.controller.offerHandoffToPhone(attemptId: attemptId)

        XCTAssertTrue(handedOff)
        XCTAssertTrue(h.health.finishCalls.isEmpty)
        XCTAssertNotNil(h.transport.lastData(forKey: WCMessageKey.offlineHandoff, in: h.transport.durableMessages))
        let transferred = try await h.store.attemptSnapshot(attemptId: attemptId)
        XCTAssertEqual(transferred.custody.state, .transferred)
        XCTAssertEqual(transferred.custody.ownerDeviceId, "phone-device")
        XCTAssertEqual(transferred.custody.writerGeneration, 2)
        XCTAssertEqual(h.controller.state.activeOwnership?.ownership, .remoteWriter(deviceId: "phone-device"))
        XCTAssertTrue(h.controller.state.activeOwnership?.isReadOnly == true)
        XCTAssertEqual(h.controller.state.activeOwnership?.headline, "Continue on iPhone")

        let operationCount = transferred.operations.count
        let late = await h.controller.logSet(
            attemptId: attemptId,
            exerciseId: "bench",
            setId: "bench-2",
            reps: 8,
            weight: 105
        )
        guard case .failed = late else {
            XCTFail("Expected late write to be fenced")
            return
        }
        let afterLate = try await h.store.attemptSnapshot(attemptId: attemptId)
        XCTAssertEqual(afterLate.operations.count, operationCount)
    }

    func testFailedHandoffStaysFrozenAndResumesWhenPhoneReturns() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let storeStorage = OfflineWorkoutMemoryStorage()
        let metadataStorage = OfflineWorkoutMemoryStorage()
        let clock = WatchOfflineTestClock()
        let h = WatchOfflineControllerHarness.make(
            scope: scope,
            storeStorage: storeStorage,
            metadataStorage: metadataStorage,
            clock: clock
        )
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        await storePackageAndRefresh(package, harness: h)
        let started = await h.controller.startAttempt(workoutId: package.workoutId)
        XCTAssertTrue(started)
        let attemptId = try XCTUnwrap(h.controller.state.activeAttemptId)
        h.transport.isPhoneReachable = true
        h.transport.replyProvider = { _ in nil }

        let firstAttempt = await h.controller.offerHandoffToPhone(attemptId: attemptId)

        XCTAssertFalse(firstAttempt)
        let frozen = try await h.store.attemptSnapshot(attemptId: attemptId)
        XCTAssertEqual(frozen.custody.state, .frozen)
        XCTAssertEqual(h.controller.state.activeOwnership?.headline, "Handoff pending")
        XCTAssertTrue(h.controller.state.activeOwnership?.isReadOnly == true)

        let relaunched = WatchOfflineControllerHarness.make(
            scope: scope,
            storeStorage: storeStorage,
            metadataStorage: metadataStorage,
            clock: clock
        )
        await relaunched.controller.refresh()
        XCTAssertEqual(relaunched.controller.state.activeOwnership?.headline, "Handoff pending")
        let frozenLog = await relaunched.controller.logSet(
            attemptId: attemptId,
            exerciseId: "bench",
            setId: "bench-1",
            reps: 8,
            weight: 100
        )
        guard case .failed = frozenLog else {
            XCTFail("Expected frozen custody to reject writes")
            return
        }

        relaunched.transport.isPhoneReachable = true
        relaunched.transport.replyProvider = { message in
            guard let data = message[WCMessageKey.offlineHandoff] as? Data,
                  let transfer = WatchOfflineWireDecoder.decode(
                      OfflineWorkoutHandoffTransfer.self,
                      from: data
                  ),
                  let digest = try? transfer.computeSnapshotDigest() else { return nil }
            let ack = OfflineWorkoutCustodyAcknowledgement(
                handoffId: transfer.handoff.handoffId,
                scope: transfer.handoff.scope,
                workoutId: transfer.handoff.workoutId,
                attemptId: transfer.handoff.attemptId,
                ownerDeviceId: "phone-device",
                writerGeneration: transfer.handoff.toGeneration,
                highWaterSequence: transfer.handoff.highWaterSequence,
                acceptedAt: clock.now(),
                snapshotDigest: digest
            )
            guard let ackData = WatchOfflineWireDecoder.encode(ack) else { return nil }
            return [
                "received": true,
                WCMessageKey.offlineCustody: ackData
            ]
        }
        let resumed = await relaunched.controller.retryPendingHandoff(attemptId: attemptId)
        XCTAssertTrue(resumed)
        let resumedSnapshot = try await relaunched.store.attemptSnapshot(attemptId: attemptId)
        XCTAssertEqual(resumedSnapshot.custody.state, .transferred)
    }

    func testIncomingHandoffMakesWatchOwnerAfterDurableCustodyAcknowledgement() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let clock = WatchOfflineTestClock()
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        let phoneHarness = WatchOfflineControllerHarness.make(
            scope: scope,
            deviceId: "phone-device",
            clock: clock
        )
        await storePackageAndRefresh(package, harness: phoneHarness)
        let phoneStart = try await phoneHarness.store.startAttempt(workoutId: package.workoutId)
        let attemptId = phoneStart.snapshot.attempt.attemptId
        _ = try await phoneHarness.store.recordLocalOperation(
            attemptId: attemptId,
            draft: OfflineWorkoutOperationDraft(
                kind: .logSet,
                payload: .init(
                    exerciseId: "bench",
                    setId: "bench-1",
                    actualReps: 8,
                    actualWeight: 105,
                    status: .completed
                ),
                clientTimestamp: clock.now()
            )
        )
        let handoff = try await phoneHarness.store.beginHandoff(
            attemptId: attemptId,
            toDeviceId: "watch-device"
        )
        let transfer = try await phoneHarness.store.handoffTransfer(
            handoffId: handoff.handoffId,
            attemptId: attemptId
        )
        let transferData = try XCTUnwrap(WatchOfflineWireDecoder.encode(transfer))

        let watchHarness = WatchOfflineControllerHarness.make(scope: nil, clock: clock)
        let reply = await watchHarness.controller.handleOfflineWatchMessage([
            WCMessageKey.offlineHandoff: transferData
        ])

        XCTAssertEqual(reply["received"] as? Bool, true)
        let custodyData = try XCTUnwrap(reply[WCMessageKey.offlineCustody] as? Data)
        let acknowledgement = try XCTUnwrap(
            WatchOfflineWireDecoder.decode(OfflineWorkoutCustodyAcknowledgement.self, from: custodyData)
        )
        XCTAssertEqual(acknowledgement.ownerDeviceId, "watch-device")
        XCTAssertEqual(acknowledgement.writerGeneration, 2)
        XCTAssertEqual(acknowledgement.handoffId, handoff.handoffId)
        await watchHarness.controller.refresh()
        XCTAssertEqual(watchHarness.controller.state.activeOwnership?.ownership, .localWriter)
        XCTAssertEqual(watchHarness.controller.state.activeSnapshot?.operations.count, 2)
        XCTAssertEqual(watchHarness.controller.state.activeHealthEffect, nil)

        let duplicateReply = await watchHarness.controller.handleOfflineWatchMessage([
            WCMessageKey.offlineHandoff: transferData
        ])
        XCTAssertEqual(duplicateReply["received"] as? Bool, true)
        let watchAttempts = try await watchHarness.store.attempts()
        XCTAssertEqual(watchAttempts.count, 1)

        let outcome = await watchHarness.controller.logSet(
            attemptId: attemptId,
            exerciseId: "bench",
            setId: "bench-2",
            reps: 9,
            weight: 110
        )
        XCTAssertEqual(outcome, .savedLocally)
        let updated = try await watchHarness.store.attemptSnapshot(attemptId: attemptId)
        XCTAssertEqual(updated.operations.last?.writerDeviceId, "watch-device")
        XCTAssertEqual(updated.operations.last?.writerGeneration, 2)
        XCTAssertEqual(updated.operations.last?.localSequence, 3)
    }

    func testHealthEffectDeniedFailureRetryAndDedupeStaySeparateFromJournal() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        let deniedHealth = TestWatchHealthEffectExecutor()
        deniedHealth.auth = .denied
        let denied = WatchOfflineControllerHarness.make(scope: scope, health: deniedHealth)
        await storePackageAndRefresh(package, harness: denied)
        let deniedStarted = await denied.controller.startAttempt(workoutId: package.workoutId)
        XCTAssertTrue(deniedStarted)
        let deniedAttemptId = try XCTUnwrap(denied.controller.state.activeAttemptId)
        XCTAssertEqual(denied.controller.state.activeHealthEffect?.stage, .denied)
        XCTAssertEqual(denied.controller.state.activeHealthDisplay?.detail, "Health not recorded · Permission denied")
        let deniedCompleted = await denied.controller.completeAttempt(
            attemptId: deniedAttemptId,
            confirmRemainingSets: true
        )
        XCTAssertTrue(deniedCompleted)
        XCTAssertEqual(denied.controller.state.attempts.first?.attempt.status, .completedLocally)
        XCTAssertEqual(denied.controller.state.activeHealthEffect, nil)
        XCTAssertEqual(deniedHealth.startCalls.count, 0)

        deniedHealth.auth = .authorized
        await denied.controller.retryHealthEffect(attemptId: deniedAttemptId)
        await denied.controller.refresh()
        let deniedRecord = try denied.metadata.healthEffect(
            scopeId: scope.identifier,
            attemptId: deniedAttemptId
        )
        XCTAssertEqual(deniedRecord?.stage, .completed)
        XCTAssertEqual(deniedHealth.finishCalls.count, 1)
        XCTAssertEqual(deniedHealth.finishCalls.first?.endedAt, deniedRecord?.endedAt)
        let deniedAttempts = try await denied.store.attempts()
        XCTAssertEqual(deniedAttempts.count, 1)

        let transientHealth = TestWatchHealthEffectExecutor()
        transientHealth.startError = .failed(category: "healthkit")
        let transient = WatchOfflineControllerHarness.make(scope: scope, health: transientHealth)
        await storePackageAndRefresh(package, harness: transient)
        let transientStarted = await transient.controller.startAttempt(workoutId: package.workoutId)
        XCTAssertTrue(transientStarted)
        XCTAssertEqual(transient.controller.state.activeHealthEffect?.stage, .failed)
        XCTAssertEqual(transient.controller.state.activeHealthEffect?.requiresManualRetry, false)
        let attemptId = try XCTUnwrap(transient.controller.state.activeAttemptId)
        let originalStart = try XCTUnwrap(transient.controller.state.activeSnapshot?.attempt.startedAt)
        transientHealth.startError = nil
        let failedStartCalls = transientHealth.startCalls.count
        await transient.controller.retryHealthEffect(attemptId: attemptId)
        await transient.controller.refresh()
        XCTAssertEqual(transientHealth.startCalls.count, failedStartCalls + 1)
        XCTAssertEqual(transientHealth.startCalls.last?.startedAt, originalStart)
        XCTAssertEqual(transient.controller.state.activeHealthEffect?.stage, .active)
        let transientSnapshot = try await transient.store.attemptSnapshot(attemptId: attemptId)
        XCTAssertEqual(transientSnapshot.operations.count, 1)

        transientHealth.finishError = .failed(category: "healthkit")
        transient.clock.advance(600)
        let transientCompleted = await transient.controller.completeAttempt(
            attemptId: attemptId,
            confirmRemainingSets: true
        )
        XCTAssertTrue(transientCompleted)
        XCTAssertEqual(transient.controller.state.attempts.first?.attempt.status, .completedLocally)
        let failedRecord = try transient.metadata.healthEffect(scopeId: scope.identifier, attemptId: attemptId)
        XCTAssertEqual(failedRecord?.stage, .failed)
        XCTAssertNotNil(failedRecord?.endedAt)
        let failedEndedAt = try XCTUnwrap(failedRecord?.endedAt)
        transientHealth.finishError = nil
        await transient.controller.retryHealthEffect(attemptId: attemptId)
        await transient.controller.refresh()
        let recovered = try transient.metadata.healthEffect(scopeId: scope.identifier, attemptId: attemptId)
        XCTAssertEqual(recovered?.stage, .completed)
        XCTAssertEqual(recovered?.endedAt, failedEndedAt)
        XCTAssertEqual(transientHealth.startCalls.count, failedStartCalls + 1)
        let transientAttempts = try await transient.store.attempts()
        XCTAssertEqual(transientAttempts.count, 1)

        let recordedHealth = TestWatchHealthEffectExecutor()
        recordedHealth.hasRecorded = true
        let recorded = WatchOfflineControllerHarness.make(scope: scope, health: recordedHealth)
        await storePackageAndRefresh(package, harness: recorded)
        let recordedStarted = await recorded.controller.startAttempt(workoutId: package.workoutId)
        XCTAssertTrue(recordedStarted)
        let recordedAttemptId = try XCTUnwrap(recorded.controller.state.activeAttemptId)
        let record = try recorded.metadata.healthEffect(
            scopeId: scope.identifier,
            attemptId: recordedAttemptId
        )
        XCTAssertEqual(record?.stage, .completed)
        XCTAssertEqual(recordedHealth.startCalls.count, 0)
    }

    func testRelaunchRestoresActiveAttemptRestAndReconcilesHealthOnce() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let storeStorage = OfflineWorkoutMemoryStorage()
        let metadataStorage = OfflineWorkoutMemoryStorage()
        let clock = WatchOfflineTestClock()
        let firstHealth = TestWatchHealthEffectExecutor()
        let h = WatchOfflineControllerHarness.make(
            scope: scope,
            storeStorage: storeStorage,
            metadataStorage: metadataStorage,
            health: firstHealth,
            clock: clock
        )
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        await storePackageAndRefresh(package, harness: h)
        let started = await h.controller.startAttempt(workoutId: package.workoutId)
        XCTAssertTrue(started)
        let attemptId = try XCTUnwrap(h.controller.state.activeAttemptId)
        clock.advance(60)
        let logged = await h.controller.logSet(
            attemptId: attemptId,
            exerciseId: "bench",
            setId: "bench-1",
            reps: 7,
            weight: 112.5
        )
        XCTAssertEqual(logged, .savedLocally)
        let restSource = try XCTUnwrap(
            h.controller.state.activeSnapshot?.projection.restState?.sourceOperationId
        )
        let startedAt = try XCTUnwrap(h.controller.state.activeSnapshot?.attempt.startedAt)
        XCTAssertEqual(firstHealth.startCalls.count, 1)

        let restartedHealth = TestWatchHealthEffectExecutor()
        let relaunched = WatchOfflineControllerHarness.make(
            scope: scope,
            storeStorage: storeStorage,
            metadataStorage: metadataStorage,
            health: restartedHealth,
            clock: clock
        )
        await relaunched.controller.refresh()

        XCTAssertEqual(relaunched.controller.state.activeAttemptId, attemptId)
        XCTAssertEqual(relaunched.controller.state.activeSnapshot?.operations.count, 2)
        let restoredSet = try XCTUnwrap(
            relaunched.controller.state.activeSnapshot?.projection.set(withId: "bench-1")
        )
        XCTAssertEqual(restoredSet.actualReps, 7)
        XCTAssertEqual(restoredSet.actualWeight, 112.5)
        XCTAssertEqual(
            relaunched.controller.state.activeSnapshot?.projection.restState?.sourceOperationId,
            restSource
        )
        XCTAssertEqual(restartedHealth.startCalls.count, 0)

        await relaunched.controller.reconcileHealthEffects()
        XCTAssertEqual(restartedHealth.startCalls.count, 1)
        XCTAssertEqual(restartedHealth.startCalls.first?.startedAt, startedAt)
        await relaunched.controller.reconcileHealthEffects()
        XCTAssertEqual(restartedHealth.startCalls.count, 1)
        let afterReconcile = try await relaunched.store.attemptSnapshot(attemptId: attemptId)
        XCTAssertEqual(afterReconcile.attempt.attemptId, attemptId)
        XCTAssertEqual(afterReconcile.operations.count, 2)
        let record = try relaunched.metadata.healthEffect(
            scopeId: scope.identifier,
            attemptId: attemptId
        )
        XCTAssertEqual(record?.stage, .active)
    }

    func testFailedLocalWriteRetainsDraftAndRetriesWithSameOperation() async throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let h = WatchOfflineControllerHarness.make(scope: scope)
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        await storePackageAndRefresh(package, harness: h)
        let started = await h.controller.startAttempt(workoutId: package.workoutId)
        XCTAssertTrue(started)
        let attemptId = try XCTUnwrap(h.controller.state.activeAttemptId)

        h.storeStorage.setFailNextSave(.beforePersisting)
        let beforePersist = await h.controller.logSet(
            attemptId: attemptId,
            exerciseId: "bench",
            setId: "bench-1",
            reps: 7,
            weight: 102.5
        )
        guard case .failed = beforePersist else {
            XCTFail("Expected persisted local write failure")
            return
        }
        let firstDraft = try XCTUnwrap(h.controller.state.failedDraft)
        XCTAssertEqual(h.controller.state.saveError, "Set not saved — retry")
        XCTAssertEqual(
            h.controller.state.activeSnapshot?.projection.set(withId: "bench-1")?.status,
            .pending
        )
        let afterFailure = try await h.store.attemptSnapshot(attemptId: attemptId)
        XCTAssertEqual(afterFailure.operations.count, 1)

        let firstRetry = await h.controller.logSet(
            attemptId: attemptId,
            exerciseId: "bench",
            setId: "bench-1",
            reps: 7,
            weight: 102.5,
            operationId: firstDraft.operationId,
            timestamp: firstDraft.timestamp
        )
        XCTAssertEqual(firstRetry, .savedLocally)
        XCTAssertNil(h.controller.state.failedDraft)
        XCTAssertEqual(
            h.controller.state.activeSnapshot?.projection.set(withId: "bench-1")?.actualWeight,
            102.5
        )

        h.storeStorage.setFailNextSave(.afterPersisting)
        let afterPersist = await h.controller.logSet(
            attemptId: attemptId,
            exerciseId: "bench",
            setId: "bench-2",
            reps: 6,
            weight: 100
        )
        guard case .failed = afterPersist else {
            XCTFail("Expected post-persist local write failure")
            return
        }
        let secondDraft = try XCTUnwrap(h.controller.state.failedDraft)
        XCTAssertEqual(secondDraft.setId, "bench-2")
        let secondRetry = await h.controller.logSet(
            attemptId: attemptId,
            exerciseId: "bench",
            setId: "bench-2",
            reps: 6,
            weight: 100,
            operationId: secondDraft.operationId,
            timestamp: secondDraft.timestamp
        )
        XCTAssertEqual(secondRetry, .savedLocally)
        let settled = try await h.store.attemptSnapshot(attemptId: attemptId)
        XCTAssertEqual(settled.operations.count, 3)
        XCTAssertEqual(settled.projection.set(withId: "bench-2")?.actualReps, 6)
        XCTAssertEqual(settled.projection.completedSetCount, 2)
    }

    private func storePackageAndRefresh(
        _ package: OfflineWorkoutPackage,
        harness: WatchOfflineControllerHarness
    ) async {
        guard let data = try? packageEnvelopeData(
            packages: [package],
            verifiedAt: harness.clock.now()
        ) else { return }
        _ = await harness.controller.handleOfflineWatchMessage([
            WCMessageKey.offlinePackage: data
        ])
        await harness.controller.refresh()
    }

    private func startLogAndComplete(harness: WatchOfflineControllerHarness) async throws -> String {
        let started = await harness.controller.startAttempt(workoutId: "workout-1")
        XCTAssertTrue(started)
        let attemptId = try XCTUnwrap(harness.controller.state.activeAttemptId)
        harness.clock.advance(60)
        let logged = await harness.controller.logSet(
            attemptId: attemptId,
            exerciseId: "bench",
            setId: "bench-1",
            reps: 8,
            weight: 105
        )
        XCTAssertEqual(logged, .savedLocally)
        harness.clock.advance(300)
        let completed = await harness.controller.completeAttempt(
            attemptId: attemptId,
            confirmRemainingSets: true
        )
        XCTAssertTrue(completed)
        return attemptId
    }

    private func packageEnvelopeData(
        packages: [OfflineWorkoutPackage],
        verifiedAt: Date
    ) throws -> Data {
        try XCTUnwrap(
            WatchOfflineWireDecoder.encode(
                WatchOfflinePackageEnvelope(
                    senderDeviceId: "phone-device",
                    packages: packages,
                    verifiedAt: verifiedAt
                )
            )
        )
    }

    private func makeAcceptedReceipts(
        for snapshot: OfflineWorkoutAttemptSnapshot,
        package: OfflineWorkoutPackage
    ) -> [OfflineWorkoutReceipt] {
        snapshot.operations.map { operation in
            let isComplete = operation.kind == .complete
            return OfflineWorkoutReceipt(
                receiptId: "receipt-\(operation.operationId)",
                operationId: operation.operationId,
                workoutId: package.workoutId,
                attemptId: snapshot.attempt.attemptId,
                status: .accepted,
                serverRevision: operation.localSequence,
                acceptedAt: snapshot.attempt.endedAt ?? snapshot.attempt.startedAt,
                effects: isComplete
                    ? [
                        OfflineWorkoutEffectReceipt(
                            effectId: "effect-\(operation.operationId)",
                            kind: .progression,
                            status: .completed,
                            mandatory: true,
                            completedAt: snapshot.attempt.endedAt ?? snapshot.attempt.startedAt
                        )
                    ]
                    : [],
                isTerminal: isComplete
            )
        }
    }
}
