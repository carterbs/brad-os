import Foundation
import Testing
@testable import BradOSCore

@Suite("OfflineWorkoutCustody")
struct OfflineWorkoutCustodyTests {
    @Test("A dismissal on the receiving device survives a handoff frozen before the dismissal")
    func handoffPreservesMirrorDismissal() async throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let clock = OfflineWorkoutTestClock()
        let watch = OfflineWorkoutTestFixtures.makeStore(
            scope: scope, storage: OfflineWorkoutMemoryStorage(), deviceId: "watch", clock: clock
        )
        let phone = OfflineWorkoutTestFixtures.makeStore(
            scope: scope, storage: OfflineWorkoutMemoryStorage(), deviceId: "phone", clock: clock
        )
        let package = try OfflineWorkoutTestFixtures.package(scope: scope)
        _ = try await watch.storePackage(package)
        _ = try await phone.storePackage(package)
        let started = try await watch.startAttempt(workoutId: package.workoutId)
        let id = started.snapshot.attempt.attemptId
        let logged = try await watch.recordLocalOperation(
            attemptId: id, draft: OfflineWorkoutTestFixtures.logDraft(timestamp: clock.now())
        )
        _ = try await phone.mergePeerAttempt(logged.snapshot)
        let handoff = try await watch.beginHandoff(attemptId: id, toDeviceId: "phone")
        let transfer = try await watch.handoffTransfer(handoffId: handoff.handoffId, attemptId: id)
        _ = try await phone.dismissRest(attemptId: id, sourceOperationId: logged.operation.operationId)
        _ = try await phone.acceptHandoff(transfer)
        let received = try await phone.attemptSnapshot(attemptId: id)
        #expect(received.attempt.restDismissedOperationId == logged.operation.operationId)
        #expect(received.projection.restState == nil)
    }

    @Test("handoff freezes old writer, persists custody, and fences late operations", arguments: [false, true])
    func handoffFencesOldWriter(alreadyMirrored: Bool) async throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let clock = OfflineWorkoutTestClock()
        let watchStorage = OfflineWorkoutMemoryStorage()
        let watch = OfflineWorkoutTestFixtures.makeStore(
            scope: scope,
            storage: watchStorage,
            deviceId: "device-watch",
            clock: clock
        )
        _ = try await watch.storePackage(OfflineWorkoutTestFixtures.package(scope: scope), verifiedAt: clock.now())
        let start = try await watch.startAttempt(workoutId: OfflineWorkoutTestFixtures.workoutId)
        let attemptId = start.snapshot.attempt.attemptId
        _ = try await watch.recordLocalOperation(
            attemptId: attemptId,
            draft: OfflineWorkoutTestFixtures.logDraft(timestamp: clock.now())
        )

        let handoff = try await watch.beginHandoff(attemptId: attemptId, toDeviceId: "device-phone")
        #expect(handoff.stage == .sourceFrozen)
        #expect(handoff.fromGeneration == 1)
        #expect(handoff.toGeneration == 2)
        #expect(handoff.highWaterSequence == 2)
        let frozen = try await watch.attemptSnapshot(attemptId: attemptId)
        #expect(frozen.custody.state == .frozen)

        await OfflineWorkoutTestFixtures.expectStoreError(.notWriter) {
            _ = try await watch.recordLocalOperation(
                attemptId: attemptId,
                draft: OfflineWorkoutTestFixtures.logDraft(
                    setId: OfflineWorkoutTestFixtures.setTwoId,
                    timestamp: clock.now()
                )
            )
        }

        let relaunchedWatch = OfflineWorkoutTestFixtures.makeStore(
            scope: scope,
            storage: watchStorage,
            deviceId: "device-watch",
            clock: clock
        )
        let transfer = try await relaunchedWatch.handoffTransfer(
            handoffId: handoff.handoffId,
            attemptId: attemptId
        )
        #expect(transfer.package?.packageId == OfflineWorkoutTestFixtures.package(scope: scope).packageId)
        #expect(transfer.snapshot.operations.count == 2)
        #expect(try transfer.computeSnapshotDigest().count == 64)

        let phone = OfflineWorkoutTestFixtures.makeStore(
            scope: scope,
            storage: OfflineWorkoutMemoryStorage(),
            deviceId: "device-phone",
            clock: clock
        )
        if alreadyMirrored {
            _ = try await phone.storePackage(OfflineWorkoutTestFixtures.package(scope: scope), verifiedAt: clock.now())
            _ = try await phone.mergePeerAttempt(start.snapshot)
            // The phone received the server receipt after the Watch froze its transfer.
            _ = try await phone.applyServerReceipt(OfflineWorkoutReceipt(
                receiptId: "receipt-start",
                operationId: start.snapshot.operations[0].operationId,
                workoutId: OfflineWorkoutTestFixtures.workoutId,
                attemptId: attemptId,
                status: .accepted,
                serverRevision: 1,
                acceptedAt: clock.now()
            ))
        }
        let acknowledgement = try await phone.acceptHandoff(transfer)
        #expect(acknowledgement.ownerDeviceId == "device-phone")
        #expect(acknowledgement.writerGeneration == 2)
        #expect(acknowledgement.highWaterSequence == 2)
        let duplicateAck = try await phone.acceptHandoff(transfer)
        #expect(duplicateAck.acknowledgementId == acknowledgement.acknowledgementId)

        let phoneOperation = OfflineWorkoutTestFixtures.logDraft(
            setId: OfflineWorkoutTestFixtures.setTwoId,
            timestamp: clock.now()
        )
        let phoneAccepted = try await phone.recordLocalOperation(attemptId: attemptId, draft: phoneOperation)
        #expect(phoneAccepted.operation.writerGeneration == 2)
        #expect(phoneAccepted.operation.localSequence == 3)
        #expect(phoneAccepted.snapshot.attempt.serverRevision == (alreadyMirrored ? 1 : nil))

        let transferred = try await relaunchedWatch.acknowledgeHandoff(acknowledgement)
        #expect(transferred.custody.state == .transferred)
        #expect(transferred.custody.ownerDeviceId == "device-phone")
        _ = try await relaunchedWatch.acknowledgeHandoff(acknowledgement)

        let newOwner = try await phone.attemptSnapshot(attemptId: attemptId)
        let merged = try await relaunchedWatch.mergePeerAttempt(newOwner)
        #expect(merged == .merged(operationCount: 1))
        let observed = try await relaunchedWatch.attemptSnapshot(attemptId: attemptId)
        #expect(observed.operations.last?.operationId == phoneAccepted.operation.operationId)
        #expect(observed.custody.ownerDeviceId == "device-phone")

        await OfflineWorkoutTestFixtures.expectStoreError(.notWriter) {
            _ = try await relaunchedWatch.recordLocalOperation(
                attemptId: attemptId,
                draft: OfflineWorkoutTestFixtures.logDraft(
                    setId: OfflineWorkoutTestFixtures.setThreeId,
                    exerciseId: OfflineWorkoutTestFixtures.exerciseTwoId,
                    timestamp: clock.now()
                )
            )
        }
    }

    @Test("peer custody conflicts preserve the current owner and record remote custody")
    func peerCustodyConflict() async throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let clock = OfflineWorkoutTestClock()
        let started = try await OfflineWorkoutTestFixtures.startedAttempt(scope: scope, clock: clock)
        let attemptId = started.snapshot.attempt.attemptId

        let conflicting = OfflineWorkoutCustody(
            scope: scope,
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            ownerDeviceId: "device-other",
            writerGeneration: 1,
            state: .active,
            lastAcceptedSequence: 2,
            updatedAt: clock.now()
        )
        let conflictResult = try await started.store.applyPeerCustody(conflicting)
        guard case .conflict(let conflict) = conflictResult else {
            Issue.record("Expected custody conflict")
            return
        }
        #expect(conflict.code == .custodyConflict)
        let current = try #require(try await started.store.custody(attemptId: attemptId))
        #expect(current.ownerDeviceId == "device-phone")
        #expect(current.writerGeneration == 1)

        let remoteOnly = OfflineWorkoutCustody(
            scope: scope,
            workoutId: "workout-remote",
            attemptId: "attempt-remote",
            ownerDeviceId: "device-watch",
            writerGeneration: 1,
            state: .active,
            lastAcceptedSequence: 1,
            updatedAt: clock.now()
        )
        #expect(try await started.store.applyPeerCustody(remoteOnly) == .recordedRemoteCustody)
        #expect(try await started.store.custody(attemptId: "attempt-remote")?.ownerDeviceId == "device-watch")

        let sameWriter = OfflineWorkoutCustody(
            scope: scope,
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            ownerDeviceId: "device-phone",
            writerGeneration: 1,
            state: .active,
            lastAcceptedSequence: 1,
            updatedAt: clock.now()
        )
        #expect(try await started.store.applyPeerCustody(sameWriter) == .updated)
    }

    @Test("divergent attempts are preserved and require explicit resolution")
    func divergentAttempts() async throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let clock = OfflineWorkoutTestClock()
        let phone = OfflineWorkoutTestFixtures.makeStore(
            scope: scope,
            deviceId: "device-phone",
            clock: clock
        )
        let watch = OfflineWorkoutTestFixtures.makeStore(
            scope: scope,
            deviceId: "device-watch",
            clock: clock
        )
        _ = try await phone.storePackage(OfflineWorkoutTestFixtures.package(scope: scope), verifiedAt: clock.now())
        _ = try await watch.storePackage(OfflineWorkoutTestFixtures.package(scope: scope), verifiedAt: clock.now())
        let phoneStart = try await phone.startAttempt(workoutId: OfflineWorkoutTestFixtures.workoutId)
        let watchStart = try await watch.startAttempt(workoutId: OfflineWorkoutTestFixtures.workoutId)
        #expect(phoneStart.snapshot.attempt.attemptId != watchStart.snapshot.attempt.attemptId)

        let mergeResult = try await phone.mergePeerAttempt(watchStart.snapshot)
        guard case .divergent(let conflict) = mergeResult else {
            Issue.record("Expected divergent attempt conflict")
            return
        }
        #expect(conflict.code == .divergentAttempts)
        let both = try await phone.attempts(forWorkoutId: OfflineWorkoutTestFixtures.workoutId)
        #expect(both.count == 2)

        let resolution = OfflineWorkoutConflictResolution(
            kind: .keepLocal,
            selectedAttemptId: phoneStart.snapshot.attempt.attemptId,
            resolvedByDeviceId: "device-phone"
        )
        let resolved = try await phone.resolveConflict(conflictId: conflict.conflictId, resolution: resolution)
        #expect(resolved?.attempt.attemptId == phoneStart.snapshot.attempt.attemptId)
        let afterResolution = try await phone.attempts(forWorkoutId: OfflineWorkoutTestFixtures.workoutId)
        #expect(afterResolution.count == 2)
        let local = try #require(afterResolution.first { $0.attempt.attemptId == phoneStart.snapshot.attempt.attemptId })
        let remote = try #require(afterResolution.first { $0.attempt.attemptId == watchStart.snapshot.attempt.attemptId })
        #expect(local.attempt.status == .active)
        #expect(remote.attempt.status == .superseded)
        #expect(remote.operations.count == watchStart.snapshot.operations.count)
    }

    @Test("same-attempt safe merge appends non-overlapping operations and preserves conflicts")
    func safeMergeAndConflict() async throws {
        let scope = try OfflineWorkoutTestFixtures.scope()
        let clock = OfflineWorkoutTestClock()
        let started = try await OfflineWorkoutTestFixtures.startedAttempt(scope: scope, clock: clock)
        let attemptId = started.snapshot.attempt.attemptId
        let logOne = OfflineWorkoutTestFixtures.logDraft(timestamp: clock.now())
        let local = try await started.store.recordLocalOperation(attemptId: attemptId, draft: logOne)

        let remoteOperation = OfflineWorkoutOperation(
            operationId: "op-remote-set-two",
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            writerDeviceId: "device-phone",
            writerGeneration: 1,
            localSequence: 3,
            kind: .logSet,
            payload: OfflineWorkoutOperationPayload(
                exerciseId: OfflineWorkoutTestFixtures.exerciseOneId,
                setId: OfflineWorkoutTestFixtures.setTwoId,
                actualReps: 10,
                actualWeight: 135,
                status: .completed
            ),
            clientTimestamp: clock.now().addingTimeInterval(10)
        )
        var remote = local.snapshot
        remote.operations.append(remoteOperation)
        remote.deliveries[remoteOperation.operationId] = OfflineWorkoutDeliveryRecord(
            operationId: remoteOperation.operationId
        )
        let merged = try await started.store.mergePeerAttempt(remote)
        #expect(merged == .merged(operationCount: 1))
        let afterMerge = try await started.store.attemptSnapshot(attemptId: attemptId)
        #expect(afterMerge.operations.count == 3)
        #expect(afterMerge.projection.set(withId: OfflineWorkoutTestFixtures.setTwoId)?.status == .completed)

        let duplicate = try await started.store.mergePeerAttempt(afterMerge)
        #expect(duplicate == .duplicate)

        let changedOperation = OfflineWorkoutOperation(
            operationId: remoteOperation.operationId,
            workoutId: OfflineWorkoutTestFixtures.workoutId,
            attemptId: attemptId,
            writerDeviceId: "device-phone",
            writerGeneration: 1,
            localSequence: 3,
            kind: .logSet,
            payload: OfflineWorkoutOperationPayload(
                exerciseId: OfflineWorkoutTestFixtures.exerciseOneId,
                setId: OfflineWorkoutTestFixtures.setTwoId,
                actualReps: 4,
                actualWeight: 100,
                status: .completed
            ),
            clientTimestamp: clock.now().addingTimeInterval(10)
        )
        var conflicting = afterMerge
        conflicting.operations[2] = changedOperation
        let conflictResult = try await started.store.mergePeerAttempt(conflicting)
        guard case .conflict(let conflict) = conflictResult else {
            Issue.record("Expected duplicate operation conflict")
            return
        }
        #expect(conflict.code == .duplicateOperationMismatch)
        let preserved = try await started.store.attemptSnapshot(attemptId: attemptId)
        #expect(preserved.projection.set(withId: OfflineWorkoutTestFixtures.setTwoId)?.actualWeight == 135)
    }

    @Test("protected export and restoration enforce scope, integrity, and idempotent merge")
    func exportRestoreAndLegacyMigration() async throws {
        let devScope = try OfflineWorkoutTestFixtures.scope()
        let prodScope = try OfflineWorkoutTestFixtures.scope(
            environment: "https://api.example.test/api/prod"
        )
        let clock = OfflineWorkoutTestClock()
        let started = try await OfflineWorkoutTestFixtures.startedAttempt(scope: devScope, clock: clock)
        let attemptId = started.snapshot.attempt.attemptId
        _ = try await started.store.recordLocalOperation(
            attemptId: attemptId,
            draft: OfflineWorkoutTestFixtures.logDraft(timestamp: clock.now())
        )
        let legacyDraft = OfflineWorkoutLegacyDraft(
            workoutId: "workout-legacy",
            sets: [
                OfflineWorkoutTestFixtures.setOneId: OfflineWorkoutLegacySetState(
                    actualReps: 8,
                    actualWeight: 130,
                    status: .completed
                )
            ],
            pendingEdits: [
                OfflineWorkoutTestFixtures.setTwoId: OfflineWorkoutLegacyPendingEdit(weight: 135, reps: 10)
            ],
            lastUpdated: clock.now(),
            activeTimer: OfflineWorkoutLegacyTimer(
                startedAt: clock.now(),
                deadline: clock.now().addingTimeInterval(60),
                targetSeconds: 60,
                exerciseId: OfflineWorkoutTestFixtures.exerciseOneId,
                setNumber: 1
            ),
            currentExerciseId: OfflineWorkoutTestFixtures.exerciseOneId,
            exerciseOrder: [
                OfflineWorkoutTestFixtures.exerciseTwoId,
                OfflineWorkoutTestFixtures.exerciseOneId
            ],
            sourceIdentifier: "legacy-user-defaults"
        )
        let migrated = try await started.store.migrateLegacyDraft(legacyDraft)
        #expect(migrated.migratedAt != nil)
        #expect(try await started.store.attempts().count == 1)
        #expect(try await started.store.legacyDrafts().count == 1)
        _ = try await started.store.migrateLegacyDraft(legacyDraft)
        #expect(try await started.store.legacyDrafts().count == 1)

        let archive = try await started.store.exportArchive(scope: devScope)
        try archive.validateIntegrity()
        #expect(archive.attempts.count == 1)
        #expect(archive.packages.count == 1)
        #expect(archive.legacyDrafts.count == 1)

        let restoredStore = OfflineWorkoutTestFixtures.makeStore(
            scope: devScope,
            clock: clock
        )
        let restored = try await restoredStore.restoreArchive(archive)
        #expect(restored.restoredAttemptCount == 1)
        #expect(restored.restoredPackageCount == 1)
        let restoredSnapshot = try await restoredStore.attemptSnapshot(attemptId: attemptId)
        #expect(restoredSnapshot.operations.count == 2)
        let repeated = try await restoredStore.restoreArchive(archive)
        #expect(repeated.mergedOperationCount == 0)
        #expect(try await restoredStore.attempts().count == 1)

        let prodStore = OfflineWorkoutTestFixtures.makeStore(scope: prodScope, clock: clock)
        await OfflineWorkoutTestFixtures.expectStoreError(.archiveScopeMismatch) {
            _ = try await prodStore.restoreArchive(archive)
        }

        var tamperedObject = try #require(
            JSONSerialization.jsonObject(with: OfflineWorkoutWireCoding.encode(archive)) as? [String: Any]
        )
        tamperedObject["exportedAt"] = "2028-01-01T00:00:00Z"
        let tamperedData = try JSONSerialization.data(withJSONObject: tamperedObject)
        let tampered = try OfflineWorkoutWireCoding.decode(OfflineWorkoutArchive.self, from: tamperedData)
        await OfflineWorkoutTestFixtures.expectStoreError(.archiveIntegrityFailed) {
            _ = try await restoredStore.restoreArchive(tampered)
        }

        let activation = try await started.store.activate(scope: prodScope)
        #expect(activation.quarantinedPreviousScope == true)
        await OfflineWorkoutTestFixtures.expectStoreError(.scopeMismatch) {
            _ = try await started.store.exportArchive(scope: devScope)
        }
        let quarantinedArchive = try await started.store.exportArchive(
            scope: devScope,
            includeQuarantined: true
        )
        #expect(quarantinedArchive.wasQuarantined == true)
    }

    @Test("file storage atomically roundtrips and deletes app-private data")
    func fileStorageRoundtrip() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-workout-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = try OfflineWorkoutFileStorage(directoryURL: directory)
        let first = Data("first".utf8)
        let second = Data("second".utf8)

        #expect(try storage.load() == nil)
        try storage.save(first)
        #expect(try storage.load() == first)
        try storage.save(second)
        #expect(try storage.load() == second)
        try storage.delete()
        #expect(try storage.load() == nil)
    }
}
