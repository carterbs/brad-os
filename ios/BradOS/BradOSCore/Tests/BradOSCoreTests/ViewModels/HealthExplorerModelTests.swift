import Foundation
import Testing
@testable import BradOSCore

@Suite("Health explorer model")
@MainActor
struct HealthExplorerModelTests {
    private let now = healthInstant("2026-12-29T17:00:00.000Z")
    private let scope = HealthExplorerScope(
        installationIdentifier: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
        apiEnvironment: "https://example.test/api/dev"
    )

    @Test("defaults to overview, one month, and the approved pins")
    func defaults() {
        let model = makeModel(client: configuredClient())
        #expect(model.selectedCategory == .overview)
        #expect(model.selectedRange == .oneMonth)
        #expect(model.pins == [.weight, .sleep, .hrv, .restingHeartRate])
        #expect(model.window.current.startDay == "2026-11-30")
        #expect(model.window.current.endDay == "2026-12-29")
        #expect(model.availableMetrics == HealthMetricID.allCases)
    }

    @Test("overview loads pinned metrics, training summary, freshness, and latest activity")
    func overviewLoad() async {
        let client = configuredClient()
        let model = makeModel(client: client)

        await model.load()

        #expect(model.state == .loaded)
        #expect(model.errorMessage == nil)
        #expect(model.historyAccessState == .enabled)
        #expect(model.freshness?.state == .fresh)
        let overview = model.overviewData
        #expect(overview?.pinnedMetrics.map(\.metricID) == [.weight, .sleep, .hrv, .restingHeartRate])
        #expect(overview?.pinnedMetrics.first { $0.metricID == .weight }?.latest?.value == 180.4)
        #expect(overview?.pinnedMetrics.first { $0.metricID == .hrv }?.latest?.value == 48)
        #expect(overview?.pinnedMetrics.first { $0.metricID == .restingHeartRate }?.latest?.value == 58)
        #expect(overview?.trainingSummary?.currentStreak == 4)
        #expect(overview?.latestActivity?.title == "Walk")
        #expect(overview?.window == model.window)
        #expect(model.detail(for: .weight)?.summary.latest?.value == 180.4)
        #expect(model.detail(for: .sleep)?.summary.latest?.value == 8)
        #expect(model.loadedCategories.contains(.overview))
    }

    @Test("category loads populate complete category data and details")
    func categoryLoads() async {
        let client = configuredClient()
        let model = makeModel(client: client)

        model.selectedCategory = .recovery
        await model.load()
        #expect(model.recoveryData?.averageSleepNightCount == 2)
        #expect(model.recoveryData?.lastNight?.totalSleepMinutes == 480)
        #expect(model.recoveryData?.hrv.summary.latest?.value == 48)
        #expect(model.recoveryData?.wristTemperature.baseline != nil)
        #expect(model.detail(for: .wristTemperature)?.summary.latest?.value == 36)

        model.selectedCategory = .body
        await model.load()
        #expect(model.bodyData?.weight.summary.latest?.value == 180.4)
        #expect(model.bodyData?.composition?.leanMassKg == 64.2)
        #expect(model.bodyData?.bodyFat.summary.latest?.value == 20)

        model.selectedRange = .oneWeek
        model.selectedCategory = .cardio
        await model.load()
        #expect(model.cardioData?.steps.summary.aggregateValue == 2000)
        #expect(model.cardioData?.walkingMinutes.summary.aggregateValue == 20)
        #expect(model.cardioData?.cardioFitness.summary.latest?.value == 43.2)
        #expect(model.cardioData?.cyclingVO2Max.summary.latest?.value == 51.2)
        #expect(model.cardioData?.heartRateRecovery.summary.latest?.value == 24)
        #expect(model.detail(for: .cardioFitness)?.summary.metricID == .cardioFitness)
    }

    @Test("range changes clear mismatched data immediately and reload the new window")
    func rangeChangeClearsMismatch() async {
        let client = configuredClient()
        let model = makeModel(client: client)
        await model.load()
        #expect(model.overviewData != nil)

        model.selectedRange = .oneWeek

        #expect(model.window.current.startDay == "2026-12-23")
        #expect(model.overviewData == nil)
        #expect(model.metricDetails.isEmpty)
        #expect(model.state == .idle)

        await model.load()
        #expect(model.overviewData?.window.range == .oneWeek)
        #expect(model.overviewData?.window.current.startDay == "2026-12-23")
        #expect(client.capturedWeightHistoryDays == [365, 365])
    }

    @Test("training loads split a year into disjoint queries and deduplicate a boundary ride")
    func trainingSplitAndBoundaryRide() async {
        let client = configuredClient()
        let status = healthStatus(
            groups: healthFullGroups(
                healthWindow(.oneYear, endingOn: "2026-12-29"),
                groups: [.workouts]
            )
        )
        client.mockHealthHistoryStatus = status
        client.mockImportedWorkouts = []
        client.mockLegacyActivities = []
        let summary = client.mockTrainingSummary
        let fulfilled = HealthTrainingEntry(
            id: "plan-ride-p1",
            date: "2026-07-03",
            name: "Endurance Ride",
            kind: .ride,
            status: .fulfilled,
            reason: "Completed 2026-07-04",
            credit: 0,
            scheduledDate: "2026-07-03",
            planId: "ride-p1",
            adherence: .excluded
        )
        let completed = HealthTrainingEntry(
            id: "ride-abc",
            date: "2026-07-04",
            time: healthInstant("2026-07-04T12:00:00.000Z"),
            minutes: 60,
            name: "Endurance Ride",
            kind: .ride,
            status: .completed,
            reason: "Completed the following day",
            credit: 1,
            scheduledDate: "2026-07-03",
            planId: "ride-p1",
            adherence: .completed
        )
        client.mockTrainingCalendarEntries = [fulfilled, completed]
        let model = makeModel(client: client)
        model.selectedCategory = .training
        model.selectedRange = .oneYear

        await model.load()

        let requests = client.capturedTrainingCalendarRequests
        #expect(requests.count == 2)
        #expect(requests[0].from == "2025-12-30")
        #expect(requests[0].to == "2026-07-03")
        #expect(requests[1].from == "2026-07-04")
        #expect(requests[1].to == "2026-12-29")
        #expect(dayDifference(requests[0].from, requests[0].to) <= 185)
        #expect(dayDifference(requests[1].from, requests[1].to) <= 185)
        #expect(model.trainingData?.confirmedActivities.filter { $0.kind == .cycling }.count == 1)
        #expect(model.trainingData?.totalRecordedSeconds == 3600)
        #expect(model.trainingData?.summary?.currentStreak == summary.current)
        #expect(model.trainingData?.entries.count == 2)
    }

    @Test("long-range measurements follow 200-row pagination")
    func measurementPagination() async {
        let client = configuredClient()
        var measurements: [DiscreteMeasurementRecord] = []
        let calendar = HealthHistoryDates.calendar(timeZone: healthNewYork)
        for offset in 0..<450 {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: now) else { continue }
            let dayString = healthDayString(day)
            measurements.append(
                healthMeasurement(
                    type: .bodyFatPercentage,
                    sampleId: String(format: "00000000-0000-4000-8000-%012d", offset),
                    startAt: "\(dayString)T17:00:00.000Z",
                    value: 20 + Double(offset % 5) * 0.1
                )
            )
        }
        client.mockMeasurements = measurements
        client.mockHealthHistoryStatus = healthStatus(
            groups: healthFullGroups(
                healthWindow(.oneYear, endingOn: "2026-12-29"),
                groups: [.measurements]
            )
        )
        let model = makeModel(client: client)
        model.selectedCategory = .body
        model.selectedRange = .oneYear

        await model.load()

        #expect(model.bodyData?.bodyFat.samples.count == 365)
        #expect(model.bodyData?.bodyFat.samples.first.map { healthDayString($0.date) } == "2026-12-29")
    }

    @Test("refresh clears cached results and issue retries recover after failure")
    func refreshAndRetry() async {
        let client = configuredClient()
        let model = makeModel(client: client)
        await model.load()
        let firstSummaryRequests = client.capturedTrainingSummaryRequests
        #expect(firstSummaryRequests == 1)

        await model.refresh()
        #expect(client.capturedTrainingSummaryRequests == 2)
        #expect(model.state == .loaded)

        let priorOverview = model.overviewData
        client.shouldFail = true
        await model.refresh()
        #expect(model.state == .failed("Mock error for testing"))
        #expect(model.overviewData?.pinnedMetrics == priorOverview?.pinnedMetrics)
        #expect(model.overviewData?.state == .failed("Mock error for testing"))
        #expect(model.errorMessage == "Mock error for testing")

        client.shouldFail = false
        await model.load()
        #expect(model.state == .loaded)
        #expect(model.errorMessage == nil)
        #expect(model.overviewData != nil)
    }

    @Test("not-configured history keeps legacy pins and training visible")
    func notConfiguredHistory() async {
        let client = configuredClient()
        client.mockHealthHistoryStatus = healthStatus(
            configured: false,
            enrolled: false,
            enabled: false,
            groups: [:]
        )
        let model = makeModel(client: client)

        await model.load()

        #expect(model.historyAccessState == .notConfigured)
        #expect(model.state == .loaded)
        #expect(model.overviewData != nil)
        #expect(model.overviewData?.state == .partial)
        #expect(model.overviewData?.pinnedMetrics.first { $0.metricID == .weight }?.latest?.value == 180.4)
        #expect(model.overviewData?.trainingSummary?.currentStreak == 4)
    }

    @Test("late superseded status response cannot replace the new range")
    func lateResponseIgnored() async {
        let client = configuredClient()
        let gate = StatusGate(status: client.mockHealthHistoryStatus)
        client.mockHealthHistoryStatusHandler = { await gate.request() }
        let model = makeModel(client: client)

        let first = Task { await model.load() }
        await gate.waitUntilEntered()
        model.selectedRange = .oneWeek
        let second = Task { await model.load() }
        await second.value
        #expect(model.window.range == .oneWeek)
        #expect(model.overviewData?.window.range == .oneWeek)

        await gate.release()
        await first.value
        #expect(model.window.range == .oneWeek)
        #expect(model.overviewData?.window.range == .oneWeek)
    }

    @Test("pin editing persists and reloads the new pinned metric")
    func pinEditing() async {
        let client = configuredClient()
        let defaults = MockUserDefaults()
        let fixedNow = now
        let model = HealthExplorerModel(
            apiClient: client,
            scope: scope,
            userDefaults: defaults,
            timeZone: healthNewYork,
            now: { fixedNow }
        )
        await model.load()

        model.addPin(.steps)
        #expect(model.pins == [.weight, .sleep, .hrv, .restingHeartRate, .steps])

        await model.load()
        #expect(model.overviewData?.pinnedMetrics.last?.metricID == .steps)
        #expect(model.overviewData?.pinnedMetrics.last?.latest?.value == 2000)

        let reloaded = HealthExplorerModel(
            apiClient: client,
            scope: scope,
            userDefaults: defaults,
            timeZone: healthNewYork,
            now: { fixedNow }
        )
        #expect(reloaded.pins == model.pins)

        model.resetPinsToDefaults()
        #expect(model.pins == HealthPinStore.defaultPins)
    }

    @Test("metric detail loading works outside the selected category")
    func metricDetailLoad() async {
        let client = configuredClient()
        let model = makeModel(client: client)
        model.selectedRange = .oneWeek
        await model.load()
        #expect(model.detail(for: .steps) == nil)

        await model.loadMetricDetail(for: .steps)

        #expect(model.selectedCategory == .overview)
        #expect(model.detail(for: .steps)?.summary.latest?.value == 2000)
        #expect(model.detail(for: .steps)?.summary.aggregateValue == 2000)
    }

    @Test("all category and range combinations publish data for the selected window")
    func allCategoryAndRangeCombinations() async {
        for category in HealthCategory.allCases {
            for range in HealthTimeRange.allCases {
                let client = configuredClient()
                let model = makeModel(client: client)
                model.selectedCategory = category
                model.selectedRange = range

                await model.load()

                #expect(model.window.range == range)
                switch category {
                case .overview:
                    #expect(model.overviewData?.window.range == range)
                case .training:
                    #expect(model.trainingData?.window.range == range)
                case .recovery:
                    #expect(model.recoveryData?.window.range == range)
                case .body:
                    #expect(model.bodyData?.window.range == range)
                case .cardio:
                    #expect(model.cardioData?.window.range == range)
                }
            }
        }
    }

    @Test("cache keys include scope, range, zone, and request generation")
    func cacheKeyScoping() {
        let bounds = windowBounds(for: .oneMonth)
        let base = HealthExplorerCacheKey(
            scope: scope,
            range: .oneMonth,
            startDay: bounds.startDay,
            endDay: bounds.endDay,
            timeZoneIdentifier: healthNewYork.identifier,
            generation: 1,
            slot: .dailyMovement
        )
        let otherScope = HealthExplorerCacheKey(
            scope: HealthExplorerScope(
                installationIdentifier: scope.installationIdentifier,
                apiEnvironment: "https://example.test/api/prod"
            ),
            range: .oneMonth,
            startDay: bounds.startDay,
            endDay: bounds.endDay,
            timeZoneIdentifier: healthNewYork.identifier,
            generation: 1,
            slot: .dailyMovement
        )
        let otherRange = HealthExplorerCacheKey(
            scope: scope,
            range: .oneWeek,
            startDay: bounds.startDay,
            endDay: bounds.endDay,
            timeZoneIdentifier: healthNewYork.identifier,
            generation: 1,
            slot: .dailyMovement
        )
        let otherZone = HealthExplorerCacheKey(
            scope: scope,
            range: .oneMonth,
            startDay: bounds.startDay,
            endDay: bounds.endDay,
            timeZoneIdentifier: "UTC",
            generation: 1,
            slot: .dailyMovement
        )
        let otherGeneration = HealthExplorerCacheKey(
            scope: scope,
            range: .oneMonth,
            startDay: bounds.startDay,
            endDay: bounds.endDay,
            timeZoneIdentifier: healthNewYork.identifier,
            generation: 2,
            slot: .dailyMovement
        )

        #expect(base != otherScope)
        #expect(base != otherRange)
        #expect(base != otherZone)
        #expect(base != otherGeneration)
    }

    private func makeModel(client: MockAPIClient) -> HealthExplorerModel {
        let fixedNow = now
        return HealthExplorerModel(
            apiClient: client,
            scope: scope,
            userDefaults: MockUserDefaults(),
            timeZone: healthNewYork,
            now: { fixedNow }
        )
    }

    private func configuredClient() -> MockAPIClient {
        let client = MockAPIClient.empty
        let window = healthWindow(.oneMonth, endingOn: "2026-12-29")
        client.mockHealthHistoryStatus = healthStatus(
            groups: healthFullGroups(
                window,
                groups: [.dailyMovement, .workouts, .measurements, .overnightVitals]
            )
        )
        client.mockHRVHistory = [
            HRVHistoryEntry(id: "hrv-prev", date: "2026-11-20", avgMs: 40),
            HRVHistoryEntry(id: "hrv-1", date: "2026-12-28", avgMs: 45),
            HRVHistoryEntry(id: "hrv-2", date: "2026-12-29", avgMs: 48),
        ]
        client.mockRHRHistory = [
            RHRHistoryEntry(id: "rhr-prev", date: "2026-11-20", avgBpm: 60),
            RHRHistoryEntry(id: "rhr-1", date: "2026-12-29", avgBpm: 58),
        ]
        client.mockSleepHistory = [
            SleepHistoryEntry(id: "sleep-prev", date: "2026-11-20", totalSleepMinutes: 400, coreMinutes: 200, deepMinutes: 80, remMinutes: 100, awakeMinutes: 20, sleepEfficiency: 92),
            SleepHistoryEntry(id: "sleep-1", date: "2026-12-28", totalSleepMinutes: 420, coreMinutes: 220, deepMinutes: 90, remMinutes: 100, awakeMinutes: 15, sleepEfficiency: 95),
            SleepHistoryEntry(id: "sleep-2", date: "2026-12-29", totalSleepMinutes: 480, coreMinutes: 250, deepMinutes: 100, remMinutes: 130, awakeMinutes: 10, sleepEfficiency: 96),
        ]
        client.mockWeightHistory = [
            HealthWeightRecord(id: "weight-prev", date: "2026-11-20", weightLbs: 181.2, source: "healthkit"),
            HealthWeightRecord(id: "weight-compose", date: "2026-12-28", weightLbs: 180.6, source: "healthkit"),
            HealthWeightRecord(id: "weight-latest", date: "2026-12-29", weightLbs: 180.4, source: "healthkit"),
        ]
        client.mockRecoveryBaseline = HealthRecoveryBaseline(hrvMedian: 42, hrvStdDev: 10, rhrMedian: 58)
        client.mockTrainingSummary = HealthTrainingSummary(
            today: "2026-12-29",
            timeZone: healthNewYork.identifier,
            current: 4,
            best: 9,
            completed: 12,
            resolved: 15,
            pending: 1,
            percent: 80,
            revision: "synthetic",
            coverageStart: "2026-09-01",
            verifiedThrough: "2026-12-29",
            delayed: false,
            todayCredit: 1
        )
        client.mockTrainingCalendarEntries = []
        client.mockImportedWorkouts = [
            healthWorkout(
                sampleId: "walk-1",
                type: .walking,
                startAt: "2026-12-28T17:00:00.000Z",
                durationSeconds: 1800
            ),
            healthWorkout(
                sampleId: "run-1",
                type: .running,
                startAt: "2026-12-27T17:00:00.000Z",
                durationSeconds: 1800
            ),
        ]
        client.mockLegacyActivities = [
            LegacyActivityProjection(
                id: "cycling-synthetic",
                kind: "ride",
                provider: "strava",
                name: "Synthetic Ride",
                startAt: "2026-12-27T15:00:00.000Z",
                endAt: "2026-12-27T16:00:00.000Z",
                durationMinutes: 60,
                distanceMeters: 30000,
                stravaId: 12345,
                sourceIdentities: nil
            ),
        ]
        client.mockMeasurements = [
            healthMeasurement(
                type: .bodyFatPercentage,
                sampleId: "fat-1",
                startAt: "2026-12-28T17:00:00.000Z",
                sourceName: "Smart Scale",
                value: 20
            ),
            healthMeasurement(
                type: .leanBodyMassKg,
                sampleId: "lean-1",
                startAt: "2026-12-28T17:00:30.000Z",
                sourceName: "Smart Scale",
                value: 64.2
            ),
            healthMeasurement(
                type: .vo2Max,
                sampleId: "vo2-1",
                startAt: "2026-12-28T17:40:00.000Z",
                sourceName: "Apple Watch",
                value: 43.2,
                vo2MaxMethod: "Watch Exercise"
            ),
            healthMeasurement(
                type: .heartRateRecoveryOneMinute,
                sampleId: "hrr-1",
                startAt: "2026-12-28T17:35:00.000Z",
                sourceName: "Apple Watch",
                value: 24,
                workoutSampleId: "walk-1"
            ),
        ]
        client.mockCyclingVO2MaxHistory = [
            HealthCyclingVO2MaxRecord(
                id: "cycling-vo2-1",
                date: "2026-12-28T12:00:00.000Z",
                value: 51.2,
                method: "ftp_derived",
                sourcePower: 250,
                sourceWeight: 75
            ),
        ]
        client.mockOvernightVitals = [
            healthOvernight(wakeDate: "2026-12-22", respiratory: 14.4, wristCelsius: 35.5),
            healthOvernight(wakeDate: "2026-12-23", respiratory: 14.5, wristCelsius: 35.6),
            healthOvernight(wakeDate: "2026-12-24", respiratory: 14.6, wristCelsius: 35.7),
            healthOvernight(wakeDate: "2026-12-25", respiratory: 14.4, wristCelsius: 35.8),
            healthOvernight(wakeDate: "2026-12-26", respiratory: 14.5, wristCelsius: 35.9),
            healthOvernight(wakeDate: "2026-12-27", respiratory: 14.6, wristCelsius: 36.0),
            healthOvernight(wakeDate: "2026-12-28", respiratory: 14.5, wristCelsius: 36.1),
            healthOvernight(wakeDate: "2026-12-29", respiratory: 14.2, wristCelsius: 36.0),
        ]
        client.mockDailyMovement = (0..<7).map { offset in
            let currentDate = String(format: "2026-12-%02d", 23 + offset)
            return DailyMovementRecord(
                date: currentDate,
                reportingTimeZone: healthNewYork.identifier,
                steps: 2000,
                walkingMinutes: 20,
                coverage: .full,
                reducerVersion: "health-history-v1",
                computedAt: "2026-12-29T12:00:00.000Z"
            )
        } + (0..<7).map { offset in
            let previousDate = String(format: "2026-12-%02d", 16 + offset)
            return DailyMovementRecord(
                date: previousDate,
                reportingTimeZone: healthNewYork.identifier,
                steps: 1000,
                walkingMinutes: 10,
                coverage: .full,
                reducerVersion: "health-history-v1",
                computedAt: "2026-12-29T12:00:00.000Z"
            )
        }
        return client
    }

    private func dayDifference(_ start: String, _ end: String) -> Int {
        let calendar = HealthHistoryDates.calendar(timeZone: healthNewYork)
        guard let startDate = HealthHistoryDates.parseDay(start, timeZone: healthNewYork),
              let endDate = HealthHistoryDates.parseDay(end, timeZone: healthNewYork) else {
            return 0
        }
        return calendar.dateComponents([.day], from: startDate, to: endDate).day ?? 0
    }

    private func windowBounds(for range: HealthTimeRange) -> HealthDateBounds {
        healthWindow(range, endingOn: "2026-12-29").current
    }
}

private actor StatusGate {
    let status: HealthHistorySyncStatus
    private var calls = 0
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var enteredContinuation: CheckedContinuation<Void, Never>?

    init(status: HealthHistorySyncStatus) {
        self.status = status
    }

    func request() async -> HealthHistorySyncStatus {
        calls += 1
        if calls == 1 {
            enteredContinuation?.resume()
            enteredContinuation = nil
            await withCheckedContinuation { continuation in
                releaseContinuation = continuation
            }
        }
        return status
    }

    func waitUntilEntered() async {
        guard calls == 0 else { return }
        await withCheckedContinuation { continuation in
            enteredContinuation = continuation
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}
