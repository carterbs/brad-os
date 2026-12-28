import SwiftUI
import UIKit
import BradOSCore

/// Full workout tracking view with API integration
struct WorkoutView: View {
    let workoutId: String
    @EnvironmentObject var appState: AppState
    @Environment(\.apiClient) var apiClient
    @Environment(\.dismiss) var dismiss
    @EnvironmentObject var watchWorkoutController: WatchWorkoutService
    @EnvironmentObject var stateManager: WorkoutStateManager
    @EnvironmentObject var restTimer: RestTimerService
    @EnvironmentObject var liftingLiveActivityCoordinator: LiftingLiveActivityCoordinator

    // Workout state
    @State var workout: Workout?
    @State var isLoading = true
    @State var error: Error?

    // Action states
    @State var isStarting = false
    @State var isCompleting = false
    @State var isSkipping = false
    var isWorkoutMutationInProgress: Bool {
        isCompleting || isSkipping || watchWorkoutController.isWritingSets(for: workoutId)
    }

    // Alerts
    @State var showingCompleteAlert = false
    @State var showingSkipAlert = false
    @State var showingStretchPrompt = false

    // Local edit state (set ID -> edited values)
    @State var localSetEdits: [String: SetEditState] = [:]
    @State var selectedCompletedSet: WorkoutSet?

    // Most recent completed set by exercise ID, loaded independently of logging
    @State private var lastSetByExerciseID: [String: HistorySet] = [:]
    @State private var previousSessionStateByExerciseID: [String: PreviousSessionReferenceState] = [:]

    // Full-screen timer overlay
    @State var showingTimerOverlay = false

    // Barcode wallet
    @State var showingBarcodeSheet = false
    @State var walletBarcodes: [Barcode] = []
    @State var showingExerciseOrderEditor = false

    // Managers for persistence and timer
    var body: some View {
        ZStack {
            ScrollViewReader { scrollProxy in
                ScrollView {
                    if isLoading {
                        loadingContent
                    } else if let error = error {
                        errorContent(error)
                    } else if let workout = workout {
                        workoutContent(workout)
                            .id(workout.id)
                            // Watch startup can suspend while the loading view is still visible.
                            .onChange(of: workout.exercises?.map(\.exerciseId), initial: true) { _, _ in
                                restoreExercisePosition(using: scrollProxy)
                            }
                    } else {
                        emptyContent
                    }
                }
                .sheet(isPresented: $showingExerciseOrderEditor) {
                    if let workout, let exercises = workout.exercises {
                        WorkoutExerciseOrderEditor(exercises: exercises) { exerciseIds in
                            guard stateManager.updateExerciseOrder(
                                exerciseIds,
                                forWorkoutId: workoutId
                            ) else {
                                return false
                            }
                            self.workout = workout.applyingExerciseOrder(exerciseIds)
                            Task { await refreshVerifiedWorkoutState() }
                            return true
                        }
                        .presentationDetents([.large])
                        .presentationDragIndicator(.visible)
                    }
                }
            }

            // Floating action buttons at bottom
            if let workout = workout {
                VStack {
                    Spacer()
                    floatingActionButtons(workout)
                }
            }

            // Rest Timer Bar (compact, above floating buttons)
            if restTimer.isActive(forWorkoutId: workoutId) && !showingTimerOverlay {
                VStack {
                    Spacer()
                    RestTimerBar(
                        elapsedSeconds: restTimer.elapsedSeconds,
                        targetSeconds: restTimer.targetSeconds,
                        isComplete: restTimer.isComplete,
                        onTap: { showingTimerOverlay = true },
                        onDismiss: { dismissRestTimer() }
                    )
                    .padding(.bottom, workout?.status == .inProgress || workout?.status == .pending ? 80 : 0)
                }
            }

            // Rest Timer Overlay (full screen)
            if showingTimerOverlay && restTimer.isActive(forWorkoutId: workoutId) {
                RestTimerOverlay(
                    elapsedSeconds: restTimer.elapsedSeconds,
                    targetSeconds: restTimer.targetSeconds,
                    isComplete: restTimer.isComplete,
                    onDismiss: { dismissRestTimer() }
                )
            }
        }
        .onChange(of: watchWorkoutController.completedWorkout) { _, completedWorkout in
            guard let completedWorkout else { return }
            showCompletedWorkout(completedWorkout)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            restTimer.handleForeground()
            guard workout?.status == .inProgress else { return }
            Task { await refreshVerifiedWorkoutState() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .watchSetLogRequested)) { notification in
            guard let requestedWorkoutId = notification.userInfo?["workoutId"] as? String,
                  requestedWorkoutId == workoutId,
                  let currentWorkout = workout,
                  currentWorkout.id == workoutId,
                  currentWorkout.status == .inProgress,
                  let setId = notification.userInfo?["setId"] as? String,
                  let exerciseId = notification.userInfo?["exerciseId"] as? String,
                  let exercises = currentWorkout.exercises,
                  let exercise = exercises.first(where: { $0.exerciseId == exerciseId }),
                  let set = exercise.sets.first(where: { $0.id == setId }),
                  set.workoutId == requestedWorkoutId,
                  set.exerciseId == exerciseId,
                  set.status == .pending else { return }
            Task { await logSet(set, exercise: exercise) }
        }
        .onChange(of: watchWorkoutController.isWatchPairedButUnreachable) { wasUnreachable, isUnreachable in
            guard wasUnreachable, !isUnreachable,
                  workout?.id == workoutId,
                  workout?.status == .inProgress else { return }
            Task { await refreshVerifiedWorkoutState() }
        }
        .background(AuroraBackground().ignoresSafeArea())
        .navigationTitle(workout?.planDayName ?? "Workout")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            if workout?.status == .inProgress {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showingExerciseOrderEditor = true
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                            .foregroundColor(Theme.textPrimary)
                    }
                    .accessibilityLabel("Reorder Exercises")
                    .accessibilityIdentifier("workout-reorder-exercises")
                }
            }
            if !walletBarcodes.isEmpty {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(
                        action: { showingBarcodeSheet = true },
                        label: {
                            Image(systemName: "barcode")
                                .foregroundColor(Theme.textPrimary)
                        }
                    )
                }
            }
        }
        .sheet(isPresented: $showingBarcodeSheet) {
            BarcodeDisplaySheet(barcodes: walletBarcodes)
        }
        .sheet(item: $selectedCompletedSet) { set in
            CompletedSetCorrectionSheet(set: set) { reps, weight in
                try await correctCompletedSet(set, actualReps: reps, actualWeight: weight)
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .task {
            // Load barcodes silently for quick access
            do {
                walletBarcodes = try await apiClient.getBarcodes()
            } catch {
                // Non-critical — barcode access is secondary to the workout
            }
        }
        .task {
            restTimer.reconcile(forWorkoutId: workoutId)
            await loadWorkout()
        }
        .task(id: workout?.id) {
            guard let exercises = workout?.exercises else {
                lastSetByExerciseID = [:]
                previousSessionStateByExerciseID = [:]
                return
            }

            lastSetByExerciseID = [:]
            previousSessionStateByExerciseID = [:]
            await loadLastSetReferences(for: exercises)
            await loadPreviousSessionReferences(for: exercises, currentWorkoutID: workoutId)
        }
        .refreshable {
            await loadWorkout()
            if let exercises = workout?.exercises {
                await loadPreviousSessionReferences(for: exercises, currentWorkoutID: workoutId)
            }
        }
        .alert("Complete Workout?", isPresented: $showingCompleteAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Complete") {
                Task { await completeWorkout() }
            }
        } message: {
            let pendingSets = workout?.exercises?.reduce(0) { total, exercise in
                total + exercise.sets.filter { $0.status == .pending }.count
            } ?? 0
            if pendingSets > 0 {
                Text("You have \(pendingSets) sets remaining. Complete anyway?")
            } else {
                Text("Great work! Mark this workout as complete?")
            }
        }
        .alert("Skip Workout?", isPresented: $showingSkipAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Skip", role: .destructive) {
                Task { await skipWorkout() }
            }
        } message: {
            Text("This workout will be marked as skipped.")
        }
        .alert("Time to Stretch?", isPresented: $showingStretchPrompt) {
            Button("Not Now", role: .cancel) {}
            Button("Start Stretch") {
                appState.openStretch()
            }
        } message: {
            Text("Stretching after a workout helps with recovery. Start a stretch session?")
        }
    }

    // MARK: - Content Views

    var loadingContent: some View {
        VStack(spacing: Theme.Spacing.space4) {
            ProgressView()
                .scaleEffect(1.5)
            Text("Loading workout...")
                .font(.subheadline)
                .foregroundColor(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, minHeight: 300)
    }

    func errorContent(_ error: Error) -> some View {
        VStack(spacing: Theme.Spacing.space4) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: Theme.Typography.iconLG))
                .foregroundColor(Theme.destructive)

            Text("Failed to load workout")
                .font(.headline)
                .foregroundColor(Theme.textPrimary)

            Text(error.localizedDescription)
                .font(.subheadline)
                .foregroundColor(Theme.textSecondary)
                .multilineTextAlignment(.center)

            Button("Retry") {
                Task { await loadWorkout() }
            }
            .buttonStyle(PrimaryButtonStyle())
        }
        .padding(Theme.Spacing.space6)
        .frame(maxWidth: .infinity, minHeight: 300)
    }

    var emptyContent: some View {
        VStack(spacing: Theme.Spacing.space4) {
            Image(systemName: "questionmark.circle")
                .font(.system(size: Theme.Typography.iconLG))
                .foregroundColor(Theme.textSecondary)

            Text("Workout not found")
                .font(.headline)
                .foregroundColor(Theme.textPrimary)
        }
        .frame(maxWidth: .infinity, minHeight: 300)
    }

    func workoutContent(_ workout: Workout) -> some View {
        VStack(spacing: Theme.Spacing.space6) {
            // Header
            workoutHeader(workout)

            // Watch not connected hint
            if watchWorkoutController.isWatchPairedButUnreachable {
                HStack(spacing: 6) {
                    Image(systemName: "applewatch.slash")
                        .font(.caption2)
                    Text("Apple Watch not connected")
                        .font(.caption)
                }
                .foregroundColor(Theme.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Spacing.space2)
            }

            // Exercises
            if let exercises = workout.exercises {
                exercisesSection(exercises, workoutStatus: workout.status)
            }
        }
        .padding(Theme.Spacing.space4)
        .padding(.bottom, bottomPadding(for: workout))
    }

    /// Calculate bottom padding based on floating UI elements
    func bottomPadding(for workout: Workout) -> CGFloat {
        var padding: CGFloat = 0

        // Add space for floating action buttons (button height + padding + safe area)
        if workout.status == .pending || workout.status == .inProgress {
            padding += 120
        }

        // Add space for rest timer bar
        if restTimer.isActive(forWorkoutId: workoutId) {
            padding += 80
        }

        return padding
    }

    // MARK: - Header

    @ViewBuilder
    func workoutHeader(_ workout: Workout) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(workout.planDayName ?? "Workout")
                        .font(.title2)
                        .fontWeight(.bold)
                        .foregroundColor(Theme.textPrimary)

                    // Show today's date if workout is in progress, otherwise scheduled date
                    Text(formattedDate(workout.status == .inProgress ? Date() : workout.scheduledDate))
                        .font(.subheadline)
                        .foregroundColor(Theme.textSecondary)
                }

                if watchWorkoutController.isWorkoutActive && watchWorkoutController.currentHeartRate > 0 {
                    HStack(spacing: 4) {
                        Image(systemName: "heart.fill")
                            .font(.caption)
                            .foregroundColor(.red)
                        Text("\(Int(watchWorkoutController.currentHeartRate))")
                            .font(.subheadline)
                            .fontWeight(.semibold)
                            .foregroundColor(Theme.textPrimary)
                            .monospacedDigit()
                            .contentTransition(.numericText())
                    }
                }

                Spacer()

                StatusBadge(status: workout.status)
            }

            if workout.weekNumber == (workout.durationWeeks ?? 7) {
                GenericBadge(text: "Deload Week", color: Theme.warning)
            } else {
                GenericBadge(text: "Week \(workout.weekNumber)", color: Theme.interactivePrimary)
            }
        }
        .daymarkSection(padding: Theme.Spacing.space4)
    }

    func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .full
        return formatter.string(from: date)
    }

    private func restoreExercisePosition(using scrollProxy: ScrollViewProxy) {
        guard let state = stateManager.currentState,
              state.workoutId == workoutId,
              let exerciseId = state.currentExerciseId,
              workout?.exercises?.contains(where: { $0.exerciseId == exerciseId }) == true else {
            return
        }
        scrollProxy.scrollTo(exerciseId, anchor: .top)
    }

    // MARK: - Floating Action Buttons

    @ViewBuilder
    func floatingActionButtons(_ workout: Workout) -> some View {
        switch workout.status {
        case .pending:
            pendingActionButtons

        case .inProgress:
            inProgressActionButtons

        case .completed, .skipped:
            EmptyView()
        }
    }

    // MARK: - Exercises Section

    @ViewBuilder
    func exercisesSection(_ exercises: [WorkoutExercise], workoutStatus: WorkoutStatus) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Exercises")

            ForEach(exercises) { exercise in
                ExerciseCard(
                    exercise: exercise,
                    lastSet: lastSetByExerciseID[exercise.exerciseId],
                    currentWorkoutID: workoutId,
                    previousSessionState: previousSessionStateByExerciseID[exercise.exerciseId] ?? PreviousSessionReferenceState(),
                    isEditable: workoutStatus == .inProgress,
                    isCompletedWorkout: workoutStatus == .completed,
                    localEdits: localSetEditsForExercise(exercise.exerciseId),
                    onSetEdited: { setId, weight, reps, editedField in
                        updateLocalEdit(setId: setId, weight: weight, reps: reps)
                        cascadeValue(setId: setId, weight: weight, reps: reps, editedField: editedField, in: exercise)
                    },
                    onLogSet: { set in
                        Task { await logSet(set, exercise: exercise) }
                    },
                    onUnlogSet: { set in
                        Task { await unlogSet(set) }
                    },
                    onCorrectSet: { set in
                        selectedCompletedSet = set
                    },
                    onSkipSet: { set in
                        Task { await skipSet(set) }
                    },
                    onAddSet: {
                        Task { await addSet(exerciseId: exercise.exerciseId) }
                    },
                    onRemoveSet: {
                        Task { await removeSet(exerciseId: exercise.exerciseId) }
                    },
                    onRetryPreviousSession: {
                        Task {
                            await loadPreviousSessionReference(
                                for: exercise.exerciseId,
                                excludingWorkoutID: workoutId
                            )
                        }
                    }
                )
                .id(exercise.exerciseId)
            }
        }
    }

    private func loadPreviousSessionReferences(
        for exercises: [WorkoutExercise],
        currentWorkoutID: String
    ) async {
        for exerciseID in Set(exercises.map(\.exerciseId)) {
            guard !Task.isCancelled else { return }
            await loadPreviousSessionReference(
                for: exerciseID,
                excludingWorkoutID: currentWorkoutID
            )
        }
    }

    private func loadPreviousSessionReference(
        for exerciseID: String,
        excludingWorkoutID: String
    ) async {
        var state = previousSessionStateByExerciseID[exerciseID] ?? PreviousSessionReferenceState()
        state.beginLoading()
        previousSessionStateByExerciseID[exerciseID] = state

        do {
            let session = try await apiClient.getPreviousExerciseSession(
                id: exerciseID,
                excludingWorkoutId: excludingWorkoutID
            )
            guard !Task.isCancelled else { return }
            state.receive(session, for: exerciseID, excluding: excludingWorkoutID)
        } catch {
            guard !Task.isCancelled else { return }
            state.markUnavailable()
        }

        previousSessionStateByExerciseID[exerciseID] = state
    }

    private func loadLastSetReferences(for exercises: [WorkoutExercise]) async {
        for exerciseID in Set(exercises.map(\.exerciseId)) {
            do {
                let history = try await apiClient.getExerciseHistory(id: exerciseID)
                guard !Task.isCancelled else { return }
                if let lastSet = history.mostRecentSet {
                    lastSetByExerciseID[exerciseID] = lastSet
                }
            } catch {
                // History is a read-only reference; keep it absent when unavailable.
            }
        }
    }
}
