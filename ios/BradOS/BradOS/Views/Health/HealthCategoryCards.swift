import SwiftUI
import BradOSCore

struct HealthSleepSummaryCard: View {
    let model: HealthExplorerModel
    let data: HealthRecoveryData
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var window: HealthRangeWindow { data.window }
    private var chartPoints: [HealthChartPoint] {
        data.sleep.chartPoints
            .filter { window.current.contains($0.date) }
            .sorted { $0.date < $1.date }
    }

    private var plotPoints: [HealthChartPlotPoint] {
        HealthMetricFormat.plotPoints(from: chartPoints)
    }

    private var averageValue: Double? {
        data.averageSleepHours ?? data.sleep.summary.aggregateValue
    }

    var body: some View {
        VStack(spacing: 0) {
            NavigationLink {
                HealthMetricDetailView(model: model, metric: .sleep)
            } label: {
                cardContent
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint("Opens sleep details, chart and stages")
            .accessibilityIdentifier("health.sleep.card")

            Divider().background(Theme.divider)

            NavigationLink(destination: SleepHistoryView()) {
                legacyRow(
                    title: "Sleep stages history",
                    subtitle: "Open full sleep history and stage breakdown"
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("health.sleep.legacy")
        }
        .background(Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(Theme.divider, lineWidth: 1)
        )
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            HStack(alignment: .firstTextBaseline) {
                Text("Sleep")
                    .font(Theme.Font.section)
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)
            }
            sleepMetrics
            chartContent
        }
        .padding(Theme.Spacing.space4)
        .contentShape(Rectangle())
    }

    private var sleepMetrics: some View {
        let layout: AnyLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.space3))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Theme.Spacing.space4))
        return layout {
            averageMetric
            if !dynamicTypeSize.isAccessibilitySize {
                Divider().frame(height: 54).background(Theme.divider)
            }
            lastNightMetric
        }
    }

    private var averageMetric: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Average nightly")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
            if let averageValue {
                Text(HealthMetricFormat.value(averageValue, unit: "hrs", precision: 1))
                    .font(Theme.Font.timerCompact)
                    .monospacedDigit()
                    .foregroundStyle(Theme.textPrimary)
                Text("\(data.averageSleepNightCount) recorded \(data.averageSleepNightCount == 1 ? "night" : "nights")")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textTertiary)
            } else {
                Text("Unavailable")
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var lastNightMetric: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Last night")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
            if let lastNight = data.lastNight {
                Text(lastNight.totalSleepMinutes > 0
                    ? HealthMetricFormat.sleepDuration(minutes: lastNight.totalSleepMinutes)
                    : "Unavailable")
                    .font(Theme.Font.timerCompact)
                    .monospacedDigit()
                    .foregroundStyle(Theme.textPrimary)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Theme.Spacing.space1) { lastNightMetadata(lastNight) }
                    VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                        lastNightMetadata(lastNight)
                    }
                }
            } else {
                Text("Unavailable")
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func lastNightMetadata(_ night: HealthSleepNight) -> some View {
        Text(HealthMetricFormat.sampleDate(night.date, timeZone: window.timeZone))
            .font(Theme.Font.caption)
            .foregroundStyle(Theme.textTertiary)
        if !night.isComplete {
            HealthTag(title: "Incomplete", tone: .warning)
        }
    }

    @ViewBuilder
    private var chartContent: some View {
        if plotPoints.isEmpty {
            HealthChartPlaceholder(
                message: data.lastNight == nil
                    ? "No sleep nights in this range"
                    : "No completed sleep nights in this range",
                height: 140
            )
        } else {
            HealthMetricChart(
                points: plotPoints,
                style: .bar,
                bucket: .day,
                timeZone: window.timeZone,
                unit: "hrs",
                formatValue: { HealthMetricFormat.numeric($0, precision: 1) },
                xDomain: HealthChartPlotSeries.chartXDomain(
                    for: chartPoints,
                    window: window
                ),
                dateAxis: HealthMetricFormat.dateAxis(for: window.range),
                isCompact: false,
                chartHeight: 150
            )
        }
    }

    private var accessibilityLabel: String {
        var parts = ["Sleep"]
        if let averageValue {
            parts.append("Average nightly \(HealthMetricFormat.value(averageValue, unit: "hrs", precision: 1)) across \(data.averageSleepNightCount) recorded nights")
        } else {
            parts.append("Average nightly unavailable")
        }
        if let lastNight = data.lastNight {
            let incomplete = lastNight.isComplete ? "" : ", incomplete"
            let duration = lastNight.totalSleepMinutes > 0
                ? HealthMetricFormat.sleepDuration(minutes: lastNight.totalSleepMinutes)
                : "duration unavailable"
            parts.append("Last night \(duration)\(incomplete) on \(HealthMetricFormat.sampleDate(lastNight.date, timeZone: window.timeZone))")
        } else {
            parts.append("Last night unavailable")
        }
        parts.append(window.displayLabel())
        return parts.joined(separator: ". ")
    }

    private func legacyRow(title: String, subtitle: String) -> some View {
        HStack(spacing: Theme.Spacing.space3) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.interactivePrimary)
                Text(subtitle)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Theme.Spacing.space2)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.textTertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Theme.Spacing.space4)
        .padding(.vertical, Theme.Spacing.space3)
        .frame(maxWidth: .infinity, minHeight: Theme.Dimensions.tapMin, alignment: .leading)
        .contentShape(Rectangle())
    }
}

struct HealthWeightSummaryCard: View {
    let model: HealthExplorerModel
    let data: HealthBodyData

    private var summary: HealthMetricSummary { data.weight.summary }
    private var display: HealthMetricDisplayValue? {
        HealthMetricFormat.primaryValue(for: summary)
    }
    private var window: HealthRangeWindow { data.window }
    private var chartPoints: [HealthChartPoint] {
        data.weight.chartPoints
            .filter { window.current.contains($0.date) }
            .sorted { $0.date < $1.date }
    }
    private var plotPoints: [HealthChartPlotPoint] {
        HealthMetricFormat.plotPoints(from: chartPoints)
    }

    var body: some View {
        VStack(spacing: 0) {
            NavigationLink {
                HealthMetricDetailView(model: model, metric: .weight)
            } label: {
                cardContent
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityHint("Opens body weight details and chart")
            .accessibilityIdentifier("health.weight.card")

            Divider().background(Theme.divider)

            NavigationLink(destination: WeightGoalView()) {
                legacyRow(
                    title: "Log weight & weight goal",
                    subtitle: "Manual entry, goal tracking and full history"
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("health.weight.legacy")
        }
        .background(Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(Theme.divider, lineWidth: 1)
        )
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
            HStack(alignment: .firstTextBaseline) {
                Text("Body weight")
                    .font(Theme.Font.section)
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)
            }
            if let display {
                valueRow(display)
                if let date = display.date {
                    Text(HealthMetricFormat.sampleMoment(date, timeZone: window.timeZone))
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
                if display.isStale {
                    Label("Latest available outside this range", systemImage: "clock.badge.exclamationmark")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.warning)
                }
            } else {
                Text(HealthMetricFormat.stateMessage(for: summary.state) ?? "No weight readings in this range")
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.textSecondary)
            }
            if let comparisonCaption {
                Text(comparisonCaption)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            chartContent
        }
        .padding(Theme.Spacing.space4)
        .contentShape(Rectangle())
    }

    private func valueRow(_ display: HealthMetricDisplayValue) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space2) {
            Text(display.text)
                .font(Theme.Font.timerCompact)
                .monospacedDigit()
                .foregroundStyle(Theme.textPrimary)
            Text(display.unit)
                .font(Theme.Font.subheadline)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var comparisonCaption: String? {
        if let comparison = summary.comparison {
            return HealthMetricFormat.comparison(
                comparison,
                unit: summary.unit,
                precision: summary.precision
            )
        }
        if let baseline = summary.baseline {
            return HealthMetricFormat.baseline(
                baseline,
                unit: summary.unit,
                precision: summary.precision
            )
        }
        return nil
    }

    @ViewBuilder
    private var chartContent: some View {
        if plotPoints.isEmpty {
            HealthChartPlaceholder(message: "No weight chart data in this range", height: 140)
        } else {
            HealthMetricChart(
                points: plotPoints,
                style: .lineWithPoints,
                bucket: HealthMetricFormat.chartBucket(for: chartPoints),
                timeZone: window.timeZone,
                unit: summary.unit,
                formatValue: { HealthMetricFormat.numeric($0, precision: summary.precision) },
                xDomain: HealthChartPlotSeries.chartXDomain(
                    for: chartPoints,
                    window: window
                ),
                dateAxis: HealthMetricFormat.dateAxis(for: window.range),
                isCompact: false,
                chartHeight: 150
            )
        }
    }

    private var accessibilityLabel: String {
        var parts = ["Body weight"]
        if let display {
            parts.append("\(display.text) \(display.unit)")
            if let date = display.date {
                parts.append(HealthMetricFormat.sampleMoment(date, timeZone: window.timeZone))
            }
            if display.isStale {
                parts.append("stale")
            }
        } else {
            parts.append("No weight reading in this range")
        }
        if let comparisonCaption {
            parts.append(comparisonCaption)
        }
        parts.append(window.displayLabel())
        return parts.joined(separator: ". ")
    }

    private func legacyRow(title: String, subtitle: String) -> some View {
        HStack(spacing: Theme.Spacing.space3) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.interactivePrimary)
                Text(subtitle)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Theme.Spacing.space2)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.textTertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Theme.Spacing.space4)
        .padding(.vertical, Theme.Spacing.space3)
        .frame(maxWidth: .infinity, minHeight: Theme.Dimensions.tapMin, alignment: .leading)
        .contentShape(Rectangle())
    }
}
