import Foundation
import XCTest
@testable import Brad_OS_Watch

@MainActor
final class WatchOfflineLocalMetadataTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    func testHealthEffectJournalPersistsAndFailsClosedOnWriteFailure() throws {
        let storage = OfflineWorkoutMemoryStorage()
        let store = WatchOfflineLocalMetadataStore(storage: storage, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        let scopeId = "scope-a"
        let pending = WatchHealthEffectRecord(
            attemptId: "attempt-1",
            workoutId: "workout-1",
            stage: .startPending,
            startedAt: fixedNow,
            updatedAt: fixedNow
        )

        try store.saveHealthEffect(pending, scopeId: scopeId)
        let reloaded = WatchOfflineLocalMetadataStore(storage: storage, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        XCTAssertEqual(try reloaded.healthEffect(scopeId: scopeId, attemptId: "attempt-1"), pending)

        storage.setFailNextSave(.beforePersisting)
        var active = pending
        active.stage = .active
        XCTAssertThrowsError(try reloaded.saveHealthEffect(active, scopeId: scopeId))

        XCTAssertEqual(
            try WatchOfflineLocalMetadataStore(storage: storage).healthEffect(
                scopeId: scopeId,
                attemptId: "attempt-1"
            ),
            pending
        )
    }

    func testHealthEffectAndRestDismissalScopesAreIsolated() throws {
        let storage = OfflineWorkoutMemoryStorage()
        let store = WatchOfflineLocalMetadataStore(storage: storage, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        let recordA = WatchHealthEffectRecord(
            attemptId: "attempt-1",
            workoutId: "workout-1",
            stage: .active,
            startedAt: fixedNow,
            updatedAt: fixedNow
        )
        let recordB = WatchHealthEffectRecord(
            attemptId: "attempt-1",
            workoutId: "workout-1",
            stage: .completed,
            startedAt: fixedNow,
            endedAt: fixedNow.addingTimeInterval(600),
            updatedAt: fixedNow.addingTimeInterval(600)
        )

        try store.saveHealthEffect(recordA, scopeId: "scope-a")
        try store.saveHealthEffect(recordB, scopeId: "scope-b")
        try store.dismissRest(scopeId: "scope-a", attemptId: "attempt-1", sourceOperationId: "op-log-1")

        XCTAssertEqual(try store.healthEffect(scopeId: "scope-a", attemptId: "attempt-1"), recordA)
        XCTAssertEqual(try store.healthEffect(scopeId: "scope-b", attemptId: "attempt-1"), recordB)
        XCTAssertEqual(
            try store.dismissedRestOperationId(scopeId: "scope-a", attemptId: "attempt-1"),
            "op-log-1"
        )
        XCTAssertNil(try store.dismissedRestOperationId(scopeId: "scope-b", attemptId: "attempt-1"))
    }

    func testUnsupportedOrCorruptMetadataFailsClosedWithoutOverwriting() throws {
        let unsupported = OfflineWorkoutMemoryStorage(data: Data(#"{"schemaVersion":2,"scopes":{}}"#.utf8))
        let unsupportedStore = WatchOfflineLocalMetadataStore(storage: unsupported)
        XCTAssertThrowsError(try unsupportedStore.load())
        XCTAssertEqual(unsupported.rawData(), Data(#"{"schemaVersion":2,"scopes":{}}"#.utf8))

        let corruptBytes = Data("not-json".utf8)
        let corrupt = OfflineWorkoutMemoryStorage(data: corruptBytes)
        let corruptStore = WatchOfflineLocalMetadataStore(storage: corrupt)
        XCTAssertThrowsError(try corruptStore.load())
        XCTAssertEqual(corrupt.rawData(), corruptBytes)
    }

    func testEquipmentCuesNormalizeAndScopeByWorkout() throws {
        let storage = OfflineWorkoutMemoryStorage()
        let store = WatchOfflineLocalMetadataStore(storage: storage, now: { Date(timeIntervalSince1970: 1_800_000_000) })

        let cached = try store.cacheEquipmentCues(
            ["bench": "  Arcadia ·  low\nmark  ", "row": "   "],
            scopeId: "scope-a",
            workoutId: "workout-1"
        )

        XCTAssertEqual(cached, ["bench": "Arcadia · low mark"])
        XCTAssertEqual(
            try store.equipmentCues(scopeId: "scope-a", workoutId: "workout-1"),
            ["bench": "Arcadia · low mark"]
        )
        XCTAssertEqual(try store.equipmentCues(scopeId: "scope-a", workoutId: "workout-2"), [:])
        XCTAssertEqual(try store.equipmentCues(scopeId: "scope-b", workoutId: "workout-1"), [:])
        XCTAssertNil(WatchEquipmentCueFormatter.normalizedCue(" \n\t "))
        XCTAssertNil(WatchEquipmentCueFormatter.normalizedCue(nil))
    }

    func testHealthEffectDisplaysHonestStages() {
        XCTAssertNil(WatchHealthEffectDisplayBuilder.make(record: nil))

        let completed = WatchHealthEffectRecord(
            attemptId: "attempt-1",
            workoutId: "workout-1",
            stage: .completed,
            startedAt: fixedNow,
            endedAt: fixedNow,
            updatedAt: fixedNow
        )
        let completedDisplay = WatchHealthEffectDisplayBuilder.make(record: completed)
        XCTAssertEqual(completedDisplay?.isRecorded, true)
        XCTAssertEqual(completedDisplay?.isPending, false)

        let denied = WatchHealthEffectRecord(
            attemptId: "attempt-1",
            workoutId: "workout-1",
            stage: .denied,
            startedAt: fixedNow,
            endedAt: fixedNow,
            updatedAt: fixedNow
        )
        let deniedDisplay = WatchHealthEffectDisplayBuilder.make(record: denied)
        XCTAssertEqual(deniedDisplay?.detail, "Health not recorded · Permission denied")
        XCTAssertEqual(deniedDisplay?.isPending, false)

        var retryable = WatchHealthEffectRecord(
            attemptId: "attempt-1",
            workoutId: "workout-1",
            stage: .failed,
            startedAt: fixedNow,
            endedAt: fixedNow,
            updatedAt: fixedNow
        )
        retryable.requiresManualRetry = false
        let retryableDisplay = WatchHealthEffectDisplayBuilder.make(record: retryable)
        XCTAssertEqual(retryableDisplay?.isPending, true)
        XCTAssertEqual(retryableDisplay?.canRetry, true)

        var manual = retryable
        manual.requiresManualRetry = true
        let manualDisplay = WatchHealthEffectDisplayBuilder.make(record: manual)
        XCTAssertEqual(manualDisplay?.isPending, false)
        XCTAssertEqual(manualDisplay?.canRetry, true)
        XCTAssertEqual(manualDisplay?.detail, "Health recording failed · Needs review")
    }

    func testPeerDeviceAndMirrorOutboxPersistUntilServerReceipt() throws {
        let storage = OfflineWorkoutMemoryStorage()
        let store = WatchOfflineLocalMetadataStore(storage: storage, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        let scopeId = "scope-a"
        let operation = WatchOfflineTestFixtures.operation(
            id: "op-forward-1",
            sequence: 2,
            kind: .logSet,
            payload: .init(
                exerciseId: "bench",
                setId: "bench-1",
                actualReps: 8,
                actualWeight: 105,
                status: .completed
            )
        )

        try store.recordPeerDeviceId("phone-device", scopeId: scopeId)
        try store.enqueueMirrorOperation(operation, scopeId: scopeId)

        let reloaded = WatchOfflineLocalMetadataStore(storage: storage)
        XCTAssertEqual(try reloaded.peerDeviceId(scopeId: scopeId), "phone-device")
        let pending = try reloaded.mirrorOutbox(scopeId: scopeId, attemptId: "attempt-1")
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.operation, operation)
        XCTAssertEqual(pending.first?.state, .pendingTransport)

        let accepted = try reloaded.markMirrorOperationAccepted(
            operationId: operation.operationId,
            scopeId: scopeId,
            attemptId: "attempt-1",
            acceptedAt: fixedNow
        )
        XCTAssertEqual(accepted?.state, .peerAccepted)
        XCTAssertEqual(
            try reloaded.mirrorOutbox(scopeId: scopeId, attemptId: "attempt-1").first?.state,
            .peerAccepted
        )

        try reloaded.removeMirrorOperations(
            operationIds: [operation.operationId],
            scopeId: scopeId
        )
        XCTAssertTrue(try reloaded.mirrorOutbox(scopeId: scopeId, attemptId: "attempt-1").isEmpty)
        XCTAssertEqual(try reloaded.peerDeviceId(scopeId: "scope-b"), nil)
    }

    func testDeviceIdentityLoadsOrCreatesAndFailsClosed() throws {
        let storage = OfflineWorkoutMemoryStorage()
        let first = try XCTUnwrap(WatchOfflineDeviceIdentity.loadOrCreate(storage: storage))
        XCTAssertNotNil(UUID(uuidString: first))
        XCTAssertEqual(WatchOfflineDeviceIdentity.loadOrCreate(storage: storage), first)

        let corruptBytes = Data("bad".utf8)
        let corrupt = OfflineWorkoutMemoryStorage(data: corruptBytes)
        XCTAssertNil(WatchOfflineDeviceIdentity.loadOrCreate(storage: corrupt))
        XCTAssertEqual(corrupt.rawData(), corruptBytes)

        let failing = OfflineWorkoutMemoryStorage()
        failing.setFailNextSave(.beforePersisting)
        XCTAssertNil(WatchOfflineDeviceIdentity.loadOrCreate(storage: failing))
    }
}
