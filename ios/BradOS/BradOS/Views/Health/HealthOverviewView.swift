import SwiftUI
import BradOSCore

struct HealthOverviewView: View {
    let model: HealthExplorerModel
    let onEditPins: () -> Void
    let onSelectTraining: () -> Void
    let onOpenHistory: () -> Void
    let onOpenSource: () -> Void
    let onRetry: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if let overview = model.overviewData {
            content(overview)
        } else if model.isLoading || model.state == .loading || model.state == .idle {
            LoadingView(message: "Loading health overview…")
                .frame(minHeight: 280)
        } else if case .failed(let message) = model.state {
            ErrorStateView(message: message, retryAction: onRetry)
        } else {
            EmptyStateView(
                iconName: "heart.text.square",
                title: "No health data",
                message: model.errorMessage ?? "No health data is available for this range.",
                buttonTitle: "Try Again",
                buttonAction: onRetry
            )
        }
    }

    private func content(_ overview: HealthOverviewData) -> some View {
        LazyVStack(spacing: Theme.Spacing.space4) {
            if case .failed(let message) = overview.state {
                overviewFailureCard(message)
            }
            pinnedSection
            trainingSummaryCard(overview)
            latestActivitySection(overview)
            sourceSection(overview)
            if !overview.notes.isEmpty {
                HealthCategoryNotesView(notes: overview.notes)
            }
        }
    }

    private var pinnedSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            HStack(spacing: Theme.Spacing.space2) {
                Text("Pinned")
                    .font(Theme.Font.section)
                    .foregroundColor(Theme.textPrimary)
                Spacer(minLength: Theme.Spacing.space2)
                Button("Edit", action: onEditPins)
                    .font(Theme.Font.button)
                    .foregroundColor(Theme.interactivePrimary)
                    .frame(minHeight: Theme.Dimensions.tapMin)
                    .buttonStyle(.plain)
                    .accessibilityLabel("Edit pinned metrics")
                    .accessibilityIdentifier("health.pins.edit")
            }
            if model.pins.isEmpty {
                emptyPinsCard
            } else {
                HealthMetricGrid {
                    ForEach(model.pins) { metric in
                        HealthMetricTile(model: model, metric: metric)
                    }
                }
                .accessibilityIdentifier("health.overview.pins")
            }
        }
    }

    private var emptyPinsCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            Text("No pinned metrics")
                .font(Theme.Font.headline)
                .foregroundColor(Theme.textPrimary)
            Text("Add weight, sleep, HRV, resting heart rate, or another supported metric.")
                .font(Theme.Font.subheadline)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Add pins", action: onEditPins)
                .buttonStyle(SecondaryButtonStyle())
                .accessibilityIdentifier("health.pins.add")
        }
        .padding(Theme.Spacing.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(Theme.divider, lineWidth: 1)
        )
    }

    private func trainingSummaryCard(_ overview: HealthOverviewData) -> some View {
        Button(action: onSelectTraining) {
            VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
                HStack(spacing: Theme.Spacing.space2) {
                    Text("Training")
                        .font(Theme.Font.section)
                        .foregroundColor(Theme.textPrimary)
                    Spacer(minLength: Theme.Spacing.space2)
                    Text("View")
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.interactivePrimary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.textTertiary)
                        .accessibilityHidden(true)
                }
                if let summary = overview.trainingSummary {
                    trainingSummaryMetrics(summary, window: overview.window)
                } else {
                    Text("Training summary unavailable")
                        .font(Theme.Font.subheadline)
                        .foregroundColor(Theme.textSecondary)
                }
            }
            .padding(Theme.Spacing.space3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.Background.surface)
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                    .stroke(Theme.divider, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            HealthOverviewPresentation.trainingSummaryAccessibilityLabel(
                overview.trainingSummary,
                window: overview.window
            )
        )
        .accessibilityIdentifier("health.overview.training")
    }

    private func trainingSummaryMetrics(
        _ summary: HealthTrainingSummaryData,
        window: HealthRangeWindow
    ) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.space3))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Theme.Spacing.space4))
        return VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Current streak")
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.textSecondary)
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space1) {
                        Text("\(summary.currentStreak)")
                            .font(Theme.Font.timerCompact)
                            .monospacedDigit()
                            .foregroundColor(Theme.textPrimary)
                        Text(summary.currentStreak == 1 ? "session" : "sessions")
                            .font(Theme.Font.caption)
                            .foregroundColor(Theme.textSecondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Period adherence")
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.textSecondary)
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space2) {
                        Text(HealthTrainingPresentation.adherenceSummary(summary))
                            .font(Theme.Font.headline)
                            .foregroundColor(Theme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let percent = HealthTrainingPresentation.adherencePercent(summary) {
                            Text(percent)
                                .font(Theme.Font.headline)
                                .monospacedDigit()
                                .foregroundColor(Theme.textPrimary)
                        }
                    }
                    Text(window.displayLabel())
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.textTertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if summary.pendingCount > 0 || summary.isDelayed {
                HStack(spacing: Theme.Spacing.space2) {
                    if summary.pendingCount > 0 {
                        HealthTag(title: "\(summary.pendingCount) pending · no credit", tone: .warning)
                    }
                    if summary.isDelayed {
                        HealthTag(title: "Sync delayed", tone: .warning)
                    }
                }
            }
        }
    }

    private func latestActivitySection(_ overview: HealthOverviewData) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            HStack(spacing: Theme.Spacing.space2) {
                Text("Latest activity")
                    .font(Theme.Font.section)
                    .foregroundColor(Theme.textPrimary)
                Spacer(minLength: Theme.Spacing.space2)
                Button("History", action: onOpenHistory)
                    .font(Theme.Font.button)
                    .foregroundColor(Theme.interactivePrimary)
                    .frame(minHeight: Theme.Dimensions.tapMin)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("health.overview.history")
            }
            if let activity = overview.latestActivity {
                Button(action: onOpenHistory) {
                    HealthTrainingActivityRow(
                        activity: activity,
                        timeZone: overview.window.timeZone
                    )
                    .background(Theme.Background.surface)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                            .stroke(Theme.divider, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("health.overview.latestActivity")
            } else {
                Text("No reconciled recorded activity in this range")
                    .font(Theme.Font.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .padding(Theme.Spacing.space4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: Theme.Dimensions.listRowMinHeight)
                    .stereoListGroup()
            }
        }
    }

    private func sourceSection(_ overview: HealthOverviewData) -> some View {
        Button(action: onOpenSource) {
            HStack(alignment: .top, spacing: Theme.Spacing.space3) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: Theme.Typography.iconSM, weight: .semibold))
                    .foregroundColor(freshnessTint(overview.freshness))
                    .frame(width: 24, height: 24)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Source & freshness")
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.textSecondary)
                    Text(sourceSummaryLabel(overview))
                        .font(Theme.Font.headline)
                        .foregroundColor(Theme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(HealthOverviewPresentation.freshnessDetail(
                        overview.freshness,
                        timeZone: overview.window.timeZone
                    ))
                    .font(Theme.Font.caption)
                    .foregroundColor(Theme.textTertiary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Theme.Spacing.space2)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(Theme.Spacing.space4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.Background.surface)
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                    .stroke(Theme.divider, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            HealthOverviewPresentation.sourceAccessibilityLabel(
                freshness: overview.freshness,
                coverage: overview.coverage,
                timeZone: overview.window.timeZone
            )
        )
        .accessibilityIdentifier("health.overview.source")
    }

    private func overviewFailureCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            Label("Some health data could not be loaded", systemImage: "exclamationmark.triangle")
                .font(Theme.Font.headline)
                .foregroundColor(Theme.destructive)
            Text(message)
                .font(Theme.Font.caption)
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Try again", action: onRetry)
                .buttonStyle(SecondaryButtonStyle())
        }
        .padding(Theme.Spacing.space4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(Theme.divider, lineWidth: 1)
        )
    }

    private func sourceSummaryLabel(_ overview: HealthOverviewData) -> String {
        switch overview.state {
        case .unavailable:
            return "Health data unavailable"
        case .notEnrolled:
            return "Health history not enabled"
        case .loading:
            return "Loading health data"
        case .available, .partial, .empty, .failed:
            break
        }
        let freshness = HealthOverviewPresentation.freshnessTitle(overview.freshness)
        let coverage = HealthOverviewPresentation.coverageLabel(overview.coverage)
        return "\(freshness) · \(coverage)"
    }

    private func freshnessTint(_ freshness: HealthFreshness?) -> Color {
        guard let freshness else { return Theme.textSecondary }
        switch freshness.state {
        case .fresh: return Theme.success
        case .stale, .notEnrolled, .unavailable: return Theme.warning
        case .neverSynced: return Theme.textSecondary
        }
    }
}
