import SwiftUI
import Charts
import BradOSCore

/// Unified history view for HRV and RHR metrics (replaces HRVHistoryView & RHRHistoryView)
struct HealthMetricHistoryView: View {
    @EnvironmentObject private var healthKit: HealthKitService
    @EnvironmentObject private var syncService: HealthSyncBridge
    @State private var viewModel: HealthMetricHistoryViewModel
    @State private var selectedDate: Date?

    private var metric: HealthMetric { viewModel.metric }

    private var syncMetric: HealthSyncMetric? {
        switch metric {
        case .hrv: .hrv
        case .rhr: .rhr
        default: nil
        }
    }

    init(_ metric: HealthMetric) {
        _viewModel = State(initialValue: HealthMetricHistoryViewModel(metric))
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.space6) {
                if viewModel.isLoading && viewModel.allHistory.isEmpty {
                    loadingState
                } else {
                    currentValueSection
                    sourceAndDerivedSection

                    if let error = viewModel.error {
                        statusNotice(error)
                    }
                    if let syncMetric,
                       let localIssue = syncService.latestReport.localIssue(
                        for: syncMetric,
                        setupStatus: healthKit.setupStatus
                    ) {
                        let message = viewModel.allHistory.isEmpty
                            ? localIssue
                            : "\(localIssue). Saved history remains visible."
                        statusNotice(message)
                    }

                    if !viewModel.history.isEmpty {
                        trendChart
                    }
                }
            }
            .padding(Theme.Spacing.space5)
        }
        .background(AppBackground().ignoresSafeArea())
        .navigationTitle(metric.navigationTitle)
        .navigationBarTitleDisplayMode(.large)
        .toolbarBackground(.hidden, for: .navigationBar)
        .task {
            await viewModel.loadData()
        }
    }

    // MARK: - Loading State

    @ViewBuilder
    private var loadingState: some View {
        VStack(spacing: Theme.Spacing.space4) {
            ProgressView()
                .tint(Theme.textSecondary)
            Text("Loading \(metric.chartLabel) data...")
                .font(Theme.Font.subheadline)
                .foregroundStyle(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, Theme.Spacing.space8)
    }

    // MARK: - Current Value Section

    @ViewBuilder
    private var currentValueSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            SectionHeader(title: metric.currentSectionTitle)

            HStack {
                if let value = viewModel.currentValue {
                    if metric.iconBeforeValue {
                        metricIcon(color: metric.color)
                    }
                    Text(String(format: "%.\(metric.precision)f", value))
                        .font(Theme.Font.title)
                        .monospacedDigit()
                        .foregroundStyle(Theme.textPrimary)
                    Text(metric.unit)
                        .font(Theme.Font.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                    if !metric.iconBeforeValue {
                        metricIcon(color: metric.color)
                    }
                } else {
                    metricIcon(color: Theme.textTertiary)
                    Text(metric.noDataText)
                        .font(Theme.Font.subheadline)
                        .foregroundStyle(Theme.textSecondary)
                }
                Spacer()
            }
            .padding(Theme.Spacing.space4)
            .frame(minHeight: Theme.Dimensions.listRowMinHeight)
            .daymarkListGroup()
        }
    }

    @ViewBuilder
    private var sourceAndDerivedSection: some View {
        if metric.isAppleHealthHistoryMetric {
            VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
                if let latest = latestMeasurement {
                    if let source = latest.sourceName, !source.isEmpty {
                        Text("Source: \(source)")
                            .font(Theme.Font.caption)
                            .foregroundColor(Theme.textSecondary)
                    }
                    if let derived = latest.context?.derived, derived {
                        Text("Derived from a paired weigh-in from the same source")
                            .font(Theme.Font.caption)
                            .foregroundColor(Theme.warning)
                    } else if latest.recordType == .leanBodyMassKg {
                        Text("Direct scale measurement")
                            .font(Theme.Font.caption)
                            .foregroundColor(Theme.textSecondary)
                    }
                    if let method = latest.context?.vo2MaxMethod {
                        Text("Apple cardio fitness method: \(method). Separate from the BradOS cycling VO2 estimate.")
                            .font(Theme.Font.caption)
                            .foregroundColor(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if latest.recordType == .vo2Max {
                        Text("Apple cardio fitness is shown separately from the BradOS cycling VO2 estimate.")
                            .font(Theme.Font.caption)
                            .foregroundColor(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let workoutId = latest.context?.workoutSampleId {
                        Text("Linked to workout \(workoutId.prefix(8))")
                            .font(Theme.Font.caption)
                            .foregroundColor(Theme.textTertiary)
                    }
                }
                if metric == .wristTemperature {
                    if let deviation = viewModel.latestWristTemperatureDeviation {
                        Text(String(
                            format: "BradOS deviation from prior 28-night median: %+.2f °C",
                            deviation
                        ))
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.textSecondary)
                    } else {
                        Text("BradOS deviation unavailable: needs 7 prior nights from the same Watch source (have \(viewModel.wristTemperatureBaselineNightCount)).")
                            .font(Theme.Font.caption)
                            .foregroundColor(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("Absolute temperature is shown separately from the BradOS rolling-median deviation.")
                        .font(Theme.Font.caption)
                        .foregroundColor(Theme.textTertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Spacing.space4)
            .daymarkListGroup()
        }
    }

    private var latestMeasurement: DiscreteMeasurementRecord? {
        guard metric.isAppleHealthHistoryMetric else { return nil }
        if metric == .respiratoryRate || metric == .wristTemperature {
            return nil
        }
        return viewModel.measurementRecords.last
    }

    private func metricIcon(color: Color) -> some View {
        Image(systemName: metric.icon)
            .font(.system(.title3))
            .foregroundStyle(color)
    }

    // MARK: - Trend Chart

    @ViewBuilder
    private var trendChart: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            HStack {
                SectionHeader(title: metric.trendTitle)
                Spacer()
                HStack(spacing: Theme.Spacing.space1) {
                    ForEach(HealthChartRange.allCases, id: \.self) { range in
                        FilterChip(
                            title: range.rawValue,
                            isSelected: viewModel.selectedRange == range
                        ) {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                viewModel.selectedRange = range
                            }
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: Theme.Spacing.space3) {
                // Selected point detail
                if let selectedDate,
                   let nearest = nearestPoint(to: selectedDate) {
                    HStack(spacing: Theme.Spacing.space2) {
                        Text(nearest.date, format: .dateTime.month(.abbreviated).day())
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.textSecondary)
                        Text(String(format: "%.\(metric.precision)f \(metric.unit)", nearest.value))
                            .font(Theme.Font.caption)
                            .fontWeight(.semibold)
                            .monospacedDigit()
                            .foregroundStyle(metric.color)
                    }
                    .transition(.opacity)
                }

                Chart {
                    // Actual data points
                    ForEach(viewModel.history) { point in
                        PointMark(
                            x: .value("Date", point.date),
                            y: .value(metric.chartLabel, point.value)
                        )
                        .foregroundStyle(metric.color.opacity(0.5))
                        .symbolSize(20)
                    }

                    // 7-day smoothed average line (legacy daily metrics only).
                    // Apple Health sparse readings are plotted as actual dated points
                    // with gaps preserved and no interpolation between readings.
                    if !metric.isAppleHealthHistoryMetric {
                        ForEach(viewModel.smoothedHistory) { point in
                            LineMark(
                                x: .value("Date", point.date),
                                y: .value(metric.chartLabel, point.value)
                            )
                            .foregroundStyle(metric.color)
                            .interpolationMethod(.catmullRom)
                            .lineStyle(StrokeStyle(lineWidth: 2))
                        }
                    }

                    // Selection indicator
                    if let selectedDate,
                       let nearest = nearestPoint(to: selectedDate) {
                        RuleMark(x: .value("Selected", nearest.date))
                            .foregroundStyle(Theme.textSecondary.opacity(0.4))
                            .lineStyle(StrokeStyle(lineWidth: 1))

                        PointMark(
                            x: .value("Selected", nearest.date),
                            y: .value(metric.chartLabel, nearest.value)
                        )
                        .foregroundStyle(metric.color)
                        .symbolSize(50)

                        PointMark(
                            x: .value("Selected", nearest.date),
                            y: .value(metric.chartLabel, nearest.value)
                        )
                        .foregroundStyle(Theme.Background.surface)
                        .symbolSize(20)
                    }
                }
                .chartYScale(domain: viewModel.chartYDomain)
                .chartYAxis {
                    AxisMarks(position: .leading) { _ in
                        AxisValueLabel()
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .chartXAxis {
                    if metric.isAppleHealthHistoryMetric {
                        AxisMarks(values: .automatic) { _ in
                            AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                                .font(Theme.Font.caption)
                                .foregroundStyle(Theme.textTertiary)
                        }
                    } else {
                        AxisMarks(values: .stride(by: .month, count: 2)) { _ in
                            AxisValueLabel(format: .dateTime.month(.abbreviated))
                                .font(Theme.Font.caption)
                                .foregroundStyle(Theme.textTertiary)
                        }
                    }
                }
                .frame(height: 200)
                .chartOverlay { chart in
                    GeometryReader { geo in
                        Rectangle()
                            .fill(.clear)
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { value in
                                        guard let plotFrame = chart.plotFrame else { return }
                                        let origin = geo[plotFrame].origin
                                        let x = value.location.x - origin.x
                                        if let date: Date = chart.value(atX: x) {
                                            selectedDate = date
                                        }
                                    }
                                    .onEnded { _ in
                                        selectedDate = nil
                                    }
                            )
                    }
                }

                // Legend
                HStack(spacing: Theme.Spacing.space4) {
                    HStack(spacing: Theme.Spacing.space1) {
                        Circle()
                            .fill(metric.color.opacity(0.5))
                            .frame(width: 6, height: 6)
                        Text("Daily")
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.textTertiary)
                    }

                    if !metric.isAppleHealthHistoryMetric {
                        HStack(spacing: Theme.Spacing.space1) {
                            RoundedRectangle(cornerRadius: 1)
                                .fill(metric.color)
                                .frame(width: 16, height: 2)
                            Text("7-Day Avg")
                                .font(Theme.Font.caption)
                                .foregroundStyle(Theme.textTertiary)
                        }
                    } else {
                        Text("Dated readings only — gaps are not interpolated")
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
            }
            .daymarkSection()
        }
    }

    // MARK: - Helpers

    private func nearestPoint(to date: Date) -> HealthMetricChartPoint? {
        viewModel.history.min(by: {
            abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date))
        })
    }

    private func statusNotice(_ message: String) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.space2) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(.caption))
                .foregroundStyle(Theme.warning)
            Text(message)
                .font(Theme.Font.caption)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.Spacing.space1)
    }
}

// MARK: - Previews

#Preview("HRV") {
    NavigationStack {
        HealthMetricHistoryView(.hrv)
    }
    .environmentObject(HealthKitManager())
    .environmentObject(HealthKitSyncService(healthKitManager: HealthKitManager()))
    .preferredColorScheme(.light)
}

#Preview("RHR") {
    NavigationStack {
        HealthMetricHistoryView(.rhr)
    }
    .environmentObject(HealthKitManager())
    .environmentObject(HealthKitSyncService(healthKitManager: HealthKitManager()))
    .preferredColorScheme(.light)
}
