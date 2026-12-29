import Foundation

struct WristBaselineContext {
    let baseline: HealthMetricBaseline?
    let comparison: HealthMetricComparison?
    let supplementary: [HealthMetricSupplementaryReading]
    let notes: [String]
}

enum HealthExplorerWristBaselineReducer {
    static func context(
        snapshot: HealthExplorerSnapshot,
        samples: [HealthMetricSample]
    ) -> WristBaselineContext {
        guard let latest = latestSample(samples, window: snapshot.window),
              let record = record(for: latest, snapshot: snapshot) else {
            return unavailableContext()
        }
        return makeContext(latest: latest, record: record, snapshot: snapshot)
    }

    private static func latestSample(
        _ samples: [HealthMetricSample],
        window: HealthRangeWindow
    ) -> HealthMetricSample? {
        let current = HealthExplorerMetricSupport.currentSamples(samples, window: window)
        return HealthExplorerMetricSupport.latest(current) ?? HealthExplorerMetricSupport.latest(samples)
    }

    private static func record(
        for sample: HealthMetricSample,
        snapshot: HealthExplorerSnapshot
    ) -> OvernightVitalsRecord? {
        snapshot.overnightVitals.last { record in
            guard let celsius = record.wristTemperatureCelsius,
                  let day = HealthHistoryDates.parseDay(
                      record.wakeDate,
                      timeZone: snapshot.window.timeZone
                  ) else {
                return false
            }
            return day == sample.date && abs(celsius - sample.value) < 0.0001
        }
    }

    private static func makeContext(
        latest: HealthMetricSample,
        record: OvernightVitalsRecord,
        snapshot: HealthExplorerSnapshot
    ) -> WristBaselineContext {
        guard let celsius = record.wristTemperatureCelsius else {
            return unavailableContext()
        }
        let sourceKey = HealthHistoryOvernightReducer.wristBaselineSourceKey(
            sourceName: record.sourceName,
            sourceBundle: record.sourceBundle,
            deviceRevision: record.wristTemperatureDeviceRevision
        ) ?? ""
        let prior = priorTemperatureObservations(
            before: record.wakeDate,
            records: snapshot.overnightVitals
        )
        let compatibleCount = compatiblePriorCount(prior, sourceKey: sourceKey)
        guard let deviation = HealthHistoryOvernightReducer.bradOSDeviation(
            currentCelsius: celsius,
            currentSourceKey: sourceKey,
            priorNights: prior
        ) else {
            return unavailableContext()
        }
        let median = celsius - deviation
        let percent = median == 0 ? nil : deviation / median * 100
        let baseline = HealthMetricBaseline(
            label: "28-night same-device median",
            value: median,
            difference: deviation,
            percentDifference: percent,
            sourceNote: "\(compatibleCount) prior compatible nights"
        )
        let comparison = HealthMetricComparison(
            kind: .baseline,
            label: "vs 28-night same-device median",
            currentValue: celsius,
            referenceValue: median,
            absoluteDifference: deviation,
            percentDifference: percent
        )
        let supplementary = HealthMetricSupplementaryReading(
            label: "Deviation from 28-night median",
            value: deviation,
            unit: "°C",
            date: latest.date,
            note: "\(compatibleCount) prior nights from the same source and device revision"
        )
        return WristBaselineContext(
            baseline: baseline,
            comparison: comparison,
            supplementary: [supplementary],
            notes: []
        )
    }

    private static func unavailableContext() -> WristBaselineContext {
        WristBaselineContext(
            baseline: nil,
            comparison: nil,
            supplementary: [],
            notes: ["Wrist-temperature deviation is unavailable: it requires at least 7 prior nights from the same source and device revision. The absolute reading is shown."]
        )
    }

    private static func priorTemperatureObservations(
        before wakeDate: String,
        records: [OvernightVitalsRecord]
    ) -> [NightlyTemperatureObservation] {
        records.filter { $0.wakeDate < wakeDate }.compactMap { record in
            guard let celsius = record.wristTemperatureCelsius else { return nil }
            let key = HealthHistoryOvernightReducer.wristBaselineSourceKey(
                sourceName: record.sourceName,
                sourceBundle: record.sourceBundle,
                deviceRevision: record.wristTemperatureDeviceRevision
            ) ?? ""
            return NightlyTemperatureObservation(
                wakeDate: record.wakeDate,
                sourceKey: key,
                celsius: celsius
            )
        }
    }

    private static func compatiblePriorCount(
        _ observations: [NightlyTemperatureObservation],
        sourceKey: String
    ) -> Int {
        let dates = Set(observations.filter { $0.sourceKey == sourceKey }.map(\.wakeDate))
        return min(dates.count, HealthHistoryOvernightReducer.baselineWindowNights)
    }
}
