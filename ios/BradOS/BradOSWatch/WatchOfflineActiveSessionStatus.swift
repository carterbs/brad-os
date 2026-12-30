import Foundation

struct WatchOfflineRestPresentation: Equatable, Sendable {
    let deadline: Date
    let remainingSeconds: Int
    let isExpired: Bool
    let targetSeconds: Int
    let exerciseId: String
    let exerciseName: String?
    let setNumber: Int
    let sourceOperationId: String

    func shouldNotify(after previous: Self) -> Bool {
        // Catching up to a changed, already-expired deadline is not a new completion.
        sourceOperationId == previous.sourceOperationId && deadline == previous.deadline
            && !previous.isExpired && isExpired
    }
}

enum WatchOfflineActiveSessionPolicy {
    static func currentExercise(
        in projection: OfflineWorkoutAttemptProjection
    ) -> OfflineWorkoutProjectedExercise? {
        if let currentId = projection.currentExerciseId,
           let current = projection.exercise(withId: currentId) {
            return current
        }
        if let next = projection.exerciseOrder
            .compactMap({ projection.exercise(withId: $0) })
            .first(where: { $0.pendingSetCount > 0 }) {
            return next
        }
        return projection.exercises.first
    }

    static func nextPendingSet(
        in projection: OfflineWorkoutAttemptProjection
    ) -> OfflineWorkoutProjectedSet? {
        guard let exercise = currentExercise(in: projection) else { return nil }
        return exercise.activeSets.first { $0.status == .pending }
    }

    static func remainingPendingCount(
        in projection: OfflineWorkoutAttemptProjection
    ) -> Int {
        projection.pendingSetCount
    }

    static func completionRequiresRemainingConfirmation(
        in projection: OfflineWorkoutAttemptProjection
    ) -> Bool {
        projection.pendingSetCount > 0
    }

    static func canComplete(in projection: OfflineWorkoutAttemptProjection) -> Bool {
        projection.status == .active
    }

    static func effectiveRest(
        in projection: OfflineWorkoutAttemptProjection,
        dismissedSourceOperationId: String?,
        at now: Date
    ) -> WatchOfflineRestPresentation? {
        guard let rest = projection.restState else { return nil }
        if let dismissedSourceOperationId, dismissedSourceOperationId == rest.sourceOperationId {
            return nil
        }
        return WatchOfflineRestPresentation(
            deadline: rest.deadline,
            remainingSeconds: rest.remainingSeconds(at: now),
            isExpired: rest.isExpired(at: now),
            targetSeconds: rest.targetSeconds,
            exerciseId: rest.exerciseId,
            exerciseName: rest.exerciseName,
            setNumber: rest.setNumber,
            sourceOperationId: rest.sourceOperationId
        )
    }
}

enum WatchOfflineOwnership: Equatable, Sendable {
    case noAttempt
    case localWriter
    case remoteWriter(deviceId: String)
    case handoffInProgress(handoffId: String?)
    case recoveryBranch
    case completed
    case conflict
}

struct WatchOfflineOwnershipDisplay: Equatable, Sendable {
    let ownership: WatchOfflineOwnership
    let isReadOnly: Bool
    let headline: String
    let detail: String
    let warning: String?
    let canOfferHandoff: Bool
}

enum WatchOfflineOwnershipBuilder {
    static func make(
        snapshot: OfflineWorkoutAttemptSnapshot?,
        watchDeviceId: String
    ) -> WatchOfflineOwnershipDisplay {
        guard let snapshot else {
            return WatchOfflineOwnershipDisplay(
                ownership: .noAttempt,
                isReadOnly: true,
                headline: "No workout",
                detail: "Choose a saved workout",
                warning: nil,
                canOfferHandoff: false
            )
        }
        if snapshot.attempt.status.isCompleted {
            return completedDisplay(snapshot: snapshot)
        }
        if snapshot.attempt.status == .needsReview {
            return conflictDisplay()
        }
        if let handoffDisplay = activeHandoffDisplay(snapshot: snapshot, watchDeviceId: watchDeviceId) {
            return handoffDisplay
        }
        let isLocalActiveWriter = snapshot.custody.state == .active
            && snapshot.custody.ownerDeviceId == watchDeviceId
            && snapshot.custody.writerGeneration == snapshot.attempt.writerGeneration
        if !snapshot.unresolvedConflicts.isEmpty {
            let onlyDivergent = snapshot.unresolvedConflicts.allSatisfy { $0.code == .divergentAttempts }
            return isLocalActiveWriter && onlyDivergent ? recoveryBranchDisplay() : conflictDisplay()
        }
        return custodyDisplay(snapshot: snapshot, watchDeviceId: watchDeviceId)
    }

    private static func completedDisplay(
        snapshot: OfflineWorkoutAttemptSnapshot
    ) -> WatchOfflineOwnershipDisplay {
        WatchOfflineOwnershipDisplay(
            ownership: .completed,
            isReadOnly: true,
            headline: snapshot.attempt.status == .completedSynced ? "Synced" : "Workout finished",
            detail: "Summary is read only",
            warning: nil,
            canOfferHandoff: false
        )
    }

    private static func conflictDisplay() -> WatchOfflineOwnershipDisplay {
        WatchOfflineOwnershipDisplay(
            ownership: .conflict,
            isReadOnly: true,
            headline: "Needs review",
            detail: "Resolve the workout conflict before editing",
            warning: "No changes will be merged automatically",
            canOfferHandoff: false
        )
    }

    private static func recoveryBranchDisplay() -> WatchOfflineOwnershipDisplay {
        WatchOfflineOwnershipDisplay(
            ownership: .recoveryBranch,
            isReadOnly: false,
            headline: "Independent branch",
            detail: "Saved on this Watch",
            warning: "iPhone may also have edits. Resolve when reconnected.",
            canOfferHandoff: true
        )
    }

    private static func activeHandoffDisplay(
        snapshot: OfflineWorkoutAttemptSnapshot,
        watchDeviceId: String
    ) -> WatchOfflineOwnershipDisplay? {
        guard let latest = snapshot.handoffs.max(by: { $0.updatedAt < $1.updatedAt }) else {
            return nil
        }
        // The recipient atomically persists the new generation and its acknowledgement.
        // The source stays frozen until it receives that acknowledgement.
        if latest.stage == .acknowledged,
           latest.toDeviceId == watchDeviceId,
           snapshot.custody.ownerDeviceId == watchDeviceId,
           snapshot.custody.state == .active,
           snapshot.custody.writerGeneration == latest.toGeneration {
            return nil
        }
        switch latest.stage {
        case .requested, .sourceFrozen, .snapshotSent, .acknowledged:
            let detail = latest.fromDeviceId == watchDeviceId
                ? "Read only while iPhone takes over"
                : "Read only while handing off from iPhone"
            return WatchOfflineOwnershipDisplay(
                ownership: .handoffInProgress(handoffId: latest.handoffId),
                isReadOnly: true,
                headline: "Handoff pending",
                detail: detail,
                warning: "Wait for iPhone to confirm custody",
                canOfferHandoff: false
            )
        case .conflict:
            return conflictDisplay()
        case .completed, .aborted:
            return nil
        }
    }

    private static func custodyDisplay(
        snapshot: OfflineWorkoutAttemptSnapshot,
        watchDeviceId: String
    ) -> WatchOfflineOwnershipDisplay {
        let custody = snapshot.custody
        switch custody.state {
        case .frozen:
            return WatchOfflineOwnershipDisplay(
                ownership: .handoffInProgress(handoffId: custody.handoffId),
                isReadOnly: true,
                headline: "Handoff pending",
                detail: "Read only while custody transfers",
                warning: "Finish or resolve the handoff before editing",
                canOfferHandoff: false
            )
        case .transferred, .released:
            return remoteDisplay(deviceId: custody.ownerDeviceId)
        case .recoveryBranch:
            guard custody.ownerDeviceId == watchDeviceId,
                  custody.writerGeneration == snapshot.attempt.writerGeneration else {
                return remoteDisplay(deviceId: custody.ownerDeviceId)
            }
            return recoveryBranchDisplay()
        case .active:
            guard custody.ownerDeviceId == watchDeviceId,
                  custody.writerGeneration == snapshot.attempt.writerGeneration else {
                return remoteDisplay(deviceId: custody.ownerDeviceId)
            }
            return WatchOfflineOwnershipDisplay(
                ownership: .localWriter,
                isReadOnly: false,
                headline: "Saved on this Watch",
                detail: "Editing here",
                warning: nil,
                canOfferHandoff: true
            )
        }
    }

    private static func remoteDisplay(deviceId: String) -> WatchOfflineOwnershipDisplay {
        WatchOfflineOwnershipDisplay(
            ownership: .remoteWriter(deviceId: deviceId),
            isReadOnly: true,
            headline: "Continue on iPhone",
            detail: "Workout is owned by iPhone",
            warning: nil,
            canOfferHandoff: false
        )
    }
}
