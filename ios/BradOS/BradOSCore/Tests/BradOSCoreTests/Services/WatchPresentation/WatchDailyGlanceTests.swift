import Foundation
import Testing
@testable import BradOSCore

@Suite("Watch daily glance publication")
struct WatchDailyGlanceTests {
    private let calendar = WatchTestSupport.calendar("America/New_York")

    @Test("Dashboard publishes recovery, sleep, and stretch completion for today")
    @MainActor
    func publishesDailyGlance() async throws {
        let now = WatchTestSupport.date("2026-12-30", hour: 10, calendar: calendar)
        let mock = MockAPIClient()
        mock.mockWorkout = nil
        mock.mockWorkoutSchedule = []
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .connected,
            events: [],
            lastSuccessfulAt: now,
            isStale: false,
            message: "Up to date"
        )
        mock.mockStretchSession = StretchSession(
            id: "stretch-1",
            completedAt: now,
            totalDurationSeconds: 300,
            regionsCompleted: 1,
            regionsSkipped: 0
        )
        mock.mockVacationSnapshot = VacationSnapshot(
            revision: 1,
            planningDate: "2026-12-30",
            planningTimeZone: calendar.timeZone.identifier,
            verifiedAt: now,
            windows: []
        )
        var received: [WatchDailyGlanceSnapshot?] = []
        let publisher = DashboardWatchPresentation(
            scopeTokenProvider: { WatchTestSupport.scope },
            clock: { now },
            publishEvent: { _ in },
            publishGlance: { received.append($0) }
        )
        let recovery = RecoveryData(
            date: now,
            hrvMs: 55,
            hrvVsBaseline: 2,
            rhrBpm: 58,
            rhrVsBaseline: -1,
            sleepHours: 7 + 32.0 / 60.0,
            sleepEfficiency: 91,
            deepSleepPercent: 20,
            score: 84,
            state: .ready
        )
        let viewModel = DashboardViewModel(
            apiClient: mock,
            calendar: calendar,
            locale: WatchTestSupport.enUS,
            todayDate: now,
            watchPresentation: publisher,
            recoveryLoader: { recovery }
        )

        await viewModel.loadDashboard(date: now)
        await viewModel.loadDashboard(date: now)

        let glance = try #require(received.compactMap { $0 }.last)
        #expect(received.compactMap { $0 }.count == 1)
        #expect(glance.localDate == "2026-12-30")
        #expect(glance.recoveryPercent == 84)
        #expect(glance.sleepMinutes == 452)
        #expect(glance.liftCompletion == .notCompleted)
        #expect(glance.stretchCompletion == .completed)
    }

    @Test("Yesterday recovery and stretch never appear as today")
    @MainActor
    func dropsYesterdayMetrics() async throws {
        let now = WatchTestSupport.date("2026-12-30", hour: 10, calendar: calendar)
        let yesterday = WatchTestSupport.date("2026-12-29", hour: 10, calendar: calendar)
        let mock = MockAPIClient()
        mock.mockWorkout = nil
        mock.mockWorkoutSchedule = []
        mock.mockStretchSession = StretchSession(
            id: "stretch-old",
            completedAt: yesterday,
            totalDurationSeconds: 300,
            regionsCompleted: 1,
            regionsSkipped: 0
        )
        mock.mockVacationSnapshot = VacationSnapshot(
            revision: 1,
            planningDate: "2026-12-30",
            planningTimeZone: calendar.timeZone.identifier,
            verifiedAt: now,
            windows: []
        )
        var received: [WatchDailyGlanceSnapshot?] = []
        let publisher = DashboardWatchPresentation(
            scopeTokenProvider: { WatchTestSupport.scope },
            clock: { now },
            publishEvent: { _ in },
            publishGlance: { received.append($0) }
        )
        let recovery = RecoveryData(
            date: yesterday,
            hrvMs: 55,
            hrvVsBaseline: 0,
            rhrBpm: 58,
            rhrVsBaseline: 0,
            sleepHours: 8,
            sleepEfficiency: 90,
            deepSleepPercent: 20,
            score: 84,
            state: .ready
        )
        let viewModel = DashboardViewModel(
            apiClient: mock,
            calendar: calendar,
            locale: WatchTestSupport.enUS,
            todayDate: now,
            watchPresentation: publisher,
            recoveryLoader: { recovery }
        )

        await viewModel.loadDashboard(date: now)

        let glance = try #require(received.compactMap { $0 }.last)
        #expect(glance.localDate == "2026-12-30")
        #expect(glance.recoveryPercent == nil)
        #expect(glance.sleepMinutes == nil)
        #expect(glance.stretchCompletion == .notCompleted)
    }

    @Test("Zero sleep is omitted instead of rendered as a zero duration")
    @MainActor
    func omitsZeroSleep() async throws {
        let now = WatchTestSupport.date("2026-12-30", hour: 10, calendar: calendar)
        let mock = MockAPIClient()
        mock.mockWorkout = nil
        mock.mockWorkoutSchedule = []
        mock.mockStretchSession = nil
        mock.mockVacationSnapshot = VacationSnapshot(
            revision: 1,
            planningDate: "2026-12-30",
            planningTimeZone: calendar.timeZone.identifier,
            verifiedAt: now,
            windows: []
        )
        var received: [WatchDailyGlanceSnapshot?] = []
        let publisher = DashboardWatchPresentation(
            scopeTokenProvider: { WatchTestSupport.scope },
            clock: { now },
            publishEvent: { _ in },
            publishGlance: { received.append($0) }
        )
        let recovery = RecoveryData(
            date: now,
            hrvMs: 55,
            hrvVsBaseline: 0,
            rhrBpm: 58,
            rhrVsBaseline: 0,
            sleepHours: 0,
            sleepEfficiency: 0,
            deepSleepPercent: 0,
            score: 84,
            state: .ready
        )
        let viewModel = DashboardViewModel(
            apiClient: mock,
            calendar: calendar,
            locale: WatchTestSupport.enUS,
            todayDate: now,
            watchPresentation: publisher,
            recoveryLoader: { recovery }
        )

        await viewModel.loadDashboard(date: now)

        let glance = try #require(received.compactMap { $0 }.last)
        #expect(glance.recoveryPercent == 84)
        #expect(glance.sleepMinutes == nil)
    }

    @Test("Scope changes clear the previous glance")
    @MainActor
    func scopeChangeClearsGlance() async throws {
        let now = WatchTestSupport.date("2026-12-30", hour: 10, calendar: calendar)
        var scope: String? = "scope-1"
        let mock = MockAPIClient()
        mock.mockWorkout = nil
        mock.mockWorkoutSchedule = []
        mock.mockVacationSnapshot = VacationSnapshot(
            revision: 1,
            planningDate: "2026-12-30",
            planningTimeZone: calendar.timeZone.identifier,
            verifiedAt: now,
            windows: []
        )
        var received: [WatchDailyGlanceSnapshot?] = []
        let publisher = DashboardWatchPresentation(
            scopeTokenProvider: { scope },
            clock: { now },
            publishEvent: { _ in },
            publishGlance: { received.append($0) }
        )
        let recovery = RecoveryData(
            date: now,
            hrvMs: 55,
            hrvVsBaseline: 0,
            rhrBpm: 58,
            rhrVsBaseline: 0,
            sleepHours: 7,
            sleepEfficiency: 90,
            deepSleepPercent: 20,
            score: 84,
            state: .ready
        )
        let viewModel = DashboardViewModel(
            apiClient: mock,
            calendar: calendar,
            locale: WatchTestSupport.enUS,
            todayDate: now,
            watchPresentation: publisher,
            recoveryLoader: { recovery }
        )

        await viewModel.loadDashboard(date: now)
        scope = nil
        publisher.publishGlance(from: viewModel)

        #expect(received.first.flatMap { $0 }?.recoveryPercent == 84)
        #expect(received.count == 2)
        #expect(received.last.map { $0 == nil } == true)
    }

    @Test("Daily glance sanitizes invalid dates and out-of-range values")
    func sanitizesSnapshot() {
        let snapshot = WatchDailyGlanceSnapshot(
            localDate: "not-a-date",
            recoveryPercent: 150,
            sleepMinutes: 2_000,
            liftCompletion: .completed
        )
        #expect(snapshot.localDate.isEmpty)
        #expect(snapshot.recoveryPercent == 100)
        #expect(snapshot.sleepMinutes == 1_440)
        #expect(snapshot.liftCompletion == .completed)

        let zero = WatchDailyGlanceSnapshot(
            localDate: "2026-12-30",
            recoveryPercent: -4,
            sleepMinutes: 0
        )
        #expect(zero.recoveryPercent == 0)
        #expect(zero.sleepMinutes == nil)
    }
}
