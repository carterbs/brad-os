import Foundation
import UIKit
import BradOSCore

extension RestTimerManager {
    /// Use the logged set's timestamp even if Watch delivery or handoff took part of the rest.
    func reconcileOfflineRest(_ projection: OfflineWorkoutAttemptProjection) {
        let workoutId = projection.workoutId
        guard projection.status == .active, projection.pendingSetCount > 0,
              let rest = projection.restState else {
            dismiss(forWorkoutId: workoutId)
            if projection.status.isCompleted {
                stateManager.clearState(for: workoutId)
            }
            return
        }
        // Keep the original timer and its completion state. A dismissal is also final for this set.
        guard latestSnapshot.sourceOperationId != rest.sourceOperationId else { return }
        if stateManager.currentState?.workoutId != workoutId, stateManager.loadState(for: workoutId) == nil {
            stateManager.initializeForWorkout(workoutId: workoutId)
        }
        let timer = RestTimerState(
            workoutId: workoutId,
            startedAt: rest.startedAt,
            deadline: rest.deadline,
            targetSeconds: rest.targetSeconds,
            exerciseId: rest.exerciseId,
            exerciseName: rest.exerciseName,
            setNumber: rest.setNumber
        )
        install(timer, sourceOperationId: rest.sourceOperationId)
    }

    /// Use the same timer to publish a Live Activity update near the deadline.
    func keepTimerUntilActivityExpiry() -> Bool {
        guard let timer, let activeState,
              hasRestLiveActivity?(activeState.workoutId) == true else { return false }
        let remaining = activeState.deadline.timeIntervalSince(currentTime)
        guard remaining > 0, remaining <= 15 else { return false }
        let expectedLifecycleRevision = lifecycleRevision
        let expire: () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self, !self.isForegroundActive,
                      self.lifecycleRevision == expectedLifecycleRevision else { return }
                self.stopTimer()
                self.endExpiryBackgroundTask()
            }
        }
        expiryBackgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "Lifting rest expiry",
            expirationHandler: expire
        )
        guard expiryBackgroundTask != .invalid else { return false }
        timer.fireDate = activeState.deadline
        return true
    }

    func didPublishActivityRestSnapshot(_ snapshot: RestTimerSnapshot) {
        guard let timerID = snapshot.timer?.id,
              timerID == expiryRefreshTimerID,
              snapshot.revision == latestSnapshot.revision else { return }
        endExpiryBackgroundTask()
    }

    func endExpiryBackgroundTask() {
        guard expiryBackgroundTask != .invalid else { return }
        let task = expiryBackgroundTask
        expiryBackgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }
}
