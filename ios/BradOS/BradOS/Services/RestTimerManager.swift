import AudioToolbox
import Foundation
import UIKit
import UserNotifications
import BradOSCore

@MainActor
protocol RestTimerNotificationScheduling: AnyObject {
    func schedule(deadline: Date, now: Date, timerID: UUID)
    func cancel()
    func canMakeSound(completion: @escaping @MainActor (Bool) -> Void)
}

@MainActor
final class LocalRestTimerNotificationScheduler: RestTimerNotificationScheduling {
    private let center: UNUserNotificationCenter
    private let legacyIdentifier = "restTimer"
    private let identifierPrefix = "restTimer."
    private var scheduleRevision: UInt64 = 0
    private var scheduledIdentifier: String?

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
    }

    func schedule(deadline: Date, now: Date, timerID: UUID) {
        let remaining = deadline.timeIntervalSince(now)
        guard remaining > 0 else {
            cancel()
            return
        }

        scheduleRevision &+= 1
        let revision = scheduleRevision
        let identifier = "\(identifierPrefix)\(timerID.uuidString).\(revision)"
        removeTrackedRequests()
        scheduledIdentifier = identifier

        center.getPendingNotificationRequests { [weak self] requests in
            Task { @MainActor [weak self] in
                guard let self,
                      self.scheduleRevision == revision,
                      self.scheduledIdentifier == identifier else { return }

                let staleIdentifiers = requests
                    .map(\.identifier)
                    .filter { $0 == self.legacyIdentifier || $0.hasPrefix(self.identifierPrefix) }
                self.center.removePendingNotificationRequests(withIdentifiers: staleIdentifiers)
                self.center.removeDeliveredNotifications(withIdentifiers: staleIdentifiers)

                let content = UNMutableNotificationContent()
                content.title = "Rest Complete"
                content.body = "Time for your next set!"
                content.sound = .default
                content.badge = 1
                content.userInfo["restTimerID"] = timerID.uuidString

                let trigger = UNTimeIntervalNotificationTrigger(
                    timeInterval: max(1, remaining),
                    repeats: false
                )
                let request = UNNotificationRequest(
                    identifier: identifier,
                    content: content,
                    trigger: trigger
                )
                self.center.add(request) { [weak self] error in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        guard self.scheduleRevision == revision,
                              self.scheduledIdentifier == identifier else {
                            self.center.removePendingNotificationRequests(withIdentifiers: [identifier])
                            self.center.removeDeliveredNotifications(withIdentifiers: [identifier])
                            return
                        }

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
            }
        }
    }

    func cancel() {
        scheduleRevision &+= 1
        let revision = scheduleRevision
        removeTrackedRequests()
        center.setBadgeCount(0) { _ in }

        center.getPendingNotificationRequests { [weak self] requests in
            Task { @MainActor [weak self] in
                guard let self,
                      self.scheduleRevision == revision,
                      self.scheduledIdentifier == nil else { return }
                let identifiers = requests
                    .map(\.identifier)
                    .filter { $0 == self.legacyIdentifier || $0.hasPrefix(self.identifierPrefix) }
                self.center.removePendingNotificationRequests(withIdentifiers: identifiers)
                self.center.removeDeliveredNotifications(withIdentifiers: identifiers)
            }
        }
    }

    func canMakeSound(completion: @escaping @MainActor (Bool) -> Void) {
        center.getNotificationSettings { settings in
            let isAuthorized: Bool
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                isAuthorized = true
            case .denied, .notDetermined:
                isAuthorized = false
            @unknown default:
                isAuthorized = false
            }
            let canMakeSound = isAuthorized && settings.soundSetting == .enabled
            Task { @MainActor in
                completion(canMakeSound)
            }
        }
    }

    private func removeTrackedRequests() {
        var identifiers = [legacyIdentifier]
        if let scheduledIdentifier {
            identifiers.append(scheduledIdentifier)
        }
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        scheduledIdentifier = nil
    }
}

@MainActor
protocol RestTimerCompletionCuePlaying: AnyObject {
    func playCompletionCue()
}

@MainActor
final class SystemRestTimerCompletionCuePlayer: RestTimerCompletionCuePlaying {
    func playCompletionCue() {
        AudioServicesPlaySystemSound(SystemSoundID(1007))
    }
}

private final class RestTimerNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    var onRestTimerNotification: (@MainActor (
        UUID,
        @escaping (UNNotificationPresentationOptions) -> Void
    ) -> Void)?

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        guard let timerIDString = notification.request.content.userInfo["restTimerID"] as? String,
              let timerID = UUID(uuidString: timerIDString) else {
            completionHandler([.banner, .sound, .badge])
            return
        }

        Task { @MainActor [weak self] in
            guard let handler = self?.onRestTimerNotification else {
                completionHandler([])
                return
            }
            handler(timerID, completionHandler)
        }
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
    private let completionCuePlayer: RestTimerCompletionCuePlaying
    var timer: Timer?
    var isForegroundActive = false
    var lifecycleRevision: UInt64 = 0
    private var completionResolution: CompletionResolution?
    private var suppressedCompletionTimerID: UUID?
    var expiryRefreshTimerID: UUID?
    var expiryBackgroundTask = UIBackgroundTaskIdentifier.invalid
    var hasRestLiveActivity: ((String) -> Bool)?
    var onSnapshotChange: ((RestTimerSnapshot) -> Void)?

    private enum CompletionPath: Equatable {
        case notification
        case directCue
    }

    private struct CompletionResolution {
        let timerID: UUID
        let lifecycleRevision: UInt64
        var path: CompletionPath?
        var presentationHandlers: [(
            UNNotificationPresentationOptions
        ) -> Void]
    }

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
        notificationScheduler: RestTimerNotificationScheduling? = nil,
        completionCuePlayer: RestTimerCompletionCuePlaying? = nil
    ) {
        self.stateManager = stateManager
        self.userDefaults = userDefaults
        self.clock = clock
        self.notificationScheduler = notificationScheduler ?? LocalRestTimerNotificationScheduler()
        self.completionCuePlayer = completionCuePlayer ?? SystemRestTimerCompletionCuePlayer()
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
        guard targetSeconds > 0 else {
            dismiss(forWorkoutId: workoutId)
            return false
        }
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

        clearCompletionResolution()
        suppressedCompletionTimerID = nil
        expiryRefreshTimerID = nil
        endExpiryBackgroundTask()
        stopTimer()
        notificationScheduler.cancel()
        activeState = state
        currentTime = start
        publishSnapshot(timer: state)
        notificationScheduler.schedule(deadline: state.deadline, now: start, timerID: state.id)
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

    /// Recompute after foregrounding; an expiry that happened while inactive never replays its cue.
    func handleForeground() {
        currentTime = clock()
        guard let activeState else { return }
        guard !activeState.isComplete(at: currentTime) else {
            stopTimer()
            publishExpiryRefreshIfNeeded(for: activeState, at: currentTime)
            if suppressedCompletionTimerID != activeState.id {
                checkForegroundCompletion(for: activeState.id)
            }
            return
        }
        if isForegroundActive, timer == nil {
            startTimer()
        }
    }

    /// Mark the app scene active after its lifecycle transition has completed.
    func handleSceneActive() {
        let wasForegroundActive = isForegroundActive
        if expiryBackgroundTask != .invalid {
            stopTimer()
            endExpiryBackgroundTask()
        }
        isForegroundActive = true
        currentTime = clock()
        guard let activeState else { return }
        guard !activeState.isComplete(at: currentTime) else {
            if !wasForegroundActive {
                suppressedCompletionTimerID = activeState.id
            }
            stopTimer()
            publishExpiryRefreshIfNeeded(for: activeState, at: currentTime)
            return
        }

        if !wasForegroundActive {
            notificationScheduler.schedule(
                deadline: activeState.deadline,
                now: currentTime,
                timerID: activeState.id
            )
        }
        if timer == nil {
            startTimer()
        }
    }

    /// Stop foreground completion handling while the scene is inactive or backgrounded.
    func handleBackground() {
        guard isForegroundActive else { return }
        currentTime = clock()
        if let activeState {
            publishExpiryRefreshIfNeeded(for: activeState, at: currentTime)
        }
        isForegroundActive = false
        lifecycleRevision &+= 1
        if !keepTimerUntilActivityExpiry() {
            stopTimer()
        }

        guard let resolution = completionResolution, resolution.path == nil else { return }
        completionResolution = nil
        resolution.presentationHandlers.forEach { $0([]) }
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

    static func configureNotificationHandling(for manager: RestTimerManager) {
        notificationDelegate.onRestTimerNotification = { [weak manager] timerID, completionHandler in
            manager?.handleRestTimerNotification(timerID: timerID, completionHandler: completionHandler)
                ?? completionHandler([])
        }
        UNUserNotificationCenter.current().delegate = notificationDelegate
    }

    private func restore(_ state: RestTimerState) {
        currentTime = clock()
        if activeState?.id != state.id {
            clearCompletionResolution()
            suppressedCompletionTimerID = nil
            expiryRefreshTimerID = nil
        }
        activeState = state
        if latestSnapshot.timer != state {
            publishSnapshot(timer: state)
        }
        if state.isComplete(at: currentTime) {
            stopTimer()
        } else {
            notificationScheduler.schedule(deadline: state.deadline, now: currentTime, timerID: state.id)
            if isForegroundActive {
                startTimer()
            }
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
        endExpiryBackgroundTask()
        clearCompletionResolution()
        suppressedCompletionTimerID = nil
        expiryRefreshTimerID = nil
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

    func handleRestTimerNotification(
        timerID: UUID,
        completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        guard let activeState, activeState.id == timerID else {
            completionHandler([])
            return
        }
        guard suppressedCompletionTimerID != timerID else {
            completionHandler([])
            return
        }
        if let resolution = completionResolution,
           resolution.timerID == timerID,
           resolution.path == .directCue {
            completionHandler([])
            return
        }
        guard isForegroundActive else {
            completionHandler([.banner, .sound, .badge])
            return
        }

        currentTime = clock()
        guard activeState.isComplete(at: currentTime) else {
            notificationScheduler.schedule(
                deadline: activeState.deadline,
                now: currentTime,
                timerID: activeState.id
            )
            completionHandler([])
            return
        }
        checkForegroundCompletion(for: timerID, presentationHandler: completionHandler)
    }

    private func checkForegroundCompletion(
        for timerID: UUID,
        presentationHandler: ((UNNotificationPresentationOptions) -> Void)? = nil
    ) {
        let now = clock()
        currentTime = now
        guard isForegroundActive,
              let activeState,
              activeState.id == timerID,
              suppressedCompletionTimerID != timerID,
              activeState.isComplete(at: now) else {
            presentationHandler?([])
            return
        }

        if var resolution = completionResolution,
           resolution.timerID == timerID,
           resolution.lifecycleRevision == lifecycleRevision {
            if let path = resolution.path {
                presentationHandler?(presentationOptions(for: path))
            } else if let presentationHandler {
                resolution.presentationHandlers.append(presentationHandler)
                completionResolution = resolution
            }
            return
        }

        var resolution = CompletionResolution(
            timerID: timerID,
            lifecycleRevision: lifecycleRevision,
            path: nil,
            presentationHandlers: []
        )
        if let presentationHandler {
            resolution.presentationHandlers.append(presentationHandler)
        }
        completionResolution = resolution
        notificationScheduler.canMakeSound { [weak self] canMakeSound in
            self?.resolveForegroundCompletion(
                timerID: timerID,
                lifecycleRevision: resolution.lifecycleRevision,
                canMakeSound: canMakeSound
            )
        }
    }

    private func resolveForegroundCompletion(
        timerID: UUID,
        lifecycleRevision expectedLifecycleRevision: UInt64,
        canMakeSound: Bool
    ) {
        guard var resolution = completionResolution,
              resolution.timerID == timerID,
              resolution.lifecycleRevision == expectedLifecycleRevision,
              resolution.path == nil else { return }

        let now = clock()
        currentTime = now
        guard expectedLifecycleRevision == lifecycleRevision,
              isForegroundActive,
              let activeState,
              activeState.id == timerID,
              suppressedCompletionTimerID != timerID,
              activeState.isComplete(at: now) else {
            completionResolution = nil
            resolution.presentationHandlers.forEach { $0([]) }
            return
        }

        if canMakeSound {
            resolution.path = .notification
            completionResolution = resolution
            resolution.presentationHandlers.forEach { $0(presentationOptions(for: .notification)) }
        } else {
            resolution.path = .directCue
            completionResolution = resolution
            notificationScheduler.cancel()
            completionCuePlayer.playCompletionCue()
            resolution.presentationHandlers.forEach { $0([]) }
        }
    }

    private func clearCompletionResolution() {
        guard let resolution = completionResolution else { return }
        completionResolution = nil
        resolution.presentationHandlers.forEach { $0([]) }
    }

    private func presentationOptions(for path: CompletionPath) -> UNNotificationPresentationOptions {
        switch path {
        case .notification:
            return [.banner, .sound, .badge]
        case .directCue:
            return []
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

    private func publishExpiryRefreshIfNeeded(for state: RestTimerState, at now: Date) {
        guard state.isComplete(at: now),
              expiryRefreshTimerID != state.id else { return }
        expiryRefreshTimerID = state.id
        publishSnapshot(timer: state)
    }

    private func startTimer() {
        guard isForegroundActive else { return }
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
        if let timer {
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    func tick() {
        currentTime = clock()
        guard isForegroundActive || expiryBackgroundTask != .invalid,
              let activeState,
              activeState.isComplete(at: currentTime) else { return }
        publishExpiryRefreshIfNeeded(for: activeState, at: currentTime)
        if isForegroundActive {
            checkForegroundCompletion(for: activeState.id)
        } else {
            stopTimer()
        }
    }

    func stopTimer() {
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
}
