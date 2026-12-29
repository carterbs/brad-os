import SwiftUI
import BradOSCore

struct HealthMetricGrid<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private let content: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: Theme.Spacing.space3) {
            content()
        }
    }

    private var columns: [GridItem] {
        if dynamicTypeSize.isAccessibilitySize {
            return [GridItem(.flexible(), spacing: Theme.Spacing.space3)]
        }
        return [GridItem(.adaptive(minimum: 150), spacing: Theme.Spacing.space3)]
    }
}

struct HealthChartPlaceholder: View {
    let message: String
    var height: CGFloat = 48

    var body: some View {
        Text(message)
            .font(Theme.Font.caption)
            .foregroundStyle(Theme.textTertiary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, Theme.Spacing.space2)
            .frame(maxWidth: .infinity, minHeight: height)
            .background(Theme.Background.deep)
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.CornerRadius.sm, style: .continuous)
                    .stroke(Theme.divider, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            )
            .accessibilityHidden(true)
    }
}

struct HealthDetailValueRow: View {
    let title: String
    let value: String
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                    titleText
                    valueText
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space2) {
                        titleText
                        Spacer(minLength: Theme.Spacing.space2)
                        valueText
                    }
                    VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                        titleText
                        valueText
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var titleText: some View {
        Text(title)
            .font(Theme.Font.subheadline)
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var valueText: some View {
        Text(value)
            .font(Theme.Font.headline)
            .monospacedDigit()
            .foregroundStyle(Theme.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct HealthTag: View {
    enum Tone {
        case neutral
        case warning
        case info
    }

    let title: String
    var tone: Tone = .neutral

    var body: some View {
        Text(title)
            .font(Theme.Font.badge)
            .foregroundStyle(foreground)
            .padding(.horizontal, Theme.Spacing.space2)
            .padding(.vertical, 3)
            .background(background)
            .clipShape(Capsule(style: .continuous))
    }

    private var foreground: Color {
        switch tone {
        case .neutral: return Theme.neutral
        case .warning: return Theme.warning
        case .info: return Theme.info
        }
    }

    private var background: Color {
        switch tone {
        case .neutral: return Theme.neutralFill
        case .warning: return Theme.warningFill
        case .info: return Theme.infoFill
        }
    }
}

struct HealthMetricTileContent: View {
    let summary: HealthMetricSummary
    let window: HealthRangeWindow?
    let timeZone: TimeZone
    var chartPoints: [HealthChartPoint]?
    var descriptor: String?
    var showsChart = true
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var display: HealthMetricDisplayValue? {
        HealthMetricFormat.primaryValue(for: summary)
    }

    private var plotPoints: [HealthChartPlotPoint] {
        HealthMetricFormat.plotPoints(from: chartPoints ?? summary.chartPoints)
    }

    private var hasObservedChartData: Bool {
        !HealthChartPlotSeries.observedPoints(from: plotPoints).isEmpty
    }

    private var stateMessage: String? {
        HealthMetricFormat.stateMessage(for: summary.state)
    }

    private var contextCaption: String? {
        guard let display else {
            return summary.coverage.state == .partial ? "Partial coverage" : nil
        }
        if display.isStale {
            let date = display.date.map {
                HealthMetricFormat.sampleDate($0, timeZone: timeZone)
            }
            return date.map { "Stale · \($0)" } ?? "Stale"
        }
        if summary.metricID.aggregation != .latestReading {
            let label = compactAggregateLabel
            return "\(label) · \(HealthMetricFormat.coverageShort(summary.coverage))\(partialSuffix)"
        }
        if let context = display.contextLabel, !context.isEmpty {
            return "\(context)\(partialSuffix)"
        }
        if let descriptor = resolvedDescriptor {
            if let date = display.date {
                return "\(descriptor) · \(HealthMetricFormat.shortSampleDate(date, timeZone: timeZone))\(partialSuffix)"
            }
            return "\(descriptor)\(partialSuffix)"
        }
        if let date = display.date {
            return "\(HealthMetricFormat.sampleDate(date, timeZone: timeZone))\(partialSuffix)"
        }
        if summary.coverage.state != .full {
            return "\(HealthMetricFormat.coverageShort(summary.coverage))\(partialSuffix)"
        }
        return nil
    }

    private var comparisonCaption: String? {
        if summary.metricID == .wristTemperature, let baseline = summary.baseline {
            let baselineText = HealthMetricFormat.value(
                baseline.value,
                unit: summary.unit,
                precision: summary.precision
            )
            return "Baseline \(baselineText)"
        }
        if let comparison = summary.comparison {
            return HealthMetricFormat.comparison(
                comparison,
                unit: comparisonUnit,
                precision: summary.precision
            )
        }
        if let baseline = summary.baseline {
            return HealthMetricFormat.baseline(
                baseline,
                unit: comparisonUnit,
                precision: summary.precision
            )
        }
        return nil
    }

    var accessibilityDescription: String {
        var parts = [summary.metricID.title]
        if let display {
            parts.append("\(display.text) \(display.unit)")
            if display.isStale {
                parts.append("stale")
            }
            if let context = display.contextLabel {
                parts.append(context)
            }
        } else if let stateMessage {
            parts.append(stateMessage)
        }
        if let descriptor = resolvedDescriptor, !descriptor.isEmpty {
            parts.append(descriptor)
        }
        if let date = display?.date {
            parts.append(HealthMetricFormat.sampleMoment(date, timeZone: timeZone))
        } else if let window {
            parts.append(window.displayLabel())
        }
        if let comparisonCaption {
            parts.append(comparisonCaption)
        }
        if summary.coverage.state == .partial {
            parts.append(HealthMetricFormat.coverage(summary.coverage))
        }
        return parts.joined(separator: ". ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
            header
            valueSection
            if let contextCaption {
                contextLine(contextCaption)
            }
            if let comparisonCaption {
                Text(comparisonCaption)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if showsChart {
                chartSection
            }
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

    private var header: some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space2) {
            Text(summary.metricID.shortTitle)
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
    }

    @ViewBuilder
    private var valueSection: some View {
        if let display {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 0) {
                        tileValueText(display)
                        tileUnitText(display)
                    }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space1) {
                            tileValueText(display)
                            tileUnitText(display)
                        }
                        VStack(alignment: .leading, spacing: 0) {
                            tileValueText(display)
                            tileUnitText(display)
                        }
                    }
                }
            }
            .accessibilityElement(children: .combine)
        } else if summary.state == .loading {
            HStack(spacing: Theme.Spacing.space2) {
                ProgressView().controlSize(.small).tint(Theme.textSecondary)
                Text("Loading")
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.textSecondary)
            }
            .frame(minHeight: 38)
        } else {
            Text(stateMessage ?? "No readings")
                .font(Theme.Font.subheadline)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 38, alignment: .leading)
        }
    }

    @ViewBuilder
    private func contextLine(_ text: String) -> some View {
        if display?.isStale == true {
            Label(text, systemImage: "clock.badge.exclamationmark")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.warning)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(text)
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var chartSection: some View {
        if hasObservedChartData {
            HealthMetricChart(
                points: plotPoints,
                style: HealthMetricFormat.chartStyle(for: summary.metricID),
                bucket: HealthMetricFormat.chartBucket(for: chartPoints ?? summary.chartPoints),
                timeZone: timeZone,
                unit: comparisonUnit,
                formatValue: { HealthMetricFormat.numeric($0, precision: summary.precision) },
                xDomain: chartDomain,
                isCompact: true
            )
        } else {
            HealthChartPlaceholder(
                message: summary.state == .loading ? "Loading chart" : "No chart data"
            )
        }
    }

    private var chartDomain: ClosedRange<Date>? {
        guard let window else { return nil }
        return HealthChartPlotSeries.chartXDomain(
            for: chartPoints ?? summary.chartPoints,
            window: window
        )
    }

    private var comparisonUnit: String {
        summary.metricID.aggregation == .latestReading
            ? summary.unit
            : summary.aggregatedUnit
    }

    private var partialSuffix: String {
        summary.coverage.state == .partial ? " · Partial" : ""
    }

    private var compactAggregateLabel: String {
        switch summary.metricID {
        case .sleep:
            return "Avg/night"
        case .steps, .walkingMinutes:
            return "Avg/day"
        default:
            return summary.aggregateLabel ?? "Range average"
        }
    }

    private func tileValueText(_ display: HealthMetricDisplayValue) -> some View {
        Text(display.text)
            .font(Theme.Font.timerCompact)
            .monospacedDigit()
            .foregroundStyle(Theme.textPrimary)
    }

    private func tileUnitText(_ display: HealthMetricDisplayValue) -> some View {
        Text(display.unit)
            .font(Theme.Font.caption)
            .foregroundStyle(Theme.textSecondary)
    }

    private var resolvedDescriptor: String? {
        if let descriptor, !descriptor.isEmpty {
            return descriptor
        }
        switch summary.metricID {
        case .bodyFat:
            return summary.sourceSummary ?? "Scale measurement"
        case .leanMass:
            let isDerived = summary.latest?.isDerived == true
                || summary.latestAvailable?.isDerived == true
            return isDerived ? "Derived paired weigh-in" : "Direct scale measurement"
        case .cardioFitness:
            return "Apple Health measure"
        case .cyclingVO2Max:
            return "Cycling-derived estimate"
        case .heartRateRecovery:
            return "One-minute post-workout"
        default:
            return nil
        }
    }
}

struct HealthCategoryNotesView: View {
    let notes: [String]

    private var uniqueNotes: [String] {
        var seen = Set<String>()
        return notes.compactMap { raw in
            let note = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !note.isEmpty, seen.insert(note).inserted else { return nil }
            return note
        }
    }

    var body: some View {
        if !uniqueNotes.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
                SectionHeader(title: "Coverage notes")
                ForEach(uniqueNotes, id: \.self) { note in
                    HStack(alignment: .top, spacing: Theme.Spacing.space2) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Theme.info)
                            .accessibilityHidden(true)
                        Text(note)
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

struct HealthLegacyDestinationLink: View {
    let metric: HealthMetricID

    var body: some View {
        switch metric {
        case .weight:
            NavigationLink(destination: WeightGoalView()) {
                destinationRow(
                    title: "Log weight & weight goal",
                    subtitle: "Manual entry, goal tracking and full weight history"
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("health.legacy.weight")
        case .sleep:
            NavigationLink(destination: SleepHistoryView()) {
                destinationRow(
                    title: "Sleep stages history",
                    subtitle: "Full sleep history with duration and stage breakdown"
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("health.legacy.sleep")
        default:
            EmptyView()
        }
    }

    private func destinationRow(title: String, subtitle: String) -> some View {
        HStack(spacing: Theme.Spacing.space3) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.Font.headline)
                    .foregroundStyle(Theme.textPrimary)
                Text(subtitle)
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Theme.Spacing.space2)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textTertiary)
                .accessibilityHidden(true)
        }
        .padding(Theme.Spacing.space4)
        .frame(maxWidth: .infinity, minHeight: Theme.Dimensions.listRowMinHeight, alignment: .leading)
        .background(Theme.Background.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous)
                .stroke(Theme.divider, lineWidth: 1)
        )
        .contentShape(Rectangle())
    }
}
