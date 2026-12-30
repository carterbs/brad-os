import Foundation

struct HealthExplorerSnapshot: Sendable {
    let window: HealthRangeWindow
    let now: Date
    let status: HealthHistorySyncStatus?
    let accessState: HealthHistoryAccessState
    let dailyMovement: [DailyMovementRecord]
    let workouts: [ImportedWorkoutRecord]
    let measurements: [DiscreteMeasurementRecord]
    let overnightVitals: [OvernightVitalsRecord]
    let legacyActivities: [LegacyActivityProjection]
    let hrv: [HRVHistoryEntry]
    let rhr: [RHRHistoryEntry]
    let sleep: [SleepHistoryEntry]
    let weight: [HealthWeightRecord]
    let recoveryBaseline: HealthRecoveryBaseline?
    let trainingSummary: HealthTrainingSummary?
    let trainingCalendar: HealthTrainingCalendar?
    let trainingSummaryState: HealthSourceState?
    let trainingCalendarState: HealthSourceState?
    let cyclingVO2Max: [HealthCyclingVO2MaxRecord]
    let sourceStates: [HealthSourceKind: HealthSourceState]
    let freshness: HealthFreshness
    let notes: [String]

    func sourceState(_ source: HealthSourceKind) -> HealthSourceState {
        sourceStates[source] ?? .available
    }
}

enum HealthExplorerFreshnessReducer {
    static let staleAfter: TimeInterval = 48 * 60 * 60

    static func make(
        status: HealthHistorySyncStatus?,
        accessState: HealthHistoryAccessState,
        now: Date,
        timeZone: TimeZone
    ) -> HealthFreshness {
        let lastSyncedAt = status?.lastSuccessfulCommitAt.flatMap(HealthHistoryDates.parseInstant)
        let backfillProgress = status?.groups.values
            .compactMap(\.progress)
            .first { !$0.isEmpty }
        let sourceSummary = status == nil
            ? "Apple Health history status unavailable"
            : "Apple Health · \(timeZone.identifier)"
        return HealthFreshness(
            state: freshnessState(
                status: status,
                accessState: accessState,
                lastSyncedAt: lastSyncedAt,
                now: now
            ),
            lastSyncedAt: lastSyncedAt,
            lastSyncedAtString: status?.lastSuccessfulCommitAt,
            reportingTimeZoneIdentifier: timeZone.identifier,
            sourceSummary: sourceSummary,
            isBackfilling: backfillProgress != nil,
            backfillProgress: backfillProgress,
            coverageNotes: coverageNotes(status: status)
        )
    }

    private static func freshnessState(
        status: HealthHistorySyncStatus?,
        accessState: HealthHistoryAccessState,
        lastSyncedAt: Date?,
        now: Date
    ) -> HealthFreshnessState {
        switch accessState {
        case .notConfigured, .notEnrolled, .disabled, .deletionPending:
            return .notEnrolled
        case .failed, .unknown:
            return status == nil ? .unavailable : .neverSynced
        case .enabled:
            guard let lastSyncedAt else { return .neverSynced }
            return now.timeIntervalSince(lastSyncedAt) > staleAfter ? .stale : .fresh
        }
    }

    private static func coverageNotes(status: HealthHistorySyncStatus?) -> [String] {
        guard let status else { return [] }
        return status.groups.values
            .filter { $0.availability != .full }
            .sorted { $0.group.rawValue < $1.group.rawValue }
            .map { "\($0.group.title): \($0.availability.rawValue)" }
    }
}

enum HealthExplorerCoverageReducer {
    static func historySource(
        source: HealthSourceKind,
        window: HealthRangeWindow,
        status: HealthHistorySyncStatus?,
        accessState: HealthHistoryAccessState,
        sampleCount: Int,
        sourceState: HealthSourceState = .available
    ) -> HealthSourceCoverage {
        let requestedStart = window.current.startDay
        let requestedEnd = window.current.endDay
        if let unavailable = unavailableHistoryCoverage(
            source: source,
            window: window,
            accessState: accessState,
            sampleCount: sampleCount,
            sourceState: sourceState
        ) {
            return unavailable
        }
        guard let group = historyGroup(for: source),
              let state = status?.groups[group.rawValue] else {
            return HealthSourceCoverage(
                source: source,
                state: sampleCount > 0 ? .partial : .none,
                availability: nil,
                requestedStartDay: requestedStart,
                requestedEndDay: requestedEnd,
                coveredStartDay: nil,
                coveredEndDay: nil,
                sampleCount: sampleCount,
                note: sampleCount > 0
                    ? "Sync coverage metadata is unavailable; dates come from returned records."
                    : "No sync coverage has been recorded for this source."
            )
        }
        let effectiveStart = state.coverageStart.map { max($0, requestedStart) }
        let effectiveEnd = state.coverageEnd.map { min($0, requestedEnd) }
        let hasOverlap = effectiveStart != nil && effectiveEnd != nil
            && (effectiveStart ?? "") <= (effectiveEnd ?? "")
        let coversAll = hasOverlap
            && (effectiveStart ?? "") <= requestedStart
            && (effectiveEnd ?? "") >= requestedEnd
        let coverageState: HealthCoverageState
        if state.availability == .none || state.availability == .unsupported || state.availability == .error {
            coverageState = .none
        } else if coversAll && state.availability == .full {
            coverageState = .full
        } else if hasOverlap {
            coverageState = .partial
        } else {
            coverageState = .none
        }
        return HealthSourceCoverage(
            source: source,
            state: coverageState,
            availability: state.availability,
            requestedStartDay: requestedStart,
            requestedEndDay: requestedEnd,
            coveredStartDay: hasOverlap ? effectiveStart : nil,
            coveredEndDay: hasOverlap ? effectiveEnd : nil,
            sampleCount: sampleCount,
            note: coverageNote(state: state, hasOverlap: hasOverlap)
        )
    }

    static func movementSource(
        window: HealthRangeWindow,
        records: [DailyMovementRecord]
    ) -> HealthSourceCoverage {
        let inRange = records.filter { window.current.contains(day: $0.date) }
        let readableDays = inRange.filter { $0.coverage != .none }.count
        let isFull = readableDays == window.current.dayCount
            && inRange.allSatisfy { $0.coverage == .full }
        let dates = inRange.map(\.date).sorted()
        let note: String?
        if readableDays == 0 {
            note = "No readable movement records in this range; missing samples do not imply denied access."
        } else if !isFull {
            note = "\(readableDays) of \(window.current.dayCount) days have movement coverage; gaps are not zeros."
        } else {
            note = nil
        }
        return HealthSourceCoverage(
            source: .dailyMovement,
            state: readableDays == 0 ? .none : (isFull ? .full : .partial),
            requestedStartDay: window.current.startDay,
            requestedEndDay: window.current.endDay,
            coveredStartDay: dates.first,
            coveredEndDay: dates.last,
            sampleCount: inRange.count,
            note: note
        )
    }

    static func legacySource(
        source: HealthSourceKind,
        window: HealthRangeWindow,
        dates: [String],
        sampleCount: Int,
        sourceState: HealthSourceState = .available,
        boundedStartDay: String? = nil,
        note: String? = nil
    ) -> HealthSourceCoverage {
        let sortedDates = dates.sorted()
        let effectiveStart = boundedStartDay.map { max($0, window.current.startDay) } ?? window.current.startDay
        let hasLimitedCoverage = effectiveStart > window.current.startDay
        if sourceState == .notEnrolled || sourceState == .unavailable {
            return HealthSourceCoverage(
                source: source,
                state: .none,
                requestedStartDay: window.current.startDay,
                requestedEndDay: window.current.endDay,
                sampleCount: 0,
                note: note ?? "\(source.title) is unavailable."
            )
        }
        if case .failed(let message) = sourceState {
            return HealthSourceCoverage(
                source: source,
                state: .none,
                requestedStartDay: window.current.startDay,
                requestedEndDay: window.current.endDay,
                sampleCount: sampleCount,
                note: note ?? message
            )
        }
        let coverageState: HealthCoverageState
        if sampleCount == 0 {
            coverageState = .none
        } else if hasLimitedCoverage {
            coverageState = .partial
        } else {
            coverageState = .full
        }
        let coverageNote = note ?? (hasLimitedCoverage
            ? "Coverage starts at \(effectiveStart); earlier dates are not available from this bounded source."
            : nil)
        return HealthSourceCoverage(
            source: source,
            state: coverageState,
            requestedStartDay: window.current.startDay,
            requestedEndDay: window.current.endDay,
            coveredStartDay: sortedDates.first ?? (sampleCount > 0 ? effectiveStart : nil),
            coveredEndDay: sortedDates.last ?? (sampleCount > 0 ? window.current.endDay : nil),
            sampleCount: sampleCount,
            note: coverageNote
        )
    }

    static func combined(
        window: HealthRangeWindow,
        sources: [HealthSourceCoverage],
        notes: [String] = []
    ) -> HealthDataCoverage {
        let states = sources.map(\.state)
        let overall: HealthCoverageState
        if states.isEmpty || states.allSatisfy({ $0 == .none }) {
            overall = .none
        } else if states.allSatisfy({ $0 == .full }) {
            overall = .full
        } else {
            overall = .partial
        }
        let sourceNotes = sources.compactMap(\.note)
        return HealthDataCoverage(
            window: window,
            sources: sources,
            overallState: overall,
            notes: Array(Set(notes + sourceNotes)).sorted()
        )
    }

    private static func accessNote(_ accessState: HealthHistoryAccessState) -> String {
        switch accessState {
        case .notConfigured:
            return "Apple Health history is not configured on this server."
        case .notEnrolled:
            return "Apple Health history is not enrolled."
        case .disabled:
            return "Apple Health history sync is disabled."
        case .deletionPending:
            return "Apple Health history deletion is pending."
        case .failed(let message):
            return message
        case .unknown:
            return "Apple Health history status is unavailable."
        case .enabled:
            return "Apple Health history is enabled."
        }
    }

    private static func unavailableHistoryCoverage(
        source: HealthSourceKind,
        window: HealthRangeWindow,
        accessState: HealthHistoryAccessState,
        sampleCount: Int,
        sourceState: HealthSourceState
    ) -> HealthSourceCoverage? {
        let requestedStartDay = window.current.startDay
        let requestedEndDay = window.current.endDay
        guard accessState == .enabled || accessState == .disabled else {
            return HealthSourceCoverage(
                source: source,
                state: .none,
                availability: HealthHistoryAvailability.none,
                requestedStartDay: requestedStartDay,
                requestedEndDay: requestedEndDay,
                sampleCount: 0,
                note: accessNote(accessState)
            )
        }
        if sourceState == .notEnrolled || sourceState == .unavailable {
            return HealthSourceCoverage(
                source: source,
                state: .none,
                requestedStartDay: requestedStartDay,
                requestedEndDay: requestedEndDay,
                sampleCount: sampleCount,
                note: "\(source.title) is unavailable."
            )
        }
        if case .failed(let message) = sourceState {
            return HealthSourceCoverage(
                source: source,
                state: .none,
                requestedStartDay: requestedStartDay,
                requestedEndDay: requestedEndDay,
                sampleCount: sampleCount,
                note: message
            )
        }
        return nil
    }

    private static func historyGroup(for source: HealthSourceKind) -> HealthHistoryGroup? {
        switch source {
        case .dailyMovement: return .dailyMovement
        case .workouts: return .workouts
        case .measurements: return .measurements
        case .overnightVitals: return .overnightVitals
        default: return nil
        }
    }

    private static func coverageNote(
        state: SyncGroupState,
        hasOverlap: Bool
    ) -> String? {
        if state.availability == .error {
            return "The last sync for \(state.group.title) reported an error."
        }
        if state.availability == .unsupported {
            return "\(state.group.title) is not supported by this server."
        }
        if state.availability == .none {
            return "No \(state.group.title.lowercased()) coverage is available."
        }
        if !hasOverlap {
            return "Recorded coverage does not overlap the selected dates."
        }
        if state.availability == .partial {
            return "\(state.group.title) coverage is partial or still backfilling."
        }
        return nil
    }
}

enum HealthExplorerChartReducer {
    static func granularity(for range: HealthTimeRange) -> HealthChartGranularity {
        switch range {
        case .oneWeek, .oneMonth: return .day
        case .threeMonths, .sixMonths: return .week
        case .oneYear: return .month
        }
    }

    static func readingPoints(
        samples: [HealthMetricSample],
        timeZone: TimeZone
    ) -> [HealthChartPoint] {
        guard !samples.isEmpty, !Task.isCancelled else { return [] }
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        let formatter = HealthHistoryDates.dateFormatter("MMM d, yyyy", timeZone: timeZone)
        let sorted = samples.sorted { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date < rhs.date }
            return lhs.id < rhs.id
        }
        var previousDay: Date?
        var points: [HealthChartPoint] = []
        points.reserveCapacity(sorted.count)
        for sample in sorted {
            guard !Task.isCancelled else { return [] }
            let day = calendar.startOfDay(for: sample.date)
            let connects: Bool
            if let previousDay {
                let delta = calendar.dateComponents([.day], from: previousDay, to: day).day ?? 0
                connects = delta <= 1
            } else {
                connects = false
            }
            previousDay = day
            points.append(HealthChartPoint(
                id: sample.id,
                date: sample.date,
                endDate: sample.date,
                value: sample.value,
                unit: sample.unit,
                sampleCount: 1,
                granularity: .reading,
                sourceLabel: sample.sourceLabel,
                isDerived: sample.isDerived,
                isPartial: sample.isPartial,
                connectsToPrevious: connects,
                accessibilityLabel: accessibilityLabel(sample: sample, formatter: formatter)
            ))
        }
        return points
    }

    static func movementPoints(
        metricID: HealthMetricID,
        samples: [HealthMetricSample],
        bounds: HealthDateBounds,
        timeZone: TimeZone,
        granularity: HealthChartGranularity,
        sampleNoun: String = "day"
    ) -> [HealthChartPoint] {
        guard !samples.isEmpty, !Task.isCancelled else { return [] }
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        let inBounds = samples.filter { bounds.contains($0.date) }
        let grouped = Dictionary(grouping: inBounds) { sample in
            bucketStart(for: sample.date, granularity: granularity, calendar: calendar)
        }
        let sortedBuckets = grouped.keys.sorted()
        let formatter = HealthHistoryDates.dateFormatter(
            granularity == .month ? "MMMM yyyy" : "MMM d, yyyy",
            timeZone: timeZone
        )
        var points: [HealthChartPoint] = []
        points.reserveCapacity(sortedBuckets.count)
        var previousBucketEnd: Date?
        for bucketStart in sortedBuckets {
            guard !Task.isCancelled else { return [] }
            guard let nextBucketEnd = bucketEnd(
                for: bucketStart,
                granularity: granularity,
                calendar: calendar
            ), let entries = grouped[bucketStart], !entries.isEmpty else {
                continue
            }
            let average = entries.map(\.value).reduce(0, +) / Double(entries.count)
            let intersectionStart = max(bucketStart, bounds.start)
            let intersectionEnd = min(nextBucketEnd, bounds.endExclusive)
            let expectedDays = max(
                calendar.dateComponents([.day], from: intersectionStart, to: intersectionEnd).day ?? 1,
                1
            )
            let isPartial = entries.contains(where: \.isPartial) || entries.count < expectedDays
            let point = HealthChartPoint(
                id: "\(metricID.rawValue)-\(granularity.rawValue)-\(HealthHistoryDates.dayString(from: bucketStart, timeZone: timeZone))",
                date: bucketStart,
                endDate: nextBucketEnd,
                value: average,
                unit: metricID.aggregatedUnit,
                sampleCount: entries.count,
                granularity: granularity,
                sourceLabel: commonSource(entries),
                isDerived: false,
                isPartial: isPartial,
                connectsToPrevious: previousBucketEnd == bucketStart,
                accessibilityLabel: movementAccessibilityLabel(MovementLabelInput(
                    metricID: metricID,
                    dateLabel: formatter.string(from: bucketStart),
                    average: average,
                    coveredDays: entries.count,
                    granularity: granularity,
                    sampleNoun: sampleNoun
                ))
            )
            points.append(point)
            previousBucketEnd = nextBucketEnd
        }
        return points
    }

    static func bucketStart(
        for date: Date,
        granularity: HealthChartGranularity,
        calendar: Calendar
    ) -> Date {
        switch granularity {
        case .reading:
            return date
        case .day:
            return calendar.startOfDay(for: date)
        case .week:
            var weekCalendar = calendar
            weekCalendar.firstWeekday = 2
            return weekCalendar.dateInterval(of: .weekOfYear, for: date)?.start
                ?? weekCalendar.startOfDay(for: date)
        case .month:
            return calendar.dateInterval(of: .month, for: date)?.start
                ?? calendar.startOfDay(for: date)
        }
    }

    private static func bucketEnd(
        for start: Date,
        granularity: HealthChartGranularity,
        calendar: Calendar
    ) -> Date? {
        switch granularity {
        case .reading:
            return start
        case .day:
            return calendar.date(byAdding: .day, value: 1, to: start)
        case .week:
            return calendar.date(byAdding: .weekOfYear, value: 1, to: start)
        case .month:
            return calendar.date(byAdding: .month, value: 1, to: start)
        }
    }

    private static func commonSource(_ samples: [HealthMetricSample]) -> String? {
        let sources = Set(samples.compactMap(\.sourceLabel))
        return sources.count == 1 ? sources.first : nil
    }

    private static func accessibilityLabel(
        sample: HealthMetricSample,
        formatter: DateFormatter
    ) -> String {
        let value = String(format: "%.\(sample.metricID.precision)f", sample.value)
        let source = sample.sourceLabel.map { " from \($0)" } ?? ""
        let derived = sample.isDerived ? ", derived" : ""
        return "\(formatter.string(from: sample.date)): \(value) \(sample.unit)\(source)\(derived)"
    }

    private struct MovementLabelInput {
        let metricID: HealthMetricID
        let dateLabel: String
        let average: Double
        let coveredDays: Int
        let granularity: HealthChartGranularity
        let sampleNoun: String
    }

    private static func movementAccessibilityLabel(
        _ input: MovementLabelInput
    ) -> String {
        let metricID = input.metricID
        let average = input.average
        let coveredDays = input.coveredDays
        let granularity = input.granularity
        let sampleNoun = input.sampleNoun
        let prefix = granularity == .week ? "Week of " : ""
        let value = String(format: "%.\(metricID.precision)f", average)
        let dayLabel = coveredDays == 1 ? sampleNoun : "\(sampleNoun)s"
        return "\(prefix)\(input.dateLabel): \(value) \(metricID.aggregatedUnit), averaged over \(coveredDays) covered \(dayLabel)"
    }
}
