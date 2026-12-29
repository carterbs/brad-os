import Foundation
import BradOSCore

/// View-ready chart datum. Core reducers own aggregation and normalization;
/// this type only carries the plotted value and its presentation state.
struct HealthChartPlotPoint: Identifiable, Equatable, Sendable {
    let id: String
    let date: Date
    let value: Double?
    let coverage: HealthCoverageState
    let sourceName: String?
    let note: String?
    let unit: String?
    let endDate: Date?
    let sampleCount: Int
    let isDerived: Bool
    let connectsToPrevious: Bool

    init(
        id: String,
        date: Date,
        value: Double?,
        coverage: HealthCoverageState = .full,
        sourceName: String? = nil,
        note: String? = nil,
        unit: String? = nil,
        endDate: Date? = nil,
        sampleCount: Int = 1,
        isDerived: Bool = false,
        connectsToPrevious: Bool = true
    ) {
        self.id = id
        self.date = date
        self.value = value
        self.coverage = coverage
        self.sourceName = sourceName
        self.note = note
        self.unit = unit
        self.endDate = endDate
        self.sampleCount = sampleCount
        self.isDerived = isDerived
        self.connectsToPrevious = connectsToPrevious
    }

    var isObserved: Bool {
        value != nil && coverage != .none
    }
}

struct HealthChartPlotSegment: Identifiable, Equatable, Sendable {
    let id: String
    let points: [HealthChartPlotPoint]
}

enum HealthChartBucket: Equatable, Sendable {
    case reading
    case day
    case week
    case month
}

enum HealthChartPlotSeries {
    static func observedPoints(from points: [HealthChartPlotPoint]) -> [HealthChartPlotPoint] {
        points
            .filter(\.isObserved)
            .sorted(by: pointOrder)
    }

    static func segments(
        from points: [HealthChartPlotPoint],
        bucket: HealthChartBucket,
        timeZone: TimeZone
    ) -> [HealthChartPlotSegment] {
        let observed = observedPoints(from: points)
        guard let first = observed.first else { return [] }

        let calendar = calendar(for: bucket, timeZone: timeZone)
        var segments: [[HealthChartPlotPoint]] = [[first]]
        for point in observed.dropFirst() {
            if let previous = segments.last?.last,
               point.connectsToPrevious,
               areAdjacent(previous.date, point.date, bucket: bucket, calendar: calendar) {
                segments[segments.count - 1].append(point)
            } else {
                segments.append([point])
            }
        }

        return segments.map { segment in
            HealthChartPlotSegment(id: "segment-\(segment[0].id)", points: segment)
        }
    }

    static func nearestObserved(
        to target: Date,
        among points: [HealthChartPlotPoint]
    ) -> HealthChartPlotPoint? {
        let observed = observedPoints(from: points)
        if let containing = observed.first(where: { point in
            guard let endDate = point.endDate, endDate > point.date else { return false }
            return target >= point.date && target < endDate
        }) {
            return containing
        }
        return observed.min { lhs, rhs in
            let lhsDistance = distance(from: target, to: lhs)
            let rhsDistance = distance(from: target, to: rhs)
            if lhsDistance == rhsDistance {
                return lhs.date < rhs.date
            }
            return lhsDistance < rhsDistance
        }
    }

    static func adjacent(
        to id: String?,
        offset: Int,
        among points: [HealthChartPlotPoint]
    ) -> HealthChartPlotPoint? {
        let observed = observedPoints(from: points)
        guard !observed.isEmpty else { return nil }
        guard let id, let currentIndex = observed.firstIndex(where: { $0.id == id }) else {
            return offset >= 0 ? observed.first : observed.last
        }
        let nextIndex = min(max(currentIndex + offset, 0), observed.count - 1)
        return observed[nextIndex]
    }

    static func chartPointOverlaps(
        _ point: HealthChartPoint,
        bounds: HealthDateBounds
    ) -> Bool {
        let end = max(point.endDate, point.date.addingTimeInterval(1))
        return point.date < bounds.endExclusive && end > bounds.start
    }

    static func chartXDomain(
        for points: [HealthChartPoint],
        window: HealthRangeWindow
    ) -> ClosedRange<Date> {
        guard !points.isEmpty else {
            return window.current.start...window.current.endExclusive
        }
        let first = points.map(\.date).min() ?? window.current.start
        let lastEnd = points
            .map { max($0.endDate, $0.date) }
            .max() ?? window.current.endExclusive
        let start = min(window.current.start, first)
        let end = max(window.current.endExclusive, lastEnd)
        return start...end
    }

    static func calendar(
        for bucket: HealthChartBucket,
        timeZone: TimeZone
    ) -> Calendar {
        var calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        if bucket == .week {
            calendar.firstWeekday = 2
        }
        return calendar
    }

    static func yDomain(
        for points: [HealthChartPlotPoint],
        includeZero: Bool,
        minimumSpan: Double = 1
    ) -> ClosedRange<Double>? {
        let values = observedPoints(from: points).compactMap(\.value)
        guard let minValue = values.min(), let maxValue = values.max() else { return nil }

        let minimumSpan = max(minimumSpan, 0.001)
        if includeZero {
            var lower = min(0, minValue)
            var upper = max(0, maxValue)
            let currentSpan = upper - lower
            let padding = max(
                max(currentSpan * 0.08, abs(upper) * 0.02),
                minimumSpan * 0.2
            )
            if maxValue <= 0, minValue < 0 {
                lower -= padding
            } else {
                upper += padding
            }
            if upper - lower < minimumSpan {
                upper = lower + minimumSpan
            }
            return lower...upper
        }

        let rawSpan = maxValue - minValue
        let span = max(rawSpan, minimumSpan)
        let padding = max(span * 0.12, (span - rawSpan) / 2)
        return (minValue - padding)...(maxValue + padding)
    }

    private static func pointOrder(_ lhs: HealthChartPlotPoint, _ rhs: HealthChartPlotPoint) -> Bool {
        if lhs.date != rhs.date { return lhs.date < rhs.date }
        return lhs.id < rhs.id
    }

    private static func distance(
        from target: Date,
        to point: HealthChartPlotPoint
    ) -> TimeInterval {
        let end = max(point.endDate ?? point.date, point.date)
        if target < point.date {
            return point.date.timeIntervalSince(target)
        }
        if target >= end {
            return target.timeIntervalSince(end)
        }
        return 0
    }

    private static func areAdjacent(
        _ lhs: Date,
        _ rhs: Date,
        bucket: HealthChartBucket,
        calendar: Calendar
    ) -> Bool {
        switch bucket {
        case .reading:
            return true
        case .day:
            let left = calendar.startOfDay(for: lhs)
            let right = calendar.startOfDay(for: rhs)
            let dayGap = calendar.dateComponents([.day], from: left, to: right).day ?? 0
            return dayGap >= 0 && dayGap <= 1
        case .week:
            let left = calendar.dateInterval(of: .weekOfYear, for: lhs)?.start ?? lhs
            let right = calendar.dateInterval(of: .weekOfYear, for: rhs)?.start ?? rhs
            let dayGap = calendar.dateComponents([.day], from: left, to: right).day ?? 0
            return dayGap >= 0 && dayGap <= 7
        case .month:
            let left = calendar.dateComponents([.year, .month], from: lhs)
            let right = calendar.dateComponents([.year, .month], from: rhs)
            guard let leftYear = left.year, let rightYear = right.year,
                  let leftMonth = left.month, let rightMonth = right.month else { return false }
            let monthGap = (rightYear * 12 + rightMonth) - (leftYear * 12 + leftMonth)
            return monthGap >= 0 && monthGap <= 1
        }
    }
}
