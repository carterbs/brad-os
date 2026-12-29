import Foundation

enum HealthExplorerBodyReducer {
    private struct WeightBoundary {
        let availableStartDay: String
        let isBounded: Bool
    }

    static func reduce(_ snapshot: HealthExplorerSnapshot) -> HealthBodyData {
        let window = snapshot.window
        let weight = weightSection(snapshot)
        let measurements = measurementSection(snapshot)
        let composition = bodyComposition(
            window: window,
            weightSamples: weight.samples,
            bodyFatSamples: measurements.bodyFatSamples,
            leanSamples: measurements.leanSamples
        )
        let compositionNotes = compositionNotes(
            composition: composition,
            window: window,
            bodyFatSamples: measurements.bodyFatSamples,
            leanSamples: measurements.leanSamples
        )
        let coverage = HealthExplorerCoverageReducer.combined(
            window: window,
            sources: [weight.coverage, measurements.coverage],
            notes: snapshot.notes + weight.notes + compositionNotes
        )
        return HealthBodyData(
            window: window,
            weight: weight.detail,
            bodyFat: measurements.bodyFat,
            leanMass: measurements.leanMass,
            composition: composition,
            coverage: coverage,
            notes: coverage.notes
        )
    }

    private struct WeightSection {
        let detail: HealthMetricDetail
        let samples: [HealthMetricSample]
        let coverage: HealthSourceCoverage
        let notes: [String]
    }

    private static func weightSection(
        _ snapshot: HealthExplorerSnapshot
    ) -> WeightSection {
        let window = snapshot.window
        let samples = weightSamples(records: snapshot.weight, timeZone: window.timeZone)
        let boundary = internalWeightBoundary(window: window)
        let coverage = weightSourceCoverage(
            snapshot: snapshot,
            samples: samples,
            boundary: boundary
        )
        let allowPriorComparison = window.previous.startDay >= boundary.availableStartDay
        let notes = weightNotes(
            boundary: boundary,
            allowPriorComparison: allowPriorComparison
        )
        let detail = HealthExplorerMetricSupport.build(
            metricID: .weight,
            samples: samples,
            window: window,
            sourceState: snapshot.sourceState(.weight),
            sourceCoverage: coverage,
            chartGranularity: .reading,
            allowPriorComparison: allowPriorComparison,
            freshness: snapshot.freshness,
            notes: notes
        )
        return WeightSection(
            detail: detail,
            samples: samples,
            coverage: coverage,
            notes: notes
        )
    }

    private struct MeasurementSection {
        let bodyFat: HealthMetricDetail
        let leanMass: HealthMetricDetail
        let bodyFatSamples: [HealthMetricSample]
        let leanSamples: [HealthMetricSample]
        let coverage: HealthSourceCoverage
    }

    private static func measurementSection(
        _ snapshot: HealthExplorerSnapshot
    ) -> MeasurementSection {
        let window = snapshot.window
        let bodyFatRecords = snapshot.measurements.filter { $0.recordType == .bodyFatPercentage }
        let leanRecords = directLeanPrecedence(
            snapshot.measurements.filter { $0.recordType == .leanBodyMassKg }
        )
        let bodyFatSamples = measurementSamples(
            records: bodyFatRecords,
            metricID: .bodyFat
        )
        let leanSamples = measurementSamples(
            records: leanRecords,
            metricID: .leanMass
        )
        let coverage = measurementSourceCoverage(snapshot: snapshot)
        let bodyFat = HealthExplorerMetricSupport.build(
            metricID: .bodyFat,
            samples: bodyFatSamples,
            window: window,
            sourceState: snapshot.sourceState(.measurements),
            sourceCoverage: coverage,
            chartGranularity: .reading,
            freshness: snapshot.freshness
        )
        let leanMass = HealthExplorerMetricSupport.build(
            metricID: .leanMass,
            samples: leanSamples,
            window: window,
            sourceState: snapshot.sourceState(.measurements),
            sourceCoverage: coverage,
            chartGranularity: .reading,
            freshness: snapshot.freshness
        )
        return MeasurementSection(
            bodyFat: bodyFat,
            leanMass: leanMass,
            bodyFatSamples: bodyFatSamples,
            leanSamples: leanSamples,
            coverage: coverage
        )
    }

    static func directLeanPrecedence(
        _ records: [DiscreteMeasurementRecord]
    ) -> [DiscreteMeasurementRecord] {
        let direct = records.filter { $0.context?.derived != true }
        let derived = records.filter { $0.context?.derived == true }
        let retainedDerived = derived.filter { candidate in
            !direct.contains { isSameWeighIn($0, candidate) }
        }
        return (direct + retainedDerived).sorted { lhs, rhs in
            if lhs.startAt != rhs.startAt { return lhs.startAt < rhs.startAt }
            return lhs.id < rhs.id
        }
    }

    static func weightSamples(
        records: [HealthWeightRecord],
        timeZone: TimeZone
    ) -> [HealthMetricSample] {
        records.compactMap { record in
            guard let date = HealthHistoryDates.parseDay(record.date, timeZone: timeZone) else {
                return nil
            }
            return HealthMetricSample(
                id: "weight-\(record.id)",
                metricID: .weight,
                date: date,
                value: record.weightLbs,
                sourceLabel: weightSourceLabel(record.source),
                method: record.source == "manual" ? "Manual weight entry" : "HealthKit weight reading"
            )
        }.sorted { HealthExplorerMetricSupport.compareSamples($0, $1) }
    }

    static func weightBoundary(window: HealthRangeWindow) -> (availableStartDay: String, isBounded: Bool) {
        let boundary = internalWeightBoundary(window: window)
        return (boundary.availableStartDay, boundary.isBounded)
    }

    private static func internalWeightBoundary(window: HealthRangeWindow) -> WeightBoundary {
        let calendar = HealthHistoryDates.calendar(timeZone: window.timeZone)
        let availableStart = calendar.date(
            byAdding: .day,
            value: -365,
            to: window.current.endExclusive
        ) ?? window.current.start
        let availableStartDay = HealthHistoryDates.dayString(
            from: availableStart,
            timeZone: window.timeZone
        )
        return WeightBoundary(
            availableStartDay: availableStartDay,
            isBounded: availableStartDay > window.current.startDay
        )
    }

    private static func weightSourceCoverage(
        snapshot: HealthExplorerSnapshot,
        samples: [HealthMetricSample],
        boundary: WeightBoundary
    ) -> HealthSourceCoverage {
        let current = HealthExplorerMetricSupport.currentSamples(
            samples,
            window: snapshot.window
        )
        let dates = current.map {
            HealthHistoryDates.dayString(from: $0.date, timeZone: snapshot.window.timeZone)
        }
        return HealthExplorerCoverageReducer.legacySource(
            source: .weight,
            window: snapshot.window,
            dates: dates,
            sampleCount: current.count,
            sourceState: snapshot.sourceState(.weight),
            boundedStartDay: boundary.availableStartDay,
            note: boundary.isBounded
                ? "Weight history is bounded to 365 days; coverage begins \(boundary.availableStartDay)."
                : nil
        )
    }

    private static func weightNotes(
        boundary: WeightBoundary,
        allowPriorComparison: Bool
    ) -> [String] {
        var notes: [String] = []
        if boundary.isBounded {
            notes.append("Weight history is bounded to 365 days; earliest ranges may be incomplete.")
        }
        if !allowPriorComparison {
            notes.append("Prior-period weight comparison is unavailable because the weight endpoint is bounded to 365 days.")
        }
        return notes
    }

    private static func measurementSamples(
        records: [DiscreteMeasurementRecord],
        metricID: HealthMetricID
    ) -> [HealthMetricSample] {
        records.compactMap { record in
            guard let value = record.value,
                  let date = HealthHistoryDates.parseInstant(record.startAt) else {
                return nil
            }
            let derived = record.context?.derived == true
            return HealthMetricSample(
                id: record.id,
                metricID: metricID,
                date: date,
                value: value,
                sourceLabel: record.sourceName ?? "Apple Health",
                method: measurementMethod(metricID: metricID, derived: derived),
                isDerived: derived,
                note: derived ? "Derived from a paired same-source weigh-in." : nil
            )
        }.sorted { HealthExplorerMetricSupport.compareSamples($0, $1) }
    }

    private static func measurementMethod(
        metricID: HealthMetricID,
        derived: Bool
    ) -> String {
        if metricID == .leanMass {
            return derived
                ? "Derived from paired same-source weight and body fat"
                : "Direct scale lean-mass measurement"
        }
        return "Scale body-fat measurement"
    }

    private static func measurementSourceCoverage(
        snapshot: HealthExplorerSnapshot
    ) -> HealthSourceCoverage {
        let currentCount = snapshot.measurements.filter { record in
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

    private static func bodyComposition(
        window: HealthRangeWindow,
        weightSamples: [HealthMetricSample],
        bodyFatSamples: [HealthMetricSample],
        leanSamples: [HealthMetricSample]
    ) -> HealthBodyCompositionBreakdown? {
        let currentWeights = HealthExplorerMetricSupport.currentSamples(
            weightSamples.filter { $0.sourceLabel != "Manual entry" },
            window: window
        )
        let currentFat = HealthExplorerMetricSupport.currentSamples(
            bodyFatSamples,
            window: window
        )
        let currentLean = HealthExplorerMetricSupport.currentSamples(
            leanSamples,
            window: window
        )
        let pairs = currentFat.flatMap { fat in
            currentLean.compactMap { lean -> (HealthMetricSample, HealthMetricSample)? in
                guard isCompatiblePair(fat, lean) else { return nil }
                return (fat, lean)
            }
        }.sorted { lhs, rhs in
            HealthExplorerMetricSupport.compareSamples(lhs.0, rhs.0)
        }.reversed()
        for (fat, lean) in pairs {
            let day = HealthHistoryDates.dayString(from: fat.date, timeZone: window.timeZone)
            guard let weight = currentWeights.first(where: {
                HealthHistoryDates.dayString(from: $0.date, timeZone: window.timeZone) == day
            }) else {
                continue
            }
            let source = fat.sourceLabel ?? lean.sourceLabel ?? "Scale"
            return HealthBodyCompositionBreakdown(
                date: fat.date,
                sourceLabel: source,
                weightLbs: weight.value,
                bodyFatPercentage: fat.value,
                leanMassKg: lean.value,
                isLeanMassDerived: lean.isDerived,
                note: "Body fat and lean mass share the same weigh-in; weight is from the same day."
            )
        }
        return nil
    }

    private static func compositionNotes(
        composition: HealthBodyCompositionBreakdown?,
        window: HealthRangeWindow,
        bodyFatSamples: [HealthMetricSample],
        leanSamples: [HealthMetricSample]
    ) -> [String] {
        guard composition == nil else { return [] }
        let hasCurrentMeasurements = !HealthExplorerMetricSupport.currentSamples(
            bodyFatSamples,
            window: window
        ).isEmpty || !HealthExplorerMetricSupport.currentSamples(
            leanSamples,
            window: window
        ).isEmpty
        guard hasCurrentMeasurements else { return [] }
        return ["No compatible same-day weigh-in was available for a body-composition breakdown."]
    }

    private static func isCompatiblePair(
        _ fat: HealthMetricSample,
        _ lean: HealthMetricSample
    ) -> Bool {
        guard fat.sourceLabel == lean.sourceLabel else { return false }
        return abs(fat.date.timeIntervalSince(lean.date)) <= 120
    }

    private static func isSameWeighIn(
        _ lhs: DiscreteMeasurementRecord,
        _ rhs: DiscreteMeasurementRecord
    ) -> Bool {
        guard (lhs.sourceName ?? "") == (rhs.sourceName ?? ""),
              (lhs.sourceBundle ?? "") == (rhs.sourceBundle ?? ""),
              let lhsDate = HealthHistoryDates.parseInstant(lhs.startAt),
              let rhsDate = HealthHistoryDates.parseInstant(rhs.startAt) else {
            return false
        }
        return abs(lhsDate.timeIntervalSince(rhsDate)) <= 120
    }

    private static func weightSourceLabel(_ source: String?) -> String {
        switch source {
        case "healthkit", nil: return "Apple Health"
        case "manual": return "Manual entry"
        default: return source ?? "Weight source"
        }
    }
}
