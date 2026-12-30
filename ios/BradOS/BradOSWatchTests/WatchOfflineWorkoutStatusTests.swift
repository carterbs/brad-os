import Foundation
import XCTest
@testable import Brad_OS_Watch

final class WatchOfflineWorkoutStatusTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    func testPeerCustodyIsNeverTreatedAsServerAcknowledgement() throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        var attempt = try WatchOfflineTestFixtures.attempt(package: package, status: .completedLocally)
        attempt.endedAt = fixedNow.addingTimeInterval(900)
        let operation = WatchOfflineTestFixtures.operation(
            id: "op-log-1",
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
        let peerAck = WatchOfflineTestFixtures.peerAck(package: package)
        let snapshot = WatchOfflineTestFixtures.snapshot(
            package: package,
            attempt: attempt,
            operations: [operation],
            deliveries: [
                operation.operationId: WatchOfflineTestFixtures.delivery(
                    operationId: operation.operationId,
                    state: .peerCustodyAccepted,
                    peerAcknowledgement: peerAck
                )
            ]
        )

        let display = try XCTUnwrap(WatchOfflineSyncDisplayBuilder.make(snapshot: snapshot, healthEffect: nil))

        XCTAssertEqual(display.phase, .peerCustodyPendingServer)
        XCTAssertFalse(display.isWorkoutConfirmed)
        XCTAssertNotEqual(display.headline, "Synced")
        XCTAssertEqual(display.pendingOperationCount, 1)
        XCTAssertFalse(display.detail.contains("Synced"))
    }

    func testSyncedRequiresTerminalReceiptAndCompletedMandatoryEffects() throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        var attempt = try WatchOfflineTestFixtures.attempt(package: package, status: .completedLocally)
        attempt.endedAt = fixedNow.addingTimeInterval(900)
        let operations = [
            WatchOfflineTestFixtures.operation(id: "op-start", sequence: 1, kind: .start, payload: .init()),
            WatchOfflineTestFixtures.operation(
                id: "op-complete",
                sequence: 2,
                kind: .complete,
                payload: .init(completedAt: fixedNow.addingTimeInterval(900))
            )
        ]
        let deliveries = Dictionary(uniqueKeysWithValues: operations.map { operation in
            (operation.operationId, WatchOfflineTestFixtures.delivery(
                operationId: operation.operationId,
                state: .serverAccepted
            ))
        })
        let pendingEffect = OfflineWorkoutEffectReceipt(
            effectId: "effect-progression",
            kind: .progression,
            status: .pending,
            mandatory: true
        )
        let receiptsWithPendingEffect = [
            WatchOfflineTestFixtures.acceptedReceipt(operationId: "op-start"),
            WatchOfflineTestFixtures.acceptedReceipt(
                operationId: "op-complete",
                isTerminal: true,
                effects: [pendingEffect]
            )
        ]
        let pendingSnapshot = WatchOfflineTestFixtures.snapshot(
            package: package,
            attempt: attempt,
            operations: operations,
            receipts: receiptsWithPendingEffect,
            deliveries: deliveries
        )

        let pendingDisplay = try XCTUnwrap(
            WatchOfflineSyncDisplayBuilder.make(snapshot: pendingSnapshot, healthEffect: nil)
        )
        XCTAssertEqual(pendingDisplay.phase, .serverEffectsPending)
        XCTAssertFalse(pendingDisplay.isWorkoutConfirmed)
        XCTAssertNotEqual(pendingDisplay.headline, "Synced")

        let completedEffect = OfflineWorkoutEffectReceipt(
            effectId: "effect-progression",
            kind: .progression,
            status: .completed,
            mandatory: true,
            completedAt: fixedNow
        )
        let completedSnapshot = WatchOfflineTestFixtures.snapshot(
            package: package,
            attempt: attempt,
            operations: operations,
            receipts: [
                WatchOfflineTestFixtures.acceptedReceipt(operationId: "op-start"),
                WatchOfflineTestFixtures.acceptedReceipt(
                    operationId: "op-complete",
                    isTerminal: true,
                    effects: [completedEffect]
                )
            ],
            deliveries: deliveries
        )
        let syncedDisplay = try XCTUnwrap(
            WatchOfflineSyncDisplayBuilder.make(snapshot: completedSnapshot, healthEffect: nil)
        )
        XCTAssertEqual(syncedDisplay.phase, .synced)
        XCTAssertTrue(syncedDisplay.isWorkoutConfirmed)
        XCTAssertEqual(syncedDisplay.headline, "Synced")
        XCTAssertEqual(syncedDisplay.pendingOperationCount, 0)
    }

    func testServerAcceptedWithoutTerminalReceiptIsNotSynced() throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        var attempt = try WatchOfflineTestFixtures.attempt(package: package, status: .completedLocally)
        attempt.endedAt = fixedNow.addingTimeInterval(900)
        let operation = WatchOfflineTestFixtures.operation(
            id: "op-log",
            sequence: 1,
            kind: .logSet,
            payload: .init(
                exerciseId: "bench",
                setId: "bench-1",
                actualReps: 8,
                actualWeight: 100,
                status: .completed
            )
        )
        let snapshot = WatchOfflineTestFixtures.snapshot(
            package: package,
            attempt: attempt,
            operations: [operation],
            receipts: [WatchOfflineTestFixtures.acceptedReceipt(operationId: "op-log")],
            deliveries: [
                operation.operationId: WatchOfflineTestFixtures.delivery(
                    operationId: operation.operationId,
                    state: .serverAccepted
                )
            ]
        )

        let display = try XCTUnwrap(WatchOfflineSyncDisplayBuilder.make(snapshot: snapshot, healthEffect: nil))

        XCTAssertFalse(display.isWorkoutConfirmed)
        XCTAssertNotEqual(display.phase, .synced)
        XCTAssertNotEqual(display.headline, "Synced")
    }

    func testSyncedWithPendingOrDeniedHealthExplainsHealthState() throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        var attempt = try WatchOfflineTestFixtures.attempt(package: package, status: .completedLocally)
        attempt.endedAt = fixedNow.addingTimeInterval(900)
        let operation = WatchOfflineTestFixtures.operation(
            id: "op-complete",
            sequence: 1,
            kind: .complete,
            payload: .init(completedAt: fixedNow.addingTimeInterval(900))
        )
        let snapshot = WatchOfflineTestFixtures.snapshot(
            package: package,
            attempt: attempt,
            operations: [operation],
            receipts: [
                WatchOfflineTestFixtures.acceptedReceipt(
                    operationId: "op-complete",
                    isTerminal: true,
                    effects: [
                        OfflineWorkoutEffectReceipt(
                            effectId: "effect",
                            kind: .history,
                            status: .completed,
                            completedAt: fixedNow
                        )
                    ]
                )
            ],
            deliveries: [
                operation.operationId: WatchOfflineTestFixtures.delivery(
                    operationId: operation.operationId,
                    state: .serverAccepted
                )
            ]
        )
        let pendingHealth = WatchHealthEffectRecord(
            attemptId: attempt.attemptId,
            workoutId: attempt.workoutId,
            stage: .finishPending,
            startedAt: attempt.startedAt,
            endedAt: attempt.endedAt,
            updatedAt: fixedNow
        )

        let pendingDisplay = try XCTUnwrap(
            WatchOfflineSyncDisplayBuilder.make(snapshot: snapshot, healthEffect: pendingHealth)
        )
        XCTAssertEqual(pendingDisplay.phase, .syncedHealthPending)
        XCTAssertTrue(pendingDisplay.isWorkoutConfirmed)
        XCTAssertEqual(pendingDisplay.headline, "Synced")
        XCTAssertTrue(pendingDisplay.detail.contains("Health recording pending"))

        var deniedHealth = pendingHealth
        deniedHealth.stage = .denied
        let deniedDisplay = try XCTUnwrap(
            WatchOfflineSyncDisplayBuilder.make(snapshot: snapshot, healthEffect: deniedHealth)
        )
        XCTAssertEqual(deniedDisplay.phase, .syncedHealthNotRecorded)
        XCTAssertTrue(deniedDisplay.isWorkoutConfirmed)
        XCTAssertTrue(deniedDisplay.detail.contains("Health not recorded"))
    }

    func testConflictAuthAndPermanentFailuresAreDistinguished() throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        let attempt = try WatchOfflineTestFixtures.attempt(package: package)
        let operation = WatchOfflineTestFixtures.operation(
            id: "op-log-1",
            sequence: 1,
            kind: .logSet,
            payload: .init(
                exerciseId: "bench",
                setId: "bench-1",
                actualReps: 8,
                actualWeight: 105,
                status: .completed
            )
        )
        let baseSnapshot = WatchOfflineTestFixtures.snapshot(
            package: package,
            attempt: attempt,
            operations: [operation]
        )
        let conflict = OfflineWorkoutConflict(
            code: .competingSetValues,
            message: "Competing values",
            workoutId: package.workoutId,
            attemptId: attempt.attemptId,
            detectedAt: fixedNow
        )
        let conflictSnapshot = WatchOfflineTestFixtures.snapshot(
            package: package,
            attempt: attempt,
            operations: [operation],
            conflicts: [conflict]
        )
        XCTAssertEqual(
            WatchOfflineSyncDisplayBuilder.make(snapshot: conflictSnapshot, healthEffect: nil)?.phase,
            .needsReview
        )

        let authSnapshot = WatchOfflineTestFixtures.snapshot(
            package: package,
            attempt: attempt,
            operations: [operation],
            deliveries: [
                operation.operationId: WatchOfflineTestFixtures.delivery(
                    operationId: operation.operationId,
                    state: .pendingTransport,
                    lastFailure: .authExpired,
                    requiresManualRetry: true
                )
            ]
        )
        let authDisplay = try XCTUnwrap(
            WatchOfflineSyncDisplayBuilder.make(snapshot: authSnapshot, healthEffect: nil)
        )
        XCTAssertEqual(authDisplay.phase, .signInOnPhone)
        XCTAssertFalse(authDisplay.canRetryServer)

        let rejectedSnapshot = WatchOfflineTestFixtures.snapshot(
            package: package,
            attempt: attempt,
            operations: [operation],
            deliveries: [
                operation.operationId: WatchOfflineTestFixtures.delivery(
                    operationId: operation.operationId,
                    state: .rejected,
                    lastFailure: .permanentValidation,
                    requiresManualRetry: true
                )
            ]
        )
        XCTAssertEqual(
            WatchOfflineSyncDisplayBuilder.make(snapshot: rejectedSnapshot, healthEffect: nil)?.phase,
            .needsReview
        )

        let blockedSnapshot = WatchOfflineTestFixtures.snapshot(
            package: package,
            attempt: attempt,
            operations: [operation],
            deliveries: [
                operation.operationId: WatchOfflineTestFixtures.delivery(
                    operationId: operation.operationId,
                    state: .blocked,
                    lastFailure: .storage,
                    requiresManualRetry: true
                )
            ]
        )
        let blockedDisplay = try XCTUnwrap(
            WatchOfflineSyncDisplayBuilder.make(snapshot: blockedSnapshot, healthEffect: nil)
        )
        XCTAssertEqual(blockedDisplay.phase, .retryRequired)
        XCTAssertTrue(blockedDisplay.canRetryServer)
        XCTAssertNotNil(baseSnapshot.projection)
    }

    func testActiveAttemptReportsSavedLocallyUntilCompletionIsConfirmed() throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        let attempt = try WatchOfflineTestFixtures.attempt(package: package)
        let operation = WatchOfflineTestFixtures.operation(
            id: "op-start",
            sequence: 1,
            kind: .start,
            payload: .init()
        )
        let pendingSnapshot = WatchOfflineTestFixtures.snapshot(
            package: package,
            attempt: attempt,
            operations: [operation],
            deliveries: [
                operation.operationId: WatchOfflineTestFixtures.delivery(
                    operationId: operation.operationId,
                    state: .pendingTransport
                )
            ]
        )
        let pendingDisplay = try XCTUnwrap(
            WatchOfflineSyncDisplayBuilder.make(snapshot: pendingSnapshot, healthEffect: nil)
        )
        XCTAssertEqual(pendingDisplay.phase, .syncPending)
        XCTAssertEqual(pendingDisplay.headline, "Saved locally")
        XCTAssertFalse(pendingDisplay.isWorkoutConfirmed)

        let acceptedSnapshot = WatchOfflineTestFixtures.snapshot(
            package: package,
            attempt: attempt,
            operations: [operation],
            receipts: [WatchOfflineTestFixtures.acceptedReceipt(operationId: operation.operationId)],
            deliveries: [
                operation.operationId: WatchOfflineTestFixtures.delivery(
                    operationId: operation.operationId,
                    state: .serverAccepted
                )
            ]
        )
        let acceptedDisplay = try XCTUnwrap(
            WatchOfflineSyncDisplayBuilder.make(snapshot: acceptedSnapshot, healthEffect: nil)
        )
        XCTAssertEqual(acceptedDisplay.phase, .savedLocally)
        XCTAssertFalse(acceptedDisplay.isWorkoutConfirmed)
        XCTAssertEqual(acceptedDisplay.pendingOperationCount, 0)
    }

    func testScheduleBuilderChoosesStartResumeStaleAndBlockedActions() throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-29T15:00:00Z"))
        let todayPackage = try WatchOfflineTestFixtures.package(
            workoutId: "workout-today",
            scheduledLocalDate: "2026-12-29",
            generatedAt: now.addingTimeInterval(-3_600),
            expiresAt: now.addingTimeInterval(86_400),
            scope: scope
        )
        let stalePackage = try WatchOfflineTestFixtures.package(
            workoutId: "workout-stale",
            scheduledLocalDate: "2026-12-30",
            generatedAt: now.addingTimeInterval(-3_600),
            expiresAt: now.addingTimeInterval(-60),
            scope: scope
        )
        let invalidPackage = try WatchOfflineTestFixtures.package(
            workoutId: "workout-invalid",
            scheduledLocalDate: "2026-12-31",
            generatedAt: now.addingTimeInterval(-3_600),
            scope: scope,
            exercises: []
        )
        let activePackage = try WatchOfflineTestFixtures.package(
            workoutId: "workout-active",
            scheduledLocalDate: "2026-12-28",
            generatedAt: now.addingTimeInterval(-3_600),
            scope: scope
        )
        let activeAttempt = try WatchOfflineTestFixtures.attempt(
            package: activePackage,
            attemptId: "attempt-active"
        )
        let cached = try [
            todayPackage, stalePackage, invalidPackage, activePackage
        ].map { try WatchOfflineTestFixtures.cachedPackage($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))

        let entries = WatchOfflineScheduleBuilder.build(
            packages: cached,
            attempts: [
                WatchOfflineTestFixtures.snapshot(package: activePackage, attempt: activeAttempt)
            ],
            now: now,
            calendar: calendar,
            locale: Locale(identifier: "en_US_POSIX")
        )

        let activeEntry = try XCTUnwrap(entries.first)
        XCTAssertEqual(activeEntry.cached.package.workoutId, "workout-active")
        XCTAssertEqual(activeEntry.action, WatchOfflineScheduleAction.resume)
        let today = try XCTUnwrap(entries.first { $0.cached.package.workoutId == "workout-today" })
        XCTAssertEqual(today.action, .blocked("Finish current workout first"))
        XCTAssertEqual(today.scheduledDateLabel, "Today")

        let withoutActive = WatchOfflineScheduleBuilder.build(
            packages: cached.filter { $0.package.workoutId != "workout-active" },
            attempts: [],
            now: now,
            calendar: calendar,
            locale: Locale(identifier: "en_US_POSIX")
        )
        let startEntry = try XCTUnwrap(withoutActive.first { $0.cached.package.workoutId == "workout-today" })
        let staleEntry = try XCTUnwrap(withoutActive.first { $0.cached.package.workoutId == "workout-stale" })
        let invalidEntry = try XCTUnwrap(withoutActive.first { $0.cached.package.workoutId == "workout-invalid" })
        XCTAssertEqual(startEntry.action, WatchOfflineScheduleAction.start)
        XCTAssertEqual(staleEntry.action, WatchOfflineScheduleAction.confirmStaleStart)
        XCTAssertEqual(invalidEntry.action, WatchOfflineScheduleAction.blocked("Plan unavailable"))
    }

    func testScheduleBuilderSurfacesPendingLocalResultAndSyncedHistory() throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        var completedAttempt = try WatchOfflineTestFixtures.attempt(package: package, status: .completedLocally)
        completedAttempt.endedAt = fixedNow.addingTimeInterval(300)
        let entries = WatchOfflineScheduleBuilder.build(
            packages: [try WatchOfflineTestFixtures.cachedPackage(package)],
            attempts: [WatchOfflineTestFixtures.snapshot(package: package, attempt: completedAttempt)],
            now: fixedNow,
            calendar: Calendar(identifier: .gregorian),
            locale: Locale(identifier: "en_US_POSIX")
        )
        XCTAssertEqual(entries.first?.action, .viewPendingResult)
        XCTAssertEqual(entries.first?.isPendingLocalResult, true)

        var syncedAttempt = completedAttempt
        syncedAttempt.status = .completedSynced
        let syncedEntries = WatchOfflineScheduleBuilder.build(
            packages: [try WatchOfflineTestFixtures.cachedPackage(package)],
            attempts: [WatchOfflineTestFixtures.snapshot(package: package, attempt: syncedAttempt)],
            now: fixedNow,
            calendar: Calendar(identifier: .gregorian),
            locale: Locale(identifier: "en_US_POSIX")
        )
        XCTAssertEqual(syncedEntries.first?.action, .viewSynced)
    }

    func testActiveSessionPolicyTracksPendingSetsRestAndCompletionConfirmation() throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        let attempt = try WatchOfflineTestFixtures.attempt(package: package)
        let logOp = WatchOfflineTestFixtures.operation(
            id: "op-log-1",
            sequence: 2,
            kind: .logSet,
            payload: .init(
                exerciseId: "bench",
                setId: "bench-1",
                actualReps: 8,
                actualWeight: 105,
                status: .completed
            ),
            timestamp: fixedNow
        )
        let operations = [
            WatchOfflineTestFixtures.operation(id: "op-start", sequence: 1, kind: .start, payload: .init()),
            logOp
        ]
        let projection = try WatchOfflineTestFixtures.projection(
            package: package,
            attempt: attempt,
            operations: operations
        )

        XCTAssertEqual(WatchOfflineActiveSessionPolicy.nextPendingSet(in: projection)?.id, "bench-2")
        XCTAssertEqual(WatchOfflineActiveSessionPolicy.remainingPendingCount(in: projection), 1)
        XCTAssertTrue(WatchOfflineActiveSessionPolicy.completionRequiresRemainingConfirmation(in: projection))
        XCTAssertTrue(WatchOfflineActiveSessionPolicy.canComplete(in: projection))

        let activeRest = try XCTUnwrap(
            WatchOfflineActiveSessionPolicy.effectiveRest(
                in: projection,
                dismissedSourceOperationId: nil,
                at: fixedNow.addingTimeInterval(30)
            )
        )
        XCTAssertFalse(activeRest.isExpired)
        XCTAssertEqual(activeRest.remainingSeconds, 60)

        let expiredRest = try XCTUnwrap(
            WatchOfflineActiveSessionPolicy.effectiveRest(
                in: projection,
                dismissedSourceOperationId: nil,
                at: fixedNow.addingTimeInterval(120)
            )
        )
        XCTAssertTrue(expiredRest.isExpired)
        XCTAssertEqual(expiredRest.remainingSeconds, 0)
        XCTAssertTrue(expiredRest.shouldNotify(after: activeRest))
        XCTAssertFalse(expiredRest.shouldNotify(after: expiredRest))
        XCTAssertFalse(activeRest.shouldNotify(after: activeRest))
        let otherSet = WatchOfflineRestPresentation(
            deadline: activeRest.deadline,
            remainingSeconds: 1, isExpired: false, targetSeconds: 90,
            exerciseId: "bench", exerciseName: "Bench Press", setNumber: 2,
            sourceOperationId: "op-log-2"
        )
        XCTAssertFalse(expiredRest.shouldNotify(after: otherSet))

        XCTAssertNil(
            WatchOfflineActiveSessionPolicy.effectiveRest(
                in: projection,
                dismissedSourceOperationId: logOp.operationId,
                at: fixedNow.addingTimeInterval(30)
            )
        )
    }

    func testOwnershipAndHandoffPresentationIsReadOnlyWhenNotLocalWriter() throws {
        let scope = try WatchOfflineTestFixtures.scope()
        let package = try WatchOfflineTestFixtures.package(scope: scope)
        let attempt = try WatchOfflineTestFixtures.attempt(package: package)
        let localSnapshot = WatchOfflineTestFixtures.snapshot(package: package, attempt: attempt)

        let local = WatchOfflineOwnershipBuilder.make(
            snapshot: localSnapshot,
            watchDeviceId: "watch-device"
        )
        XCTAssertEqual(local.ownership, .localWriter)
        XCTAssertFalse(local.isReadOnly)
        XCTAssertNil(local.warning)

        let remoteSnapshot = WatchOfflineTestFixtures.snapshot(
            package: package,
            attempt: attempt,
            custody: WatchOfflineTestFixtures.custody(
                package: package,
                ownerDeviceId: "phone-device"
            )
        )
        let remote = WatchOfflineOwnershipBuilder.make(
            snapshot: remoteSnapshot,
            watchDeviceId: "watch-device"
        )
        XCTAssertEqual(remote.ownership, .remoteWriter(deviceId: "phone-device"))
        XCTAssertTrue(remote.isReadOnly)
        XCTAssertEqual(remote.headline, "Continue on iPhone")

        var frozenSnapshot = localSnapshot
        frozenSnapshot.custody = WatchOfflineTestFixtures.custody(
            package: package,
            ownerDeviceId: "watch-device",
            state: .frozen,
            handoffId: "handoff-1"
        )
        let frozen = WatchOfflineOwnershipBuilder.make(
            snapshot: frozenSnapshot,
            watchDeviceId: "watch-device"
        )
        XCTAssertTrue(frozen.isReadOnly)
        XCTAssertEqual(frozen.headline, "Handoff pending")

        var recoverySnapshot = localSnapshot
        recoverySnapshot.custody = WatchOfflineTestFixtures.custody(
            package: package,
            ownerDeviceId: "watch-device",
            state: .recoveryBranch
        )
        let recovery = WatchOfflineOwnershipBuilder.make(
            snapshot: recoverySnapshot,
            watchDeviceId: "watch-device"
        )
        XCTAssertEqual(recovery.ownership, .recoveryBranch)
        XCTAssertFalse(recovery.isReadOnly)
        XCTAssertNotNil(recovery.warning)
    }
}
