import Foundation
import HealthKit
import Testing
@testable import Brad_OS
import BradOSCore

@Suite @MainActor
struct HealthKitRecoveryScoringTests {

    @Test("foreground refresh migrates a legacy cached baseline")
    func foregroundRefreshMigratesLegacyBaseline() async throws {
        let context = try makeManagerContext()
        defer { context.defaults.removePersistentDomain(forName: context.name) }
        seedLegacyBaseline(in: context.defaults, updatedAt: context.now)

        let manager = context.manager
        manager.hrvToday = 50
        manager.rhrToday = 60
        manager.sleepMetricsLoader = { _ in sleepMetrics(hours: 7.5) }
        manager.hrvHistoryResult = [
            HRVReading(date: context.day(-3), valueMs: 30),
            HRVReading(date: context.day(-2), valueMs: 40),
            HRVReading(date: context.day(-1), valueMs: 50)
        ]
        manager.rhrHistoryResult = [
            RHRReading(date: context.day(-3), valueBpm: 60),
            RHRReading(date: context.day(-2), valueBpm: 60),
            RHRReading(date: context.day(-1), valueBpm: 60)
        ]

        let recovery = try await manager.calculateRecoveryScore()
        let baseline = try #require(manager.cachedBaseline)

        #expect(manager.hrvHistoryRequests == [61])
        #expect(manager.rhrHistoryRequests == [61])
        #expect(baseline.isCurrentCalculation)
        #expect(baseline.hrvMedian == 40)
        #expect(abs(baseline.hrvStdDev - 14.826) < 0.0001)
        #expect(baseline.rhrMedian == 60)
        #expect(baseline.hrvDayCount == 3)
        #expect(recovery.score == 83)
        #expect(recovery.state == .ready)

        let persisted = try decodeCachedBaseline(from: context.defaults)
        #expect(persisted.isCurrentCalculation)
        #expect(persisted.hrvMedian == 40)
    }

    @Test("background sync migrates legacy cache and refreshes a stale current cache")
    func backgroundRefreshAndMigration() async throws {
        let context = try makeManagerContext()
        defer { context.defaults.removePersistentDomain(forName: context.name) }
        seedLegacyBaseline(in: context.defaults, updatedAt: context.now)

        let manager = context.manager
        manager.hrvToday = 50
        manager.rhrToday = 60
        manager.sleepMetricsLoader = { _ in sleepMetrics(hours: 7.5) }
        manager.hrvHistoryResult = [
            HRVReading(date: context.day(-3), valueMs: 30),
            HRVReading(date: context.day(-2), valueMs: 40),
            HRVReading(date: context.day(-1), valueMs: 50)
        ]
        manager.rhrHistoryResult = [
            RHRReading(date: context.day(-3), valueBpm: 60),
            RHRReading(date: context.day(-2), valueBpm: 60),
            RHRReading(date: context.day(-1), valueBpm: 60)
        ]

        let migrated = try await manager.calculateRecoveryScoreForBackground()
        #expect(manager.hrvHistoryRequests == [61])
        #expect(manager.rhrHistoryRequests == [61])
        #expect(migrated.baseline?.isCurrentCalculation == true)
        #expect(migrated.recovery.score == 83)

        manager.resetHistoryRequests()
        let cached = try await manager.calculateRecoveryScoreForBackground()
        #expect(manager.hrvHistoryRequests.isEmpty)
        #expect(manager.rhrHistoryRequests.isEmpty)
        #expect(cached.recovery.score == 83)

        manager.baselineLastUpdated = context.now.addingTimeInterval(-13 * 3600)
        manager.resetHistoryRequests()
        let refreshed = try await manager.calculateRecoveryScoreForBackground()
        #expect(manager.hrvHistoryRequests == [61])
        #expect(manager.rhrHistoryRequests == [61])
        #expect(refreshed.recovery.score == 83)
    }

    @Test("missing heart signals are neutral and baseline is never reused as current HRV")
    func missingHeartSignalsStayNeutral() async throws {
        let context = try makeManagerContext()
        defer { context.defaults.removePersistentDomain(forName: context.name) }

        let manager = context.manager
        manager.cacheBaseline(currentBaseline())
        manager.hrvToday = nil
        manager.rhrToday = 62
        manager.sleepMetricsLoader = { _ in sleepMetrics(hours: 7) }

        let missingHRV = try await manager.calculateRecoveryScore()
        #expect(missingHRV.hrvMs == 0)
        #expect(missingHRV.hrvVsBaseline == 0)
        #expect(missingHRV.rhrBpm == 62)
        #expect(missingHRV.rhrVsBaseline == 2)
        #expect(missingHRV.score == 70)
        #expect(missingHRV.state == .ready)

        manager.hrvToday = 50
        manager.rhrToday = nil
        manager.sleepMetricsLoader = { _ in SleepMetrics() }
        let missingRHR = try await manager.calculateRecoveryScoreForBackground().recovery
        #expect(missingRHR.hrvMs == 50)
        #expect(missingRHR.rhrBpm == 0)
        #expect(missingRHR.rhrVsBaseline == 0)
        #expect(missingRHR.score == 85)

        manager.hrvToday = nil
        manager.rhrToday = nil
        await #expect(throws: HealthKitError.self) {
            _ = try await manager.calculateRecoveryScore()
        }
    }

    @Test("sync payloads clamp to the unchanged backend schema")
    func syncPayloadCompatibility() throws {
        let extreme = RecoveryData(
            date: Date(timeIntervalSince1970: 1_700_000_000),
            hrvMs: 400,
            hrvVsBaseline: 500,
            rhrBpm: 250,
            rhrVsBaseline: 100,
            sleepHours: 30,
            sleepEfficiency: 120,
            deepSleepPercent: -5,
            score: 100,
            state: .ready
        )
        let payload = try #require(RecoverySyncData.make(
            date: "2026-12-30",
            recovery: extreme,
            baseline: currentBaseline()
        ))

        #expect(payload.hrvMs == 300)
        #expect(payload.hrvVsBaseline == 200)
        #expect(payload.rhrBpm == 200)
        #expect(payload.rhrVsBaseline == 50)
        #expect(payload.sleepHours == 24)
        #expect(payload.sleepEfficiency == 100)
        #expect(payload.deepSleepPercent == 0)
        #expect(payload.score == 100)
        #expect(payload.state == "ready")

        let missingRHR = RecoveryData(
            date: Date(timeIntervalSince1970: 1_700_000_000),
            hrvMs: 0,
            hrvVsBaseline: 0,
            rhrBpm: 0,
            rhrVsBaseline: 0,
            sleepHours: 0,
            sleepEfficiency: 0,
            deepSleepPercent: 0,
            score: 75,
            state: .ready
        )
        let fallback = try #require(RecoverySyncData.make(
            date: "2026-12-30",
            recovery: missingRHR,
            baseline: currentBaseline()
        ))
        #expect(fallback.rhrBpm == 60)
        let encoded = try JSONEncoder().encode(fallback)
        let restored = try JSONDecoder().decode(RecoverySnapshotResponse.self, from: encoded)
        #expect(restored.toRecoveryData()?.rhrBpm == 0)
        #expect(RecoverySyncData.make(date: "2026-12-30", recovery: missingRHR, baseline: nil) == nil)

        let clampedBaseline = try #require(RecoveryBaselineSyncData.make(
            RecoveryBaseline(
                hrvMedian: 40,
                hrvStdDev: 150,
                rhrMedian: 60,
                hrvDayCount: 60,
                rhrDayCount: 60,
                calculationVersion: RecoveryBaseline.currentCalculationVersion
            )
        ))
        #expect(clampedBaseline.hrvStdDev == 100)
        #expect(clampedBaseline.sampleCount == 60)

        let partialBaseline = RecoveryBaseline(
            hrvMedian: 40,
            hrvStdDev: 10,
            rhrMedian: 0,
            hrvDayCount: 60,
            rhrDayCount: 0,
            calculationVersion: RecoveryBaseline.currentCalculationVersion
        )
        #expect(RecoveryBaselineSyncData.make(partialBaseline) == nil)
    }
}

@MainActor
private final class RecoveryScoringTestManager: HealthKitManager {
    var hrvToday: Double?
    var rhrToday: Double?
    var hrvHistoryResult: [HRVReading] = []
    var rhrHistoryResult: [RHRReading] = []
    private(set) var hrvHistoryRequests: [Int] = []
    private(set) var rhrHistoryRequests: [Int] = []

    init(userDefaults: UserDefaults, calendar: Calendar, now: @escaping () -> Date) {
        super.init(userDefaults: userDefaults, calendar: calendar, now: now, syntheticQAEnabled: false)
    }

    override func fetchLatestHRV() async throws -> Double? {
        hrvToday
    }

    override func fetchTodayRHR() async throws -> Double? {
        rhrToday
    }

    override func fetchHRVHistory(days: Int) async throws -> [HRVReading] {
        hrvHistoryRequests.append(days)
        return hrvHistoryResult
    }

    override func fetchRHRHistory(days: Int) async throws -> [RHRReading] {
        rhrHistoryRequests.append(days)
        return rhrHistoryResult
    }

    func resetHistoryRequests() {
        hrvHistoryRequests = []
        rhrHistoryRequests = []
    }
}

@MainActor
private struct ManagerContext {
    let name: String
    let defaults: UserDefaults
    let calendar: Calendar
    let now: Date
    let manager: RecoveryScoringTestManager

    func day(_ offset: Int) -> Date {
        calendar.date(byAdding: .day, value: offset, to: now) ?? now
    }
}

@MainActor
private func makeManagerContext() throws -> ManagerContext {
    let name = "HealthKitRecoveryScoringTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defaults.removePersistentDomain(forName: name)
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
    let now = try #require(calendar.date(from: DateComponents(
        calendar: calendar,
        timeZone: calendar.timeZone,
        year: 2026,
        month: 12,
        day: 30,
        hour: 12
    )))
    let manager = RecoveryScoringTestManager(
        userDefaults: defaults,
        calendar: calendar,
        now: { now }
    )
    return ManagerContext(
        name: name,
        defaults: defaults,
        calendar: calendar,
        now: now,
        manager: manager
    )
}

@MainActor
private func seedLegacyBaseline(in defaults: UserDefaults, updatedAt: Date) {
    let legacy = #"{"hrvMedian":30,"hrvStdDev":12,"rhrMedian":55}"#
    defaults.set(Data(legacy.utf8), forKey: HealthKitManager.cachedBaselineKey)
    defaults.set(updatedAt, forKey: HealthKitManager.baselineUpdatedKey)
}

@MainActor
private func decodeCachedBaseline(from defaults: UserDefaults) throws -> RecoveryBaseline {
    let data = try #require(defaults.data(forKey: HealthKitManager.cachedBaselineKey))
    return try JSONDecoder().decode(RecoveryBaseline.self, from: data)
}

private func currentBaseline() -> RecoveryBaseline {
    RecoveryBaseline(
        hrvMedian: 40,
        hrvStdDev: 10,
        rhrMedian: 60,
        hrvDayCount: 60,
        rhrDayCount: 60,
        calculationVersion: RecoveryBaseline.currentCalculationVersion
    )
}

private func sleepMetrics(hours: Double) -> SleepMetrics {
    let totalSleep = hours * 3600
    return SleepMetrics(
        inBed: totalSleep,
        totalSleep: totalSleep,
        core: 0,
        deep: totalSleep * 0.2,
        rem: 0,
        awake: 0
    )
}
