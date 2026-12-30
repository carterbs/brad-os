import HealthKit
import Foundation
import BradOSCore

// MARK: - Sleep Queries

extension HealthKitManager {

    /// Fetch sleep data for a specific date (looks at previous night's sleep)
    func fetchSleepData(for date: Date) async throws -> SleepMetrics {
        guard !SyntheticQAConfiguration.isEnabled else { throw HealthKitError.notAvailable }
        let sleepType = HKCategoryType(.sleepAnalysis)
        let calendar = Calendar.current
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
            return HealthKitSleepAggregator.aggregate(
                samples: samples.compactMap { Self.sleepSample(from: $0) },
                forWakeDate: wakeDate,
                calendar: calendar
            )
        } catch {
            throw HealthKitError.queryFailed(error)
        }
    }

    /// Fetch sleep history for multiple nights, grouped by wake date.
    func fetchSleepHistory(days: Int) async throws -> [(date: String, metrics: SleepMetrics)] {
        guard !SyntheticQAConfiguration.isEnabled else { throw HealthKitError.notAvailable }
        guard days > 0 else { return [] }
        let sleepType = HKCategoryType(.sleepAnalysis)
        let calendar = Calendar.current
        let now = Date()
        guard let window = HealthKitSleepAggregator.queryWindow(
            days: days,
            endingOn: now,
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
                endingOn: now,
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

    /// Calculate complete recovery data
    func calculateRecoveryScore() async throws -> RecoveryData {
        guard !SyntheticQAConfiguration.isEnabled else { throw HealthKitError.notAvailable }
        isLoading = true
        defer { isLoading = false }

        async let hrvTask = fetchLatestHRV()
        async let rhrTask = fetchTodayRHR()
        async let sleepTask = fetchSleepData(for: Date())

        let hrv = try await hrvTask
        let rhr = try await rhrTask
        let sleep = try await sleepTask

        guard hrv != nil || rhr != nil else {
            throw HealthKitError.noData
        }

        let baseline = try await getOrUpdateBaseline()

        let recovery = RecoveryData.calculate(
            date: Date(),
            hrvMs: hrv ?? baseline.hrvMedian,
            hrvBaseline: baseline,
            rhrBpm: rhr ?? baseline.rhrMedian,
            sleepMetrics: sleep
        )

        return recovery
    }

    /// Calculates today's recovery snapshot without rebuilding the 60-day baseline.
    func calculateRecoveryScoreForBackground() async throws -> (
        recovery: RecoveryData,
        baseline: RecoveryBaseline?
    ) {
        guard !SyntheticQAConfiguration.isEnabled else { throw HealthKitError.notAvailable }
        isLoading = true
        defer { isLoading = false }

        async let hrvTask = fetchLatestHRV()
        async let rhrTask = fetchTodayRHR()
        async let sleepTask = fetchSleepData(for: Date())

        let hrv = try await hrvTask
        let rhr = try await rhrTask
        let sleep = try await sleepTask

        guard hrv != nil || rhr != nil else {
            throw HealthKitError.noData
        }

        let storedBaseline = cachedBaseline
        let calculationBaseline = storedBaseline ?? .default
        let recovery = RecoveryData.calculate(
            date: Date(),
            hrvMs: hrv ?? calculationBaseline.hrvMedian,
            hrvBaseline: calculationBaseline,
            rhrBpm: rhr ?? calculationBaseline.rhrMedian,
            sleepMetrics: sleep
        )

        return (recovery, storedBaseline)
    }

    /// Get cached baseline or calculate new one
    func getOrUpdateBaseline() async throws -> RecoveryBaseline {
        let needsUpdate = baselineLastUpdated.map {
            Date().timeIntervalSince($0) > 86400
        } ?? true

        if let cached = cachedBaseline, !needsUpdate {
            return cached
        }

        async let hrvHistory = fetchHRVHistory(days: 60)
        async let rhrHistory = fetchRHRHistory(days: 60)

        let hrvReadings = (try? await hrvHistory) ?? []
        let rhrReadings = (try? await rhrHistory) ?? []

        let baseline: RecoveryBaseline
        if hrvReadings.count >= 7 && rhrReadings.count >= 7 {
            baseline = RecoveryBaseline.calculate(
                hrvReadings: hrvReadings.map(\.valueMs),
                rhrReadings: rhrReadings.map(\.valueBpm)
            )
        } else {
            baseline = .default
        }

        cacheBaseline(baseline)
        return baseline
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
