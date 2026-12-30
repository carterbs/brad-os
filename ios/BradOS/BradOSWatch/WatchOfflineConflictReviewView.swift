import SwiftUI

struct WatchOfflineConflictReviewView: View {
    @EnvironmentObject var workoutManager: WorkoutManager
    @State private var prompt: WatchOfflineResolutionPrompt?

    private var state: WatchOfflineWorkoutState {
        workoutManager.offlineState
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if state.conflicts.isEmpty {
                    Text("No unresolved conflicts")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(state.conflicts, id: \.conflictId) { conflict in
                        conflictCard(conflict)
                    }
                }
                Text("No changes are merged or deleted automatically. Both branches stay preserved until you choose.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal)
        }
        .navigationTitle("Review")
        .confirmationDialog(
            prompt?.title ?? "Resolve conflict?",
            isPresented: Binding(
                get: { prompt != nil },
                set: { if !$0 { prompt = nil } }
            )
        ) {
            if let prompt {
                Button(prompt.confirmButtonTitle) {
                    Task {
                        _ = await workoutManager.offlineWorkout?.resolveConflict(
                            conflictId: prompt.conflictId,
                            resolution: prompt.resolution
                        )
                    }
                    self.prompt = nil
                }
                Button("Cancel", role: .cancel) {
                    self.prompt = nil
                }
            }
        } message: {
            if let prompt {
                Text(prompt.message)
            }
        }
    }

    private func conflictCard(_ conflict: OfflineWorkoutConflict) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(conflict.message)
                .font(.caption)
            Text(conflict.code.rawValue)
                .font(.caption2)
                .foregroundStyle(.secondary)
            if let local = state.attempts.first(where: { $0.attempt.attemptId == conflict.attemptId }) {
                attemptLine(title: "Watch", snapshot: local)
            }
            if let competingId = conflict.competingAttemptId,
               let remote = state.attempts.first(where: { $0.attempt.attemptId == competingId }) {
                attemptLine(title: "iPhone", snapshot: remote)
            } else if conflict.competingAttemptId == nil {
                Text("After resolving, use Correct Set to enter the iPhone value if needed.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            resolutionButtons(conflict)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    private func attemptLine(title: String, snapshot: OfflineWorkoutAttemptSnapshot) -> some View {
        Text("\(title): \(snapshot.projection.completedSetCount) done · \(snapshot.projection.pendingSetCount) left · \(WatchOfflineFormatting.dateTime(snapshot.attempt.updatedAt))")
            .font(.caption2)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func resolutionButtons(_ conflict: OfflineWorkoutConflict) -> some View {
        if let localAttemptId = conflict.attemptId {
            Button("Keep Watch version") {
                prompt = makePrompt(
                    conflict: conflict,
                    kind: .keepLocal,
                    selectedAttemptId: localAttemptId,
                    title: "Keep Watch version?",
                    message: "The other branch is preserved for review and is not deleted."
                )
            }
            .buttonStyle(.bordered)
        }
        if let competing = conflict.competingAttemptId {
            Button("Use iPhone version") {
                prompt = makePrompt(
                    conflict: conflict,
                    kind: .useRemote,
                    selectedAttemptId: competing,
                    title: "Use iPhone version?",
                    message: "The Watch branch is preserved for review and is not deleted."
                )
            }
            .buttonStyle(.bordered)
        }
        if let attemptId = conflict.attemptId {
            Button("Review later") {
                prompt = makePrompt(
                    conflict: conflict,
                    kind: .markReviewed,
                    selectedAttemptId: attemptId,
                    title: "Mark as reviewed?",
                    message: "The conflict stays visible and no recorded sets are changed."
                )
            }
            .buttonStyle(.plain)
        }
    }

    private func makePrompt(
        conflict: OfflineWorkoutConflict,
        kind: OfflineWorkoutConflictResolutionKind,
        selectedAttemptId: String,
        title: String,
        message: String
    ) -> WatchOfflineResolutionPrompt {
        WatchOfflineResolutionPrompt(
            conflictId: conflict.conflictId,
            title: title,
            message: message,
            confirmButtonTitle: title.replacingOccurrences(of: "?", with: ""),
            resolution: OfflineWorkoutConflictResolution(
                kind: kind,
                selectedAttemptId: selectedAttemptId,
                resolvedByDeviceId: workoutManager.offlineWorkout?.localDeviceId
            )
        )
    }
}

private struct WatchOfflineResolutionPrompt: Identifiable {
    let conflictId: String
    let title: String
    let message: String
    let confirmButtonTitle: String
    let resolution: OfflineWorkoutConflictResolution

    var id: String { "\(conflictId)-\(resolution.kind.rawValue)" }
}
