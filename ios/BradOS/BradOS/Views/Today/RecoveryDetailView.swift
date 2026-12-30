import SwiftUI
import BradOSCore

/// Detailed recovery view showing score breakdown, metrics, and training recommendation
struct RecoveryDetailView: View {
    let recovery: RecoveryData
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Theme.Spacing.space6) {
                    heroSection
                    scoreBreakdown
                    metricsSection
                    if recovery.sleepHours > 0 { sleepSection }
                    recommendationSection
                }
                .padding(Theme.Spacing.space5)
            }
            .background(AppBackground().ignoresSafeArea())
            .navigationTitle("Recovery")
            .navigationBarTitleDisplayMode(.large)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
            }
        }
    }

    // MARK: - Hero Section

    private var heroSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space2) {
                Text("\(recovery.score)")
                    .font(Theme.Font.score)
                    .foregroundColor(stateColor)
                Text("/100")
                    .font(Theme.Font.detail)
                    .foregroundColor(Theme.onPanel)
            }

            // State badge
            HStack(spacing: Theme.Spacing.space1) {
                Circle()
                    .fill(stateColor)
                    .frame(width: Theme.Dimensions.dotMD, height: Theme.Dimensions.dotMD)
                Text(recovery.state.displayName)
                    .font(Theme.Font.badge)
            }
            .padding(.horizontal, Theme.Spacing.space3)
            .padding(.vertical, Theme.Spacing.space2)
            .background(stateFill)
            .foregroundColor(stateColor)
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))

            // Date
            Text(recovery.date, style: .date)
                .font(Theme.Font.detail)
                .foregroundColor(Theme.onPanel)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .stereoPanel(padding: Theme.Spacing.space5)
    }

    // MARK: - Score Breakdown

    private var scoreBreakdown: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Text("How this score is calculated")
                .font(Theme.Font.section)
                .foregroundColor(Theme.textPrimary)

            scoreComponent(
                label: "Starting point",
                detail: "75 points before personal adjustments",
                icon: "plus.circle.fill",
                color: Theme.interactivePrimary
            )

            scoreComponent(
                label: "HRV",
                detail: "Your usual daily range sets the scale. Higher HRV adds up to 16 points. Lower HRV costs up to 45.",
                icon: "waveform.path.ecg",
                color: Theme.interactivePrimary
            )

            scoreComponent(
                label: "Resting Heart Rate",
                detail: "Each beat per minute above your median costs 2.5 points, up to 30. A lower rate adds up to 6.",
                icon: "heart.fill",
                color: Theme.destructive
            )

            scoreComponent(
                label: "Sleep",
                detail: "Each hour short of 7 costs 8 points. Longer sleep adds up to 2.",
                icon: "bed.double.fill",
                color: Theme.interactiveSecondary
            )

            Text("Your baseline uses the previous 60 days. Missing readings leave the score unchanged.")
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .stereoSection(padding: Theme.Spacing.space4)
    }

    private func scoreComponent(label: String, detail: String, icon: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space3) {
            Image(systemName: icon)
                .font(.system(size: Theme.Typography.listRowIcon))
                .foregroundColor(color)
                .frame(width: Theme.Dimensions.iconFrameMD, height: Theme.Dimensions.iconFrameMD)

            VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                Text(label)
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textPrimary)
                Text(detail)
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Metrics Section

    private var metricsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            Text("Metrics")
                .font(Theme.Font.section)
                .foregroundColor(Theme.textPrimary)

            // HRV
            NavigationLink(destination: HealthMetricHistoryView(.hrv)) {
                metricDetail(MetricDetailConfig(
                    icon: "waveform.path.ecg",
                    label: "Heart Rate Variability",
                    value: recovery.hrvMs > 0 ? String(format: "%.0f ms", recovery.hrvMs) : "No recent reading",
                    trend: recovery.hrvMs > 0 ? recovery.hrvVsBaseline : nil,
                    trendLabel: "vs 60-day personal median",
                    isPercentage: true,
                    positiveIsGood: true,
                    showChevron: true
                ))
            }
            .buttonStyle(.plain)

            Divider()
                .overlay(Theme.divider)

            // RHR
            NavigationLink(destination: HealthMetricHistoryView(.rhr)) {
                metricDetail(MetricDetailConfig(
                    icon: "heart.fill",
                    label: "Resting Heart Rate",
                    value: recovery.rhrBpm > 0 ? String(format: "%.0f bpm", recovery.rhrBpm) : "No reading",
                    trend: recovery.rhrBpm > 0 ? recovery.rhrVsBaseline : nil,
                    trendLabel: "vs personal median",
                    isPercentage: false,
                    positiveIsGood: false,
                    showChevron: true
                ))
            }
            .buttonStyle(.plain)

            Divider()
                .overlay(Theme.divider)

            // Sleep
            NavigationLink(destination: SleepHistoryView()) {
                HStack {
                    Image(systemName: "bed.double.fill")
                        .font(.system(size: Theme.Typography.listRowIcon))
                        .foregroundStyle(Theme.interactiveSecondary)
                        .frame(width: Theme.Dimensions.iconFrameMD, height: Theme.Dimensions.iconFrameMD)

                    VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                        Text("Sleep")
                            .font(Theme.Font.subheadline)
                            .foregroundStyle(Theme.textPrimary)
                        Text(recovery.sleepHours > 0
                            ? String(
                                format: "%.1f hrs · %.0f%% efficiency",
                                recovery.sleepHours, recovery.sleepEfficiency
                            )
                            : "No sleep data")
                            .font(Theme.Font.caption)
                            .monospacedDigit()
                            .foregroundStyle(Theme.textSecondary)
                    }

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .stereoListGroup()
    }

    struct MetricDetailConfig {
        let icon: String
        let label: String
        let value: String
        let trend: Double?
        let trendLabel: String
        let isPercentage: Bool
        let positiveIsGood: Bool
        var showChevron: Bool = false
    }

    private func metricDetail(_ config: MetricDetailConfig) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            HStack(spacing: Theme.Spacing.space2) {
                Image(systemName: config.icon)
                    .font(.system(size: Theme.Typography.listRowIcon))
                    .foregroundColor(Theme.textSecondary)
                    .frame(width: Theme.Dimensions.iconFrameSM)

                Text(config.label)
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textSecondary)

                if config.showChevron {
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.textTertiary)
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space3) {
                Text(config.value)
                    .font(Theme.Font.title2)
                    .foregroundColor(Theme.textPrimary)

                Spacer()

                if let trend = config.trend {
                    VStack(alignment: .trailing, spacing: 2) {
                        trendBadge(trend, isPercentage: config.isPercentage, positiveIsGood: config.positiveIsGood)

                        Text(config.trendLabel)
                            .font(Theme.Font.caption)
                            .foregroundColor(Theme.textTertiary)
                    }
                }
            }
        }
        .contentShape(Rectangle())
    }

    private func trendBadge(_ trend: Double, isPercentage: Bool, positiveIsGood: Bool) -> some View {
        let isPositive = trend >= 0
        let isGood = positiveIsGood ? isPositive : !isPositive
        let absValue = abs(trend)
        let color = isGood ? Theme.success : Theme.destructive
        let format = isPercentage ? String(format: "%.1f%%", absValue) : String(format: "%.0f bpm", absValue)

        return HStack(spacing: 2) {
            Image(systemName: isPositive ? "arrow.up.right" : "arrow.down.right")
                .font(.system(size: 11, weight: .semibold))
            Text((isPositive ? "+" : "-") + format)
                .font(Theme.Font.caption)
                .monospacedDigit()
        }
        .foregroundColor(color)
        .padding(.horizontal, Theme.Spacing.space2)
        .padding(.vertical, Theme.Spacing.space1)
        .background(isGood ? Theme.successFill : Theme.dangerFill)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
    }
}

// MARK: - Previews

#Preview("Ready") {
    RecoveryDetailView(
        recovery: RecoveryData(
            date: Date(),
            hrvMs: 42,
            hrvVsBaseline: 16.7,
            rhrBpm: 52,
            rhrVsBaseline: -3,
            sleepHours: 7.8,
            sleepEfficiency: 92,
            deepSleepPercent: 18,
            score: 78,
            state: .ready
        )
    )
    .preferredColorScheme(.light)
}

#Preview("Moderate") {
    RecoveryDetailView(
        recovery: RecoveryData(
            date: Date(),
            hrvMs: 32,
            hrvVsBaseline: -11.1,
            rhrBpm: 58,
            rhrVsBaseline: 3,
            sleepHours: 6.2,
            sleepEfficiency: 78,
            deepSleepPercent: 12,
            score: 58,
            state: .moderate
        )
    )
    .preferredColorScheme(.light)
}

#Preview("Recover") {
    RecoveryDetailView(
        recovery: RecoveryData(
            date: Date(),
            hrvMs: 24,
            hrvVsBaseline: -33.3,
            rhrBpm: 65,
            rhrVsBaseline: 10,
            sleepHours: 5.1,
            sleepEfficiency: 65,
            deepSleepPercent: 8,
            score: 35,
            state: .recover
        )
    )
    .preferredColorScheme(.light)
}
