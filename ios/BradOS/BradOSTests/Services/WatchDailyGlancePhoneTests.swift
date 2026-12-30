import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@MainActor
@Suite("Phone Watch daily glance publication")
struct WatchDailyGlancePhoneTests {
    private let storageKey = "brad_os_phone_watch_application_context"

    @Test("Daily glance persists through the existing Watch application context")
    func persistsGlanceInApplicationContext() throws {
        let suite = "WatchDailyGlancePhoneTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_798_641_000)
        let scope = GlanceTestScope("scope-1")
        let controller = makeController(defaults: defaults, scope: scope, now: now)
        let glance = WatchDailyGlanceSnapshot(
            localDate: "2026-12-30",
            recoveryPercent: 84,
            sleepMinutes: 452,
            liftCompletion: .completed,
            stretchCompletion: .notCompleted
        )

        controller.receiveWatchDailyGlancePublication(glance)

        let context = try #require(readContext(defaults))
        #expect(context.watchDailyGlanceSnapshot == glance)
        #expect(context.watchPresentationPayload.dailyGlance == glance)
        let merged = try #require(
            WatchPresentationMerger.apply(
                context.watchPresentationPayload,
                receivedAt: now,
                to: nil
            ).snapshot
        )
        #expect(merged.dailyGlance == glance)
    }

    @Test("Scope changes clear the daily glance while preserving elapsed state")
    func scopeChangeClearsGlance() throws {
        let suite = "WatchDailyGlancePhoneTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_798_641_000)
        let first = makeController(defaults: defaults, scope: GlanceTestScope("scope-1"), now: now)
        let glance = WatchDailyGlanceSnapshot(localDate: "2026-12-30", recoveryPercent: 84)
        first.receiveWatchDailyGlancePublication(glance)
        #expect(readContext(defaults)?.watchDailyGlanceSnapshot == glance)

        let second = makeController(defaults: defaults, scope: GlanceTestScope("scope-2"), now: now.addingTimeInterval(30))
        second.publishApplicationContext()

        let context = try #require(readContext(defaults))
        #expect(context.watchPresentationScopeToken == "scope-2")
        #expect(context.watchDailyGlanceSnapshot == nil)
        #expect(context.watchPresentationIsCleared)
    }

    @Test("An explicit nil glance clears only the daily metrics")
    func explicitNilClearsGlance() throws {
        let suite = "WatchDailyGlancePhoneTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_798_641_000)
        let controller = makeController(defaults: defaults, scope: GlanceTestScope("scope-1"), now: now)
        let glance = WatchDailyGlanceSnapshot(localDate: "2026-12-30", recoveryPercent: 84)
        controller.receiveWatchDailyGlancePublication(glance)
        controller.receiveWatchDailyGlancePublication(nil)

        let context = try #require(readContext(defaults))
        #expect(context.watchDailyGlanceSnapshot == nil)
        #expect(context.watchPresentationScopeToken == "scope-1")
        #expect(!context.watchPresentationIsCleared)
        let saved = WatchPresentationSnapshot(
            scopeToken: "scope-1",
            generatedAt: now,
            dailyGlance: glance
        )
        let merged = WatchPresentationMerger.apply(
            context.watchPresentationPayload,
            receivedAt: now,
            to: saved
        )
        #expect(merged.snapshot?.dailyGlance == nil)
    }

    @Test("Completing a lift updates today's glance without dropping recovery or sleep")
    func completingLiftUpdatesGlance() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York") ?? .current
        let day = try #require(WatchLocalDate.date(from: "2026-12-30", calendar: calendar))
        let now = try #require(calendar.date(bySettingHour: 15, minute: 0, second: 0, of: day))
        let elapsed = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: now.addingTimeInterval(-600),
            status: .ended,
            revision: 5
        )
        let existing = WatchDailyGlanceSnapshot(
            localDate: "2026-12-30",
            recoveryPercent: 84,
            sleepMinutes: 452,
            liftCompletion: .notCompleted,
            stretchCompletion: .notCompleted
        )
        let context = WorkoutApplicationContext.empty
            .applying(watchPresentationScopeToken: "scope-1")
            .applying(workoutElapsedState: elapsed)
            .applying(watchDailyGlanceSnapshot: existing)
        let workout = Workout(
            id: "workout-1",
            mesocycleId: "meso",
            planDayId: "day",
            weekNumber: 1,
            scheduledDate: now,
            status: .completed,
            startedAt: now.addingTimeInterval(-600),
            completedAt: now
        )
        let bridge = WatchWorkoutPresentationBridge(
            scopeTokenProvider: { "scope-1" },
            clock: { now },
            calendar: calendar
        )

        let updated = bridge.recordingTerminalWorkout(workout, in: context)
        #expect(updated.watchDailyGlanceSnapshot?.liftCompletion == .completed)
        #expect(updated.watchDailyGlanceSnapshot?.recoveryPercent == 84)
        #expect(updated.watchDailyGlanceSnapshot?.sleepMinutes == 452)
        #expect(updated.watchDailyGlanceSnapshot?.stretchCompletion == .notCompleted)

        let stale = WorkoutApplicationContext.empty
            .applying(watchPresentationScopeToken: "scope-1")
            .applying(workoutElapsedState: elapsed)
            .applying(watchDailyGlanceSnapshot: WatchDailyGlanceSnapshot(
                localDate: "2026-12-29",
                recoveryPercent: 84,
                sleepMinutes: 452
            ))
        let reset = bridge.recordingTerminalWorkout(workout, in: stale)
        #expect(reset.watchDailyGlanceSnapshot?.localDate == "2026-12-30")
        #expect(reset.watchDailyGlanceSnapshot?.recoveryPercent == nil)
        #expect(reset.watchDailyGlanceSnapshot?.sleepMinutes == nil)
        #expect(reset.watchDailyGlanceSnapshot?.liftCompletion == .completed)

        let tomorrow = try #require(calendar.date(byAdding: .day, value: 1, to: now))
        let nextDay = WatchDailyGlanceSnapshot(localDate: "2026-12-31", recoveryPercent: 70)
        let delayed = WatchWorkoutPresentationBridge(
            scopeTokenProvider: { "scope-1" },
            clock: { tomorrow },
            calendar: calendar
        ).recordingTerminalWorkout(workout, in: context.applying(watchDailyGlanceSnapshot: nextDay))
        #expect(delayed.watchDailyGlanceSnapshot == nextDay)
    }

    private func makeController(
        defaults: UserDefaults,
        scope: GlanceTestScope,
        now: Date
    ) -> WatchWorkoutController {
        WatchWorkoutController(
            defaults: defaults,
            session: nil,
            watchPresentation: WatchWorkoutPresentationBridge(
                scopeTokenProvider: { scope.token },
                clock: { now }
            )
        )
    }

    private func readContext(_ defaults: UserDefaults) -> WorkoutApplicationContext? {
        guard let data = defaults.data(forKey: storageKey) else { return nil }
        return try? JSONDecoder().decode(WorkoutApplicationContext.self, from: data)
    }
}

private final class GlanceTestScope {
    var token: String?

    init(_ token: String?) {
        self.token = token
    }
}
