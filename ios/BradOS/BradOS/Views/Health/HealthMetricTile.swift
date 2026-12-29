import SwiftUI
import BradOSCore

/// Interactive metric tile with its own navigation route to the generalized detail.
struct HealthMetricTile: View {
    let model: HealthExplorerModel
    let metric: HealthMetricID

    private var detail: HealthMetricDetail? {
        model.detail(for: metric)
    }

    var body: some View {
        NavigationLink {
            HealthMetricDetailView(model: model, metric: metric)
        } label: {
            if let detail {
                HealthMetricTileContent(
                    summary: detail.summary,
                    window: model.window,
                    timeZone: model.reportingTimeZone,
                    chartPoints: detail.summary.chartPoints
                )
            } else {
                HealthMetricTilePlaceholder(
                    metric: metric,
                    isLoading: isLoading
                )
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint("Opens \(metric.title) details")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("health.metricTile.\(metric.rawValue)")
    }

    private var accessibilityLabel: String {
        guard let detail else {
            return "\(metric.title). \(isLoading ? "Loading" : "No data available")"
        }
        return HealthMetricTileContent(
            summary: detail.summary,
            window: model.window,
            timeZone: model.reportingTimeZone,
            chartPoints: detail.summary.chartPoints
        ).accessibilityDescription
    }

    private var isLoading: Bool {
        model.isLoading || model.state == .idle || model.state == .loading
    }
}

private struct HealthMetricTilePlaceholder: View {
    let metric: HealthMetricID
    let isLoading: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            HStack(alignment: .top, spacing: Theme.Spacing.space2) {
                Text(metric.shortTitle)
                    .font(Theme.Font.detail)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
            }
            if isLoading {
                HStack(spacing: Theme.Spacing.space2) {
                    ProgressView().controlSize(.small).tint(Theme.textSecondary)
                    Text("Loading")
                        .font(Theme.Font.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                }
                .frame(minHeight: 38)
            } else {
                Text("No data available")
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 38, alignment: .leading)
            }
            HealthChartPlaceholder(message: isLoading ? "Loading chart" : "No chart data")
        }
        .padding(.horizontal, Theme.Spacing.space3)
        .padding(.vertical, Theme.Spacing.space2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(Theme.divider, lineWidth: 1)
        )
    }
}
