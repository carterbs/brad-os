import Foundation
import Testing
@testable import BradOSCore

@Suite("Dashboard Watch presentation publication")
struct WatchPresentationDashboardPublicationTests {
    private let calendar = WatchTestSupport.calendar("America/New_York")

    @Test("loadDashboard publishes fresh sources, coverage, revisions, and stable dates")
    @MainActor
    func publishesScheduleSnapshot() async throws {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let clock = MutableClock(now)
        let scope = MutableScope("scope-1")
        let recorder = WatchScheduleRecorder()
        let mock = MockAPIClient()
        mock.mockWorkout = nil
        mock.mockWorkoutSchedule = [makeWorkout(id: "lift-fri", date: "2027-01-15", title: "Upper body")]
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .connected,
            events: [makeRide(id: "ride-tue", date: "2027-01-12", title: "Endurance ride")],
            lastSuccessfulAt: now,
            isStale: false,
            message: "Up to date"
        )
        let vm = makeViewModel(mock: mock, now: now, scope: scope, clock: clock, recorder: recorder)

        await vm.loadDashboard(date: now)

        let schedule = try #require(recorder.snapshots.last)
        #expect(recorder.events.count == 1)
        #expect(schedule.scopeToken == "scope-1")
        #expect(schedule.windowStartDate == "2027-01-11")
        #expect(schedule.windowEndDate == "2027-01-24")
        #expect(schedule.timeZoneIdentifier == "America/New_York")
        #expect(schedule.sources.count == 2)
        let lifts = try #require(schedule.source(.lifts))
        let rides = try #require(schedule.source(.rides))
        #expect(lifts.status == .fresh)
        #expect(lifts.lastSuccessfulSyncAt == now)
        #expect(lifts.coveredStartDate == "2027-01-11")
        #expect(lifts.coveredEndDate == "2027-01-24")
        #expect(rides.status == .fresh)
        #expect(rides.lastSuccessfulSyncAt == now)
        #expect(Set(schedule.items.map(\.id)) == ["lift:lift-fri", "ride:ride-tue"])

        let presentation = resolvePresentation(schedule: schedule, now: now)
        #expect(presentation.headerText == "Next · Tomorrow")
        #expect(presentation.titleText == "Endurance ride")
        #expect(presentation.detailText == "45 min")

        await vm.loadDashboard(date: now)
        #expect(recorder.events.count == 1)

        clock.now = now.addingTimeInterval(60)
        await vm.loadDashboard(date: now)
        #expect(recorder.events.count == 2)
        let nextSchedule = try #require(recorder.snapshots.last)
        #expect(nextSchedule.revision > schedule.revision)
        #expect(nextSchedule.source(.lifts)?.lastSuccessfulSyncAt == now.addingTimeInterval(60))
    }

    @Test("failed Intervals refresh preserves last success and never reports fresh data")
    @MainActor
    func failedRefreshPreservesLastSuccess() async throws {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let lastRideSuccess = WatchTestSupport.date("2027-01-05", calendar: calendar)
        let clock = MutableClock(now)
        let scope = MutableScope("scope-1")
        let recorder = WatchScheduleRecorder()
        let mock = MockAPIClient()
        mock.mockWorkout = nil
        mock.mockWorkoutSchedule = [makeWorkout(id: "lift-fri", date: "2027-01-15", title: "Upper body")]
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .connected,
            events: [makeRide(id: "ride-tue", date: "2027-01-12", title: "Endurance ride")],
            lastSuccessfulAt: lastRideSuccess,
            isStale: false,
            message: "Up to date"
        )
        let vm = makeViewModel(mock: mock, now: now, scope: scope, clock: clock, recorder: recorder)
        await vm.loadDashboard(date: now)
        #expect(recorder.snapshots.last?.source(.rides)?.status == .fresh)

        mock.shouldFail = true
        mock.mockError = .network(URLError(.timedOut))
        clock.now = now.addingTimeInterval(120)
        await vm.refreshIntervalsPlan()

        let failed = try #require(recorder.snapshots.last)
        let rides = try #require(failed.source(.rides))
        #expect(rides.status == .offline)
        #expect(rides.lastSuccessfulSyncAt == lastRideSuccess)
        #expect(rides.coveredStartDate == "2027-01-11")
        #expect(rides.coveredEndDate == "2027-01-24")

        let failedPresentation = resolvePresentation(schedule: failed, now: clock.now)
        #expect(failedPresentation.headerText == "Last synced Tue")
        #expect(failedPresentation.titleText == "Open to refresh")
        #expect(failedPresentation.detailText == "Known ride · Tomorrow")
        #expect(!failedPresentation.accessibilityText.contains("Next"))

        let recoveredAt = now.addingTimeInterval(240)
        mock.shouldFail = false
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .connected,
            events: [makeRide(id: "ride-wed", date: "2027-01-13", title: "Tempo ride")],
            lastSuccessfulAt: recoveredAt,
            isStale: false,
            message: "Up to date"
        )
        clock.now = recoveredAt
        await vm.refreshIntervalsPlan()

        let recovered = try #require(recorder.snapshots.last)
        #expect(recovered.source(.rides)?.status == .fresh)
        #expect(recovered.source(.rides)?.lastSuccessfulSyncAt == recoveredAt)
        let recoveredPresentation = resolvePresentation(schedule: recovered, now: recoveredAt)
        #expect(recoveredPresentation.headerText != "Last synced Tue")
        #expect(recoveredPresentation.titleText == "Tempo ride")
    }

    @Test("authorization failures produce source-specific partial copy without credentials")
    @MainActor
    func authorizationFailureMapping() async throws {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let lastSuccess = WatchTestSupport.date("2027-01-05", calendar: calendar)
        let clock = MutableClock(now)
        let scope = MutableScope("scope-1")
        let recorder = WatchScheduleRecorder()
        let mock = MockAPIClient()
        mock.mockWorkout = nil
        mock.mockWorkoutSchedule = [makeWorkout(id: "lift-fri", date: "2027-01-15", title: "Upper body")]
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .unauthorized,
            events: [makeRide(id: "cached-ride", date: "2027-01-12", title: "Cached ride")],
            lastSuccessfulAt: lastSuccess,
            isStale: true,
            message: "Intervals.icu rejected the server API key. Rotate the key in Secret Manager."
        )
        let vm = makeViewModel(mock: mock, now: now, scope: scope, clock: clock, recorder: recorder)
        await vm.loadDashboard(date: now)

        let schedule = try #require(recorder.snapshots.last)
        #expect(schedule.source(.rides)?.status == .unauthorized)
        #expect(schedule.source(.rides)?.lastSuccessfulSyncAt == lastSuccess)
        let presentation = resolvePresentation(schedule: schedule, now: now)
        #expect(presentation.titleText == "Open to refresh")
        #expect(presentation.accessibilityText.contains("Intervals.icu API key expired"))
        #expect(!presentation.accessibilityText.contains("Secret Manager"))
        #expect(!presentation.accessibilityText.contains("Rotate the key"))
    }

    @Test("not configured rides remain partial and are not silently disabled")
    @MainActor
    func notConfiguredMapping() async throws {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let mock = MockAPIClient()
        mock.mockWorkout = nil
        mock.mockWorkoutSchedule = [makeWorkout(id: "lift-fri", date: "2027-01-15", title: "Upper body")]
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .notConfigured,
            events: [],
            lastSuccessfulAt: nil,
            isStale: true,
            message: "Intervals.icu is not configured."
        )
        let recorder = WatchScheduleRecorder()
        let vm = makeViewModel(
            mock: mock,
            now: now,
            scope: MutableScope("scope-1"),
            clock: MutableClock(now),
            recorder: recorder
        )
        await vm.loadDashboard(date: now)
        let schedule = try #require(recorder.snapshots.last)
        #expect(schedule.source(.rides)?.status == .notConfigured)

        let presentation = resolvePresentation(schedule: schedule, now: now)
        #expect(presentation.titleText == "Open to refresh")
        #expect(presentation.accessibilityText.contains("Intervals.icu is not configured"))
    }

    @Test("skipped workout is removed even when the cached schedule still contains it")
    @MainActor
    func skippedWorkoutExcluded() async throws {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let workout = makeWorkout(id: "lift-today", date: "2027-01-11", title: "Upper body")
        let mock = MockAPIClient()
        mock.mockWorkout = workout
        mock.mockWorkoutSchedule = [workout]
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .connected,
            events: [],
            lastSuccessfulAt: now,
            isStale: false,
            message: "Up to date"
        )
        let recorder = WatchScheduleRecorder()
        let vm = makeViewModel(
            mock: mock,
            now: now,
            scope: MutableScope("scope-1"),
            clock: MutableClock(now),
            recorder: recorder
        )
        await vm.loadDashboard(date: now)
        #expect(recorder.snapshots.last?.items.contains { $0.activityID == "lift-today" } == true)

        try await vm.skipWorkout()
        let afterSkip = try #require(recorder.snapshots.last)
        #expect(afterSkip.items.contains { $0.activityID == "lift-today" } == false)
        let presentation = resolvePresentation(schedule: afterSkip, now: now)
        #expect(presentation.headerText == "Nothing scheduled")
    }

    @Test("initial offline load publishes explicit offline sources without old activity")
    @MainActor
    func offlineInitialLoad() async throws {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let mock = MockAPIClient()
        mock.shouldFail = true
        mock.mockError = .network(URLError(.notConnectedToInternet))
        let recorder = WatchScheduleRecorder()
        let vm = makeViewModel(
            mock: mock,
            now: now,
            scope: MutableScope("scope-1"),
            clock: MutableClock(now),
            recorder: recorder
        )
        await vm.loadDashboard(date: now)
        let schedule = try #require(recorder.snapshots.last)
        #expect(schedule.source(.lifts)?.status == .offline)
        #expect(schedule.source(.rides)?.status == .offline)
        #expect(schedule.items.isEmpty)

        let presentation = resolvePresentation(schedule: schedule, now: now)
        #expect(presentation.headerText == "Open to sync")
        #expect(presentation.titleText == "Schedule unavailable")
        #expect(presentation.accessibilityText.contains("Offline"))
    }

    @Test("scope changes publish a new scope and missing scope clears the Watch cache")
    @MainActor
    func scopeChangesPublishAndClear() async throws {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let scope = MutableScope("scope-1")
        let clock = MutableClock(now)
        let recorder = WatchScheduleRecorder()
        let mock = MockAPIClient()
        mock.mockWorkout = nil
        mock.mockWorkoutSchedule = [makeWorkout(id: "lift-fri", date: "2027-01-15", title: "Upper body")]
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .connected,
            events: [],
            lastSuccessfulAt: now,
            isStale: false,
            message: "Up to date"
        )
        let vm = makeViewModel(mock: mock, now: now, scope: scope, clock: clock, recorder: recorder)
        await vm.loadDashboard(date: now)
        let first = try #require(recorder.snapshots.last)
        #expect(first.scopeToken == "scope-1")

        scope.token = "scope-2"
        clock.now = now.addingTimeInterval(30)
        await vm.loadDashboard(date: now)
        let second = try #require(recorder.snapshots.last)
        #expect(second.scopeToken == "scope-2")
        #expect(second.revision > first.revision)

        scope.token = nil
        await vm.refreshIntervalsPlan()
        #expect(recorder.events.last == .clear)
    }

    @Test("Watch omits paused lifts and rides and keeps the first ride after return")
    @MainActor
    func supportsVacation() async throws {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let recorder = WatchScheduleRecorder()
        let mock = MockAPIClient()
        mock.mockWorkout = nil
        mock.mockVacationSnapshot = VacationSnapshot(
            revision: 3, planningDate: "2027-01-11", planningTimeZone: calendar.timeZone.identifier,
            verifiedAt: now, windows: [
                VacationWindow(id: "trip", startDate: "2027-01-11", lastAwayDate: "2027-01-15", scopes: [.training])
            ]
        )
        mock.mockWorkoutSchedule = [makeWorkout(id: "away", date: "2027-01-15", title: "Upper body")]
        mock.mockIntervalsPlan = IntervalsPlannedRidesResponse(
            status: .connected,
            events: [
                makeRide(id: "away", date: "2027-01-12", title: "Paused ride"),
                makeRide(id: "back", date: "2027-01-16", title: "Return ride")
            ],
            lastSuccessfulAt: now, isStale: false, message: "Up to date"
        )
        let vm = makeViewModel(
            mock: mock, now: now, scope: MutableScope("scope-1"), clock: MutableClock(now), recorder: recorder
        )
        await vm.loadDashboard(date: now)
        let snapshot = try #require(recorder.snapshots.last)
        #expect(snapshot.items.map(\.id) == ["ride:back"])
        #expect(snapshot.source(.rides)?.status == .fresh)
    }

    @MainActor
    private func makeViewModel(
        mock: MockAPIClient,
        now: Date,
        scope: MutableScope,
        clock: MutableClock,
        recorder: WatchScheduleRecorder
    ) -> DashboardViewModel {
        if mock.mockVacationSnapshot == nil {
            mock.mockVacationSnapshot = VacationSnapshot(
                revision: 1, planningDate: "2027-01-11", planningTimeZone: calendar.timeZone.identifier,
                verifiedAt: now, windows: []
            )
        }
        let coordinator = DashboardWatchPresentation(
            scopeTokenProvider: { scope.token },
            clock: { clock.now },
            publishEvent: { recorder.record($0) }
        )
        return DashboardViewModel(
            apiClient: mock,
            calendar: calendar,
            locale: WatchTestSupport.enUS,
            todayDate: now,
            watchPresentation: coordinator
        )
    }

    private func resolvePresentation(
        schedule: WatchScheduleSnapshot,
        now: Date
    ) -> WatchPresentation {
        WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(
                schedule: schedule,
                scopeToken: schedule.scopeToken,
                generatedAt: schedule.generatedAt
            ),
            context: WatchTestSupport.context(
                now: now,
                calendar: calendar,
                expectedScope: schedule.scopeToken
            )
        )
    }

    private func makeWorkout(id: String, date: String, title: String) -> Workout {
        Workout(
            id: id,
            mesocycleId: "meso",
            planDayId: "day",
            weekNumber: 1,
            scheduledDate: WatchTestSupport.date(date, calendar: calendar),
            status: .pending,
            planDayName: title
        )
    }

    private func makeRide(id: String, date: String, title: String) -> IntervalsPlannedRide {
        IntervalsPlannedRide(
            providerId: id,
            date: date,
            title: title,
            activityType: "Ride",
            durationMinutes: 45
        )
    }
}

private final class MutableClock {
    var now: Date

    init(_ now: Date) {
        self.now = now
    }
}

private final class MutableScope {
    var token: String?

    init(_ token: String?) {
        self.token = token
    }
}

private final class WatchScheduleRecorder {
    private(set) var events: [WatchSchedulePublicationEvent] = []

    var snapshots: [WatchScheduleSnapshot] {
        events.compactMap { event in
            if case .snapshot(let snapshot) = event { return snapshot }
            return nil
        }
    }

    func record(_ event: WatchSchedulePublicationEvent) {
        events.append(event)
    }
}
