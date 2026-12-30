import Foundation
import Testing
@testable import BradOSCore

@Suite("Daily metrics are independent from workout state")
struct WatchGlanceIsolationTests {
    private let now = Date(timeIntervalSince1970: 1_798_641_000)
    private let glance = WatchDailyGlanceSnapshot(localDate: "2026-12-30", recoveryPercent: 84)

    @Test("A new completion value in the cache cannot erase a resumable workout")
    func unknownCompletion() throws {
        let active = WatchTestSupport.active(startedAt: now.addingTimeInterval(-240), verifiedAt: now)
        let saved = WatchPresentationSnapshot(
            scopeToken: active.scopeToken, generatedAt: now, active: active, dailyGlance: glance
        )
        let encoded = try JSONEncoder().encode(saved)
        let text = String(decoding: encoded, as: UTF8.self)
            .replacingOccurrences(of: "unavailable", with: "future_state")
        let restored = try JSONDecoder().decode(WatchPresentationSnapshot.self, from: Data(text.utf8))
        #expect(restored.active == active)
        #expect(restored.dailyGlance?.liftCompletion != .completed)
    }

    @Test("A daily update survives an independent timer update and clears on a scope change")
    func contextLifecycle() throws {
        let base = WorkoutApplicationContext(watchPresentationScopeToken: WatchTestSupport.scope)
        let context = base.applying(watchDailyGlanceSnapshot: glance)
        let decoded = try JSONDecoder().decode(WorkoutApplicationContext.self, from: JSONEncoder().encode(context))
        let first = WatchPresentationMerger.apply(decoded.watchPresentationPayload, receivedAt: now, to: nil)
        let snapshot = try #require(first.snapshot)
        #expect(snapshot.dailyGlance == glance)
        let timer = WatchApplicationContextPayload(
            scopeToken: WatchTestSupport.scope,
            rest: WatchRestSnapshot(revision: 99, timer: nil)
        )
        let next = WatchPresentationMerger.apply(timer, receivedAt: now, to: snapshot)
        #expect(next.snapshot?.dailyGlance == glance)
        #expect(next.snapshot?.rest.revision == 99)
        let withoutMetrics = decoded.applying(watchDailyGlanceSnapshot: nil)
        let reset = WatchPresentationMerger.apply(
            withoutMetrics.watchPresentationPayload, receivedAt: now, to: next.snapshot
        )
        #expect(reset.snapshot?.dailyGlance == nil)
        #expect(reset.snapshot?.rest.revision == 99)
        let switched = decoded.applying(watchPresentationScopeToken: "another-scope")
        #expect(switched.watchDailyGlanceSnapshot == nil)
        let cleared = WatchPresentationMerger.apply(switched.watchPresentationPayload, receivedAt: now, to: next.snapshot)
        #expect(cleared.snapshot?.dailyGlance == nil)
    }
}

extension WatchGlanceIsolationTests {
    @MainActor
    @Test("A lift completed today still counts when the schedule has only upcoming sessions")
    func finishedLift() async {
        let calendar = WatchTestSupport.calendar("America/New_York")
        let day = "2026-12-30"
        let date = WatchTestSupport.date(day, hour: 15, calendar: calendar)
        let lift = CalendarActivity(
            id: "lift-1", type: .workout, date: date, completedAt: date, summary: ActivitySummary()
        )
        let mock = MockAPIClient()
        mock.mockWorkout = nil
        mock.mockWorkoutSchedule = []
        mock.mockCalendarData = CalendarData(
            startDate: day, endDate: day, days: [day: CalendarDayData(date: date, activities: [lift])]
        )
        var received: WatchDailyGlanceSnapshot?
        let publisher = DashboardWatchPresentation(
            scopeTokenProvider: { WatchTestSupport.scope }, clock: { date },
            publishEvent: { _ in }, publishGlance: { received = $0 }
        )
        let model = DashboardViewModel(
            apiClient: mock, calendar: calendar, todayDate: date, watchPresentation: publisher
        )
        await model.loadDashboard(date: date)
        #expect(model.todayActivities == [lift])
        #expect(received?.liftCompletion == .completed)
    }
}
