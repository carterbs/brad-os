import SwiftUI
import BradOSCore

struct HealthMetricDetailSummarySection: View {
    let detail: HealthMetricDetail
    let window: HealthRangeWindow
    var onRetry: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var summary: HealthMetricSummary { detail.summary }
    private var display: HealthMetricDisplayValue? {
        HealthMetricFormat.primaryValue(for: summary)
    }

    private var heading: String {
        if display?.isStale == true {
            return "Latest available"
        }
        if summary.metricID.aggregation != .latestReading {
            return "Range summary"
        }
        return "Latest reading"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: heading)
            VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
                if let display {
                    displayContent(display)
                } else {
                    unavailableContent
                }
                if summary.metricID == .sleep {
                    lastNightContext
                }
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
    }

    @ViewBuilder
    private func displayContent(_ display: HealthMetricDisplayValue) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    valueText(display)
                    unitText(display)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space2) {
                        valueText(display)
                        unitText(display)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        valueText(display)
                        unitText(display)
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)

        if let context = display.contextLabel,
           !context.isEmpty,
           !(display.isStale && context == "Latest available outside this range") {
            Text(context)
                .font(Theme.Font.subheadline)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let date = display.date {
            Text(HealthMetricFormat.sampleTimestamp(date, timeZone: window.timeZone))
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
        } else if summary.metricID.aggregation != .latestReading {
            Text(window.displayLabel())
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
        }
        if display.isStale {
            Label("Latest available outside this range", systemImage: "clock.badge.exclamationmark")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.warning)
        }
        if summary.coverage.state != .full {
            Text(HealthMetricFormat.coverage(summary.coverage))
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textTertiary)
        }
        if summary.metricID == .wristTemperature {
            wristTemperatureContext
        }
    }

    @ViewBuilder
    private var unavailableContent: some View {
        if summary.state == .loading {
            HStack(spacing: Theme.Spacing.space2) {
                ProgressView().controlSize(.small).tint(Theme.textSecondary)
                Text("Loading \(summary.metricID.title.lowercased())")
                    .font(Theme.Font.subheadline)
                    .foregroundStyle(Theme.textSecondary)
            }
        } else {
            Text(HealthMetricFormat.stateMessage(for: summary.state) ?? "No readings in this range")
                .font(Theme.Font.subheadline)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if case .failed = summary.state, let onRetry = onRetry {
                Button("Try again", action: onRetry)
                    .buttonStyle(SecondaryButtonStyle())
                    .accessibilityIdentifier("health.metric.retry")
            }
        }
    }

    @ViewBuilder
    private var wristTemperatureContext: some View {
        if summary.baseline != nil,
           let sample = summary.latest ?? summary.latestAvailable {
            Divider().background(Theme.divider)
            HealthDetailValueRow(
                title: "Absolute reading",
                value: HealthMetricFormat.value(
                    sample.value,
                    unit: sample.unit,
                    precision: summary.precision
                )
            )
        }
    }

    @ViewBuilder
    private var lastNightContext: some View {
        let latest = detail.sleepNights.sorted { $0.dateString > $1.dateString }.first
        Divider().background(Theme.divider)
        if let latest {
            HealthDetailValueRow(
                title: latest.isComplete ? "Last night" : "Last night (incomplete)",
                value: latest.totalSleepMinutes > 0
                    ? HealthMetricFormat.sleepDuration(minutes: latest.totalSleepMinutes)
                    : "Unavailable"
            )
            Text(HealthMetricFormat.sampleDate(latest.date, timeZone: window.timeZone))
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
        } else {
            Text("Last night is unavailable in this range")
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private func valueText(_ display: HealthMetricDisplayValue) -> some View {
        Text(display.text)
            .font(Theme.Font.timerCompact)
            .monospacedDigit()
            .foregroundStyle(Theme.textPrimary)
    }

    private func unitText(_ display: HealthMetricDisplayValue) -> some View {
        Text(display.unit)
            .font(Theme.Font.subheadline)
            .foregroundStyle(Theme.textSecondary)
    }
}

struct HealthMetricDetailComparisonSection: View {
    let detail: HealthMetricDetail

    private var baseline: HealthMetricBaseline? {
        detail.baseline ?? detail.summary.baseline
    }

    private var comparison: HealthMetricComparison? {
        detail.comparison ?? detail.summary.comparison
    }

    var body: some View {
        if let resolvedBaseline = baseline {
            baselineSection(resolvedBaseline)
            if let resolvedComparison = comparison, resolvedComparison.kind != .baseline {
                comparisonSection(resolvedComparison)
            }
        } else if let resolvedComparison = comparison {
            comparisonSection(resolvedComparison)
        }
    }

    private func baselineSection(_ baseline: HealthMetricBaseline) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Baseline")
            VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
                HealthDetailValueRow(
                    title: baseline.label,
                    value: HealthMetricFormat.value(
                        baseline.value,
                        unit: comparisonUnit,
                        precision: detail.summary.precision
                    )
                )
                HealthDetailValueRow(
                    title: "Difference",
                    value: HealthMetricFormat.signedDifference(
                        baseline.difference,
                        unit: comparisonUnit,
                        precision: detail.summary.precision
                    )
                )
                if let percent = baseline.percentDifference {
                    HealthDetailValueRow(
                        title: "Percent difference",
                        value: "\(HealthMetricFormat.signedNumeric(percent, precision: 1))%"
                    )
                }
                if let note = baselineNote(baseline), !note.isEmpty {
                    Text(note)
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(Theme.Spacing.space4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .stereoListGroup()
        }
    }

    private func comparisonSection(_ comparison: HealthMetricComparison) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Comparison")
            VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
                Text(HealthMetricFormat.comparison(
                    comparison,
                    unit: comparisonUnit,
                    precision: detail.summary.precision
                ))
                .font(Theme.Font.headline)
                .foregroundStyle(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                if let start = comparison.referenceStartDate,
                   let end = comparison.referenceEndDate {
                    Text("Reference period \(HealthMetricFormat.sampleDate(start, timeZone: referenceTimeZone)) – \(HealthMetricFormat.sampleDate(end, timeZone: referenceTimeZone))")
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(Theme.Spacing.space4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .stereoListGroup()
            .accessibilityElement(children: .combine)
        }
    }

    private var referenceTimeZone: TimeZone {
        TimeZone(identifier: detail.provenance.freshness.reportingTimeZoneIdentifier) ?? .current
    }

    private var comparisonUnit: String {
        detail.summary.metricID.aggregation == .latestReading
            ? detail.summary.unit
            : detail.summary.aggregatedUnit
    }

    private func baselineNote(_ baseline: HealthMetricBaseline) -> String? {
        if detail.metricID == .wristTemperature,
           let note = detail.supplementary.first?.note,
           !note.isEmpty {
            return note
        }
        return baseline.sourceNote
    }
}

struct HealthMetricDetailChartSection: View {
    let detail: HealthMetricDetail
    let window: HealthRangeWindow
    @Binding var selectedPointID: String?

    private var filteredPoints: [HealthChartPoint] {
        detail.chartPoints
            .filter { overlapsCurrentRange($0) }
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date < rhs.date }
                return lhs.id < rhs.id
            }
    }

    private var plotPoints: [HealthChartPlotPoint] {
        HealthMetricFormat.plotPoints(from: filteredPoints)
    }

    private var observedPlotPoints: [HealthChartPlotPoint] {
        HealthChartPlotSeries.observedPoints(from: plotPoints)
    }

    private var selectedPoint: HealthChartPlotPoint? {
        guard let selectedPointID else { return nil }
        return observedPlotPoints.first { $0.id == selectedPointID }
    }

    private var chartSignature: String {
        let ids = filteredPoints.map(\.id).joined(separator: "|")
        return "\(window.current.startDay)|\(window.current.endDay)|\(ids)"
    }

    private var chartUnit: String {
        filteredPoints.first?.unit ?? detail.summary.unit
    }

    private var reference: HealthChartReference? {
        guard let baseline = detail.baseline ?? detail.summary.baseline else { return nil }
        return HealthChartReference(value: baseline.value, label: baseline.label)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: "Trend")
            Text(chartDescription)
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if filteredPoints.isEmpty {
                HealthChartPlaceholder(message: emptyChartMessage, height: 180)
            } else {
                if let selectedPoint {
                    selectedReadout(selectedPoint)
                }
                chart
            }
        }
        .onAppear { ensureSelection() }
        .onChange(of: chartSignature) { _, _ in ensureSelection() }
    }

    private var chart: some View {
        HealthMetricChart(
            points: plotPoints,
            style: HealthMetricFormat.chartStyle(for: detail.metricID),
            bucket: HealthMetricFormat.chartBucket(for: filteredPoints),
            timeZone: window.timeZone,
            unit: chartUnit,
            formatValue: { HealthMetricFormat.numeric($0, precision: detail.summary.precision) },
            xDomain: HealthChartPlotSeries.chartXDomain(
                for: filteredPoints,
                window: window
            ),
            dateAxis: HealthMetricFormat.dateAxis(for: window.range),
            reference: reference,
            selectedID: $selectedPointID,
            isCompact: false,
            accessibilityTitle: "\(detail.metricID.title) chart",
            accessibilityIdentifier: "health.metric.chart.\(detail.metricID.rawValue)"
        )
    }

    private var chartDescription: String {
        let isBar = HealthMetricFormat.chartStyle(for: detail.metricID) == .bar
        guard let granularity = filteredPoints.first?.granularity else {
            return "Individual dated readings. Lines break where readings are missing."
        }
        switch granularity {
        case .day:
            return isBar
                ? "Daily values. Observed zeroes are marked at the baseline; missing days are left blank."
                : "Daily readings. Lines break where readings are missing."
        case .week:
            return isBar
                ? "Weekly averages. Observed zeroes are marked at the baseline; missing weeks are left blank."
                : "Weekly averages. Each mark covers the week starting at its date; missing weeks are not connected."
        case .month:
            return isBar
                ? "Monthly averages. Observed zeroes are marked at the baseline; missing months are left blank."
                : "Monthly averages. Each mark covers one calendar month."
        case .reading:
            return "Individual dated readings. Lines break where readings are missing."
        }
    }

    private var emptyChartMessage: String {
        if let message = HealthMetricFormat.stateMessage(for: detail.summary.state) {
            return message
        }
        return "No chart data in this range"
    }

    private func selectedReadout(_ point: HealthChartPlotPoint) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space2) {
                    selectedDateText(point)
                    Spacer(minLength: Theme.Spacing.space2)
                    selectedTags(point)
                }
                VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                    selectedDateText(point)
                    selectedTags(point)
                }
            }
            if let value = point.value {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space1) {
                    Text(HealthMetricFormat.numeric(
                        value,
                        precision: detail.summary.precision
                    ))
                    .font(Theme.Font.headline)
                    .monospacedDigit()
                    .foregroundStyle(Theme.textPrimary)
                    Text(point.unit ?? chartUnit)
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            if let source = point.sourceName, !source.isEmpty {
                Text("Source: \(source)")
                    .font(Theme.Font.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(Theme.Spacing.space3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Background.deep)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.md, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("health.metric.selectedReading")
    }

    private func selectedDateText(_ point: HealthChartPlotPoint) -> some View {
        Text(selectionDateLabel(point))
            .font(Theme.Font.caption)
            .foregroundStyle(Theme.textSecondary)
    }

    @ViewBuilder
    private func selectedTags(_ point: HealthChartPlotPoint) -> some View {
        if point.isDerived { HealthTag(title: "Derived", tone: .info) }
        if point.coverage == .partial { HealthTag(title: "Partial", tone: .warning) }
    }

    private func selectionDateLabel(_ point: HealthChartPlotPoint) -> String {
        if let endDate = point.endDate,
           endDate.timeIntervalSince(point.date) > 36 * 60 * 60 {
            let inclusiveEnd = endDate.addingTimeInterval(-0.001)
            return "\(HealthMetricFormat.sampleDate(point.date, timeZone: window.timeZone)) – \(HealthMetricFormat.sampleDate(inclusiveEnd, timeZone: window.timeZone))"
        }
        return HealthMetricFormat.sampleMoment(point.date, timeZone: window.timeZone)
    }

    private func ensureSelection() {
        if let selectedPointID = selectedPointID,
           observedPlotPoints.contains(where: { $0.id == selectedPointID }) {
            return
        }
        selectedPointID = observedPlotPoints.last?.id
    }

    private func overlapsCurrentRange(_ point: HealthChartPoint) -> Bool {
        HealthChartPlotSeries.chartPointOverlaps(point, bounds: window.current)
    }
}

struct HealthMetricDetailSupplementarySection: View {
    let readings: [HealthMetricSupplementaryReading]
    let metricID: HealthMetricID
    let timeZone: TimeZone

    var body: some View {
        if metricID != .wristTemperature, !readings.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
                SectionHeader(title: "Additional readings")
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(readings.enumerated()), id: \.offset) { index, reading in
                        if index > 0 { Divider().background(Theme.divider) }
                        VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                            HealthDetailValueRow(
                                title: reading.label,
                                value: HealthMetricFormat.value(
                                    reading.value,
                                    unit: reading.unit,
                                    precision: metricID.precision
                                )
                            )
                            if let date = reading.date {
                                Text(HealthMetricFormat.sampleMoment(date, timeZone: timeZone))
                                    .font(Theme.Font.caption)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                            if let note = reading.note, !note.isEmpty {
                                Text(note)
                                    .font(Theme.Font.caption)
                                    .foregroundStyle(Theme.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(Theme.Spacing.space4)
                    }
                }
                .stereoListGroup()
            }
        }
    }
}

struct HealthMetricDetailContent: View {
    let detail: HealthMetricDetail
    let window: HealthRangeWindow
    var onRetry: (() -> Void)?
    @State private var selectedPointID: String?

    init(
        detail: HealthMetricDetail,
        window: HealthRangeWindow,
        onRetry: (() -> Void)? = nil
    ) {
        self.detail = detail
        self.window = window
        self.onRetry = onRetry
    }

    private var historyNotes: [String] {
        var notes: [String] = []
        if let note = detail.summary.note, !note.isEmpty {
            notes.append(note)
        }
        if let coverageNote = detail.coverage.note,
           !coverageNote.isEmpty,
           coverageNote != detail.summary.note {
            notes.append(coverageNote)
        }
        return notes
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space6) {
            HealthRangeBoundsLabel(window: window)
            HealthMetricDetailSummarySection(
                detail: detail,
                window: window,
                onRetry: onRetry
            )
            HealthMetricDetailComparisonSection(detail: detail)
            HealthMetricDetailChartSection(
                detail: detail,
                window: window,
                selectedPointID: $selectedPointID
            )
            HealthMetricDetailSupplementarySection(
                readings: detail.supplementary,
                metricID: detail.metricID,
                timeZone: window.timeZone
            )
            if let composition = detail.bodyComposition {
                HealthBodyCompositionBreakdownView(
                    composition: composition,
                    timeZone: window.timeZone
                )
            }
            datedHistorySection
            HealthCategoryNotesView(notes: historyNotes)
            HealthMetricProvenanceSection(
                provenance: detail.provenance,
                coverage: detail.coverage
            )
            HealthLegacyDestinationLink(metric: detail.metricID)
        }
    }

    @ViewBuilder
    private var datedHistorySection: some View {
        if detail.metricID == .sleep, !detail.sleepNights.isEmpty {
            HealthSleepNightList(nights: detail.sleepNights, timeZone: window.timeZone)
        } else {
            HealthMetricDatedSampleList(
                samples: detail.samples,
                metricID: detail.metricID,
                timeZone: window.timeZone
            )
        }
    }
}
