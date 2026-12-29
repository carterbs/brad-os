import Foundation
import BradOSCore

struct HealthMetricDisplayValue: Equatable, Sendable {
    let text: String
    let unit: String
    let date: Date?
    let isStale: Bool
    let contextLabel: String?

    var combinedText: String {
        unit.isEmpty ? text : "\(text) \(unit)"
    }
}

enum HealthMetricFormat {
    static func numeric(
        _ value: Double,
        precision: Int,
        locale: Locale = .current
    ) -> String {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.minimumFractionDigits = max(precision, 0)
        formatter.maximumFractionDigits = max(precision, 0)
        formatter.roundingMode = .halfUp
        return formatter.string(from: NSNumber(value: value))
            ?? String(format: "%.\(max(precision, 0))f", value)
    }

    static func value(
        _ value: Double,
        unit: String,
        precision: Int,
        locale: Locale = .current
    ) -> String {
        let number = numeric(value, precision: precision, locale: locale)
        return unit.isEmpty ? number : "\(number) \(unit)"
    }

    static func primaryValue(
        for summary: HealthMetricSummary,
        locale: Locale = .current
    ) -> HealthMetricDisplayValue? {
        if summary.metricID == .wristTemperature {
            return wristTemperatureValue(for: summary, locale: locale)
        }
        if summary.metricID.aggregation != .latestReading,
           let aggregateValue = summary.aggregateValue {
            return HealthMetricDisplayValue(
                text: numeric(aggregateValue, precision: summary.precision, locale: locale),
                unit: summary.aggregatedUnit,
                date: nil,
                isStale: summary.state == .stale,
                contextLabel: summary.aggregateLabel
            )
        }

        if let latest = summary.latest, !summary.isLatestOutsideSelectedRange {
            return displayValue(
                sample: latest,
                precision: summary.precision,
                isStale: summary.state == .stale,
                contextLabel: nil,
                locale: locale
            )
        }

        if let latestAvailable = summary.latestAvailable {
            return displayValue(
                sample: latestAvailable,
                precision: summary.precision,
                isStale: true,
                contextLabel: summary.isLatestOutsideSelectedRange
                    ? "Latest available outside this range"
                    : nil,
                locale: locale
            )
        }

        if let latest = summary.latest {
            return displayValue(
                sample: latest,
                precision: summary.precision,
                isStale: true,
                contextLabel: "Latest available outside this range",
                locale: locale
            )
        }

        return nil
    }

    static func signedNumeric(
        _ value: Double,
        precision: Int,
        locale: Locale = .current
    ) -> String {
        let rounded = roundedDifference(value, precision: precision)
        guard rounded != 0 else {
            return numeric(0, precision: precision, locale: locale)
        }
        let sign = rounded > 0 ? "+" : "−"
        return "\(sign)\(numeric(abs(rounded), precision: precision, locale: locale))"
    }

    static func comparison(
        _ comparison: HealthMetricComparison,
        unit: String,
        precision: Int,
        locale: Locale = .current
    ) -> String {
        let label = normalizedComparisonLabel(comparison.label)
        let rounded = roundedDifference(comparison.absoluteDifference, precision: precision)
        guard rounded != 0 else {
            return label.isEmpty ? "→ No change" : "→ No change \(label)"
        }
        let arrow = rounded > 0 ? "↑" : "↓"
        let signed = signedDifference(comparison.absoluteDifference, unit: unit, precision: precision, locale: locale)
        return label.isEmpty ? "\(arrow) \(signed)" : "\(arrow) \(signed) \(label)"
    }

    static func baseline(
        _ baseline: HealthMetricBaseline,
        unit: String,
        precision: Int,
        locale: Locale = .current
    ) -> String {
        let title = baseline.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let valueText = value(baseline.value, unit: unit, precision: precision, locale: locale)
        let differenceText = signedDifference(
            baseline.difference,
            unit: unit,
            precision: precision,
            locale: locale
        )
        return "\(title.isEmpty ? "Baseline" : title) \(valueText) · \(differenceText)"
    }

    static func signedDifference(
        _ difference: Double,
        unit: String,
        precision: Int,
        locale: Locale = .current
    ) -> String {
        let rounded = roundedDifference(difference, precision: precision)
        guard rounded != 0 else { return "No difference" }
        let sign = rounded > 0 ? "+" : "−"
        let number = numeric(abs(rounded), precision: precision, locale: locale)
        return unit.isEmpty ? "\(sign)\(number)" : "\(sign)\(number) \(unit)"
    }

    static func coverage(_ coverage: HealthMetricCoverage) -> String {
        switch coverage.state {
        case .unavailable:
            return "Coverage unavailable"
        case .none:
            return "No readings in range"
        case .full, .partial:
            let base: String
            if let covered = coverage.coveredDayCount,
               let requested = coverage.requestedDayCount {
                base = "\(covered) of \(requested) days covered"
            } else {
                let word = coverage.sampleCount == 1 ? "reading" : "readings"
                base = "\(coverage.sampleCount) \(word)"
            }
            return coverage.state == .partial ? "\(base) · Partial" : base
        }
    }

    static func coverageShort(_ coverage: HealthMetricCoverage) -> String {
        switch coverage.state {
        case .unavailable:
            return "Unavailable"
        case .none:
            return "No readings"
        case .full, .partial:
            if let covered = coverage.coveredDayCount,
               let requested = coverage.requestedDayCount {
                return "\(covered)/\(requested) days"
            }
            let word = coverage.sampleCount == 1 ? "reading" : "readings"
            return "\(coverage.sampleCount) \(word)"
        }
    }

    static func freshness(
        _ freshness: HealthFreshness,
        locale: Locale = .current
    ) -> String {
        let timestamp = formattedSyncTimestamp(freshness, locale: locale)
        var text: String
        switch freshness.state {
        case .fresh:
            text = timestamp.map { "Updated \($0)" } ?? "Last sync time unavailable"
        case .stale:
            text = timestamp.map { "Stale · last synced \($0)" } ?? "Stale"
        case .neverSynced:
            text = "Never synced"
        case .notEnrolled:
            text = "History sync not enabled"
        case .unavailable:
            text = "Sync unavailable"
        }

        if freshness.isBackfilling {
            let progress = freshness.backfillProgress?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let progress, !progress.isEmpty {
                text += " · Backfill \(progress)"
            } else {
                text += " · Backfilling"
            }
        }
        return text
    }

    static func sampleDate(
        _ date: Date,
        timeZone: TimeZone,
        locale: Locale = .current
    ) -> String {
        string(from: date, format: "MMM d, yyyy", timeZone: timeZone, locale: locale)
    }

    static func shortSampleDate(
        _ date: Date,
        timeZone: TimeZone,
        locale: Locale = .current
    ) -> String {
        string(from: date, format: "MMM d", timeZone: timeZone, locale: locale)
    }

    static func sampleTimestamp(
        _ date: Date,
        timeZone: TimeZone,
        locale: Locale = .current
    ) -> String {
        string(from: date, format: "MMM d, yyyy 'at' h:mm a", timeZone: timeZone, locale: locale)
    }

    static func sampleMoment(
        _ date: Date,
        timeZone: TimeZone,
        locale: Locale = .current
    ) -> String {
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        let hour = calendar.component(.hour, from: date)
        let minute = calendar.component(.minute, from: date)
        let second = calendar.component(.second, from: date)
        if hour == 0, minute == 0, second == 0 {
            return sampleDate(date, timeZone: timeZone, locale: locale)
        }
        return sampleTimestamp(date, timeZone: timeZone, locale: locale)
    }

    static func sleepDuration(minutes: Int) -> String {
        let clamped = max(minutes, 0)
        let hours = clamped / 60
        let remainder = clamped % 60
        if hours > 0 {
            return remainder > 0 ? "\(hours)h \(remainder)m" : "\(hours)h"
        }
        return "\(remainder)m"
    }

    static func plotPoints(from points: [HealthChartPoint]) -> [HealthChartPlotPoint] {
        points.map { point in
            HealthChartPlotPoint(
                id: point.id,
                date: point.date,
                value: point.value,
                coverage: point.isPartial ? .partial : .full,
                sourceName: point.sourceLabel,
                note: point.accessibilityLabel,
                unit: point.unit,
                endDate: point.endDate,
                sampleCount: point.sampleCount,
                isDerived: point.isDerived,
                connectsToPrevious: point.connectsToPrevious
            )
        }
    }

    static func chartBucket(for points: [HealthChartPoint]) -> HealthChartBucket {
        let granularities = Set(points.map(\.granularity))
        if granularities == [.month] { return .month }
        if granularities == [.week] { return .week }
        if granularities == [.day] { return .day }
        return .reading
    }

    static func chartStyle(for metricID: HealthMetricID) -> HealthChartStyle {
        switch metricID {
        case .sleep, .steps, .walkingMinutes:
            return .bar
        default:
            return .lineWithPoints
        }
    }

    static func dateAxis(for range: HealthTimeRange) -> HealthChartDateAxis {
        switch range {
        case .oneWeek, .oneMonth, .threeMonths:
            return .day
        case .sixMonths, .oneYear:
            return .month
        }
    }

    static func stateMessage(for state: HealthMetricDisplayState) -> String? {
        switch state {
        case .available, .knownZero:
            return nil
        case .loading:
            return "Loading…"
        case .partial:
            return "Partial coverage"
        case .stale:
            return "Latest available reading is outside this range"
        case .empty:
            return "No readings in this range"
        case .notEnrolled:
            return "Health history is not enabled"
        case .unavailable:
            return "Health data is unavailable"
        case .failed:
            return "Could not load this metric"
        }
    }

    private static func displayValue(
        sample: HealthMetricSample,
        precision: Int,
        isStale: Bool,
        contextLabel: String?,
        locale: Locale
    ) -> HealthMetricDisplayValue {
        HealthMetricDisplayValue(
            text: numeric(sample.value, precision: precision, locale: locale),
            unit: sample.unit,
            date: sample.date,
            isStale: isStale,
            contextLabel: contextLabel
        )
    }

    private static func wristTemperatureValue(
        for summary: HealthMetricSummary,
        locale: Locale
    ) -> HealthMetricDisplayValue? {
        let sample: HealthMetricSample?
        let isStale: Bool
        if let latest = summary.latest, !summary.isLatestOutsideSelectedRange {
            sample = latest
            isStale = summary.state == .stale
        } else {
            sample = summary.latestAvailable ?? summary.latest
            isStale = sample != nil
        }
        guard let sample else { return nil }

        if let baseline = summary.baseline {
            return HealthMetricDisplayValue(
                text: signedNumeric(
                    baseline.difference,
                    precision: summary.precision,
                    locale: locale
                ),
                unit: summary.unit,
                date: sample.date,
                isStale: isStale,
                contextLabel: "vs 28-night same-device median"
            )
        }
        return HealthMetricDisplayValue(
            text: numeric(sample.value, precision: summary.precision, locale: locale),
            unit: summary.unit,
            date: sample.date,
            isStale: isStale,
            contextLabel: "Absolute reading · deviation unavailable"
        )
    }

    private static func roundedDifference(_ difference: Double, precision: Int) -> Double {
        let factor = pow(10, Double(max(precision, 0)))
        return (difference * factor).rounded(.toNearestOrAwayFromZero) / factor
    }

    private static func normalizedComparisonLabel(_ rawLabel: String) -> String {
        let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return "" }
        return label.lowercased().hasPrefix("vs") ? label : "vs \(label)"
    }

    private static func formattedSyncTimestamp(
        _ freshness: HealthFreshness,
        locale: Locale
    ) -> String? {
        let date = freshness.lastSyncedAt
            ?? freshness.lastSyncedAtString.flatMap(HealthHistoryDates.parseInstant)
        guard let date else { return nil }
        let timeZone = TimeZone(identifier: freshness.reportingTimeZoneIdentifier) ?? .current
        return sampleTimestamp(date, timeZone: timeZone, locale: locale)
    }

    private static func string(
        from date: Date,
        format: String,
        timeZone: TimeZone,
        locale: Locale
    ) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter.string(from: date)
    }
}
