import Foundation

extension WorkoutManager {
    func setupOfflineWorkout() {
        guard let resources = WatchOfflineStoreFactory.make() else {
            offlineState.errorMessage = "Offline workouts unavailable"
            return
        }
        let executor = WeakWatchHealthEffectExecutor(target: self)
        let controller = WatchOfflineWorkoutController(
            store: resources.store,
            localMetadata: resources.localMetadata,
            healthExecutor: executor,
            localDeviceId: resources.localDeviceId
        )
        let transport = WatchConnectivityOfflineTransport(workoutManager: self)
        controller.attachTransport(transport)
        controller.onStateChange = { [weak self] state in
            self?.applyOfflineState(state)
        }
        offlineWorkout = controller
        Task { [weak self] in
            await self?.offlineWorkout?.onConnectivityChanged()
        }
    }

    func applyOfflineState(_ state: WatchOfflineWorkoutState) {
        let previous = offlineState.activeSnapshot?.attempt
        offlineState = state
        let current = state.activeSnapshot?.attempt
        guard previous?.attemptId != current?.attemptId else { return }
        let committed: Bool
        if let current, state.activeIsLocalWriter {
            committed = presentationController?.acceptLocalActivity(
                isActive: true, workoutId: current.workoutId, startedAt: current.startedAt, at: Date()
            ) ?? false
        } else if let previous, state.hasLocalCompletedAttempt(forWorkoutId: previous.workoutId) {
            committed = presentationController?.acceptTerminal(workoutId: previous.workoutId, at: Date()) ?? false
        } else {
            return
        }
        syncPresentationState(reload: committed)
    }

    func handleOfflineConnectivityChange() async {
        await offlineWorkout?.onConnectivityChanged()
    }

    func refreshOfflineWorkout() {
        Task { [weak self] in
            guard let self, let offlineWorkout = self.offlineWorkout else { return }
            await offlineWorkout.reconcileHealthEffects()
            await offlineWorkout.refresh()
            await offlineWorkout.requestPackagePrefetch()
            await offlineWorkout.syncPendingOperations()
        }
    }

    func handleOfflineMessage(_ message: [String: Any]) async -> [String: Any] {
        guard let offlineWorkout else { return ["received": false] }
        return await offlineWorkout.handleOfflineWatchMessage(message)
    }
}

@MainActor
private final class WeakWatchHealthEffectExecutor: WatchHealthEffectExecuting {
    private weak var target: (any WatchHealthEffectExecuting)?

    init(target: any WatchHealthEffectExecuting) {
        self.target = target
    }

    func authorizationStatus() -> WatchHealthAuthorization {
        target?.authorizationStatus() ?? .unavailable
    }

    func requestAuthorization() async -> WatchHealthAuthorization {
        guard let target else { return .unavailable }
        return await target.requestAuthorization()
    }

    func isSessionActive(workoutId: String) -> Bool {
        target?.isSessionActive(workoutId: workoutId) ?? false
    }

    func hasRecordedWorkout(workoutId: String) async -> Bool {
        guard let target else { return false }
        return await target.hasRecordedWorkout(workoutId: workoutId)
    }

    func startWorkout(workoutId: String, startedAt: Date) async throws {
        guard let target else { throw WatchHealthEffectExecutionError.unavailable }
        try await target.startWorkout(workoutId: workoutId, startedAt: startedAt)
    }

    func finishWorkout(workoutId: String, startedAt: Date, endedAt: Date) async throws {
        guard let target else { throw WatchHealthEffectExecutionError.unavailable }
        try await target.finishWorkout(workoutId: workoutId, startedAt: startedAt, endedAt: endedAt)
    }
}
