import SwiftUI
import UIKit
import BradOSCore

/// Full workout tracking view with API integration
struct WorkoutView: View {
    let workoutId: String
    private let dependencies: WorkoutViewDependencies?
    @StateObject private var viewState: WorkoutViewState
    @EnvironmentObject private var environmentAppState: AppState
    @Environment(\.apiClient) private var environmentAPIClient
    @Environment(\.dismiss) var dismiss
    @EnvironmentObject private var environmentWatchWorkoutController: WatchWorkoutService
    @EnvironmentObject private var environmentStateManager: WorkoutStateManager
    @EnvironmentObject private var environmentRestTimer: RestTimerService
    @EnvironmentObject private var environmentLiveActivityCoordinator: LiftingLiveActivityCoordinator
    @EnvironmentObject private var environmentOfflineCoordinator: OfflineWorkoutService
    @Environment(\.equipmentSetupCache) var equipmentSetupCache

    var vacationPolicyAvailable: Bool { dependencies == nil || dependencies?.appState != nil }

    var appState: AppState {
        dependencies?.appState ?? environmentAppState
    }

    var apiClient: APIClientProtocol {
        dependencies?.apiClient ?? environmentAPIClient
    }

    var watchWorkoutController: WatchWorkoutService {
        dependencies?.watchWorkoutController ?? environmentWatchWorkoutController
    }

    var stateManager: WorkoutStateManager {
        dependencies?.stateManager ?? environmentStateManager
    }

    var restTimer: RestTimerService {
        dependencies?.restTimer ?? environmentRestTimer
    }

    var liveActivityPublisher: WorkoutLiveActivityPublishing {
        dependencies?.liveActivityPublisher ?? environmentLiveActivityCoordinator
    }

    var offlineCoordinator: OfflineWorkoutService? {
        if let dependencies { return dependencies.offlineCoordinator }
        return environmentOfflineCoordinator
    }

    // Workout state
    var workout: Workout? {
        get { viewState.workout }
        nonmutating set { viewState.workout = newValue }
    }

    var isLoading: Bool {
        get { viewState.isLoading }
        nonmutating set { viewState.isLoading = newValue }
    }

    var error: Error? {
        get { viewState.error }
        nonmutating set { viewState.error = newValue }
    }

    var workoutPresentationToken: WorkoutPresentationToken? {
        get { viewState.workoutPresentationToken }
        nonmutating set { viewState.workoutPresentationToken = newValue }
    }

    // Action states
    var isStarting: Bool {
        get { viewState.isStarting }
        nonmutating set { viewState.isStarting = newValue }
    }

    var isCompleting: Bool {
        get { viewState.isCompleting }
        nonmutating set { viewState.isCompleting = newValue }
    }

    var isSkipping: Bool {
        get { viewState.isSkipping }
        nonmutating set { viewState.isSkipping = newValue }
    }

    var isWorkoutMutationInProgress: Bool {
        isStarting || isCompleting || isSkipping || offlineSetActionInFlight
            || watchWorkoutController.isWritingSets(for: workoutId)
            || watchWorkoutController.isFinishingWorkout(workoutId)
    }

    // Alerts
    @State var showingCompleteAlert = false
    @State var showingSkipAlert = false
    @State var showingStretchPrompt = false
    @State var startErrorMessage: String?
    @State var offlineActionError: String?
    @State var offlineSetActionInFlight = false

    // Local edit state (set ID -> edited values)
    var localSetEdits: [String: SetEditState] {
        get { viewState.localSetEdits }
        nonmutating set { viewState.localSetEdits = newValue }
    }

    @State var selectedCompletedSet: WorkoutSet?

    // Most recent completed set by exercise ID, loaded independently of logging
    @State var lastSetByExerciseID: [String: HistorySet] = [:]
    @State var previousSessionStateByExerciseID: [String: PreviousSessionReferenceState] = [:]

    // Full-screen timer overlay
    @State var showingTimerOverlay = false

    // Barcode wallet
    @State var showingBarcodeSheet = false
    @State var walletBarcodes: [Barcode] = []
    @State var showingExerciseOrderEditor = false
    @State var equipmentSetupPresentations: [String: EquipmentSetupPresentation] = [:]
    @State var selectedEquipmentSetupExercise: EquipmentSetupEditorTarget?

    init(workoutId: String, dependencies: WorkoutViewDependencies? = nil) {
        self.workoutId = workoutId
        self.dependencies = dependencies
        _viewState = StateObject(wrappedValue: dependencies?.viewState ?? WorkoutViewState())
        _environmentAppState = EnvironmentObject()
        _environmentAPIClient = Environment(\.apiClient)
        _environmentWatchWorkoutController = EnvironmentObject()
        _environmentStateManager = EnvironmentObject()
        _environmentRestTimer = EnvironmentObject()
        _environmentLiveActivityCoordinator = EnvironmentObject()
        _environmentOfflineCoordinator = EnvironmentObject()
    }

    // Managers for persistence and timer
    private var workoutSurface: some View {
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
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if hasBottomControls {
                        bottomControls
                    }
                }
                .sheet(isPresented: $showingExerciseOrderEditor) {
                    exerciseOrderEditorSheet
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
    }

    private var connectedSurface: some View {
        workoutSurface
        .onChange(of: watchWorkoutController.completedWorkout) { _, completedWorkout in
            guard let completedWorkout else { return }
            showCompletedWorkout(completedWorkout)
        }
        .onChange(of: offlineCoordinator?.attemptsByWorkoutId) { _, _ in
            guard let offlineCoordinator,
                  let updated = offlineCoordinator.workoutForDisplay(workoutId: workoutId) else {
                return
            }
            displayOfflineWorkout(updated)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            restTimer.handleForeground()
            guard workout?.status == .inProgress else { return }
            Task { await refreshVerifiedWorkoutState() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .watchSetLogRequested)) { notification in
            handleWatchLogRequest(notification)
        }
        .onChange(of: watchWorkoutController.isWatchPairedButUnreachable) { wasUnreachable, isUnreachable in
            guard wasUnreachable, !isUnreachable,
                  workout?.id == workoutId,
                  workout?.status == .inProgress else { return }
            Task { await refreshVerifiedWorkoutState() }
        }
        .onDisappear {
            endWorkoutPresentation()
        }
    }

    private func handleWatchLogRequest(_ notification: Notification) {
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

    private var workoutNavigation: some View {
        connectedSurface
        .background(AppBackground().ignoresSafeArea())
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
        .sheet(item: equipmentSetupEditorBinding) { target in
            equipmentSetupEditorSheet(target)
        }
    }

    private var loadedSurface: some View {
        workoutNavigation
        .task {
            // Load barcodes silently for quick access
            do {
                walletBarcodes = try await apiClient.getBarcodes()
            } catch {
                // Non-critical — barcode access is secondary to the workout
            }
        }
        .task {
            if appState.vacationViewModel.snapshot == nil {
                await appState.vacationViewModel.load()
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
            applyCachedEquipmentSetups(for: exercises)
            await refreshEquipmentSetupsFromAPI(for: exercises)
            await loadLastSetReferences(for: exercises)
            await loadPreviousSessionReferences(for: exercises, currentWorkoutID: workoutId)
        }
        .refreshable {
            await loadWorkout()
            if let exercises = workout?.exercises {
                await loadPreviousSessionReferences(for: exercises, currentWorkoutID: workoutId)
                await loadEquipmentSetups(for: exercises)
            }
        }
    }

    var body: some View {
        loadedSurface
        .alert("Complete Workout?", isPresented: $showingCompleteAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Complete") {
                Task { await completeWorkout(confirmedRemainingSets: workoutHasPendingSets) }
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
        .alert(
            "Couldn’t start workout",
            isPresented: Binding(
                get: { startErrorMessage != nil },
                set: { if !$0 { startErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(startErrorMessage ?? "Try again.")
        }
        .alert("Workout not saved", isPresented: Binding(
            get: { offlineActionError != nil },
            set: { if !$0 { offlineActionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(offlineActionError ?? "")
        }
    }
}

extension WorkoutView {
    // MARK: - Content Views

    func workoutContent(_ workout: Workout) -> some View {
        VStack(spacing: Theme.Spacing.space6) {
            // Header
            workoutHeader(workout)

            if isVacationPaused {
                vacationPauseNotice
            }

            // Watch not connected hint
            if watchWorkoutController.isWatchPairedButUnreachable {
                HStack(spacing: 6) {
                    Image(systemName: "applewatch.slash")
                        .font(.system(.caption2))
                    Text("Apple Watch not connected")
                        .font(Theme.Font.caption)
                }
                .foregroundColor(Theme.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Spacing.space2)
            }

            offlineStatusSection

            // Exercises
            if let exercises = workout.exercises {
                exercisesSection(exercises, workoutStatus: workout.status)
                    .disabled(isOfflineReadOnly)
            }
        }
        .padding(Theme.Spacing.space4)
    }

    // MARK: - Header

    @ViewBuilder
    func workoutHeader(_ workout: Workout) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(workout.planDayName ?? "Workout")
                        .font(Theme.Font.title2)
                        .foregroundColor(Theme.textPrimary)

                    // Show today's date if workout is in progress, otherwise scheduled date
                    Text(formattedDate(workout.status == .inProgress ? Date() : workout.scheduledDate))
                        .font(Theme.Font.subheadline)
                        .foregroundColor(Theme.textSecondary)
                }

                if watchWorkoutController.isWorkoutActive && watchWorkoutController.currentHeartRate > 0 {
                    HStack(spacing: 4) {
                        Image(systemName: "heart.fill")
                            .font(.system(.caption))
                            .foregroundColor(Theme.destructive)
                        Text("\(Int(watchWorkoutController.currentHeartRate))")
                            .font(Theme.Font.headline)
                            .foregroundColor(Theme.textPrimary)
                            .monospacedDigit()
                            .contentTransition(.numericText())
                    }
                }

                Spacer()

                StatusBadge(status: workout.status)
            }

            if workout.weekNumber == (workout.durationWeeks ?? 7) {
                GenericBadge(text: "Deload Week", color: Theme.warning, fill: Theme.warningFill)
            } else {
                GenericBadge(
                    text: "Week \(workout.weekNumber)",
                    color: Theme.interactivePrimary,
                    fill: Theme.infoFill
                )
            }
        }
        .stereoSection(padding: Theme.Spacing.space4)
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

    private var shouldShowRestTimerBar: Bool {
        restTimer.isActive(forWorkoutId: workoutId) && !showingTimerOverlay
    }

    private var shouldShowActionButtons: Bool {
        guard let workout else { return false }
        return workout.status == .pending || workout.status == .inProgress
    }

    private var hasBottomControls: Bool {
        shouldShowRestTimerBar || shouldShowActionButtons
    }

    @ViewBuilder
    var bottomControls: some View {
        VStack(spacing: Theme.Spacing.space4) {
            if shouldShowRestTimerBar {
                RestTimerBar(
                    elapsedSeconds: restTimer.elapsedSeconds,
                    targetSeconds: restTimer.targetSeconds,
                    isComplete: restTimer.isComplete,
                    onTap: { showingTimerOverlay = true },
                    onDismiss: { dismissRestTimer() }
                )
            }

            if let workout, shouldShowActionButtons {
                floatingActionButtons(workout)
                    .disabled(isOfflineReadOnly)
            }
        }
        .padding(.vertical, Theme.Spacing.space4)
        .frame(maxWidth: .infinity)
        .background(Theme.Background.base.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Theme.divider)
                .frame(height: 1)
        }
    }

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
                    equipmentSetup: equipmentSetupPresentation(for: exercise.exerciseId, status: workoutStatus),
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
                    },
                    onEquipmentSetupTapped: {
                        guard let presentation = equipmentSetupPresentations[exercise.exerciseId] else {
                            return
                        }
                        selectedEquipmentSetupExercise = EquipmentSetupEditorTarget(
                            exerciseId: exercise.exerciseId,
                            exerciseName: exercise.exerciseName,
                            setup: presentation.setup
                        )
                    }
                )
                .id(exercise.exerciseId)
            }
        }
    }
}
