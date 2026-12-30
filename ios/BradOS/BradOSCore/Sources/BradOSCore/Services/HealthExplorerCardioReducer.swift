import Foundation

enum HealthExplorerCardioReducer {
    static func reduce(_ snapshot: HealthExplorerSnapshot) -> HealthCardioData {
        let window = snapshot.window
        let movementCoverage = HealthExplorerCoverageReducer.movementSource(
            window: window,
            records: snapshot.dailyMovement
        )
        let steps = movementDetail(
            metricID: .steps,
            snapshot: snapshot,
            sourceCoverage: movementCoverage
        )
        let walking = movementDetail(
            metricID: .walkingMinutes,
            snapshot: snapshot,
            sourceCoverage: movementCoverage
        )
        let workoutTitles = workoutTitles(snapshot.workouts)
        let measurementSamples = measurementSamples(
            snapshot: snapshot,
            workoutTitles: workoutTitles
        )
        let measurementCoverage = measurementSourceCoverage(
            snapshot: snapshot,
            records: snapshot.measurements
        )
        let heartRateRecovery = measurementDetail(
            metricID: .heartRateRecovery,
            samples: measurementSamples[.heartRateRecovery] ?? [],
            snapshot: snapshot,
            sourceCoverage: measurementCoverage
        )
        let cardioFitness = measurementDetail(
            metricID: .cardioFitness,
            samples: measurementSamples[.cardioFitness] ?? [],
            snapshot: snapshot,
            sourceCoverage: measurementCoverage
        )
        let cyclingVO2Max = cyclingVO2Detail(snapshot: snapshot)
        let sources = [movementCoverage, measurementCoverage, cyclingVO2Max.coverageSource]
        let coverage = HealthExplorerCoverageReducer.combined(
            window: window,
            sources: sources,
            notes: snapshot.notes
        )
        return HealthCardioData(
            window: window,
            steps: steps,
            walkingMinutes: walking,
            heartRateRecovery: heartRateRecovery,
            cardioFitness: cardioFitness,
            cyclingVO2Max: cyclingVO2Max.detail,
            coverage: coverage,
            notes: coverage.notes
        )
    }

    static func movementSamples(
        metricID: HealthMetricID,
        records: [DailyMovementRecord],
        timeZone: TimeZone
    ) -> [HealthMetricSample] {
        records.compactMap { record in
            let value: Double?
            switch metricID {
            case .steps:
                value = record.steps.map { Double($0) }
            case .walkingMinutes:
                value = record.walkingMinutes
            default:
                value = nil
            }
            guard let value,
                  let date = HealthHistoryDates.parseDay(record.date, timeZone: timeZone) else {
                return nil
            }
            return HealthMetricSample(
                id: "\(metricID.rawValue)-\(record.date)",
                metricID: metricID,
                date: date,
                value: value,
                sourceLabel: "Apple Health",
                isPartial: record.coverage != .full,
                note: record.coverage == .none ? "No movement coverage for this day." : nil
            )
        }
    }

    private static func movementDetail(
        metricID: HealthMetricID,
        snapshot: HealthExplorerSnapshot,
        sourceCoverage: HealthSourceCoverage
    ) -> HealthMetricDetail {
        let samples = movementSamples(
            metricID: metricID,
            records: snapshot.dailyMovement,
            timeZone: snapshot.window.timeZone
        )
        let granularity = HealthExplorerChartReducer.granularity(for: snapshot.window.range)
        let compact = HealthExplorerChartReducer.movementPoints(
            metricID: metricID,
            samples: samples,
            bounds: snapshot.window.current,
            timeZone: snapshot.window.timeZone,
            granularity: granularity
        )
        let detail = granularity == .day ? compact : HealthExplorerChartReducer.movementPoints(
            metricID: metricID,
            samples: samples,
            bounds: snapshot.window.current,
            timeZone: snapshot.window.timeZone,
            granularity: .day
        )
        return HealthExplorerMetricSupport.build(
            metricID: metricID,
            samples: samples,
            window: snapshot.window,
            sourceState: snapshot.sourceState(.dailyMovement),
            sourceCoverage: sourceCoverage,
            chartGranularity: granularity,
            compactChartPoints: compact,
            detailChartPoints: detail,
            baseline: nil,
            supplementary: [],
            freshness: snapshot.freshness,
            notes: sourceCoverage.note.map { [$0] } ?? []
        )
    }

    private static func measurementSamples(
        snapshot: HealthExplorerSnapshot,
        workoutTitles: [String: String]
    ) -> [HealthMetricID: [HealthMetricSample]] {
        var result: [HealthMetricID: [HealthMetricSample]] = [
            .heartRateRecovery: [],
            .cardioFitness: [],
        ]
        for record in snapshot.measurements {
            guard let metricID = metricID(for: record.recordType),
                  let value = record.value,
                  let date = HealthHistoryDates.parseInstant(record.startAt) else {
                continue
            }
            let workoutID = record.context?.workoutSampleId
            let sample = HealthMetricSample(
                id: record.id,
                metricID: metricID,
                date: date,
                value: value,
                sourceLabel: record.sourceName ?? "Apple Health",
                method: measurementMethod(record: record),
                relatedWorkoutSampleID: workoutID,
                relatedWorkoutTitle: workoutID.flatMap { workoutTitles[$0] },
                note: measurementNote(record: record)
            )
            result[metricID, default: []].append(sample)
        }
        return result
    }

    private static func metricID(
        for recordType: DiscreteMeasurementType
    ) -> HealthMetricID? {
        switch recordType {
        case .heartRateRecoveryOneMinute: return .heartRateRecovery
        case .vo2Max: return .cardioFitness
        case .bodyFatPercentage, .leanBodyMassKg: return nil
        }
    }

    private static func measurementMethod(record: DiscreteMeasurementRecord) -> String? {
        switch record.recordType {
        case .vo2Max:
            return record.context?.vo2MaxMethod ?? "Apple Health cardio fitness"
        case .heartRateRecoveryOneMinute:
            return "One-minute heart-rate recovery"
        default:
            return nil
        }
    }

    private static func measurementNote(record: DiscreteMeasurementRecord) -> String? {
        if record.recordType == .vo2Max {
            return "Apple Health VO₂ max reading. Kept separate from cycling-derived estimates."
        }
        if record.context?.workoutSampleId == nil {
            return "No unique related workout was available."
        }
        return nil
    }

    private static func measurementSourceCoverage(
        snapshot: HealthExplorerSnapshot,
        records: [DiscreteMeasurementRecord]
    ) -> HealthSourceCoverage {
        let currentCount = records.filter { record in
            guard let date = HealthHistoryDates.parseInstant(record.startAt) else { return false }
            return snapshot.window.current.contains(date)
        }.count
        return HealthExplorerCoverageReducer.historySource(
            source: .measurements,
            window: snapshot.window,
            status: snapshot.status,
            accessState: snapshot.accessState,
            sampleCount: currentCount,
            sourceState: snapshot.sourceState(.measurements)
        )
    }

    private static func measurementDetail(
        metricID: HealthMetricID,
        samples: [HealthMetricSample],
        snapshot: HealthExplorerSnapshot,
        sourceCoverage: HealthSourceCoverage
    ) -> HealthMetricDetail {
        HealthExplorerMetricSupport.build(
            metricID: metricID,
            samples: samples,
            window: snapshot.window,
            sourceState: snapshot.sourceState(.measurements),
            sourceCoverage: sourceCoverage,
            chartGranularity: .reading,
            freshness: snapshot.freshness,
            notes: []
        )
    }

    private static func cyclingVO2Detail(
        snapshot: HealthExplorerSnapshot
    ) -> (detail: HealthMetricDetail, coverageSource: HealthSourceCoverage) {
        let samples = snapshot.cyclingVO2Max.compactMap { record -> HealthMetricSample? in
            guard let date = parseDate(record.date, timeZone: snapshot.window.timeZone) else {
                return nil
            }
            return HealthMetricSample(
                id: "cycling-vo2-\(record.id)",
                metricID: .cyclingVO2Max,
                date: date,
                value: record.value,
                sourceLabel: "Cycling estimate",
                method: cyclingMethod(record.method),
                isDerived: true,
                note: "Cycling-derived VO₂ estimate; separate from Apple Health cardio fitness."
            )
        }
        let dates = samples.map {
            HealthHistoryDates.dayString(from: $0.date, timeZone: snapshot.window.timeZone)
        }
        let currentCount = samples.filter { snapshot.window.current.contains($0.date) }.count
        let sourceCoverage = HealthExplorerCoverageReducer.legacySource(
            source: .cyclingVO2Max,
            window: snapshot.window,
            dates: dates,
            sampleCount: currentCount,
            note: "Cycling VO₂ estimates are separate from Apple Health cardio fitness and limited to the 10 most recent estimates."
        )
        let detail = HealthExplorerMetricSupport.build(
            metricID: .cyclingVO2Max,
            samples: samples,
            window: snapshot.window,
            sourceState: snapshot.sourceState(.cyclingVO2Max),
            sourceCoverage: sourceCoverage,
            chartGranularity: .reading,
            freshness: snapshot.freshness,
            notes: [sourceCoverage.note].compactMap { $0 }
        )
        return (detail, sourceCoverage)
    }

    private static func cyclingMethod(_ method: String?) -> String {
        switch method {
        case "ftp_derived": return "Derived from cycling FTP and weight"
        case "peak_5min": return "Derived from 5-minute peak power and weight"
        case "peak_20min": return "Derived from 20-minute peak power and weight"
        default: return method ?? "Cycling-derived estimate"
        }
    }

    private static func parseDate(_ value: String, timeZone: TimeZone) -> Date? {
        if let instant = HealthHistoryDates.parseInstant(value) {
            return instant
        }
        return HealthHistoryDates.parseDay(value, timeZone: timeZone)
    }

    private static func workoutTitles(
        _ workouts: [ImportedWorkoutRecord]
    ) -> [String: String] {
        Dictionary(grouping: workouts, by: \.sampleId).compactMapValues { records in
            guard let workout = records.first else { return nil }
            let title = workout.activityType.title
            if let source = workout.sourceName, !source.isEmpty {
                return "\(title) · \(source)"
            }
            return title
        }
    }
}
