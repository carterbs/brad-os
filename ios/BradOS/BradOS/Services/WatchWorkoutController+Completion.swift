import Foundation
import BradOSCore

extension WatchWorkoutController {
    func skipWorkout(id: String, apiClient: any APIClientProtocol) async throws -> Workout {
        try beginWorkoutTransition(id: id)
        defer { finishingWorkoutIds.remove(id) }
        return try await apiClient.skipWorkout(id: id)
    }

    func completeWorkout(
        id: String,
        apiClient: any APIClientProtocol,
        requiresFinishedSets: Bool = false
    ) async throws -> Workout {
        try beginWorkoutTransition(id: id)
        defer { finishingWorkoutIds.remove(id) }

        let completed: Workout
        if requiresFinishedSets {
            let current = try await apiClient.getWorkout(id: id)
            guard current.id == id else { throw WorkoutCompletionError.unavailable }
            if current.status == .completed {
                completed = current
            } else {
                guard current.status == .inProgress else { throw WorkoutCompletionError.unavailable }
                guard current.hasFinishedSets else {
                    sendWorkoutContext(from: current)
                    throw WorkoutCompletionError.unfinishedSets
                }
                completed = try await apiClient.completeWorkout(id: id)
            }
        } else {
            completed = try await apiClient.completeWorkout(id: id)
        }

        guard completed.id == id, completed.status == .completed else {
            throw WorkoutCompletionError.unavailable
        }
        _ = workoutReadCoordinator.invalidateReads(for: id)
        onWorkoutCompleted?(completed)
        completedWorkout = completed
        if let current = applicationContextState.workoutElapsedState,
           current.isActive, current.workoutId != completed.id {
            return completed
        }
        sendWorkoutElapsedState(from: completed)
        return completed
    }

    func workoutCompletionReply(
        for workoutId: String,
        apiClient: any APIClientProtocol
    ) async -> [String: Any] {
        if let current = applicationContextState.workoutElapsedState,
           current.isActive, current.workoutId != workoutId {
            return ["success": false, "error": WorkoutCompletionError.unavailable.localizedDescription]
        }

        do {
            _ = try await completeWorkout(id: workoutId, apiClient: apiClient, requiresFinishedSets: true)
            var reply: [String: Any] = ["success": true]
            if applicationContextState.workoutElapsedState?.workoutId == workoutId,
               let data = try? JSONEncoder().encode(applicationContextState) {
                reply[WCMessageKey.applicationState] = data
            }
            return reply
        } catch let error as WorkoutCompletionError {
            return ["success": false, "error": error.localizedDescription]
        } catch {
            DebugLogger.error(
                "Failed to complete workout from Watch: \(error)",
                attributes: ["source": "WatchWorkoutController"]
            )
            recordConnectivityFailure(.end, errorType: .workout)
            return ["success": false, "error": "Brad OS couldn't save the workout. Try again."]
        }
    }

    /// Send end workout command to Apple Watch
    /// Watch will finish tracking and send back summary
    func endWorkout() async throws {
        guard let session = wcSession, session.activationState == .activated,
              session.isPaired, session.isWatchAppInstalled else { return }
        guard isWorkoutActive || startingWatchWorkoutId != nil else { return }

        let message = ["command": WorkoutCommand.end.rawValue]

        if session.isReachable {
            _ = try await sendMessageAsync(session: session, message: message)
            isWorkoutActive = false
        } else {
            session.queueWorkoutCommand(message)
            isWorkoutActive = false
        }
    }

    /// Cancel the workout without waiting for summary
    func cancelWorkout() {
        Task { try? await endWorkout() }

        DebugLogger.info("Workout cancelled", attributes: ["source": "WatchWorkoutController"])
    }
}
