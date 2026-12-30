import SwiftUI
import BradOSCore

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
    @Environment(\.isTabActive) private var isTabActive
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var store = ReadinessRecoveryStore.shared
    var reportLoadStatus: (HealthDataLoadStatus) -> Void = { _ in }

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

    private var recovery: RecoveryData? { store.result.recovery }

    private var loadStatus: HealthDataLoadStatus {
        // A pending upload may replace an empty remote result with today's first snapshot.
        if recovery == nil && syncService.isSyncing && store.result.status == .empty { return .loading }
        return store.result.status
    }

    private var activeRevision: Int? {
        isTabActive && scenePhase == .active ? store.revision : nil
    }

    private var showsPlaceholder: Bool {
        store.result.needsPlaceholder || (recovery == nil && loadStatus == .loading)
    }

    var body: some View {
        cardContent
            .modifier(TodayCardReveal(loading: showsPlaceholder))
            #if DEBUG && targetEnvironment(simulator)
            .modifier(RecoveryUXLayoutProbe(isLoaded: recovery != nil))
            #endif
            .sheet(isPresented: $isShowingDetail) {
                if let recovery {
                    RecoveryDetailView(recovery: recovery)
                }
            }
            .onChange(of: recovery == nil) { _, empty in
                if empty { isShowingDetail = false }
            }
            .onChange(of: healthKit.setupStatus) { oldStatus, newStatus in
                guard newStatus == .requestCompleted,
                      oldStatus == .setupNeeded || syncService.latestReport.recovery == .setupNeeded else { return }
                Task {
                    store.invalidate()
                    await store.latest(synchronize: { await syncService.sync() })
                }
            }
            .task(id: activeRevision) {
                guard activeRevision != nil else { return }
                await store.latest()
            }
            .onChange(of: loadStatus, initial: true) { _, status in reportLoadStatus(status) }
    }

    @ViewBuilder
    private var cardContent: some View {
        if let recovery {
            Button { isShowingDetail = true } label: {
                recoveryContent(recovery)
            }
            .buttonStyle(PlainButtonStyle())
        } else if showsPlaceholder {
            recoveryContent(nil)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Loading recovery")
                .accessibilityIdentifier("today.recovery.loading")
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

    // MARK: - Setup and Availability States

    private var setupNeededState: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            cardHeader

            Text("Health access setup is needed before recovery can sync.")
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)

            HStack {
                Spacer()
                Button("Set Up Health Access") {
                    Task {
                        try? await healthKit.requestAuthorization()
                    }
                }
                .font(Theme.Font.button)
                .foregroundColor(Theme.interactivePrimary)
            }
        }
        .stereoSection()
    }

    private var unavailableState: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            cardHeader

            Text("Health data is unavailable on this device. Saved recovery values remain available when present.")
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .stereoSection()
    }

    private var failedState: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            cardHeader

            Text("Recovery data couldn't be loaded. Try again later.")
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)

            if let localIssue = recoveryLocalIssue {
                statusNotice(localIssue)
            }
        }
        .stereoSection()
    }

    // MARK: - No Data State

    private var noDataState: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            cardHeader

            Text("No recovery data is currently available. Health may not have visible HRV or resting heart rate samples for today.")
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if let localIssue = recoveryLocalIssue {
                statusNotice(localIssue)
            }
        }
        .stereoSection()
    }

    // MARK: - Recovery Content

    @ViewBuilder
    private func recoveryContent(_ recovery: RecoveryData?) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            // Header with state badge
            HStack {
                Text("Recovery")
                    .font(Theme.Font.section)
                    .foregroundColor(Theme.textPrimary)
                Spacer()
                stateBadge(recovery?.state)
                    .redacted(reason: recovery == nil ? .placeholder : [])
            }

            // Large score display
            recoveryScore(recovery)
                .redacted(reason: recovery == nil ? .placeholder : [])

            // Reserve the same typography, row spacing and sleep subtitle as the loaded panel.
            if let recovery {
                recoveryMetrics(recovery)
            } else {
                loadingMetrics
                    .redacted(reason: .placeholder)
            }

            if loadStatus == .failed {
                statusNotice(
                    "Showing the last saved recovery values. The latest refresh failed.",
                    onPanel: true
                )
            }
            if recovery != nil, let localIssue = recoveryLocalIssue {
                statusNotice(localIssue, onPanel: true)
            }

            // Action link
            HStack {
                Spacer()
                HStack(spacing: Theme.Spacing.space1) {
                    Text("View Details")
                        .font(Theme.Font.button)
                    Image(systemName: "chevron.right")
                        .font(.system(.caption))
                }
                .foregroundColor(Theme.interactivePrimary)
                .redacted(reason: recovery == nil ? .placeholder : [])
            }
        }
        .stereoPanel()
        .padding(.horizontal, Theme.Dimensions.pageInset)
        .padding(.vertical, Theme.Spacing.space3)
    }

    private func statusNotice(_ message: String, onPanel: Bool = false) -> some View {
        Text(message)
            .font(Theme.Font.caption)
            .foregroundColor(onPanel ? Theme.onPanel : Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func recoveryScore(_ recovery: RecoveryData?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space2) {
            Text(recovery.map { String($0.score) } ?? "––")
                .font(Theme.Font.score)
                .foregroundColor(recovery.map { stateColor($0.state) } ?? Theme.onPanel)
            Text("/100")
                .font(Theme.Font.detail)
                .foregroundColor(Theme.onPanel)
        }
    }

    private var loadingMetrics: some View {
        VStack(spacing: Theme.Spacing.space3) {
            metricRow(icon: "waveform.path.ecg", label: "HRV", value: "–– ms  ––%")
            metricRow(icon: "heart.fill", label: "RHR", value: "–– bpm  ––")
            metricRow(icon: "bed.double.fill", label: "Sleep", value: "–.– hrs", subtitle: "––% efficiency")
        }
    }

    private func recoveryMetrics(_ recovery: RecoveryData) -> some View {
        VStack(spacing: Theme.Spacing.space3) {
            metricRow(
                icon: "waveform.path.ecg",
                label: "HRV",
                value: recovery.hrvMs > 0 ? String(format: "%.0f ms", recovery.hrvMs) : "No recent HRV",
                trend: recovery.hrvMs > 0 ? recovery.hrvVsBaseline : nil,
                isPercentage: true
            )

            metricRow(
                icon: "heart.fill",
                label: "RHR",
                value: recovery.rhrBpm > 0 ? String(format: "%.0f bpm", recovery.rhrBpm) : "No reading",
                trend: recovery.rhrBpm > 0 ? -recovery.rhrVsBaseline : nil,
                isPercentage: false
            )

            metricRow(
                icon: "bed.double.fill",
                label: "Sleep",
                value: recovery.sleepHours > 0 ? String(format: "%.1f hrs", recovery.sleepHours) : "No sleep data",
                subtitle: recovery.sleepHours > 0
                    ? String(format: "%.0f%% efficiency", recovery.sleepEfficiency)
                    : nil
            )
        }
    }

    // MARK: - Card Header

    private var cardHeader: some View {
        HStack {
            Text("Recovery")
                .font(Theme.Font.section)
                .foregroundColor(Theme.textPrimary)
            Spacer()
        }
    }

    // MARK: - State Badge

    @ViewBuilder
    private func stateBadge(_ state: RecoveryState?) -> some View {
        HStack(spacing: Theme.Spacing.space1) {
            Circle()
                .fill(state.map(stateColor) ?? Theme.onPanel)
                .frame(width: Theme.Dimensions.dotMD, height: Theme.Dimensions.dotMD)
            Text(state?.displayName ?? "––––––")
                .font(Theme.Font.badge)
        }
        .padding(.horizontal, Theme.Spacing.space2)
        .padding(.vertical, Theme.Spacing.space1)
        .background(state.map(stateFill) ?? Theme.neutralFill)
        .foregroundColor(state.map(stateColor) ?? Theme.onPanel)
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
                .foregroundColor(Theme.onPanel)
                .frame(width: Theme.Dimensions.iconFrameSM)

            Text(label)
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.onPanel)

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: Theme.Spacing.space1) {
                    Text(value)
                        .font(Theme.Font.entry)
                        .foregroundColor(Theme.textPrimary)

                    if let trend = trend {
                        trendIndicator(trend, isPercentage: isPercentage)
                    }
                }

                if let subtitle = subtitle {
                    Text(subtitle)
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.onPanel)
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
                .font(Theme.Font.caption)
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

    private func stateFill(_ state: RecoveryState) -> Color {
        switch state {
        case .ready:
            return Theme.successFill
        case .moderate:
            return Theme.warningFill
        case .recover:
            return Theme.dangerFill
        }
    }
}

// MARK: - Previews

#Preview("Ready State") {
    let manager = HealthKitManager()

    return ReadinessCard()
        .padding()
        .background(AppBackground().ignoresSafeArea())
        .environmentObject(manager)
        .environmentObject(HealthKitSyncService(healthKitManager: manager))
        .preferredColorScheme(.light)
}

#Preview("Not Authorized") {
    let manager = HealthKitManager()

    return ReadinessCard()
        .padding()
        .background(AppBackground().ignoresSafeArea())
        .environmentObject(manager)
        .environmentObject(HealthKitSyncService(healthKitManager: manager))
        .preferredColorScheme(.light)
}
