import HealthKit
import WatchConnectivity
import Foundation

// MARK: - WCSessionDelegate

extension WorkoutManager: WCSessionDelegate {

    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        Task { @MainActor in
            if let error = error {
                #if DEBUG
                print("[WorkoutManager] WCSession activation failed: \(error)")
                #endif
                self.recordConnectivityFailure(operation: .delivery)
            } else {
                #if DEBUG
                print("[WorkoutManager] WCSession activated: \(activationState.rawValue)")
                #endif
                WatchMorningCheckIn.shared.flush(session: session)
                self.reconcilePresentation()
                self.reconcileRestTimer()
                self.reconcileWorkoutElapsedState()
                _ = self.handleApplicationStateMessage(session.receivedApplicationContext)
                self.requestRestTimerSnapshot()
                await self.handleOfflineConnectivityChange()
            }
        }
    }

    /// Receive commands from iPhone
    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        Task { @MainActor in
            if WCMessageKey.containsOfflinePayload(message) {
                let reply = await self.handleOfflineMessage(message)
                replyHandler(reply)
                return
            }
            if message["restTimerSyncRequest"] as? Bool == true {
                self.reconcileRestTimer()
                guard let data = try? JSONEncoder().encode(self.restTimerSnapshot ?? .empty) else {
                    replyHandler(["success": false])
                    return
                }
                replyHandler([WCMessageKey.restTimerEvent: data])
                return
            }
            if self.handleRestTimerMessage(message) {
                replyHandler(["received": true])
                return
            }
            await self.handleMessageWithReply(message, replyHandler: replyHandler)
        }
    }

    /// Handle messages without reply handler
    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any]
    ) {
        Task { @MainActor in
            if WCMessageKey.containsOfflinePayload(message) {
                _ = await self.handleOfflineMessage(message)
                return
            }
            if self.handleRestTimerMessage(message) { return }
            if self.handleDataMessage(message) { return }

            guard let commandString = message["command"] as? String,
                  let command = WorkoutCommand(rawValue: commandString) else {
                return
            }

            switch command {
            case .start:
                _ = try? await self.startWorkout(from: message)
            case .end:
                _ = try? await self.endWorkout()
            }
        }
    }

    nonisolated func session(
        _ session: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer, error: Error?
    ) {
        guard let data = userInfoTransfer.userInfo[MorningRating.key] as? Data else { return }
        Task { @MainActor in
            if error == nil {
                WatchMorningCheckIn.shared.delivered(data)
            } else {
                self.recordConnectivityFailure(operation: .delivery)
            }
        }
    }

    /// Handle queued user info from iPhone (background delivery)
    nonisolated func session(
        _ session: WCSession,
        didReceiveUserInfo userInfo: [String: Any]
    ) {
        Task { @MainActor in
            if let data = userInfo[MorningPrompt.key] as? Data {
                await WatchMorningCheckIn.shared.receive(data)
                return
            }
            if WCMessageKey.containsOfflinePayload(userInfo) {
                _ = await self.handleOfflineMessage(userInfo)
                return
            }
            if self.handleRestTimerMessage(userInfo) { return }
            guard let commandString = userInfo["command"] as? String,
                  let command = WorkoutCommand(rawValue: commandString) else {
                return
            }

            switch command {
            case .start:
                _ = try? await self.startWorkout(from: userInfo)
            case .end:
                _ = try? await self.endWorkout()
            }
        }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveApplicationContext applicationContext: [String: Any]
    ) {
        Task { @MainActor in
            if let packageData = applicationContext[WCMessageKey.offlinePackage] as? Data {
                _ = await self.handleOfflineMessage([WCMessageKey.offlinePackage: packageData])
            }
            if !self.handleApplicationStateMessage(applicationContext) {
                _ = self.handleRestTimerMessage(applicationContext)
            }
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in
            self.reconcilePresentation()
            self.reconcileRestTimer()
            self.reconcileWorkoutElapsedState()
            self.requestRestTimerSnapshot()
            await self.handleOfflineConnectivityChange()
        }
    }
}

// MARK: - Message Handling Helpers

extension WorkoutManager {

    @discardableResult
    func handleApplicationStateMessage(_ message: [String: Any]) -> Bool {
        guard let data = message[WCMessageKey.applicationState] as? Data else {
            return false
        }
        guard let context = try? JSONDecoder().decode(WorkoutApplicationContext.self, from: data) else {
            recordRestTimerSyncFailed(errorType: .decoding)
            return false
        }
        handleApplicationContext(context)
        return true
    }

    @discardableResult
    func handleRestTimerMessage(_ message: [String: Any]) -> Bool {
        guard let timerData = message[WCMessageKey.restTimerEvent] as? Data else {
            return false
        }
        guard let snapshot = try? JSONDecoder().decode(RestTimerSnapshot.self, from: timerData) else {
            recordRestTimerSyncFailed(errorType: .decoding)
            return false
        }
        handleRestTimerSnapshot(snapshot)
        return true
    }

    /// Process a received message and send a reply
    func handleMessageWithReply(
        _ message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) async {
        if handleDataMessage(message, replyHandler: replyHandler) { return }

        guard let commandString = message["command"] as? String,
              let command = WorkoutCommand(rawValue: commandString) else {
            replyHandler(["success": false, "error": "Invalid command"])
            return
        }

        switch command {
        case .start:
            do {
                let started = try await startWorkout(from: message)
                replyHandler(["success": started])
            } catch {
                replyHandler(["success": false, "error": error.localizedDescription])
            }

        case .end:
            do {
                let summary = try await endWorkout()
                let summaryData = try JSONEncoder().encode(summary)
                replyHandler(["success": true, "summary": summaryData])
            } catch {
                replyHandler(["success": false, "error": error.localizedDescription])
            }
        }
    }

    private func startWorkout(from message: [String: Any]) async throws -> Bool {
        let workoutId = message["workoutId"] as? String
        if let data = message[WCMessageKey.workoutElapsedState] as? Data {
            let state = try JSONDecoder().decode(WorkoutElapsedState.self, from: data)
            guard state.isActive, state.workoutId == workoutId else { return false }
            handleWorkoutElapsedState(state)
            guard workoutElapsedState?.workoutId == workoutId,
                  workoutElapsedState?.isActive == true else { return false }
        }
        try await startWorkout(workoutId: workoutId)
        return isWorkoutActive
    }

    /// Handle data-based messages (context, exercise update, rest timer). Returns true if handled.
    @discardableResult
    func handleDataMessage(
        _ message: [String: Any],
        replyHandler: (([String: Any]) -> Void)? = nil
    ) -> Bool {
        if handleApplicationStateMessage(message) {
            replyHandler?(["received": true])
            return true
        }

        if let contextData = message[WCMessageKey.workoutContext] as? Data,
           let context = try? JSONDecoder().decode(WatchWorkoutContext.self, from: contextData) {
            let accepted = acceptCurrentWorkoutContext(context)
            if accepted { offlineWorkout?.cacheLegacyEquipmentCues(from: context) }
            replyHandler?(["received": accepted])
            return true
        }

        if let updateData = message[WCMessageKey.exerciseUpdate] as? Data,
           let update = try? JSONDecoder().decode(WatchExerciseUpdate.self, from: updateData) {
            applyExerciseUpdate(update)
            replyHandler?(["received": true])
            return true
        }

        return false
    }
}

#if !targetEnvironment(simulator)
// MARK: - HKWorkoutSessionDelegate

extension WorkoutManager: HKWorkoutSessionDelegate {

    nonisolated func workoutSession(
        _ workoutSession: HKWorkoutSession,
        didChangeTo toState: HKWorkoutSessionState,
        from fromState: HKWorkoutSessionState,
        date: Date
    ) {
        Task { @MainActor in
            #if DEBUG
            print("[WorkoutManager] Session state: \(fromState.rawValue) -> \(toState.rawValue)")
            #endif

            switch toState {
            case .stopped:
                if case .offline = self.healthSessionOwner {
                    self.isWorkoutActive = false
                    self.stopElapsedTimer()
                    self.healthSessionOwner = .none
                } else if self.isWorkoutActive {
                    _ = try? await self.endWorkout()
                }
            default:
                break
            }
        }
    }

    nonisolated func workoutSession(
        _ workoutSession: HKWorkoutSession,
        didFailWithError error: Error
    ) {
        Task { @MainActor in
            self.isWorkoutActive = false
            self.stopElapsedTimer()
            self.healthSessionOwner = .none

            #if DEBUG
            print("[WorkoutManager] Workout session failed: \(error)")
            #endif
        }
    }
}

// MARK: - HKLiveWorkoutBuilderDelegate

extension WorkoutManager: HKLiveWorkoutBuilderDelegate {

    nonisolated func workoutBuilder(
        _ workoutBuilder: HKLiveWorkoutBuilder,
        didCollectDataOf collectedTypes: Set<HKSampleType>
    ) {
        Task { @MainActor in
            for type in collectedTypes {
                guard let quantityType = type as? HKQuantityType else { continue }

                let statistics = workoutBuilder.statistics(for: quantityType)

                switch quantityType {
                case HKQuantityType(.heartRate):
                    let unit = HKUnit.count().unitDivided(by: .minute())
                    if let value = statistics?.mostRecentQuantity()?.doubleValue(for: unit) {
                        self.heartRate = value
                        if value > self.maxHeartRate {
                            self.maxHeartRate = value
                        }
                    }

                case HKQuantityType(.activeEnergyBurned):
                    let unit = HKUnit.kilocalorie()
                    if let value = statistics?.sumQuantity()?.doubleValue(for: unit) {
                        self.activeCalories = value
                    }

                default:
                    break
                }
            }
        }
    }

    nonisolated func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {
        #if DEBUG
        Task { @MainActor in
            print("[WorkoutManager] Collected workout event")
        }
        #endif
    }
}
#endif
