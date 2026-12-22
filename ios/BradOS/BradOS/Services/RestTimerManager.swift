import Foundation
import UserNotifications
import BradOSCore

protocol RestTimerNotificationScheduling: AnyObject {
    func schedule(deadline: Date, now: Date)
    func cancel()
}

final class LocalRestTimerNotificationScheduler: RestTimerNotificationScheduling {
    private let center: UNUserNotificationCenter
    private let identifier = "restTimer"

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
    }

    func schedule(deadline: Date, now: Date) {
        let remaining = deadline.timeIntervalSince(now)
        guard remaining > 0 else { return }

        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        let content = UNMutableNotificationContent()
        content.title = "Rest Complete"
        content.body = "Time for your next set!"
        content.sound = .default
        content.badge = 1

        let trigger = UNTimeIntervalNotificationTrigger(
            timeInterval: max(1, remaining),
            repeats: false
        )
        let request = UNNotificationRequest(
            identifier: identifier,
            content: content,
            trigger: trigger
        )
        center.add(request) { error in
            #if DEBUG
            if let error {
                DebugLogger.error(
                    "Failed to schedule notification: \(error)",
                    attributes: ["source": "RestTimerManager"]
                )
            }
            #endif
        }
    }

    func cancel() {
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
        center.setBadgeCount(0) { _ in }
    }
}

private final class RestTimerNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .badge])
    }
}

/// Keeps the phone timer authoritative and derives all display state from its persisted deadline.
@MainActor
final class RestTimerManager: ObservableObject {
    private static let snapshotStorageKey = "brad_os_rest_timer_watch_snapshot"
    private static let notificationDelegate = RestTimerNotificationDelegate()

    @Published private(set) var activeState: RestTimerState?
    @Published private(set) var currentTime: Date
    @Published private(set) var latestSnapshot: RestTimerSnapshot

    private let stateManager: WorkoutStateManager
    private let userDefaults: UserDefaultsProtocol
    private let clock: () -> Date
    private let notificationScheduler: RestTimerNotificationScheduling
    private var timer: Timer?
    var onSnapshotChange: ((RestTimerSnapshot) -> Void)?

    var isActive: Bool { activeState != nil }
    var targetSeconds: Int { activeState?.targetSeconds ?? 0 }
    var elapsedSeconds: Int { activeState?.elapsedSeconds(at: currentTime) ?? 0 }
    var remainingSeconds: Int { activeState?.remainingSeconds(at: currentTime) ?? 0 }
    var isComplete: Bool { activeState?.isComplete(at: currentTime) ?? false }

    func isActive(forWorkoutId workoutId: String) -> Bool {
        activeState?.workoutId == workoutId
    }

    init(
        stateManager: WorkoutStateManager,
        userDefaults: UserDefaultsProtocol = UserDefaults.standard,
        clock: @escaping () -> Date = Date.init,
        notificationScheduler: RestTimerNotificationScheduling = LocalRestTimerNotificationScheduler()
    ) {
        self.stateManager = stateManager
        self.userDefaults = userDefaults
        self.clock = clock
        self.notificationScheduler = notificationScheduler
        self.currentTime = clock()
        self.latestSnapshot = Self.loadSnapshot(from: userDefaults)
        reconcilePersistedState()
    }

    /// Start or replace the timer for the currently persisted workout.
    @discardableResult
    func start(
        workoutId: String,
        targetSeconds: Int,
        exerciseId: String,
        exerciseName: String?,
        setNumber: Int
    ) -> Bool {
        let start = clock()
        let state = RestTimerState(
            workoutId: workoutId,
            startedAt: start,
            targetSeconds: targetSeconds,
            exerciseId: exerciseId,
            exerciseName: exerciseName,
            setNumber: setNumber
        )
        let storedState = StoredTimerState(
            id: state.id,
            startedAt: state.startedAt,
            deadline: state.deadline,
            targetSeconds: state.targetSeconds,
            exerciseId: state.exerciseId,
            exerciseName: state.exerciseName,
            setNumber: state.setNumber
        )

        guard stateManager.saveTimerState(storedState, forWorkoutId: workoutId) else { return false }

        stopTimer()
        notificationScheduler.cancel()
        activeState = state
        currentTime = start
        publishSnapshot(timer: state)
        notificationScheduler.schedule(deadline: state.deadline, now: start)
        startTimer()
        return true
    }

    /// Reconcile persisted state before a workout screen waits for its API response.
    func reconcile(forWorkoutId workoutId: String) {
        guard let storedState = stateManager.getTimerState(forWorkoutId: workoutId) else {
            if let activeState, activeState.workoutId != workoutId {
                dismiss(workoutId: activeState.workoutId)
            } else if activeState?.workoutId == workoutId {
                dismiss(workoutId: workoutId)
            }
            return
        }

        let state = storedState.restTimerState(workoutId: workoutId)
        restore(state)
    }

    /// Recompute elapsed and complete state after foregrounding without playing a second alert.
    func handleForeground() {
        currentTime = clock()
        guard let activeState else { return }
        if !activeState.isComplete(at: currentTime) {
            notificationScheduler.schedule(deadline: activeState.deadline, now: currentTime)
        }
    }

    /// Dismiss the current timer, clear its persisted record, and publish an ordered clear snapshot.
    func dismiss() {
        dismiss(workoutId: activeState?.workoutId)
    }

    func dismiss(forWorkoutId workoutId: String) {
        guard activeState?.workoutId == workoutId else { return }
        dismiss(workoutId: workoutId)
    }

    static func requestNotificationPermission() {
        installNotificationDelegate()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            #if DEBUG
            if let error {
                DebugLogger.error("Notification auth error: \(error)", attributes: ["source": "RestTimerManager"])
            } else {
                DebugLogger.info("Notification auth granted: \(granted)", attributes: ["source": "RestTimerManager"])
            }
            #endif
        }
    }

    static func configureNotificationHandling() {
        installNotificationDelegate()
    }

    private func restore(_ state: RestTimerState) {
        currentTime = clock()
        activeState = state
        if latestSnapshot.timer != state {
            publishSnapshot(timer: state)
        }
        if state.isComplete(at: currentTime) {
            stopTimer()
        } else {
            notificationScheduler.schedule(deadline: state.deadline, now: currentTime)
            startTimer()
        }
    }

    private func reconcilePersistedState() {
        if let workout = stateManager.currentState,
           let storedState = workout.activeTimer {
            restore(storedState.restTimerState(workoutId: workout.workoutId))
        } else if latestSnapshot.timer != nil {
            notificationScheduler.cancel()
            publishSnapshot(timer: nil)
        }
    }

    private func dismiss(workoutId: String?) {
        stopTimer()
        notificationScheduler.cancel()
        if let workoutId {
            stateManager.clearTimerState(forWorkoutId: workoutId)
        }
        activeState = nil
        currentTime = clock()
        if latestSnapshot.timer != nil {
            publishSnapshot(timer: nil)
        }
    }

    private func publishSnapshot(timer: RestTimerState?) {
        let snapshot = RestTimerSnapshot(revision: latestSnapshot.revision + 1, timer: timer)
        latestSnapshot = snapshot
        do {
            let data = try JSONEncoder().encode(snapshot)
            userDefaults.set(data, forKey: Self.snapshotStorageKey)
        } catch {
            #if DEBUG
            DebugLogger.error("Failed to persist Watch timer snapshot: \(error)", attributes: ["source": "RestTimerManager"])
            #endif
        }
        onSnapshotChange?(snapshot)
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.currentTime = self.clock()
            }
        }
        if let timer {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private static func loadSnapshot(from userDefaults: UserDefaultsProtocol) -> RestTimerSnapshot {
        guard let data = userDefaults.data(forKey: snapshotStorageKey),
              let snapshot = try? JSONDecoder().decode(RestTimerSnapshot.self, from: data) else {
            return .empty
        }
        return snapshot
    }

    private static func installNotificationDelegate() {
        UNUserNotificationCenter.current().delegate = notificationDelegate
    }
}
