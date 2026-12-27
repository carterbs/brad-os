import SwiftUI
import BradOSCore

struct ReadinessRecoveryLoadResult {
    let recovery: RecoveryData?
    let status: HealthDataLoadStatus
}

@MainActor
enum ReadinessRecoveryLoader {
    static func load(
        previousRecovery: RecoveryData?,
        synchronize: @MainActor () async -> Void,
        fetch: @MainActor () async throws -> RecoveryData?
    ) async -> ReadinessRecoveryLoadResult {
        await synchronize()

        do {
            let recovery = try await fetch()
            return ReadinessRecoveryLoadResult(
                recovery: recovery,
                status: recovery == nil ? .empty : .loaded
            )
        } catch let error as APIError where error.isNotFoundError {
            return ReadinessRecoveryLoadResult(recovery: nil, status: .empty)
        } catch {
            DebugLogger.error(
                "Failed to load recovery from API: \(error)",
                attributes: ["source": "ReadinessCard"]
            )
            return ReadinessRecoveryLoadResult(recovery: previousRecovery, status: .failed)
        }
    }
}

/// Dashboard card displaying recovery/readiness status from Firebase.
///
/// Architecture: HealthKit → Firebase → App
/// - HealthKitSyncService pushes recovery data to Firebase
/// - This card reads recovery from Firebase via APIClient
/// - HealthKit is only used for auth prompts (to enable the sync)
struct ReadinessCard: View {
    @EnvironmentObject var healthKit: HealthKitService
    @EnvironmentObject private var syncService: HealthSyncBridge
    @State private var isShowingDetail = false
    @State private var recovery: RecoveryData?
    @State private var isLoading = false
    @State private var loadStatus: HealthDataLoadStatus = .idle

    private var recoverySetupNeeded: Bool {
        syncService.latestReport.recovery == .setupNeeded
            && healthKit.setupStatus != .requestCompleted
    }

    private var recoveryLocalIssue: String? {
        syncService.latestReport.localIssue(
            for: .recovery,
            setupStatus: healthKit.setupStatus
        )
    }

    var body: some View {
        Button(
            action: {
                if recovery != nil {
                    isShowingDetail = true
                }
            },
            label: { cardContent }
        )
        .buttonStyle(PlainButtonStyle())
        .disabled(isLoading && recovery == nil)
        .sheet(isPresented: $isShowingDetail) {
            if let recovery = recovery {
                RecoveryDetailView(recovery: recovery) {
                    isShowingDetail = false
                }
            }
        }
        .onChange(of: healthKit.setupStatus) { _, newStatus in
            guard newStatus == .requestCompleted,
                  syncService.latestReport.recovery == .setupNeeded else { return }
            Task {
                await loadRecovery()
            }
        }
        .task {
            await loadRecovery()
        }
    }

    @ViewBuilder
    private var cardContent: some View {
        if isLoading && recovery == nil {
            loadingState
        } else if let recovery = recovery {
            recoveryContent(recovery)
        } else if loadStatus == .failed {
            failedState
        } else if syncService.latestReport.recovery == .unavailable || !healthKit.isHealthDataAvailable {
            unavailableState
        } else if recoverySetupNeeded {
            setupNeededState
        } else {
            noDataState
        }
    }

    // MARK: - Data Loading

    private func loadRecovery() async {
        isLoading = true
        loadStatus = .loading
        defer { isLoading = false }

        let result = await ReadinessRecoveryLoader.load(
            previousRecovery: recovery,
            synchronize: { await syncService.sync() },
            fetch: {
                let snapshot = try await DefaultAPIClient.concrete.getLatestRecovery()
                return snapshot?.toRecoveryData()
            }
        )
        recovery = result.recovery
        loadStatus = result.status
    }

    // MARK: - Loading State

    private var loadingState: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            cardHeader(iconColor: Theme.textSecondary)

            Text("Loading recovery data...")
                .font(.subheadline)
                .foregroundColor(Theme.textSecondary)
        }
        .daymarkSection()
    }

    // MARK: - Setup and Availability States

    private var setupNeededState: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            cardHeader(iconColor: Theme.textSecondary)

            Text("Health access setup is needed before recovery can sync.")
                .font(.subheadline)
                .foregroundColor(Theme.textSecondary)

            HStack {
                Spacer()
                Button("Set Up Health Access") {
                    Task {
                        try? await healthKit.requestAuthorization()
                    }
                }
                .font(.callout.weight(.semibold))
                .foregroundColor(Theme.interactivePrimary)
            }
        }
        .daymarkSection()
    }

    private var unavailableState: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            cardHeader(iconColor: Theme.textSecondary)

            Text("Health data is unavailable on this device. Saved recovery values remain available when present.")
                .font(.subheadline)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .daymarkSection()
    }

    private var failedState: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            cardHeader(iconColor: Theme.warning)

            Text("Recovery data couldn't be loaded. Try again later.")
                .font(.subheadline)
                .foregroundColor(Theme.textSecondary)

            if let localIssue = recoveryLocalIssue {
                statusNotice(localIssue)
            }
        }
        .daymarkSection()
    }

    // MARK: - No Data State

    private var noDataState: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            cardHeader(iconColor: Theme.textSecondary)

            Text("No recovery data is currently available. Health may not have visible HRV or resting heart rate samples for today.")
                .font(.subheadline)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if let localIssue = recoveryLocalIssue {
                statusNotice(localIssue)
            }
        }
        .daymarkSection()
    }

    // MARK: - Recovery Content

    @ViewBuilder
    private func recoveryContent(_ recovery: RecoveryData) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            // Header with state badge
            HStack {
                cardHeaderIcon(color: stateColor(recovery.state))
                Text("Recovery")
                    .font(.title3)
                    .fontWeight(.semibold)
                    .foregroundColor(Theme.textPrimary)
                Spacer()
                stateBadge(recovery.state)
            }

            // Large score display
            recoveryScore(recovery)

            // Metrics grid
            recoveryMetrics(recovery)

            if loadStatus == .failed {
                statusNotice("Recovery values are shown from the last successful load; the latest refresh failed.")
            }
            if let localIssue = recoveryLocalIssue {
                statusNotice(localIssue)
            }

            // Action link
            HStack {
                Spacer()
                HStack(spacing: Theme.Spacing.space1) {
                    Text("View Details")
                        .font(.callout.weight(.semibold))
                    Image(systemName: "chevron.right")
                        .font(.caption)
                }
                .foregroundColor(stateColor(recovery.state))
            }
        }
        .daymarkSection()
        .auroraGlow(stateColor(recovery.state))
    }

    private func statusNotice(_ message: String) -> some View {
        Text(message)
            .font(.caption)
            .foregroundColor(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func recoveryScore(_ recovery: RecoveryData) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space2) {
            Text("\(recovery.score)")
                .font(.system(size: 48, weight: .bold))
                .monospacedDigit()
                .foregroundColor(stateColor(recovery.state))
            Text("/100")
                .font(.title3)
                .foregroundColor(Theme.textSecondary)
        }
    }

    private func recoveryMetrics(_ recovery: RecoveryData) -> some View {
        VStack(spacing: Theme.Spacing.space3) {
            metricRow(
                icon: "waveform.path.ecg",
                label: "HRV",
                value: String(format: "%.0f ms", recovery.hrvMs),
                trend: recovery.hrvVsBaseline,
                isPercentage: true
            )

            metricRow(
                icon: "heart.fill",
                label: "RHR",
                value: String(format: "%.0f bpm", recovery.rhrBpm),
                trend: -recovery.rhrVsBaseline,
                isPercentage: false
            )

            metricRow(
                icon: "bed.double.fill",
                label: "Sleep",
                value: String(format: "%.1f hrs", recovery.sleepHours),
                subtitle: String(format: "%.0f%% efficiency", recovery.sleepEfficiency)
            )
        }
    }

    // MARK: - Card Header

    private func cardHeader(iconColor: Color) -> some View {
        HStack {
            cardHeaderIcon(color: iconColor)
            Text("Recovery")
                .font(.title3)
                .fontWeight(.semibold)
                .foregroundColor(Theme.textPrimary)
            Spacer()
        }
    }

    private func cardHeaderIcon(color: Color) -> some View {
        Image(systemName: "heart.text.square.fill")
            .font(.system(size: Theme.Typography.cardHeaderIcon))
            .foregroundColor(color)
            .frame(width: Theme.Dimensions.iconFrameMD, height: Theme.Dimensions.iconFrameMD)
            .background(color.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
    }

    // MARK: - State Badge

    @ViewBuilder
    private func stateBadge(_ state: RecoveryState) -> some View {
        HStack(spacing: Theme.Spacing.space1) {
            Circle()
                .fill(stateColor(state))
                .frame(width: Theme.Dimensions.dotMD, height: Theme.Dimensions.dotMD)
            Text(state.displayName)
                .font(.caption)
                .fontWeight(.medium)
        }
        .padding(.horizontal, Theme.Spacing.space2)
        .padding(.vertical, Theme.Spacing.space1)
        .background(stateColor(state).opacity(0.2))
        .foregroundColor(stateColor(state))
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
    }

    // MARK: - Metric Row

    @ViewBuilder
    private func metricRow(
        icon: String,
        label: String,
        value: String,
        trend: Double? = nil,
        isPercentage: Bool = false,
        subtitle: String? = nil
    ) -> some View {
        HStack(spacing: Theme.Spacing.space3) {
            Image(systemName: icon)
                .font(.system(size: Theme.Typography.listRowIcon))
                .foregroundColor(Theme.textSecondary)
                .frame(width: Theme.Dimensions.iconFrameSM)

            Text(label)
                .font(.subheadline)
                .foregroundColor(Theme.textSecondary)

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: Theme.Spacing.space1) {
                    Text(value)
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .monospacedDigit()
                        .foregroundColor(Theme.textPrimary)

                    if let trend = trend {
                        trendIndicator(trend, isPercentage: isPercentage)
                    }
                }

                if let subtitle = subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(Theme.textTertiary)
                }
            }
        }
    }

    @ViewBuilder
    private func trendIndicator(_ trend: Double, isPercentage: Bool) -> some View {
        let isPositive = trend >= 0
        let absValue = abs(trend)

        HStack(spacing: 2) {
            Image(systemName: isPositive ? "arrow.up.right" : "arrow.down.right")
                .font(.system(size: 10, weight: .semibold))
            Text(isPercentage ? String(format: "%.0f%%", absValue) : String(format: "%.0f", absValue))
                .font(.caption)
                .fontWeight(.medium)
                .monospacedDigit()
        }
        .foregroundColor(isPositive ? Theme.success : Theme.destructive)
    }

    // MARK: - Helpers

    private func stateColor(_ state: RecoveryState) -> Color {
        switch state {
        case .ready:
            return Theme.success
        case .moderate:
            return Theme.warning
        case .recover:
            return Theme.destructive
        }
    }
}

// MARK: - Previews

#Preview("Ready State") {
    let manager = HealthKitManager()

    return ReadinessCard()
        .padding()
        .background(AuroraBackground().ignoresSafeArea())
        .environmentObject(manager)
        .environmentObject(HealthKitSyncService(healthKitManager: manager))
        .preferredColorScheme(.dark)
}

#Preview("Not Authorized") {
    let manager = HealthKitManager()

    return ReadinessCard()
        .padding()
        .background(AuroraBackground().ignoresSafeArea())
        .environmentObject(manager)
        .environmentObject(HealthKitSyncService(healthKitManager: manager))
        .preferredColorScheme(.dark)
}
