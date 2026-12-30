import SwiftUI
import WatchKit

struct WatchOfflineActiveWorkoutView: View {
    @EnvironmentObject var workoutManager: WorkoutManager
    @State private var showSchedule = false
    @State private var showCompletionConfirmation = false
    @State private var correctionTarget: WatchOfflineCorrectionTarget?
    @State private var showHandoffConfirmation = false
    @State private var showRecoveryConfirmation = false

    private var state: WatchOfflineWorkoutState {
        workoutManager.offlineState
    }

    var body: some View {
        ScrollView {
            if let snapshot = state.activeSnapshot {
                VStack(alignment: .leading, spacing: 8) {
                    activeHeader(snapshot)
                    syncLine
                    healthStatusLine
                    ownershipSection(snapshot)
                    handoffControl
                    if let exercise = WatchOfflineActiveSessionPolicy.currentExercise(
                        in: snapshot.projection
                    ) {
                        exerciseHeader(exercise, snapshot: snapshot)
                        WatchEquipmentCueView(cue: state.activeEquipmentCues[exercise.exerciseId])
                        WatchOfflineExerciseSetsSection(
                            snapshot: snapshot,
                            exercise: exercise,
                            correctionTarget: $correctionTarget
                        )
                    }
                    completionSection
                    if let error = state.errorMessage {
                        Text(error)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 8)
            } else {
                ProgressView("Loading workout")
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let projection = state.activeProjection, projection.restState != nil {
                restSection(projection)
                    .background(.background)
            }
        }
        .sheet(isPresented: $showSchedule) {
            WatchOfflineScheduleView()
        }
        .sheet(item: $correctionTarget) { target in
            WatchOfflineCorrectionSheet(target: target)
                .environmentObject(workoutManager)
        }
        .confirmationDialog(
            "\(state.activeProjection?.pendingSetCount ?? 0) sets remaining",
            isPresented: $showCompletionConfirmation
        ) {
            Button("Finish anyway") {
                complete(confirmRemaining: true)
            }
            Button("Keep going", role: .cancel) {}
        } message: {
            Text("Unfinished sets stay saved as not performed.")
        }
        .confirmationDialog(
            "Hand off to iPhone?",
            isPresented: $showHandoffConfirmation
        ) {
            Button("Hand Off") {
                handOff()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("iPhone takes over this workout. Watch becomes read-only.")
        }
        .confirmationDialog(
            "Record independent branch?",
            isPresented: $showRecoveryConfirmation
        ) {
            Button("Record on this Watch") {
                createRecoveryBranch()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("iPhone may still have unsaved work. Both branches are preserved for review.")
        }
        .onAppear {
            workoutManager.refreshOfflineWorkout()
        }
    }

    private func activeHeader(_ snapshot: OfflineWorkoutAttemptSnapshot) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(headerTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let elapsed = WatchOfflineFormatting.elapsed(
                        from: snapshot.attempt.startedAt,
                        to: context.date
                    )
                    VStack(alignment: .leading, spacing: 0) {
                        Text("ELAPSED")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(elapsed)
                            .font(.system(.title3, design: .rounded))
                            .monospacedDigit()
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Workout elapsed time")
                    .accessibilityValue(elapsed)
                }
            }
            Spacer(minLength: 0)
            Button {
                showSchedule = true
            } label: {
                Image(systemName: "list.bullet")
                    .frame(minWidth: 32, minHeight: 32)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Schedule")
        }
    }

    private var headerTitle: String {
        guard let package = state.activePackage else { return "Active Workout" }
        return WatchOfflineFormatting.exerciseSummary(package)
    }

    @ViewBuilder
    private var syncLine: some View {
        if let display = state.activeSyncDisplay {
            HStack(alignment: .top, spacing: 4) {
                Image(systemName: display.isWorkoutConfirmed ? "checkmark.circle.fill" : "clock")
                    .font(.caption2)
                Text("\(display.headline) · \(display.detail)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(display.accessibilityText)
        }
        if !state.pendingForwardedOperations.isEmpty {
            Text("\(state.pendingForwardedOperations.count) pending iPhone")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var healthStatusLine: some View {
        if let display = state.activeHealthDisplay,
           let effect = state.activeHealthEffect,
           effect.stage == .denied || effect.stage == .unavailable || effect.stage == .failed {
            VStack(alignment: .leading, spacing: 3) {
                Text(display.headline)
                    .font(.caption)
                Text(display.detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if display.canRetry, let attemptId = state.activeAttemptId {
                    Button("Retry Health") {
                        Task {
                            await workoutManager.offlineWorkout?.retryHealthEffect(
                                attemptId: attemptId
                            )
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    @ViewBuilder
    private func ownershipSection(_ snapshot: OfflineWorkoutAttemptSnapshot) -> some View {
        if let ownership = state.activeOwnership, shouldShowOwnershipBanner(ownership) {
            VStack(alignment: .leading, spacing: 4) {
                Text(ownership.headline)
                    .font(.caption)
                Text(ownership.detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if let warning = ownership.warning {
                    Text(warning)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ownershipActions(ownership)
                if ownership.ownership == .conflict, !state.conflicts.isEmpty {
                    NavigationLink {
                        WatchOfflineConflictReviewView()
                    } label: {
                        Label("Review conflict", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            .accessibilityElement(children: .contain)
        }
    }

    private func shouldShowOwnershipBanner(_ ownership: WatchOfflineOwnershipDisplay) -> Bool {
        if ownership.ownership == .localWriter, ownership.warning == nil {
            return false
        }
        return true
    }

    @ViewBuilder
    private func ownershipActions(_ ownership: WatchOfflineOwnershipDisplay) -> some View {
        if case .remoteWriter = ownership.ownership,
           state.activeSnapshot?.custody.state == .active {
            if state.isPhoneReachable {
                Text("Changes stay pending until iPhone accepts.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Button("Record on this Watch") {
                    showRecoveryConfirmation = true
                }
                .buttonStyle(.bordered)
            }
        }
        if case .handoffInProgress = ownership.ownership {
            if state.isPhoneReachable, let attemptId = state.activeAttemptId {
                Button("Retry handoff") {
                    Task {
                        _ = await workoutManager.offlineWorkout?.retryPendingHandoff(
                            attemptId: attemptId
                        )
                    }
                }
                .buttonStyle(.bordered)
            } else {
                Text("Bring iPhone nearby to finish handoff")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var handoffControl: some View {
        if let ownership = state.activeOwnership,
           ownership.canOfferHandoff,
           state.isPhoneReachable {
            Button("Hand off to iPhone") {
                showHandoffConfirmation = true
            }
            .buttonStyle(.bordered)
            .disabled(state.isSaving)
            .accessibilityHint("iPhone takes over. Watch becomes read-only.")
        }
    }

    @ViewBuilder
    private func restSection(_ projection: OfflineWorkoutAttemptProjection) -> some View {
        if projection.pendingSetCount > 0 {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let phone = workoutManager.restTimerSnapshot
                if state.waitingForRest(phone) {
                    Text("Waiting for iPhone…")
                        .font(.caption)
                        .frame(minHeight: 32)
                        .task(id: projection.restState?.sourceOperationId) {
                            while !Task.isCancelled {
                                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                                if state.isPhoneReachable {
                                    workoutManager.requestRestTimerSnapshot()
                                }
                            }
                        }
                } else if let rest = state.restPresentation(at: context.date, phone: phone),
                   let attemptId = state.activeAttemptId {
                    WatchOfflineRestCard(rest: rest) {
                        Task {
                            await workoutManager.offlineWorkout?.dismissRest(
                                attemptId: attemptId, sourceOperationId: rest.sourceOperationId
                            )
                        }
                    }
                    .id(rest.sourceOperationId)
                }
            }
        }
    }

    private func exerciseHeader(
        _ exercise: OfflineWorkoutProjectedExercise,
        snapshot: OfflineWorkoutAttemptSnapshot
    ) -> some View {
        let order = snapshot.projection.exerciseOrder
        let index = order.firstIndex(of: exercise.exerciseId) ?? 0
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button {
                    selectExercise(at: index - 1, order: order)
                } label: {
                    Image(systemName: "chevron.left")
                        .frame(minWidth: 32, minHeight: 32)
                }
                .buttonStyle(.plain)
                .disabled(index <= 0)
                .accessibilityLabel("Previous exercise")
                Spacer(minLength: 0)
                Text("Exercise \(index + 1) of \(order.count)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button {
                    selectExercise(at: index + 1, order: order)
                } label: {
                    Image(systemName: "chevron.right")
                        .frame(minWidth: 32, minHeight: 32)
                }
                .buttonStyle(.plain)
                .disabled(index >= order.count - 1)
                .accessibilityLabel("Next exercise")
            }
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(exercise.name)
                        .font(.headline)
                        .lineLimit(2)
                    Text("\(exercise.completedSetCount)/\(exercise.activeSets.count) sets")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if state.activeCanEdit {
                    exerciseMenu(exercise, snapshot: snapshot)
                }
            }
            if let warmups = WatchOfflineFormatting.warmupSummary(exercise.warmupSets) {
                Text("Warmup \(warmups)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private func exerciseMenu(
        _ exercise: OfflineWorkoutProjectedExercise,
        snapshot: OfflineWorkoutAttemptSnapshot
    ) -> some View {
        let attemptId = snapshot.attempt.attemptId
        return WatchWorkoutActions("Exercise actions") {
            Button("Add set (this session)") {
                Task {
                    _ = await workoutManager.offlineWorkout?.addSet(
                        attemptId: attemptId,
                        exerciseId: exercise.exerciseId
                    )
                }
            }
            Button("Move exercise up") {
                Task {
                    _ = await workoutManager.offlineWorkout?.moveExercise(
                        attemptId: attemptId,
                        exerciseId: exercise.exerciseId,
                        direction: .up
                    )
                }
            }
            Button("Move exercise down") {
                Task {
                    _ = await workoutManager.offlineWorkout?.moveExercise(
                        attemptId: attemptId,
                        exerciseId: exercise.exerciseId,
                        direction: .down
                    )
                }
            }
            if let pending = exercise.activeSets.last(where: { $0.status == .pending }) {
                Button("Remove pending set") {
                    Task {
                        _ = await workoutManager.offlineWorkout?.removeSet(
                            attemptId: attemptId,
                            exerciseId: exercise.exerciseId,
                            setId: pending.id
                        )
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(minWidth: 32, minHeight: 32)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Exercise actions")
    }

    @ViewBuilder
    private var completionSection: some View {
        if state.canCompleteActiveWorkout {
            Button("Complete Workout") {
                if state.completionRequiresConfirmation {
                    showCompletionConfirmation = true
                } else {
                    complete(confirmRemaining: false)
                }
            }
            .buttonStyle(.borderedProminent)
            .frame(maxWidth: .infinity)
            .disabled(state.isSaving)
            .accessibilityIdentifier("watch-complete-workout")
        }
        if let saveError = state.saveError,
           saveError.contains("Workout") || saveError.contains("Confirm") {
            Text(saveError)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func selectExercise(at index: Int, order: [String]) {
        guard order.indices.contains(index),
              let attemptId = state.activeAttemptId else { return }
        let exerciseId = order[index]
        Task {
            await workoutManager.offlineWorkout?.selectExercise(
                attemptId: attemptId,
                exerciseId: exerciseId
            )
        }
    }

    private func complete(confirmRemaining: Bool) {
        guard let attemptId = state.activeAttemptId else { return }
        Task {
            let completed = await workoutManager.offlineWorkout?.completeAttempt(
                attemptId: attemptId,
                confirmRemainingSets: confirmRemaining
            ) ?? false
            if completed {
                WKInterfaceDevice.current().play(.success)
            }
        }
    }

    private func handOff() {
        guard let attemptId = state.activeAttemptId else { return }
        Task {
            _ = await workoutManager.offlineWorkout?.offerHandoffToPhone(attemptId: attemptId)
        }
    }

    private func createRecoveryBranch() {
        guard let workoutId = state.activeSnapshot?.attempt.workoutId else { return }
        Task {
            _ = await workoutManager.offlineWorkout?.createRecoveryBranch(workoutId: workoutId)
        }
    }
}
