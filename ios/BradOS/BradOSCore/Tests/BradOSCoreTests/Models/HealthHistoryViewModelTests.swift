import Foundation
import Testing
@testable import BradOSCore

@Suite("HealthHistoryViewModel")
struct HealthHistoryViewModelTests {

    @Test("daily movement preserves gaps and weekly activities reconcile duplicates")
    @MainActor
    func loadAndReconcile() async {
        let mock = MockAPIClient()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let today = Date()
        let todayString = formatter.string(from: today)
        mock.mockHealthHistoryStatus = HealthHistorySyncStatus(
            schemaVersion: 1,
            configured: true,
            enrolled: true,
            enabled: true,
            generation: 1,
            reportingTimeZone: TimeZone.current.identifier,
            lastSuccessfulCommitAt: ISO8601DateFormatter().string(from: today),
            deletionPending: false,
            disconnectedAt: nil,
            groups: [:]
        )
        mock.mockDailyMovement = [
            DailyMovementRecord(
                date: todayString,
                reportingTimeZone: TimeZone.current.identifier,
                steps: 9000,
                walkingMinutes: 30,
                coverage: .full,
                reducerVersion: "v1",
                computedAt: ISO8601DateFormatter().string(from: today)
            ),
            DailyMovementRecord(
                date: formatter.string(from: Calendar.current.date(byAdding: .day, value: -1, to: today) ?? today),
                reportingTimeZone: TimeZone.current.identifier,
                steps: nil,
                walkingMinutes: nil,
                coverage: .none,
                reducerVersion: "v1",
                computedAt: ISO8601DateFormatter().string(from: today)
            ),
        ]
        mock.mockImportedWorkouts = ImportedWorkoutRecord.mockEntries
        mock.mockLegacyActivities = LegacyActivityProjection.mockEntries

        let viewModel = HealthHistoryViewModel(apiClient: mock, now: { today })
        await viewModel.load()

        #expect(viewModel.featureState == .loaded)
        #expect(viewModel.unavailableMessage == nil)
        let days = viewModel.recentMovementDays(count: 7)
        #expect(days.count == 7)
        #expect(days.last?.record?.steps == 9000)
        #expect(days[days.count - 2].record?.coverage == HealthCoverageState.none)
        #expect(days[days.count - 3].record == nil)

        // Strava/Health duplicate contributes once; a separate sample stays visible.
        let rideMatches = viewModel.reconciledActivities.filter {
            $0.canonicalId == "cycling-synthetic" || $0.healthSampleId == "123e4567-e89b-42d3-a456-426614174012"
        }
        #expect(rideMatches.count == 1)
        #expect(rideMatches.first?.sourceLabel == "Strava")
        #expect(viewModel.reconciledActivities.contains {
            $0.healthSampleId == "123e4567-e89b-42d3-a456-426614174010"
        })

        let weekStart = viewModel.weekStart(for: today)
        let week = viewModel.activities(inWeekStarting: weekStart)
        let expected = week.reduce(0) { $0 + ($1.durationSeconds ?? 0) }
        #expect(abs(viewModel.totalDurationSeconds(inWeekStarting: weekStart) - expected) < 0.001)
    }

    @Test("server not configured and App Check authorization failure surface clear states without erasing history")
    @MainActor
    func unavailableStatesPreserveHistory() async {
        let mock = MockAPIClient()
        mock.mockDailyMovement = DailyMovementRecord.mockEntries
        mock.healthHistoryStatusError = APIError(
            code: .healthSyncNotConfigured,
            message: "disabled",
            statusCode: 503
        )
        let viewModel = HealthHistoryViewModel(apiClient: mock)
        viewModel.dailyMovement = mock.mockDailyMovement
        await viewModel.load()
        #expect(viewModel.featureState == .notConfigured)
        #expect(viewModel.unavailableMessage?.contains("not available") == true)
        #expect(viewModel.dailyMovement.count == mock.mockDailyMovement.count)

        mock.healthHistoryStatusError = APIError(
            code: .forbidden,
            message: "auth",
            statusCode: 403
        )
        await viewModel.load()
        #expect(viewModel.featureState == .unauthorized)
        #expect(viewModel.unavailableMessage?.contains("App Check") == true)
    }

    @Test("sparse body composition, cardio, and overnight vitals keep actual dates and separate deviation")
    @MainActor
    func sparseHistoryMetrics() async {
        let mock = MockAPIClient()
        let bodyFat = HealthMetricHistoryViewModel(.bodyFat, apiClient: mock)
        await bodyFat.loadData()
        #expect(bodyFat.loadStatus == .loaded)
        #expect(bodyFat.allHistory.count == 1)
        #expect(bodyFat.allHistory.first?.value == 18.4)
        #expect(bodyFat.measurementRecords.first?.sourceName == "Smart Scale")

        let lean = HealthMetricHistoryViewModel(.leanMass, apiClient: mock)
        await lean.loadData()
        #expect(lean.measurementRecords.first?.context?.derived == true)

        let cardio = HealthMetricHistoryViewModel(.vo2Max, apiClient: mock)
        await cardio.loadData()
        #expect(cardio.measurementRecords.first?.context?.vo2MaxMethod == "Watch Exercise")

        let recovery = HealthMetricHistoryViewModel(.hrRecovery, apiClient: mock)
        await recovery.loadData()
        #expect(recovery.measurementRecords.first?.context?.workoutSampleId != nil)

        let respiratory = HealthMetricHistoryViewModel(.respiratoryRate, apiClient: mock)
        await respiratory.loadData()
        #expect(respiratory.allHistory.count == 13)
        #expect(respiratory.overnightRecords.contains {
            $0.respiratoryRateMedianBreathsPerMin == nil
        })

        let temperature = HealthMetricHistoryViewModel(.wristTemperature, apiClient: mock)
        await temperature.loadData()
        #expect(temperature.allHistory.count == 13)
        #expect(temperature.latestWristTemperatureDeviation != nil)
        #expect(temperature.wristTemperatureBaselineNightCount == 12)

        // A new Watch source revision starts a fresh baseline.
        mock.mockOvernightVitals = OvernightVitalsRecord.mockEntries.map { record in
            OvernightVitalsRecord(
                wakeDate: record.wakeDate,
                reportingTimeZone: record.reportingTimeZone,
                sleepStartAt: record.sleepStartAt,
                sleepEndAt: record.sleepEndAt,
                respiratoryRateMedianBreathsPerMin: record.respiratoryRateMedianBreathsPerMin,
                respiratoryRateSampleCount: record.respiratoryRateSampleCount,
                wristTemperatureCelsius: record.wristTemperatureCelsius,
                sourceName: record.sourceName,
                sourceBundle: record.sourceBundle,
                wristTemperatureDeviceRevision: "new-watch-revision",
                reducerVersion: record.reducerVersion,
                computedAt: record.computedAt
            )
        }
        let newWatch = HealthMetricHistoryViewModel(.wristTemperature, apiClient: mock)
        await newWatch.loadData()
        #expect(newWatch.latestWristTemperatureDeviation != nil)

        let sparseMock = MockAPIClient()
        let latestDate = formatterDayString(Date())
        sparseMock.mockOvernightVitals = [
            OvernightVitalsRecord(
                wakeDate: latestDate,
                reportingTimeZone: TimeZone.current.identifier,
                sleepStartAt: nil,
                sleepEndAt: nil,
                respiratoryRateMedianBreathsPerMin: nil,
                respiratoryRateSampleCount: nil,
                wristTemperatureCelsius: 35.8,
                sourceName: "Apple Watch",
                sourceBundle: "com.apple.health",
                wristTemperatureDeviceRevision: "rev-b",
                reducerVersion: "v1",
                computedAt: ISO8601DateFormatter().string(from: Date())
            )
        ]
        let insufficient = HealthMetricHistoryViewModel(.wristTemperature, apiClient: sparseMock)
        await insufficient.loadData()
        #expect(insufficient.latestWristTemperatureDeviation == nil)
        #expect(insufficient.wristTemperatureBaselineNightCount == 0)
    }

    private func formatterDayString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: date)
    }
}
