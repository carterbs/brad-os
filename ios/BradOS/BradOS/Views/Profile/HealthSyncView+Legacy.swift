import SwiftUI
import BradOSCore

extension HealthSyncView {
    // MARK: - Legacy Status Section

    var statusSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            HStack(spacing: Theme.Spacing.space2) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: Theme.Typography.cardHeaderIcon))
                    .foregroundColor(Theme.interactivePrimary)
                    .frame(width: Theme.Dimensions.iconFrameMD, height: Theme.Dimensions.iconFrameMD)
                    .background(Theme.interactivePrimary.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))

                Text("Sync Status")
                    .font(.title3)
                    .fontWeight(.semibold)
                    .foregroundColor(Theme.textPrimary)
            }

            if let result = lastResult {
                Text(result)
                    .font(.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if syncingType != nil {
                HStack(spacing: Theme.Spacing.space2) {
                    ProgressView()
                        .tint(Theme.interactivePrimary)
                    Text("Syncing \(syncingType?.rawValue ?? "")...")
                        .font(.subheadline)
                        .foregroundColor(Theme.textSecondary)
                }
            }

            if let lastSync = syncService.lastSyncDate {
                HStack(spacing: Theme.Spacing.space2) {
                    Image(systemName: "clock")
                        .font(.caption)
                        .foregroundColor(Theme.textTertiary)
                    Text("Last sync: \(lastSync, style: .relative) ago")
                        .font(.caption)
                        .foregroundColor(Theme.textTertiary)
                }
            }

            if syncService.latestReport.hasAnyOutcome {
                HStack(alignment: .top, spacing: Theme.Spacing.space2) {
                    Image(
                        systemName: syncService.latestReport.hasProblems
                            ? "exclamationmark.triangle.fill"
                            : "checkmark.circle.fill"
                    )
                        .font(.caption)
                        .foregroundColor(syncService.latestReport.hasProblems ? Theme.warning : Theme.success)
                    Text(syncService.latestReport.summary)
                        .font(.caption)
                        .foregroundColor(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .daymarkSection()
    }

    // MARK: - Sync Buttons

    var syncButtonsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Force Sync")

            VStack(spacing: 0) {
                syncRow(
                    title: "Sync All",
                    subtitle: "Recovery, weight, HRV, RHR, and sleep",
                    icon: "arrow.triangle.2.circlepath",
                    color: Theme.interactivePrimary,
                    type: .all
                )

                Divider().background(Theme.divider)

                syncRow(
                    title: "Recovery",
                    subtitle: "Today's HRV, RHR, sleep score",
                    icon: "heart.text.square.fill",
                    color: Theme.success,
                    type: .recovery
                )

                Divider().background(Theme.divider)

                syncRow(
                    title: "Weight",
                    subtitle: "Last 90 days from HealthKit",
                    icon: "scalemass.fill",
                    color: Theme.textSecondary,
                    type: .weight
                )

                Divider().background(Theme.divider)

                syncRow(
                    title: "HRV",
                    subtitle: "Heart rate variability history",
                    icon: "waveform.path.ecg",
                    color: Theme.interactivePrimary,
                    type: .hrv
                )

                Divider().background(Theme.divider)

                syncRow(
                    title: "RHR",
                    subtitle: "Resting heart rate history",
                    icon: "heart.fill",
                    color: Theme.destructive,
                    type: .rhr
                )

                Divider().background(Theme.divider)

                syncRow(
                    title: "Sleep",
                    subtitle: "Sleep stages and duration history",
                    icon: "bed.double.fill",
                    color: Theme.interactiveSecondary,
                    type: .sleep
                )
            }
            .daymarkListGroup()
        }
    }

    func syncRow(
        title: String,
        subtitle: String,
        icon: String,
        color: Color,
        type: SyncType
    ) -> some View {
        Button {
            Task { await performSync(type: type) }
        } label: {
            HStack(spacing: Theme.Spacing.space4) {
                Image(systemName: icon)
                    .foregroundColor(color)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline)
                        .foregroundColor(Theme.textPrimary)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundColor(Theme.textSecondary)
                }

                Spacer()

                if syncingType == type {
                    ProgressView()
                        .tint(color)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Theme.textTertiary)
                }
            }
            .padding(Theme.Spacing.space4)
            .frame(minHeight: Theme.Dimensions.listRowMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(syncingType != nil)
    }

    // MARK: - Backfill Section

    var backfillSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Advanced")

            VStack(spacing: 0) {
                Button {
                    showResetConfirm = true
                } label: {
                    HStack(spacing: Theme.Spacing.space4) {
                        Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                            .foregroundColor(Theme.warning)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Reset Backfill")
                                .font(.headline)
                                .foregroundColor(Theme.textPrimary)
                            Text("Re-sync legacy history on next sync")
                                .font(.subheadline)
                                .foregroundColor(Theme.textSecondary)
                        }

                        Spacer()
                    }
                    .padding(Theme.Spacing.space4)
                    .frame(minHeight: Theme.Dimensions.listRowMinHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .daymarkListGroup()
        }
    }

    // MARK: - Sync Logic

    func performSync(type: SyncType) async {
        syncingType = type
        lastResult = nil

        let startTime = Date()

        switch type {
        case .all:
            await syncService.sync()
        case .recovery:
            await syncService.forceSyncRecovery()
        case .weight:
            await syncService.forceSyncWeight()
        case .hrv:
            await syncService.forceSyncHRV()
        case .rhr:
            await syncService.forceSyncRHR()
        case .sleep:
            await syncService.forceSyncSleep()
        }

        let duration = Date().timeIntervalSince(startTime)
        syncingType = nil

        lastResult = "Sync attempt finished in \(String(format: "%.1f", duration))s"
    }
}
