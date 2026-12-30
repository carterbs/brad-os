import Foundation

struct WatchSetDraft: Equatable, Sendable {
    let attemptId: String
    let exerciseId: String
    let setId: String
    var weight: Double
    var reps: Int
    let operationId: String
    let timestamp: Date
}

enum WatchLogSetOutcome: Equatable, Sendable {
    case savedLocally
    case pendingForward
    case failed(String)
}

struct WatchOfflineWorkoutState: Equatable, Sendable {
    var scope: OfflineWorkoutScope?
    var schedule: [WatchOfflineScheduleEntry] = []
    var attempts: [OfflineWorkoutAttemptSnapshot] = []
    var activeAttemptId: String?
    var activeSnapshot: OfflineWorkoutAttemptSnapshot?
    var activePackage: OfflineWorkoutPackage?
    var activeOwnership: WatchOfflineOwnershipDisplay?
    var activeSyncDisplay: WatchOfflineSyncDisplay?
    var activeHealthDisplay: WatchHealthEffectDisplay?
    var activeHealthEffect: WatchHealthEffectRecord?
    var healthEffects: [String: WatchHealthEffectRecord] = [:]
    var activeEquipmentCues: [String: String] = [:]
    var failedDraft: WatchSetDraft?
    var conflicts: [OfflineWorkoutConflict] = []
    var pendingForwardedOperations: [WatchMirrorOutboxEntry] = []
    var lastCompletedAttemptId: String?
    var lastCompletedSyncDisplay: WatchOfflineSyncDisplay?
    var lastSyncedAt: Date?
    var phoneDeviceId: String?
    var isPhoneReachable: Bool = false
    var standaloneRestOperationId: String?
    var isLoading: Bool = false
    var isSaving: Bool = false
    var errorMessage: String?
    var saveError: String?
    var notice: String?
    var scopeQuarantinedNotice: String?
    var recoveryBranchNotice: String?

    var activeProjection: OfflineWorkoutAttemptProjection? {
        activeSnapshot?.projection
    }

    var activeIsReadOnly: Bool {
        activeOwnership?.isReadOnly ?? true
    }

    var activeCanEdit: Bool {
        activeIsLocalWriter || activeIsForwardingToOwner
    }

    var activeIsLocalWriter: Bool {
        guard let ownership = activeOwnership?.ownership else { return false }
        return ownership == .localWriter || ownership == .recoveryBranch
    }

    var activeIsForwardingToOwner: Bool {
        guard let ownership = activeOwnership?.ownership else { return false }
        if case .remoteWriter = ownership,
           activeSnapshot?.custody.state == .active {
            return isPhoneReachable
        }
        return false
    }

    var activeCurrentExercise: OfflineWorkoutProjectedExercise? {
        guard let projection = activeProjection else { return nil }
        return WatchOfflineActiveSessionPolicy.currentExercise(in: projection)
    }

    var activeNextPendingSet: OfflineWorkoutProjectedSet? {
        guard let projection = activeProjection else { return nil }
        return WatchOfflineActiveSessionPolicy.nextPendingSet(in: projection)
    }

    var activeExerciseOrder: [OfflineWorkoutProjectedExercise] {
        guard let projection = activeProjection else { return [] }
        return projection.exerciseOrder.compactMap { projection.exercise(withId: $0) }
    }

    var canCompleteActiveWorkout: Bool {
        guard let projection = activeProjection else { return false }
        return WatchOfflineActiveSessionPolicy.canComplete(in: projection) && activeCanEdit
    }

    var completionRequiresConfirmation: Bool {
        guard let projection = activeProjection else { return false }
        return WatchOfflineActiveSessionPolicy.completionRequiresRemainingConfirmation(in: projection)
    }

    func waitingForRest(_ phone: RestTimerSnapshot?) -> Bool {
        guard let projection = activeProjection, projection.pendingSetCount > 0,
              let rest = projection.restState else { return false }
        return rest.sourceOperationId != standaloneRestOperationId && rest.sourceOperationId != phone?.sourceOperationId
    }

    func restPresentation(at now: Date, phone: RestTimerSnapshot? = nil) -> WatchOfflineRestPresentation? {
        guard let projection = activeProjection, projection.pendingSetCount > 0,
              let rest = projection.restState else { return nil }
        if let phone, phone.sourceOperationId == rest.sourceOperationId {
            // A matching clear is authoritative too, even after going offline.
            guard let timer = phone.timer, timer.workoutId == projection.workoutId else { return nil }
            return WatchOfflineRestPresentation(
                deadline: timer.deadline,
                remainingSeconds: timer.remainingSeconds(at: now),
                isExpired: timer.isComplete(at: now),
                targetSeconds: timer.targetSeconds,
                exerciseId: timer.exerciseId,
                exerciseName: timer.exerciseName,
                setNumber: timer.setNumber,
                sourceOperationId: rest.sourceOperationId
            )
        }
        guard standaloneRestOperationId == rest.sourceOperationId else { return nil }
        return WatchOfflineActiveSessionPolicy.effectiveRest(
            in: projection,
            dismissedSourceOperationId: nil,
            at: now
        )
    }

    var hasUnresolvedConflicts: Bool {
        !conflicts.isEmpty
    }

    func hasLocalCompletedAttempt(forWorkoutId workoutId: String?) -> Bool {
        guard let workoutId else { return false }
        return attempts.contains { snapshot in
            snapshot.attempt.workoutId == workoutId
                && (snapshot.attempt.status == .completedLocally
                    || snapshot.attempt.status == .completedSynced)
        }
    }

    func pendingForwardedOperation(
        attemptId: String,
        setId: String
    ) -> WatchMirrorOutboxEntry? {
        pendingForwardedOperations.first { entry in
            entry.operation.attemptId == attemptId
                && entry.operation.payload.setId == setId
                && entry.state == .pendingTransport
        }
    }
}
