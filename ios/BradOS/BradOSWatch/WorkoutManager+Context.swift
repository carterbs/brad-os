import WatchConnectivity
import Foundation

// MARK: - Workout Context

extension WorkoutManager {

    /// Apply an exercise update from iPhone (set logged/skipped)
    func applyExerciseUpdate(_ update: WatchExerciseUpdate) {
        guard var context = workoutContext else { return }

        if let exerciseIndex = context.exercises.firstIndex(where: { $0.exerciseId == update.exerciseId }) {
            context.exercises[exerciseIndex].completedSets = update.completedSets

            if let setIndex = context.exercises[exerciseIndex].sets.firstIndex(where: { $0.setId == update.setId }) {
                context.exercises[exerciseIndex].sets[setIndex].status = update.newStatus
            }

            workoutContext = context
            currentExerciseIndex = findCurrentExerciseIndex(in: context)
        }
    }

    /// Apply only newer iPhone snapshots. The persisted tombstone clears stale timers after reconnects.
    func handleRestTimerSnapshot(_ snapshot: RestTimerSnapshot) {
        let latest = RestTimerSnapshotReducer.apply(snapshot, to: restTimerSnapshot)
        guard latest != restTimerSnapshot else {
            restTimerNow = Date()
            return
        }

        restTimerSnapshot = latest
        persistRestTimerSnapshot(latest)
        restTimerNow = Date()
        if latest.timer == nil {
            stopRestTimerTicker()
        } else {
            startRestTimerTicker()
        }
        recordRestTimerSyncCompleted()
    }

    func handleApplicationContext(_ context: WorkoutApplicationContext) {
        handleRestTimerSnapshot(context.restTimerSnapshot)
        if let workoutElapsedState = context.workoutElapsedState {
            handleWorkoutElapsedState(workoutElapsedState)
        }
    }

    func handleWorkoutElapsedState(_ state: WorkoutElapsedState) {
        let latest = WorkoutElapsedStateReducer.apply(state, to: workoutElapsedState)
        workoutElapsedNow = Date()
        guard latest != workoutElapsedState else { return }

        let finishedCurrentWorkout = !latest.isActive && workoutElapsedState?.workoutId == latest.workoutId
        workoutElapsedState = latest
        if !latest.isActive || (workoutContext?.workoutId != nil && workoutContext?.workoutId != latest.workoutId) {
            workoutContext = nil
            currentExerciseIndex = 0
        }
        persistWorkoutElapsedState(latest)
        if latest.isActive, latest.startedAt != nil {
            startWorkoutElapsedTicker()
        } else {
            stopWorkoutElapsedTicker()
        }
        if finishedCurrentWorkout, isWorkoutActive {
            Task { _ = try? await endWorkout() }
        }
    }

    func reconcileWorkoutElapsedState() {
        if let data = UserDefaults.standard.data(forKey: workoutElapsedStorageKey),
           let persisted = try? JSONDecoder().decode(WorkoutElapsedState.self, from: data) {
            handleWorkoutElapsedState(persisted)
        } else {
            workoutElapsedNow = Date()
            if workoutElapsedState?.isActive == true, workoutElapsedState?.startedAt != nil {
                startWorkoutElapsedTicker()
            }
        }
    }

    var formattedWorkoutElapsedTime: String? {
        workoutElapsedState?.formattedElapsedTime(at: workoutElapsedNow)
    }

    private var finishableWorkoutId: String? {
        guard let context = workoutContext, let workoutId = context.workoutId else { return nil }
        let sets = context.exercises.flatMap(\.sets)
        return !sets.isEmpty && sets.allSatisfy { $0.status == "completed" || $0.status == "skipped" }
            ? workoutId
            : nil
    }

    var canCompleteWorkout: Bool { finishableWorkoutId != nil }

    func requestWorkoutCompletion() {
        guard !isCompletingWorkout, let workoutId = finishableWorkoutId else { return }
        guard let session = wcSession, session.activationState == .activated, session.isReachable else {
            workoutCompletionError = "Bring your iPhone nearby and try again."
            return
        }

        isCompletingWorkout = true
        session.sendMessage(
            [WCMessageKey.completeWorkoutRequest: workoutId],
            replyHandler: { [weak self] reply in
                let success = reply["success"] as? Bool == true
                let data = reply[WCMessageKey.applicationState] as? Data
                let error = reply["error"] as? String
                Task { @MainActor in
                    guard let self else { return }
                    self.isCompletingWorkout = false
                    if !success {
                        self.workoutCompletionError = error ?? "Open Brad OS on your iPhone and try again."
                    } else if let data {
                        self.handleApplicationStateMessage([WCMessageKey.applicationState: data])
                    } else {
                        self.requestRestTimerSnapshot()
                    }
                }
            },
            errorHandler: { [weak self] _ in
                Task { @MainActor in
                    self?.isCompletingWorkout = false
                    self?.workoutCompletionError = "Couldn't reach Brad OS on your iPhone. Try again."
                    self?.recordConnectivityFailure(operation: .delivery)
                }
            }
        )
    }

    /// Send a set log request to iPhone
    func requestSetLog(setId: String, exerciseId: String) {
        guard let session = wcSession, session.isReachable else { return }
        guard let context = workoutContext,
              let workoutId = context.workoutId,
              context.exercises.first(where: { $0.exerciseId == exerciseId })?.sets.contains(where: {
                  $0.setId == setId && $0.status == "pending"
              }) == true else { return }

        let request = WatchSetLogRequest(workoutId: workoutId, setId: setId, exerciseId: exerciseId)

        do {
            let data = try JSONEncoder().encode(request)
            let message: [String: Any] = [WCMessageKey.setLogRequest: data]
            session.sendMessage(message, replyHandler: nil, errorHandler: { [weak self] error in
                #if DEBUG
                print("[WorkoutManager] Failed to send set log request: \(error)")
                #endif
                Task { @MainActor in
                    self?.recordConnectivityFailure(operation: .delivery)
                }
            })
        } catch {
            #if DEBUG
            print("[WorkoutManager] Failed to encode set log request: \(error)")
            #endif
        }
    }

    /// Find the index of the first exercise with pending sets
    func findCurrentExerciseIndex(in context: WatchWorkoutContext) -> Int {
        for (index, exercise) in context.exercises.enumerated()
        where exercise.sets.contains(where: { $0.status == "pending" }) {
            return index
        }
        return max(0, context.exercises.count - 1)
    }

    func reconcileRestTimer() {
        guard let data = UserDefaults.standard.data(forKey: restTimerStorageKey),
              let persisted = try? JSONDecoder().decode(RestTimerSnapshot.self, from: data) else {
            restTimerNow = Date()
            return
        }

        let latest = RestTimerSnapshotReducer.apply(persisted, to: restTimerSnapshot)
        restTimerSnapshot = latest
        restTimerNow = Date()
        if latest.timer == nil {
            stopRestTimerTicker()
        } else {
            startRestTimerTicker()
        }
    }

    func requestRestTimerSnapshot() {
        guard let session = wcSession, session.isReachable else { return }
        session.sendMessage(
            ["restTimerSyncRequest": true],
            replyHandler: { [weak self] reply in
                let context = (reply[WCMessageKey.applicationState] as? Data).flatMap {
                    try? JSONDecoder().decode(WorkoutApplicationContext.self, from: $0)
                }
                let snapshot = (reply[WCMessageKey.restTimerEvent] as? Data).flatMap {
                    try? JSONDecoder().decode(RestTimerSnapshot.self, from: $0)
                }
                Task { @MainActor in
                    guard let self else { return }
                    if let context {
                        self.handleApplicationContext(context)
                    } else if let snapshot {
                        self.handleRestTimerSnapshot(snapshot)
                    } else {
                        self.recordRestTimerSyncFailed(errorType: .decoding)
                    }
                }
            },
            errorHandler: { [weak self] _ in
                Task { @MainActor in
                    self?.recordRestTimerSyncFailed(errorType: .network)
                    self?.recordConnectivityFailure(operation: .delivery)
                }
            }
        )
    }

    private func persistRestTimerSnapshot(_ snapshot: RestTimerSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: restTimerStorageKey)
    }

    private func startRestTimerTicker() {
        restTimer?.invalidate()
        restTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.restTimerNow = Date()
            }
        }
    }

    private func stopRestTimerTicker() {
        restTimer?.invalidate()
        restTimer = nil
    }

    private func persistWorkoutElapsedState(_ state: WorkoutElapsedState) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        UserDefaults.standard.set(data, forKey: workoutElapsedStorageKey)
    }

    private func startWorkoutElapsedTicker() {
        workoutElapsedTimer?.invalidate()
        workoutElapsedNow = Date()
        workoutElapsedTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.workoutElapsedNow = Date()
            }
        }
    }

    private func stopWorkoutElapsedTicker() {
        workoutElapsedTimer?.invalidate()
        workoutElapsedTimer = nil
    }
}

// MARK: - Timer

extension WorkoutManager {

    func startElapsedTimer() {
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, let startDate = self.startDate else { return }
                self.elapsedTime = Date().timeIntervalSince(startDate)
            }
        }
    }

    func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    /// Format elapsed time as MM:SS
    var formattedElapsedTime: String {
        let minutes = Int(elapsedTime) / 60
        let seconds = Int(elapsedTime) % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

// MARK: - iPhone Communication

extension WorkoutManager {

    func sendStateToiPhone() {
        guard let session = wcSession, session.isReachable else { return }

        let message: [String: Any] = [
            "isWorkoutActive": isWorkoutActive,
            "heartRate": heartRate
        ]

        session.sendMessage(message, replyHandler: nil, errorHandler: { [weak self] error in
            #if DEBUG
            print("[WorkoutManager] Failed to send state to iPhone: \(error)")
            #endif
            Task { @MainActor in
                self?.recordConnectivityFailure(operation: .delivery)
            }
        })
    }

    func sendSummaryToiPhone(_ summary: WatchWorkoutSummary) {
        guard let session = wcSession else { return }

        do {
            let summaryData = try JSONEncoder().encode(summary)
            let message: [String: Any] = [
                "summary": summaryData,
                "isWorkoutActive": false
            ]

            if session.isReachable {
                session.sendMessage(message, replyHandler: nil, errorHandler: { [weak self] error in
                    #if DEBUG
                    print("[WorkoutManager] Failed to send summary to iPhone: \(error)")
                    #endif
                    Task { @MainActor in
                        self?.recordConnectivityFailure(operation: .delivery)
                    }
                })
            } else {
                session.transferUserInfo(message)
            }
        } catch {
            #if DEBUG
            print("[WorkoutManager] Failed to encode summary: \(error)")
            #endif
        }
    }
}
