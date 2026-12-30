import SwiftUI

struct WatchOfflineRootView: View {
    @EnvironmentObject var workoutManager: WorkoutManager

    var body: some View {
        if workoutManager.offlineState.activeAttemptId != nil {
            NavigationStack {
                WatchOfflineActiveWorkoutView()
            }
        } else {
            WatchOfflineScheduleView()
        }
    }
}

struct WatchOfflineScheduleView: View {
    @EnvironmentObject var workoutManager: WorkoutManager

    private var state: WatchOfflineWorkoutState {
        workoutManager.offlineState
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    scheduleHeader
                    if let notice = state.scopeQuarantinedNotice {
                        Text(notice)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if let error = state.errorMessage {
                        Text(error)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let banner = completionBanner {
                        NavigationLink {
                            WatchOfflineSummaryView(attemptId: banner.attemptId)
                        } label: {
                            WatchOfflineCompletionBanner(display: banner.display)
                        }
                        .buttonStyle(.plain)
                    }
                    if state.schedule.isEmpty {
                        WatchOfflineEmptyStateView(isPhoneReachable: state.isPhoneReachable)
                    } else {
                        ForEach(state.schedule) { entry in
                            NavigationLink {
                                WatchOfflinePackageDetailView(entry: entry)
                            } label: {
                                WatchOfflineScheduleRow(entry: entry)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    syncLink
                }
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
            .navigationTitle("Lift")
        }
    }

    private var scheduleHeader: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Offline lifts")
                    .font(.headline)
                Spacer()
                Text(state.isPhoneReachable ? "iPhone nearby" : "No phone")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let lastSynced = state.lastSyncedAt {
                Text("Last synced \(WatchOfflineFormatting.dateTime(lastSynced))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text("Not synced yet")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var completionBanner: (attemptId: String, display: WatchOfflineSyncDisplay)? {
        guard let attemptId = state.lastCompletedAttemptId,
              let display = state.lastCompletedSyncDisplay else { return nil }
        return (attemptId, display)
    }

    private var syncLink: some View {
        NavigationLink {
            WatchOfflineSyncDetailView()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.2.circlepath")
                Text("Sync details")
                Spacer(minLength: 0)
                if pendingWorkoutCount > 0 {
                    Text("\(pendingWorkoutCount)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Sync details")
        .accessibilityValue(pendingWorkoutCount > 0 ? "\(pendingWorkoutCount) waiting" : "Up to date")
    }

    private var pendingWorkoutCount: Int {
        state.attempts.filter { !$0.isFullySynced && $0.attempt.status != .superseded }.count
    }
}

private struct WatchOfflineCompletionBanner: View {
    let display: WatchOfflineSyncDisplay

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: display.isWorkoutConfirmed ? "checkmark.circle.fill" : "clock")
                Text(display.headline)
                    .font(.headline)
            }
            Text(display.detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(display.accessibilityText)
    }
}

private struct WatchOfflineScheduleRow: View {
    let entry: WatchOfflineScheduleEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(entry.scheduledDateLabel)
                .font(.headline)
            Text(WatchOfflineFormatting.exerciseSummary(entry.cached.package))
                .font(.caption)
                .lineLimit(1)
            Text(availabilityText)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Text(actionText)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if let syncDetail = syncDetailText {
                Text(syncDetail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(entry.scheduledDateLabel). \(WatchOfflineFormatting.exerciseSummary(entry.cached.package)). \(availabilityText). \(actionText).")
    }

    private var availabilityText: String {
        switch entry.availability {
        case .available:
            return "Available offline"
        case .stale:
            let synced = WatchOfflineFormatting.dateTime(entry.cached.verifiedAt)
            return "Saved plan · Last synced \(synced)"
        case .unavailable:
            return "Plan unavailable"
        }
    }

    private var actionText: String {
        switch entry.action {
        case .start:
            return "Ready to start"
        case .confirmStaleStart:
            return "Use saved plan?"
        case .resume:
            return "Resume"
        case .viewPendingResult:
            return entry.syncDisplay?.headline ?? "View saved result"
        case .viewSynced:
            return "Synced"
        case .blocked(let reason):
            return reason
        }
    }

    private var syncDetailText: String? {
        guard let display = entry.syncDisplay else { return nil }
        switch entry.action {
        case .viewPendingResult, .resume:
            return display.detail
        case .start, .confirmStaleStart, .viewSynced, .blocked:
            return nil
        }
    }
}

private struct WatchOfflineEmptyStateView: View {
    let isPhoneReachable: Bool

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "arrow.down.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
            Text(WatchOfflineScheduleEmptyState.title)
                .font(.headline)
                .multilineTextAlignment(.center)
            Text(WatchOfflineScheduleEmptyState.detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text(isPhoneReachable ? "Waiting for saved plans from iPhone." : "Start a workout from your iPhone when connected.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }
}

struct WatchOfflineSyncDetailView: View {
    @EnvironmentObject var workoutManager: WorkoutManager

    private var state: WatchOfflineWorkoutState {
        workoutManager.offlineState
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                syncHeader
                if !state.conflicts.isEmpty {
                    NavigationLink {
                        WatchOfflineConflictReviewView()
                    } label: {
                        Label("Review conflicts", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                    }
                }
                pendingAttempts
                if let error = state.errorMessage {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Button("Retry sync") {
                    Task {
                        await workoutManager.offlineWorkout?.retrySync()
                    }
                }
                .buttonStyle(.bordered)
                .disabled(state.attempts.isEmpty)
                Text("Saved on Watch is not server confirmation. Sync completes only after server receipts.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal)
        }
        .navigationTitle("Sync")
    }

    private var syncHeader: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(state.isPhoneReachable ? "iPhone nearby" : "No phone")
                .font(.caption)
            if let lastSynced = state.lastSyncedAt {
                Text("Last synced \(WatchOfflineFormatting.dateTime(lastSynced))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text("No completed sync yet")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var pendingAttempts: some View {
        let pending = state.attempts.filter { !$0.isFullySynced }
        if pending.isEmpty {
            Text("All recorded workouts are confirmed.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            ForEach(pending, id: \.attempt.attemptId) { snapshot in
                NavigationLink {
                    WatchOfflineSummaryView(attemptId: snapshot.attempt.attemptId)
                } label: {
                    WatchOfflinePendingAttemptRow(
                        snapshot: snapshot,
                        display: WatchOfflineSyncDisplayBuilder.make(
                            snapshot: snapshot,
                            healthEffect: state.healthEffects[snapshot.attempt.attemptId]
                        )
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct WatchOfflinePendingAttemptRow: View {
    let snapshot: OfflineWorkoutAttemptSnapshot
    let display: WatchOfflineSyncDisplay?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(display?.headline ?? "Saved on Watch")
                .font(.caption)
            Text(display?.detail ?? "Sync pending")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if let display, display.pendingOperationCount > 0 {
                Text("\(display.pendingOperationCount) pending")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(snapshot.attempt.workoutId)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }
}

struct WatchOfflineSummaryView: View {
    @EnvironmentObject var workoutManager: WorkoutManager
    let attemptId: String

    private var state: WatchOfflineWorkoutState {
        workoutManager.offlineState
    }

    private var snapshot: OfflineWorkoutAttemptSnapshot? {
        state.attempts.first { $0.attempt.attemptId == attemptId }
    }

    var body: some View {
        ScrollView {
            if let snapshot {
                summaryContent(snapshot)
            } else {
                Text("Workout not found")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Summary")
    }

    @ViewBuilder
    private func summaryContent(_ snapshot: OfflineWorkoutAttemptSnapshot) -> some View {
        let display = WatchOfflineSyncDisplayBuilder.make(
            snapshot: snapshot,
            healthEffect: state.healthEffects[snapshot.attempt.attemptId]
        )
        VStack(alignment: .leading, spacing: 10) {
            summaryHeader(snapshot, display: display)
            exerciseRows(snapshot)
            healthRow(attemptId: snapshot.attempt.attemptId)
            actions(snapshot, display: display)
        }
        .padding(.horizontal)
    }

    private func summaryHeader(
        _ snapshot: OfflineWorkoutAttemptSnapshot,
        display: WatchOfflineSyncDisplay?
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(display?.headline ?? "Saved on Watch")
                .font(.headline)
            Text(display?.detail ?? "Sync pending")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if let summary = snapshot.localSummary {
                Text("\(summary.completedSetCount) done · \(summary.skippedSetCount) skipped · \(summary.remainingSetCount) left")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("Duration \(WatchOfflineFormatting.duration(summary.durationSeconds))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func exerciseRows(_ snapshot: OfflineWorkoutAttemptSnapshot) -> some View {
        ForEach(snapshot.projection.exerciseOrder, id: \.self) { exerciseId in
            if let exercise = snapshot.projection.exercise(withId: exerciseId) {
                let cue = workoutManager.offlineWorkout?.equipmentCue(
                    forExerciseId: exercise.exerciseId,
                    workoutId: snapshot.attempt.workoutId
                )
                VStack(alignment: .leading, spacing: 4) {
                    Text(exercise.name)
                        .font(.subheadline)
                    WatchEquipmentCueView(cue: cue)
                    ForEach(exercise.activeSets) { set in
                        HStack(spacing: 4) {
                            Image(systemName: WatchOfflineFormatting.statusSymbol(set.status))
                                .font(.caption2)
                            Text("Set \(set.setNumber)")
                                .font(.caption2)
                            Spacer(minLength: 0)
                            Text(WatchOfflineFormatting.actualSummary(set, exercise: exercise))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Set \(set.setNumber), \(WatchOfflineFormatting.statusLabel(set.status)), \(WatchOfflineFormatting.actualSummary(set, exercise: exercise))")
                    }
                }
                .padding(8)
                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    @ViewBuilder
    private func healthRow(attemptId: String) -> some View {
        if let record = state.healthEffects[attemptId],
           let display = WatchHealthEffectDisplayBuilder.make(record: record) {
            VStack(alignment: .leading, spacing: 4) {
                Text(display.headline)
                    .font(.caption)
                Text(display.detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if display.canRetry {
                    Button("Retry Health") {
                        Task {
                            await workoutManager.offlineWorkout?.retryHealthEffect(attemptId: attemptId)
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    @ViewBuilder
    private func actions(
        _ snapshot: OfflineWorkoutAttemptSnapshot,
        display: WatchOfflineSyncDisplay?
    ) -> some View {
        if !snapshot.unresolvedConflicts.isEmpty {
            NavigationLink {
                WatchOfflineConflictReviewView()
            } label: {
                Label("Review conflict", systemImage: "exclamationmark.triangle")
                    .font(.caption)
            }
        }
        if display?.canRetryServer == true {
            Button("Retry sync") {
                Task {
                    await workoutManager.offlineWorkout?.retrySync()
                }
            }
            .buttonStyle(.bordered)
        }
    }
}
