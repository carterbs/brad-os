import SwiftUI
import BradOSCore

struct VerifiedWorkoutSnapshot {
    let ticket: WorkoutReadTicket
    let workout: Workout
    let verifiedAt: Date
}

enum WorkoutRefreshResult {
    case accepted(VerifiedWorkoutSnapshot)
    case superseded
    case failed
}

@MainActor
final class WorkoutViewState: ObservableObject {
    @Published var workout: Workout?
    @Published var isLoading = true
    @Published var error: Error?
    @Published var isStarting = false
    @Published var isCompleting = false
    @Published var isSkipping = false
    @Published var localSetEdits: [String: SetEditState] = [:]
    @Published var workoutPresentationToken: WorkoutPresentationToken?
}

struct WorkoutViewDependencies {
    let appState: AppState?
    let apiClient: APIClientProtocol
    let watchWorkoutController: WatchWorkoutService
    let stateManager: WorkoutStateManager
    let restTimer: RestTimerService
    let liveActivityPublisher: WorkoutLiveActivityPublishing
    let viewState: WorkoutViewState?
    let offlineCoordinator: OfflineWorkoutService?

    init(
        appState: AppState?,
        apiClient: APIClientProtocol,
        watchWorkoutController: WatchWorkoutService,
        stateManager: WorkoutStateManager,
        restTimer: RestTimerService,
        liveActivityPublisher: WorkoutLiveActivityPublishing,
        viewState: WorkoutViewState?,
        offlineCoordinator: OfflineWorkoutService? = nil
    ) {
        self.appState = appState
        self.apiClient = apiClient
        self.watchWorkoutController = watchWorkoutController
        self.stateManager = stateManager
        self.restTimer = restTimer
        self.liveActivityPublisher = liveActivityPublisher
        self.viewState = viewState
        self.offlineCoordinator = offlineCoordinator
    }
}

// MARK: - Local State Helpers & Rest Timer

extension WorkoutView {

    // MARK: - Read Ordering & Publications

    func ensureWorkoutPresentation() -> WorkoutPresentationToken {
        let coordinator = watchWorkoutController.workoutReadCoordinator
        if let token = workoutPresentationToken,
           token.workoutId == workoutId,
           coordinator.isPresentationCurrent(token) {
            return token
        }
        if let token = workoutPresentationToken {
            coordinator.endPresentation(token)
        }
        let token = coordinator.beginPresentation(for: workoutId)
        workoutPresentationToken = token
        return token
    }

    func endWorkoutPresentation() {
        guard let token = workoutPresentationToken else { return }
        watchWorkoutController.workoutReadCoordinator.endPresentation(token)
        workoutPresentationToken = nil
    }

    func isCurrentVerifiedSnapshot(_ snapshot: VerifiedWorkoutSnapshot) -> Bool {
        snapshot.workout.id == workoutId
            && watchWorkoutController.workoutReadCoordinator.isCurrent(snapshot.ticket)
    }

    func scheduleLiveActivityReconciliation(
        for workout: Workout,
        restTimerSnapshot: RestTimerSnapshot,
        verifiedAt: Date
    ) {
        liveActivityPublisher.scheduleReconciliation(
            workout: workout,
            restTimerSnapshot: restTimerSnapshot,
            verifiedAt: verifiedAt
        )
    }

    func scheduleLiveActivityUnavailable(requestedAt: Date) {
        liveActivityPublisher.scheduleUnavailable(
            forWorkoutId: workoutId,
            requestedAt: requestedAt
        )
    }

    func loadWorkout(allowDuringMutation: Bool = false) async {
        guard allowDuringMutation || !isWorkoutMutationInProgress else { return }
        if let offlineCoordinator {
            await loadOfflineWorkout(
                offlineCoordinator,
                allowDuringMutation: allowDuringMutation
            )
            return
        }
        let presentation = ensureWorkoutPresentation()
        let coordinator = watchWorkoutController.workoutReadCoordinator
        guard let read = coordinator.issueRead(for: workoutId, presentation: presentation) else { return }

        restTimer.reconcile(forWorkoutId: workoutId)
        isLoading = true
        error = nil
        let requestStartedAt = Date()

        do {
            let verifiedWorkout = try await apiClient.getWorkout(id: workoutId)
            guard coordinator.isCurrent(read) else { return }
            guard verifiedWorkout.id == workoutId else {
                scheduleLiveActivityUnavailable(requestedAt: requestStartedAt)
                isLoading = false
                return
            }

            let storedState = stateManager.loadState(for: workoutId)
            let displayedWorkout = verifiedWorkout.applyingExerciseOrder(storedState?.exerciseOrder)
            workout = displayedWorkout

            if displayedWorkout.status == .inProgress {
                applyInProgressState(
                    displayedWorkout,
                    storedState: storedState,
                    verifiedAt: requestStartedAt
                )
            } else if displayedWorkout.status == .completed || displayedWorkout.status == .skipped {
                applyTerminalState(displayedWorkout, verifiedAt: requestStartedAt)
                _ = coordinator.invalidateReads(for: workoutId)
            } else {
                isLoading = false
                scheduleLiveActivityReconciliation(
                    for: displayedWorkout,
                    restTimerSnapshot: restTimer.latestSnapshot,
                    verifiedAt: requestStartedAt
                )
            }
        } catch {
            guard coordinator.isCurrent(read) else { return }
            self.error = error
            scheduleLiveActivityUnavailable(requestedAt: requestStartedAt)
            recordWorkoutOutcome(.read, outcome: .error, error: error)
            isLoading = false
        }
    }

    private func applyInProgressState(
        _ displayedWorkout: Workout,
        storedState: StoredWorkoutState?,
        verifiedAt: Date
    ) {
        if let storedState {
            restoreLocalState(from: storedState)
            syncStateWithServer()
        } else {
            stateManager.initializeForWorkout(workoutId: workoutId)
        }

        isLoading = false
        scheduleLiveActivityReconciliation(
            for: displayedWorkout,
            restTimerSnapshot: restTimer.latestSnapshot,
            verifiedAt: verifiedAt
        )
        watchWorkoutController.sendWorkoutContext(from: displayedWorkout)
    }

    private func applyTerminalState(_ displayedWorkout: Workout, verifiedAt: Date) {
        isLoading = false
        scheduleLiveActivityReconciliation(
            for: displayedWorkout,
            restTimerSnapshot: restTimer.latestSnapshot,
            verifiedAt: verifiedAt
        )
        watchWorkoutController.sendWorkoutElapsedState(from: displayedWorkout)
        dismissRestTimer()
        stateManager.clearState(for: workoutId)
    }

    @discardableResult
    func refreshVerifiedWorkoutSnapshot(
        allowDuringMutation: Bool = false,
        reconcileLiveActivity: Bool = true
    ) async -> WorkoutRefreshResult {
        guard allowDuringMutation || !isWorkoutMutationInProgress else { return .superseded }
        if let offlineCoordinator {
            return await refreshOfflineWorkoutSnapshot(
                offlineCoordinator,
                allowDuringMutation: allowDuringMutation,
                reconcileLiveActivity: reconcileLiveActivity
            )
        }
        let presentation = ensureWorkoutPresentation()
        let coordinator = watchWorkoutController.workoutReadCoordinator
        guard let read = coordinator.issueRead(for: workoutId, presentation: presentation) else {
            return .superseded
        }

        let requestStartedAt = Date()
        do {
            let verifiedWorkout = try await apiClient.getWorkout(id: workoutId)
            guard coordinator.isCurrent(read) else { return .superseded }
            isLoading = false
            guard verifiedWorkout.id == workoutId else {
                scheduleLiveActivityUnavailable(requestedAt: requestStartedAt)
                return .failed
            }

            let displayedWorkout = verifiedWorkout.applyingExerciseOrder(
                stateManager.loadState(for: workoutId)?.exerciseOrder
            )
            workout = displayedWorkout
            syncStateWithServer()
            if reconcileLiveActivity {
                scheduleLiveActivityReconciliation(
                    for: displayedWorkout,
                    restTimerSnapshot: restTimer.latestSnapshot,
                    verifiedAt: requestStartedAt
                )
            }
            if verifiedWorkout.status == .inProgress {
                watchWorkoutController.sendWorkoutContext(from: displayedWorkout)
            } else {
                watchWorkoutController.sendWorkoutElapsedState(from: verifiedWorkout)
            }
            return .accepted(VerifiedWorkoutSnapshot(
                ticket: read,
                workout: displayedWorkout,
                verifiedAt: requestStartedAt
            ))
        } catch {
            guard coordinator.isCurrent(read) else { return .superseded }
            isLoading = false
            scheduleLiveActivityUnavailable(requestedAt: requestStartedAt)
            return .failed
        }
    }

    @discardableResult
    func refreshVerifiedWorkoutState(
        allowDuringMutation: Bool = false,
        reconcileLiveActivity: Bool = true
    ) async -> Workout? {
        switch await refreshVerifiedWorkoutSnapshot(
            allowDuringMutation: allowDuringMutation,
            reconcileLiveActivity: reconcileLiveActivity
        ) {
        case .accepted(let snapshot):
            return snapshot.workout
        case .superseded, .failed:
            return nil
        }
    }

    // MARK: - Local State Helpers

    func localSetEditsForExercise(_ exerciseId: String) -> [String: SetEditState] {
        guard let exercises = workout?.exercises,
              let exercise = exercises.first(where: { $0.exerciseId == exerciseId }) else {
            return [:]
        }
        let setIds = Set(exercise.sets.map { $0.id })
        return localSetEdits.filter { setIds.contains($0.key) }
    }

    func updateLocalEdit(setId: String, weight: Double, reps: Int) {
        localSetEdits[setId] = SetEditState(weight: weight, reps: Double(reps))
        if let exercise = workout?.exercises?.first(where: { $0.sets.contains(where: { $0.id == setId }) }) {
            stateManager.updateCurrentExercise(exerciseId: exercise.exerciseId)
        }
        stateManager.updatePendingEdit(setId: setId, weight: weight, reps: reps)
    }

    func cascadeValue(
        setId: String,
        weight: Double,
        reps: Int,
        editedField: EditedField,
        in exercise: WorkoutExercise
    ) {
        guard let setIndex = exercise.sets.firstIndex(where: { $0.id == setId }) else { return }
        let currentSet = exercise.sets[setIndex]

        // Update subsequent pending sets with the edited value
        for subsequentSet in exercise.sets where subsequentSet.setNumber > currentSet.setNumber {
            if subsequentSet.status == .pending {
                let existingEdit = localSetEdits[subsequentSet.id]

                // Cascade only the field that was edited, preserve the other
                let newWeight: Double
                let newReps: Double

                switch editedField {
                case .weight:
                    newWeight = weight
                    newReps = existingEdit?.reps ?? Double(subsequentSet.targetReps)
                case .reps:
                    newWeight = existingEdit?.weight ?? subsequentSet.targetWeight
                    newReps = Double(reps)
                }

                localSetEdits[subsequentSet.id] = SetEditState(
                    weight: newWeight,
                    reps: newReps
                )
                stateManager.updatePendingEdit(
                    setId: subsequentSet.id,
                    weight: newWeight,
                    reps: Int(newReps)
                )
            }
        }
    }

    func updateSetInWorkout(setId: String, status: SetStatus, actualWeight: Double?, actualReps: Int?) {
        guard var workout = workout,
              var exercises = workout.exercises else { return }

        for exerciseIndex in exercises.indices {
            if let setIndex = exercises[exerciseIndex].sets.firstIndex(where: { $0.id == setId }) {
                exercises[exerciseIndex].sets[setIndex].status = status
                exercises[exerciseIndex].sets[setIndex].actualWeight = actualWeight
                exercises[exerciseIndex].sets[setIndex].actualReps = actualReps

                // Update completed count
                exercises[exerciseIndex].completedSets = exercises[exerciseIndex].sets
                    .filter { $0.status == .completed }.count
                break
            }
        }

        workout.exercises = exercises
        self.workout = workout
    }

    func appendSetToExercise(exerciseId: String, set: WorkoutSet) {
        guard var workout = workout,
              var exercises = workout.exercises,
              let exerciseIndex = exercises.firstIndex(where: { $0.exerciseId == exerciseId }) else { return }

        exercises[exerciseIndex].sets.append(set)
        exercises[exerciseIndex].totalSets += 1
        workout.exercises = exercises
        self.workout = workout
    }

    func removeLastPendingSetFromExercise(exerciseId: String) {
        guard var workout = workout,
              var exercises = workout.exercises,
              let exerciseIndex = exercises.firstIndex(where: { $0.exerciseId == exerciseId }) else { return }

        // Find last pending set
        if let lastPendingIndex = exercises[exerciseIndex].sets.lastIndex(where: { $0.status == .pending }) {
            let removedSetId = exercises[exerciseIndex].sets[lastPendingIndex].id
            exercises[exerciseIndex].sets.remove(at: lastPendingIndex)
            exercises[exerciseIndex].totalSets -= 1
            localSetEdits.removeValue(forKey: removedSetId)
        }

        workout.exercises = exercises
        self.workout = workout
    }

    // MARK: - Rest Timer

    func startRestTimer(targetSeconds: Int, exerciseId: String, setNumber: Int) {
        let exerciseName = workout?.exercises?.first(where: { $0.exerciseId == exerciseId })?.exerciseName
        _ = restTimer.start(
            workoutId: workoutId,
            targetSeconds: targetSeconds,
            exerciseId: exerciseId,
            exerciseName: exerciseName,
            setNumber: setNumber
        )
    }

    func dismissRestTimer() {
        showingTimerOverlay = false
        guard restTimer.isActive(forWorkoutId: workoutId) else { return }
        let source = restTimer.latestSnapshot.sourceOperationId
        restTimer.dismiss(forWorkoutId: workoutId)
        if let source, let offlineCoordinator,
           let attempt = offlineCoordinator.activeAttempt(forWorkoutId: workoutId)?.attempt {
            Task {
                await offlineCoordinator.dismissRest(attemptId: attempt.attemptId, sourceOperationId: source)
            }
        }
    }
}

// MARK: - Workout History References

struct WorkoutHistoryRequest: Equatable {
    let workoutID: String
    let exerciseIDs: [String]

    init(workoutID: String, exerciseIDs: [String]) {
        self.workoutID = workoutID
        self.exerciseIDs = Set(exerciseIDs).sorted()
    }
}

@MainActor
final class WorkoutHistoryReferences: ObservableObject {
    @Published private var states: [String: PreviousSessionReferenceState] = [:]
    private var workoutID: String?
    private var readTokens: [String: UUID] = [:]

    func state(for exerciseID: String, in workoutID: String) -> PreviousSessionReferenceState {
        guard self.workoutID == workoutID else { return PreviousSessionReferenceState() }
        return states[exerciseID] ?? PreviousSessionReferenceState()
    }

    func load(
        _ request: WorkoutHistoryRequest,
        fetch: ([String], String) async throws -> [PreviousExerciseSessionResult]
    ) async {
        guard !Task.isCancelled else { return }
        if workoutID != request.workoutID {
            workoutID = request.workoutID
            if !states.isEmpty { states = [:] }
        }
        // A newer batch replaces every read. An individual retry supersedes only its own row.
        let token = UUID()
        readTokens = Dictionary(uniqueKeysWithValues: request.exerciseIDs.map { ($0, token) })
        guard !request.exerciseIDs.isEmpty else { return }
        let results = (try? await fetch(request.exerciseIDs, request.workoutID)) ?? []
        guard !Task.isCancelled, workoutID == request.workoutID else { return }

        let grouped = Dictionary(grouping: results, by: \.exerciseId)
        var next = states
        for exerciseID in request.exerciseIDs where readTokens[exerciseID] == token {
            var reference = next[exerciseID] ?? PreviousSessionReferenceState()
            if let entries = grouped[exerciseID], entries.count == 1, let result = entries.first {
                reference.receive(result.session, for: exerciseID, excluding: request.workoutID)
            } else {
                // Omitted results (including a partial failure on an older API) do not mean no history.
                reference.markUnavailable()
            }
            next[exerciseID] = reference
        }
        if next != states { states = next }
    }

    func retry(
        exerciseID: String,
        workoutID: String,
        fetch: (String, String) async throws -> PreviousExerciseSession?
    ) async {
        guard !Task.isCancelled, self.workoutID == workoutID, readTokens[exerciseID] != nil else { return }
        let token = UUID()
        readTokens[exerciseID] = token
        let saved = states[exerciseID]
        var reference = saved ?? PreviousSessionReferenceState()
        reference.beginLoading()
        states[exerciseID] = reference
        do {
            let session = try await fetch(exerciseID, workoutID)
            reference.receive(session, for: exerciseID, excluding: workoutID)
        } catch {
            reference.markUnavailable()
        }
        guard readTokens[exerciseID] == token else { return }
        states[exerciseID] = Task.isCancelled ? saved : reference
    }
}
