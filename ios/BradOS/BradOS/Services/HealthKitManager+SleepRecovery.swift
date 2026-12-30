import HealthKit
import Foundation
import BradOSCore

// MARK: - Sleep Queries

extension HealthKitManager {

    /// Fetch sleep data for a specific date (looks at previous night's sleep)
    func fetchSleepData(for date: Date) async throws -> SleepMetrics {
        if let sleepMetricsLoader { return try await sleepMetricsLoader(date) }
        guard !syntheticQAEnabled else { throw HealthKitError.notAvailable }
        let sleepType = HKCategoryType(.sleepAnalysis)
        let wakeDate = calendar.startOfDay(for: date)
        let window = HealthKitSleepAggregator.nightWindow(
            for: wakeDate,
            calendar: calendar
        )
        let predicate = HKQuery.predicateForSamples(withStart: window.start, end: window.end)
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.categorySample(type: sleepType, predicate: predicate)],
            sortDescriptors: [SortDescriptor(\.startDate)]
        )

        do {
            let samples = try await descriptor.result(for: healthStore)
            let stages = samples.compactMap { Self.sleepSample(from: $0) }
            let metrics = HealthKitSleepAggregator.aggregate(
                samples: stages, forWakeDate: wakeDate, calendar: calendar
            )
            let end = stages.lazy.filter {
                $0.kind != .inBed && $0.kind != .awake && $0.start >= window.start
            }.map(\.end).max()
            lastNightSleep = (end, metrics.totalSleep / 3600)
            return metrics
        } catch {
            throw HealthKitError.queryFailed(error)
        }
    }

    /// Fetch sleep history for multiple nights, grouped by wake date.
    func fetchSleepHistory(days: Int) async throws -> [(date: String, metrics: SleepMetrics)] {
        guard !syntheticQAEnabled else { throw HealthKitError.notAvailable }
        guard days > 0 else { return [] }
        let sleepType = HKCategoryType(.sleepAnalysis)
        let end = now()
        guard let window = HealthKitSleepAggregator.queryWindow(
            days: days,
            endingOn: end,
            calendar: calendar
        ) else {
            return []
        }

        let predicate = HKQuery.predicateForSamples(withStart: window.start, end: window.end)
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.categorySample(type: sleepType, predicate: predicate)],
            sortDescriptors: [SortDescriptor(\.startDate)]
        )

        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd"
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.timeZone = calendar.timeZone

        do {
            let samples = try await descriptor.result(for: healthStore)
            let nights = HealthKitSleepAggregator.nights(
                samples: samples.compactMap { Self.sleepSample(from: $0) },
                days: days,
                endingOn: end,
                calendar: calendar
            )
            return nights.map { night in
                (date: dateFormatter.string(from: night.wakeDate), metrics: night.metrics)
            }
        } catch {
            throw HealthKitError.queryFailed(error)
        }
    }

    private static func sleepKind(from value: Int) -> HealthKitSleepSampleKind? {
        switch HKCategoryValueSleepAnalysis(rawValue: value) {
        case .inBed:
            return .inBed
        case .asleepCore:
            return .asleepCore
        case .asleepDeep:
            return .asleepDeep
        case .asleepREM:
            return .asleepREM
        case .asleepUnspecified:
            return .asleepUnspecified
        case .awake:
            return .awake
        default:
            return nil
        }
    }

    private static func sleepSample(from sample: HKCategorySample) -> HealthKitSleepSample? {
        guard let kind = sleepKind(from: sample.value) else { return nil }
        return HealthKitSleepSample(start: sample.startDate, end: sample.endDate, kind: kind)
    }

    /// Accumulate a single sleep sample into metrics
    static func accumulateSleepSample(
        value: Int, duration: TimeInterval, into metrics: inout SleepMetrics
    ) {
        guard let kind = sleepKind(from: value) else { return }
        switch kind {
        case .inBed:
            metrics.inBed += duration
        case .asleepCore, .asleepUnspecified:
            metrics.core += duration
            metrics.totalSleep += duration
        case .asleepDeep:
            metrics.deep += duration
            metrics.totalSleep += duration
        case .asleepREM:
            metrics.rem += duration
            metrics.totalSleep += duration
        case .awake:
            metrics.awake += duration
        }
    }
}

// MARK: - Recovery Score Calculation

extension HealthKitManager {

    func calculateRecoveryScore() async throws -> RecoveryData {
        try await currentRecovery().recovery
    }

    func calculateRecoveryScoreForBackground() async throws -> (
        recovery: RecoveryData, baseline: RecoveryBaseline?
    ) {
        try await currentRecovery()
    }

    /// Keep background and foreground scoring identical, including cache migration.
    private func currentRecovery() async throws -> (recovery: RecoveryData, baseline: RecoveryBaseline?) {
        guard !syntheticQAEnabled else { throw HealthKitError.notAvailable }
        isLoading = true
        defer { isLoading = false }

        let date = now()
        async let hrvTask = fetchLatestHRV()
        async let rhrTask = fetchTodayRHR()
        async let sleepTask = fetchSleepData(for: date)

        let hrv = try? await hrvTask
        let rhr = try? await rhrTask
        let sleep = try? await sleepTask

        guard hrv != nil || rhr != nil else {
            throw HealthKitError.noData
        }

        let baseline = try await getOrUpdateBaseline()
        let recovery = RecoveryData.calculate(
            date: date,
            hrvMs: hrv,
            hrvBaseline: baseline,
            rhrBpm: rhr,
            sleepMetrics: sleep
        )

        return (recovery, baseline.isSyncable ? baseline : nil)
    }

    /// Get a fresh current-version baseline, migrating legacy caches and
    /// rebuilding stale or partial data from the prior 60 local calendar days.
    func getOrUpdateBaseline() async throws -> RecoveryBaseline {
        if let cached = cachedBaseline, cached.isCurrentCalculation, !baselineNeedsRefresh() {
            return cached
        }

        async let hrvHistory = fetchBaselineHRVHistory()
        async let rhrHistory = fetchBaselineRHRHistory()
        let (hrvReadings, rhrReadings) = await (hrvHistory, rhrHistory)

        guard hrvReadings != nil || rhrReadings != nil else {
            if let cached = cachedBaseline, cached.isCurrentCalculation {
                return cached
            }
            return .empty
        }

        let baseline = RecoveryBaseline.calculate(
            hrvReadings: hrvReadings ?? [],
            rhrReadings: rhrReadings ?? [],
            referenceDate: now(),
            calendar: calendar
        )

        if baseline == .empty {
            if let cached = cachedBaseline, cached.isCurrentCalculation {
                return cached
            }
            return .empty
        }
        cacheBaseline(baseline)
        return baseline
    }

    private func baselineNeedsRefresh() -> Bool {
        guard let baselineLastUpdated else { return true }
        return !calendar.isDate(baselineLastUpdated, inSameDayAs: now())
    }

    private func fetchBaselineHRVHistory() async -> [HRVReading]? {
        do {
            return try await fetchHRVHistory(days: RecoveryBaseline.windowDays + 1)
        } catch {
            return nil
        }
    }

    private func fetchBaselineRHRHistory() async -> [RHRReading]? {
        do {
            return try await fetchRHRHistory(days: RecoveryBaseline.windowDays + 1)
        } catch {
            return nil
        }
    }

    /// Refresh all recovery data
    func refresh() async {
        do {
            _ = try await calculateRecoveryScore()
        } catch {
            // Silently handle refresh errors
        }
    }
}
