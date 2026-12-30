import Network
import SwiftUI
import BradOSCore

struct WorkoutOfflineStatusSection: View {
    @ObservedObject var coordinator: OfflineWorkoutService
    let workoutId: String
    let isPaused: Bool
    let isFuturePause: Bool
    let onStartSaved: () async -> Void
    let onWorkoutChanged: () -> Void

    @State private var showingConflictSheet = false
    @State private var showingStalePlanAlert = false
    @State private var actionError: String?
    @State private var isRetrying = false
    @State private var isOffline = false

    private var conflicts: [OfflineWorkoutConflict] {
        coordinator.unresolvedConflicts.filter { $0.workoutId == workoutId }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            if let notice = coordinator.scopeNotice {
                statusRow(
                    icon: "shippingbox.fill",
                    text: notice,
                    foreground: Theme.info,
                    fill: Theme.infoFill,
                    actionTitle: "Dismiss"
                ) {
                    coordinator.clearScopeNotice()
                }
            }
            Group {
                if let snapshot = coordinator.latestAttempt(forWorkoutId: workoutId) {
                    snapshotContent(snapshot)
                } else if let cached = coordinator.packagesByWorkoutId[workoutId] {
                    packageContent(cached)
                } else if let draft = coordinator.legacyDraft(forWorkoutId: workoutId) {
                    legacyContent(draft)
                }
            }
        }
        .task {
            for await path in NWPathMonitor() {
                isOffline = path.status != .satisfied
            }
        }
        .sheet(isPresented: $showingConflictSheet) {
            OfflineWorkoutConflictSheet(
                coordinator: coordinator,
                conflicts: conflicts,
                onResolved: onWorkoutChanged
            )
        }
        .alert("Use saved plan?", isPresented: $showingStalePlanAlert) {
            Button("Cancel", role: .cancel) {}
            Button(isPaused ? "Train anyway" : "Use Saved Plan") {
                Task { await onStartSaved() }
            }
        } message: {
            Text("This saved plan is past its freshness window. Targets may have changed. Starting will use the saved plan and reconcile later.")
        }
        .alert("Offline workout", isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    @ViewBuilder
    private func snapshotContent(_ snapshot: OfflineWorkoutAttemptSnapshot) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            if !conflicts.isEmpty || snapshot.attempt.status == .needsReview {
                statusRow(
                    icon: "exclamationmark.triangle.fill",
                    text: "Needs review · Saved on this iPhone",
                    foreground: Theme.warning,
                    fill: Theme.warningFill,
                    actionTitle: "Review"
                ) {
                    showingConflictSheet = true
                }
            } else if snapshot.isFullySynced {
                if snapshot.attempt.status == .completedSynced {
                    statusRow(
                        icon: "checkmark.circle.fill",
                        text: "Workout finished · Synced",
                        foreground: Theme.success,
                        fill: Theme.successFill
                    )
                }
            } else if snapshot.attempt.status == .completedLocally {
                statusRow(
                    icon: "clock.badge.exclamationmark.fill",
                    text: "Workout finished · Saved on this iPhone · Sync pending",
                    foreground: Theme.warning,
                    fill: Theme.warningFill,
                    actionTitle: isRetrying ? nil : "Retry"
                ) {
                    retry()
                }
            } else if snapshot.attempt.status == .active {
                statusRow(
                    icon: "internaldrive.fill",
                    text: "Saved locally · Sync pending",
                    foreground: Theme.warning,
                    fill: Theme.warningFill,
                    actionTitle: isRetrying ? nil : "Retry"
                ) {
                    retry()
                }
            }
            if snapshot.attempt.status == .active, conflicts.isEmpty {
                ownershipRow(for: snapshot)
            }
            healthEffectRow(for: snapshot)
            if let draft = coordinator.legacyDraft(forWorkoutId: workoutId) {
                legacyContent(draft)
            }
            if !snapshot.isFullySynced,
               let lastSynced = coordinator.lastSuccessfulSyncAt {
                Text("Last synced \(relativeDate(lastSynced))")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textTertiary)
                    .accessibilityIdentifier("workout.offlineLastSynced")
            }
        }
    }

    @ViewBuilder
    private func packageContent(_ cached: OfflineWorkoutCachedPackage) -> some View {
        let freshness = cached.freshness(at: Date())
        if freshness == .stale {
            statusRow(
                icon: "calendar.badge.exclamationmark",
                text: "Saved plan · Last synced \(relativeDate(cached.verifiedAt))",
                foreground: Theme.warning,
                fill: Theme.warningFill,
                actionTitle: isFuturePause ? nil : (isPaused ? "Train anyway" : "Use saved plan")
            ) {
                showingStalePlanAlert = true
            }
        } else if isOffline {
            statusRow(
                icon: "arrow.down.circle.fill",
                text: "Available offline · Plan saved \(relativeDate(cached.verifiedAt))",
                foreground: Theme.info,
                fill: Theme.infoFill
            )
        }
    }

    @ViewBuilder
    private func legacyContent(_ draft: OfflineWorkoutLegacyDraft) -> some View {
        statusRow(
            icon: "doc.badge.clock",
            text: "Local draft recovered · Not yet synced",
            foreground: Theme.warning,
            fill: Theme.warningFill,
            actionTitle: "Dismiss"
        ) {
            Task {
                await coordinator.resolveLegacyDraft(workoutId: draft.workoutId)
                onWorkoutChanged()
            }
        }
    }

    @ViewBuilder
    private func healthEffectRow(for snapshot: OfflineWorkoutAttemptSnapshot) -> some View {
        if let effect = coordinator.healthEffect(forAttemptId: snapshot.attempt.attemptId) {
            if effect.state == .failed {
                statusRow(
                    icon: "heart.slash.fill",
                    text: healthFailureText(effect),
                    foreground: Theme.destructive,
                    fill: Theme.dangerFill
                )
            } else if effect.state == .pending,
                      effect.endedAt != nil,
                      effect.errorCategory != nil {
                statusRow(
                    icon: "heart.circle",
                    text: "Apple Health save pending · Retry from sync",
                    foreground: Theme.warning,
                    fill: Theme.warningFill
                )
            }
        }
    }

    @ViewBuilder
    private func ownershipRow(for snapshot: OfflineWorkoutAttemptSnapshot) -> some View {
        if snapshot.custody.state == .frozen {
            statusRow(
                icon: "arrow.left.arrow.right",
                text: "Handoff pending · Reconnect Apple Watch",
                foreground: Theme.warning, fill: Theme.warningFill,
                actionTitle: "Retry"
            ) {
                Task { await coordinator.handleWatchReachable() }
            }
        } else if snapshot.custody.ownerDeviceId != coordinator.localDeviceId {
            statusRow(
                icon: "applewatch",
                text: "Logging on Watch · Use Continue on iPhone there to switch",
                foreground: Theme.info, fill: Theme.infoFill
            )
        } else if let watchId = coordinator.connectedWatchId,
                  coordinator.watchController?.isWatchReachable == true {
            statusRow(
                icon: "applewatch",
                text: "Logging on iPhone",
                foreground: Theme.info, fill: Theme.infoFill,
                actionTitle: "Move to Watch"
            ) {
                Task {
                    do {
                        try await coordinator.requestHandoffToWatch(workoutId: workoutId, watchDeviceId: watchId)
                        onWorkoutChanged()
                    } catch {
                        actionError = "Handoff not confirmed. Keep both devices nearby and retry."
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func statusRow(
        icon: String,
        text: String,
        foreground: Color,
        fill: Color,
        actionTitle: String? = nil,
        action: @escaping () -> Void = {}
    ) -> some View {
        HStack(alignment: .center, spacing: Theme.Spacing.space2) {
            Image(systemName: icon)
                .font(.system(.caption, weight: .semibold))
                .foregroundStyle(foreground)
                .accessibilityHidden(true)
            Text(text)
                .font(Theme.Font.caption)
                .foregroundStyle(foreground)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("workout.offlineStatus")
            Spacer(minLength: 0)
            if let actionTitle {
                Button(actionTitle, action: action)
                    .font(Theme.Font.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(foreground)
                    .frame(minHeight: Theme.Dimensions.tapMin)
            }
        }
        .padding(.horizontal, Theme.Spacing.space3)
        .padding(.vertical, Theme.Spacing.space2)
        .background(fill)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.md, style: .continuous))
    }

    private func retry() {
        guard !isRetrying else { return }
        isRetrying = true
        Task {
            await coordinator.retryPending()
            await coordinator.refreshFromStore()
            isRetrying = false
            onWorkoutChanged()
        }
    }

    private func healthFailureText(_ effect: PhoneWorkoutHealthEffect) -> String {
        switch effect.errorCategory {
        case "authorizationDenied":
            return "Apple Health permission is off · Workout saved in Brad OS"
        case "unavailable":
            return "Apple Health is unavailable · Workout saved in Brad OS"
        default:
            return "Apple Health not recorded · Workout saved in Brad OS"
        }
    }

    private func relativeDate(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = .current
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

private struct OfflineWorkoutConflictSheet: View {
    @ObservedObject var coordinator: OfflineWorkoutService
    let conflicts: [OfflineWorkoutConflict]
    let onResolved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Saved work stays on this iPhone until you choose. Nothing is overwritten silently.")
                        .font(Theme.Font.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                }
                ForEach(conflicts, id: \.conflictId) { conflict in
                    Section(conflictTitle(conflict)) {
                        Text(conflict.message)
                            .font(Theme.Font.subheadline)
                            .foregroundStyle(Theme.textPrimary)
                        if let operationId = conflict.operationId {
                            Text("Local operation: \(operationId)")
                                .font(Theme.Font.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }
                        if let competingAttemptId = conflict.competingAttemptId {
                            Text("Other attempt: \(competingAttemptId)")
                                .font(Theme.Font.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }
                        resolutionButtons(for: conflict)
                    }
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.destructive)
                    }
                }
            }
            .navigationTitle("Needs Review")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func resolutionButtons(for conflict: OfflineWorkoutConflict) -> some View {
        Button("Keep this device") {
            resolve(conflict, kind: .keepLocal, selectedAttemptId: conflict.attemptId)
        }
        .foregroundStyle(Theme.interactivePrimary)
        if let competing = conflict.competingAttemptId {
            Button("Use other attempt") {
                resolve(conflict, kind: .useRemote, selectedAttemptId: competing)
            }
            .foregroundStyle(Theme.interactivePrimary)
        }
        Button("Mark reviewed") {
            resolve(conflict, kind: .markReviewed, selectedAttemptId: nil)
        }
        .foregroundStyle(Theme.textSecondary)
    }

    private func resolve(
        _ conflict: OfflineWorkoutConflict,
        kind: OfflineWorkoutConflictResolutionKind,
        selectedAttemptId: String?
    ) {
        Task {
            do {
                let resolution = OfflineWorkoutConflictResolution(
                    kind: kind,
                    selectedAttemptId: selectedAttemptId,
                    resolvedByDeviceId: coordinator.localDeviceId
                )
                try await coordinator.resolveConflict(
                    conflictId: conflict.conflictId,
                    resolution: resolution
                )
                onResolved()
                if coordinator.unresolvedConflicts.isEmpty {
                    dismiss()
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func conflictTitle(_ conflict: OfflineWorkoutConflict) -> String {
        switch conflict.code {
        case .divergentAttempts: return "Two local attempts"
        case .competingSetValues: return "Different set values"
        case .staleRevision: return "Workout changed elsewhere"
        case .custodyConflict, .unexpectedCustodyTakeover: return "Device ownership changed"
        default: return "Sync conflict"
        }
    }
}
