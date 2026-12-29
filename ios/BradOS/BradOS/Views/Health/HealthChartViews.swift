import Charts
import SwiftUI
import BradOSCore

enum HealthChartStyle: Equatable {
    case line
    case lineWithPoints
    case bar
    case points

    var drawsLines: Bool {
        self == .line || self == .lineWithPoints
    }

    var drawsPoints: Bool {
        self == .lineWithPoints || self == .points
    }

    var supportsZeroBaseline: Bool {
        self == .bar
    }

    var lineWidth: CGFloat {
        self == .line ? 2 : 1.5
    }

    var pointSize: CGFloat {
        switch self {
        case .line: return 18
        case .lineWithPoints: return 24
        case .points: return 34
        case .bar: return 0
        }
    }
}

enum HealthChartDateAxis: Equatable {
    case day
    case month
}

struct HealthChartReference: Equatable {
    let value: Double
    let label: String
}

/// Shared Swift Charts surface used by compact metric tiles and detail views.
/// Lines are rendered per contiguous segment so missing readings are never bridged.
struct HealthMetricChart: View {
    let points: [HealthChartPlotPoint]
    let style: HealthChartStyle
    let bucket: HealthChartBucket
    let timeZone: TimeZone
    let unit: String
    let formatValue: (Double) -> String
    let xDomain: ClosedRange<Date>?
    var dateAxis: HealthChartDateAxis = .day
    var reference: HealthChartReference?
    var selectedID: Binding<String?>?
    var isCompact = false
    var accessibilityTitle = "Health chart"
    var accessibilityIdentifier: String?
    var chartHeight: CGFloat?
    @State private var rawSelectionDate: Date?

    init(
        points: [HealthChartPlotPoint],
        style: HealthChartStyle,
        bucket: HealthChartBucket,
        timeZone: TimeZone,
        unit: String,
        formatValue: @escaping (Double) -> String,
        xDomain: ClosedRange<Date>? = nil,
        dateAxis: HealthChartDateAxis = .day,
        reference: HealthChartReference? = nil,
        selectedID: Binding<String?>? = nil,
        isCompact: Bool = false,
        accessibilityTitle: String = "Health chart",
        accessibilityIdentifier: String? = nil,
        chartHeight: CGFloat? = nil
    ) {
        self.points = points
        self.style = style
        self.bucket = bucket
        self.timeZone = timeZone
        self.unit = unit
        self.formatValue = formatValue
        self.xDomain = xDomain
        self.dateAxis = dateAxis
        self.reference = reference
        self.selectedID = selectedID
        self.isCompact = isCompact
        self.accessibilityTitle = accessibilityTitle
        self.accessibilityIdentifier = accessibilityIdentifier
        self.chartHeight = chartHeight
    }

    private var observed: [HealthChartPlotPoint] {
        HealthChartPlotSeries.observedPoints(from: points)
    }

    private var selectedPoint: HealthChartPlotPoint? {
        guard let selectedID = selectedID?.wrappedValue else { return nil }
        return observed.first { $0.id == selectedID }
    }

    private var isInteractive: Bool {
        selectedID != nil
    }

    private var yDomain: ClosedRange<Double>? {
        var domainPoints = points
        if let reference {
            let date = points.first?.date ?? Date()
            domainPoints.append(HealthChartPlotPoint(
                id: "chart-reference",
                date: date,
                value: reference.value
            ))
        }
        return HealthChartPlotSeries.yDomain(
            for: domainPoints,
            includeZero: style.supportsZeroBaseline
        )
    }

    var body: some View {
        Group {
            if isInteractive {
                chart
                    .chartXSelection(value: $rawSelectionDate)
                    .onChange(of: rawSelectionDate) { _, date in
                        updateSelection(for: date)
                    }
            } else {
                chart
            }
        }
            .chartLegend(.hidden)
            .healthChartAxes(visible: !isCompact, dateAxis: dateAxis, timeZone: timeZone, formatValue: formatValue)
            .modifier(OptionalChartDomain(domain: xDomain, yDomain: yDomain))
            .modifier(InteractiveChartAccessibility(
                isInteractive: isInteractive,
                title: accessibilityTitle,
                value: accessibilityValue,
                hint: isCompact ? nil : "Adjust to inspect plotted values.",
                identifier: accessibilityIdentifier,
                onAdjust: adjustSelection
            ))
    }

    private var chart: some View {
        Chart {
            if style.drawsLines {
                lineMarks
            }
            if style.drawsPoints || (selectedPoint != nil && style.drawsLines) {
                pointMarks
            }
            if style == .bar {
                barMarks
            }
            if let reference {
                RuleMark(y: .value(reference.label, reference.value))
                    .foregroundStyle(Theme.neutral)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
            }
            if let selectedPoint, style.drawsLines {
                if let value = selectedPoint.value {
                    RuleMark(x: .value("Selected date", selectedPoint.date))
                        .foregroundStyle(Theme.divider)
                        .lineStyle(StrokeStyle(lineWidth: 1))
                    PointMark(
                        x: .value("Date", selectedPoint.date),
                        y: .value("Value", value)
                    )
                    .foregroundStyle(Theme.markerEdge)
                    .symbolSize(82)
                    PointMark(
                        x: .value("Date", selectedPoint.date),
                        y: .value("Value", value)
                    )
                    .foregroundStyle(Theme.marker)
                    .symbolSize(56)
                }
            }
            if let selectedPoint, style == .bar {
                RuleMark(x: .value("Selected date", barMarkerDate(for: selectedPoint)))
                    .foregroundStyle(Theme.markerEdge)
                    .lineStyle(StrokeStyle(lineWidth: 2))
            }
        }
        .frame(height: chartHeight ?? (isCompact ? 48 : 220))
    }

    @ChartContentBuilder
    private var lineMarks: some ChartContent {
        let segments = HealthChartPlotSeries.segments(from: points, bucket: bucket, timeZone: timeZone)
        ForEach(segments) { segment in
            ForEach(segment.points) { point in
                if let value = point.value {
                    LineMark(
                        x: .value("Date", point.date),
                        y: .value("Value", value),
                        series: .value("Segment", segment.id)
                    )
                    .foregroundStyle(Theme.interactivePrimary)
                    .lineStyle(StrokeStyle(lineWidth: style.lineWidth, lineCap: .round))
                    .interpolationMethod(.linear)
                }
            }
        }
    }

    @ChartContentBuilder
    private var pointMarks: some ChartContent {
        ForEach(observed) { point in
            if let value = point.value {
                PointMark(
                    x: .value("Date", point.date),
                    y: .value("Value", value)
                )
                .foregroundStyle(point.coverage == .partial ? Theme.neutral : Theme.interactivePrimary)
                .symbolSize(style.pointSize)
            }
        }
    }

    @ChartContentBuilder
    private var barMarks: some ChartContent {
        let chartCalendar = HealthChartPlotSeries.calendar(for: bucket, timeZone: timeZone)
        ForEach(observed) { point in
            if let value = point.value {
                BarMark(
                    x: .value(
                        "Date",
                        point.date,
                        unit: bucket.chartUnit,
                        calendar: chartCalendar
                    ),
                    y: .value("Value", value),
                    width: .ratio(isCompact ? 0.72 : 0.62)
                )
                .foregroundStyle(barColor(for: point))
                .cornerRadius(isCompact ? 1.5 : 2.5)
                if value == 0 {
                    PointMark(
                        x: .value(
                            "Date",
                            point.date,
                            unit: bucket.chartUnit,
                            calendar: chartCalendar
                        ),
                        y: .value("Value", 0)
                    )
                    .foregroundStyle(barColor(for: point))
                    .symbolSize(isCompact ? 14 : 20)
                }
            }
        }
    }

    private func barColor(for point: HealthChartPlotPoint) -> Color {
        if selectedPoint?.id == point.id { return Theme.marker }
        return point.coverage == .partial ? Theme.neutral : Theme.interactivePrimary
    }

    private func barMarkerDate(for point: HealthChartPlotPoint) -> Date {
        guard let endDate = point.endDate, endDate > point.date else { return point.date }
        return point.date.addingTimeInterval(endDate.timeIntervalSince(point.date) / 2)
    }

    private func updateSelection(for date: Date?) {
        guard let date,
              let nearest = HealthChartPlotSeries.nearestObserved(to: date, among: points)
        else { return }
        selectedID?.wrappedValue = nearest.id
    }

    private func adjustSelection(_ direction: AccessibilityAdjustmentDirection) {
        let offset = direction == .increment ? 1 : -1
        guard let next = HealthChartPlotSeries.adjacent(
            to: selectedID?.wrappedValue,
            offset: offset,
            among: points
        ) else { return }
        selectedID?.wrappedValue = next.id
    }

    private var accessibilityValue: String {
        if let selectedPoint, let value = selectedPoint.value {
            var parts = [selectedDateLabel(selectedPoint), "\(formatValue(value)) \(unit)"]
            if selectedPoint.isDerived {
                parts.append("derived")
            }
            if selectedPoint.coverage == .partial {
                parts.append("partial coverage")
            }
            return parts.joined(separator: ", ")
        }
        guard let first = observed.first, let last = observed.last else {
            return "No readings"
        }
        return "\(observed.count) readings from \(dateLabel(first.date)) to \(dateLabel(last.date))"
    }

    private func selectedDateLabel(_ point: HealthChartPlotPoint) -> String {
        if let endDate = point.endDate,
           endDate.timeIntervalSince(point.date) > 36 * 60 * 60 {
            let inclusiveEnd = endDate.addingTimeInterval(-0.001)
            return "\(dateLabel(point.date)) to \(dateLabel(inclusiveEnd))"
        }
        return dateLabel(point.date)
    }

    private func dateLabel(_ date: Date) -> String {
        let formatter = HealthHistoryDates.dateFormatter("EEEE, MMMM d, yyyy", timeZone: timeZone)
        return formatter.string(from: date)
    }
}

private struct OptionalChartDomain: ViewModifier {
    let domain: ClosedRange<Date>?
    let yDomain: ClosedRange<Double>?

    func body(content: Content) -> some View {
        if let domain, let yDomain {
            content
                .chartXScale(domain: domain)
                .chartYScale(domain: yDomain)
        } else if let domain {
            content.chartXScale(domain: domain)
        } else if let yDomain {
            content.chartYScale(domain: yDomain)
        } else {
            content
        }
    }
}

private struct InteractiveChartAccessibility: ViewModifier {
    let isInteractive: Bool
    let title: String
    let value: String
    let hint: String?
    let identifier: String?
    let onAdjust: (AccessibilityAdjustmentDirection) -> Void

    func body(content: Content) -> some View {
        if isInteractive {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(title)
                .accessibilityValue(value)
                .accessibilityHint(hint ?? "")
                .accessibilityAdjustableAction(onAdjust)
                .accessibilityIdentifier(identifier ?? "")
        } else {
            content
                .accessibilityHidden(true)
        }
    }
}

private extension HealthChartBucket {
    var chartUnit: Calendar.Component {
        switch self {
        case .reading: return .day
        case .day: return .day
        case .week: return .weekOfYear
        case .month: return .month
        }
    }
}

private extension View {
    @ViewBuilder
    func healthChartAxes(
        visible: Bool,
        dateAxis: HealthChartDateAxis,
        timeZone: TimeZone,
        formatValue: @escaping (Double) -> String
    ) -> some View {
        if visible {
            self
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 5)) { value in
                        AxisGridLine().foregroundStyle(Theme.divider)
                        AxisTick().foregroundStyle(Theme.divider)
                        AxisValueLabel {
                            if let date = value.as(Date.self) {
                                Text(axisLabel(date, mode: dateAxis, timeZone: timeZone))
                                    .font(Theme.Font.badge)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                        AxisGridLine().foregroundStyle(Theme.divider)
                        AxisValueLabel {
                            if let number = value.as(Double.self) {
                                Text(formatValue(number))
                                    .font(Theme.Font.badge)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                        }
                    }
                }
        } else {
            self
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
        }
    }

    private func axisLabel(_ date: Date, mode: HealthChartDateAxis, timeZone: TimeZone) -> String {
        let format = mode == .month ? "MMM" : "MMM d"
        return HealthHistoryDates.dateFormatter(format, timeZone: timeZone).string(from: date)
    }
}
