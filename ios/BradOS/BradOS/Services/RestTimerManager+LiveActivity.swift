import Foundation
import UIKit
import BradOSCore

extension RestTimerManager {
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
