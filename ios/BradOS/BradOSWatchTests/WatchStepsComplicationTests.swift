import XCTest
import WidgetKit
@testable import Brad_OS_Watch

final class WatchStepsComplicationTests: XCTestCase {
    private let locale = Locale(identifier: "en_US_POSIX")

    func testMorningShowsStepsRecoverySleepAndPace() async throws {
        let calendar = makeCalendar("America/Los_Angeles")
        let now = makeDate("2027-01-11", hour: 10, calendar: calendar)
        let glance = WatchDailyGlanceSnapshot(
            localDate: "2027-01-11",
            recoveryPercent: 84,
            sleepMinutes: 452,
            liftCompletion: .notCompleted,
            stretchCompletion: .notCompleted
        )
        let snapshot = makeSnapshot(now: now, calendar: calendar, dailyGlance: glance)
        let querying = TestStepCountQuerying { start, _ in
            calendar.isDate(start, inSameDayAs: now) ? 2_418 : 2_100
        }
        let timeline = await makeSource(snapshot: snapshot, querying: querying).timeline(
            at: now,
            calendar: calendar,
            locale: locale
        )

        let initial = try XCTUnwrap(timeline.entries.first)
        let steps = try XCTUnwrap(initial.stepsContent)
        XCTAssertEqual(steps.phase, .morning)
        XCTAssertEqual(steps.formattedSteps, "2,418")
        XCTAssertEqual(steps.recoveryText, "84%")
        XCTAssertEqual(steps.sleepText, "7h 32m")
        XCTAssertEqual(steps.goalText, "7,582 to goal")
        XCTAssertEqual(steps.fillFraction, 0.2418, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(steps.usualFraction), 0.21, accuracy: 0.0001)
        XCTAssertEqual(steps.accessibilityLabel, "2,418 steps. 84 percent recovery. 7 hours 32 minutes sleep.")
    }

    func testAfternoonReflectsActualLiftAndStretchCompletions() async throws {
        let calendar = makeCalendar("America/Los_Angeles")
        let now = makeDate("2027-01-11", hour: 14, calendar: calendar)
        let glance = WatchDailyGlanceSnapshot(
            localDate: "2027-01-11",
            recoveryPercent: 84,
            sleepMinutes: 452,
            liftCompletion: .completed,
            stretchCompletion: .notCompleted
        )
        let snapshot = makeSnapshot(now: now, calendar: calendar, dailyGlance: glance)
        let querying = TestStepCountQuerying { _, _ in 2_418 }
        let timeline = await makeSource(snapshot: snapshot, querying: querying).timeline(
            at: now,
            calendar: calendar,
            locale: locale
        )

        let steps = try XCTUnwrap(try XCTUnwrap(timeline.entries.first).stepsContent)
        XCTAssertEqual(steps.phase, .afternoon)
        XCTAssertEqual(steps.liftCompletion, .completed)
        XCTAssertEqual(steps.stretchCompletion, .notCompleted)
        XCTAssertEqual(steps.accessibilityLabel, "2,418 steps. Lift completed. Stretch not completed.")

        let bothDone = WatchStepsComplicationContentFactory.make(
            reading: WatchStepsReadingResult(todaySteps: 2_418, usualStepsAtTime: nil),
            glance: WatchDailyGlanceSnapshot(
                localDate: "2027-01-11",
                liftCompletion: .completed,
                stretchCompletion: .completed
            ),
            date: now,
            calendar: calendar,
            locale: locale
        )
        XCTAssertEqual(bothDone.accessibilityLabel, "2,418 steps. Lift completed. Stretch completed.")
    }

    func testEveningShowsRemainingToGoalAndCapsAtFull() {
        let calendar = makeCalendar("America/Los_Angeles")
        let now = makeDate("2027-01-11", hour: 19, calendar: calendar)
        let remaining = WatchStepsComplicationContentFactory.make(
            reading: WatchStepsReadingResult(todaySteps: 2_418, usualStepsAtTime: 9_000),
            glance: nil,
            date: now,
            calendar: calendar,
            locale: locale
        )
        XCTAssertEqual(remaining.phase, .evening)
        XCTAssertEqual(remaining.goalText, "7,582 to goal")
        XCTAssertFalse(remaining.isGoalReached)

        let reached = WatchStepsComplicationContentFactory.make(
            reading: WatchStepsReadingResult(todaySteps: 10_000, usualStepsAtTime: 12_000),
            glance: nil,
            date: now,
            calendar: calendar,
            locale: locale
        )
        XCTAssertEqual(reached.goalText, "Goal reached")
        XCTAssertTrue(reached.isGoalReached)
        XCTAssertEqual(reached.fillFraction, 1)
        XCTAssertEqual(reached.usualFraction ?? -1, 1)
        XCTAssertEqual(reached.accessibilityLabel, "10,000 steps. Goal reached.")

        let overGoal = WatchStepsComplicationContentFactory.make(
            reading: WatchStepsReadingResult(todaySteps: 15_000, usualStepsAtTime: nil),
            glance: nil,
            date: now,
            calendar: calendar,
            locale: locale
        )
        XCTAssertEqual(overGoal.fillFraction, 1)
        XCTAssertEqual(overGoal.goalText, "Goal reached")
    }

    func testMissingStepsKeepOtherMetricsAndNeverFakeZero() async {
        let calendar = makeCalendar("America/Los_Angeles")
        let now = makeDate("2027-01-11", hour: 10, calendar: calendar)
        let glance = WatchDailyGlanceSnapshot(
            localDate: "2027-01-11",
            recoveryPercent: 84,
            sleepMinutes: 452
        )
        let missing = WatchStepsComplicationContentFactory.make(
            reading: .unavailable,
            glance: glance,
            date: now,
            calendar: calendar,
            locale: locale
        )
        XCTAssertNil(missing.steps)
        XCTAssertNil(missing.formattedSteps)
        XCTAssertEqual(missing.fillFraction, 0)
        XCTAssertNil(missing.usualFraction)
        XCTAssertNil(missing.goalText)
        XCTAssertEqual(missing.recoveryText, "84%")
        XCTAssertEqual(missing.sleepText, "7h 32m")
        XCTAssertEqual(missing.accessibilityLabel, "Steps unavailable. 84 percent recovery. 7 hours 32 minutes sleep.")

        let unavailable = TestStepCountQuerying(isAvailable: false)
        let unavailableReading = await WatchHealthKitStepsReader(querying: unavailable).read(at: now, calendar: calendar)
        XCTAssertEqual(unavailableReading, .unavailable)
        XCTAssertTrue(unavailable.requests.isEmpty)

        let noSamples = TestStepCountQuerying { _, _ in nil }
        let emptyReading = await WatchHealthKitStepsReader(querying: noSamples).read(at: now, calendar: calendar)
        XCTAssertNil(emptyReading.todaySteps)
        XCTAssertNil(emptyReading.usualStepsAtTime)
        XCTAssertEqual(noSamples.requests.count, 8)
    }

    func testBaselineUsesPriorSevenDaysWithDataOnly() async {
        let calendar = makeCalendar("America/New_York")
        let now = makeDate("2027-01-11", hour: 10, calendar: calendar)
        let todayStart = calendar.startOfDay(for: now)
        let valuesByOffset: [Int: Int?] = [1: 1_000, 2: nil, 3: 3_000, 4: 2_000, 5: 4_000, 6: nil, 7: 5_000]
        let querying = TestStepCountQuerying { start, end in
            let dayStart = calendar.startOfDay(for: start)
            let offset = calendar.dateComponents([.day], from: dayStart, to: todayStart).day ?? 0
            if offset == 0 { return 3_000 }
            return valuesByOffset[offset] ?? nil
        }

        let reading = await WatchHealthKitStepsReader(querying: querying).read(at: now, calendar: calendar)
        XCTAssertEqual(reading.todaySteps, 3_000)
        XCTAssertEqual(reading.usualStepsAtTime, 3_000)
        XCTAssertEqual(querying.requests.count, 8)
        let priorRequests = querying.requests.filter { $0.start != todayStart }
        XCTAssertEqual(priorRequests.count, 7)
        for request in priorRequests {
            XCTAssertEqual(calendar.component(.hour, from: request.end), 10)
            XCTAssertEqual(calendar.component(.minute, from: request.end), 0)
            XCTAssertEqual(request.start, calendar.startOfDay(for: request.start))
        }

        XCTAssertNil(WatchStepsBaseline.usual(from: []))
        XCTAssertEqual(WatchStepsBaseline.usual(from: [0]), 0)
        XCTAssertEqual(WatchStepsBaseline.usual(from: [100, 400, 200, 300]), 250)
    }

    func testDSTUsesLocalWallClockAndSkipsNonexistentTime() throws {
        let calendar = makeCalendar("America/New_York")
        let springForward = try XCTUnwrap(localDate("2027-03-14", hour: 9, minute: 30, calendar: calendar))
        let dayBefore = try XCTUnwrap(localDate("2027-03-13", hour: 9, minute: 30, calendar: calendar))
        let sameSpringTime = try XCTUnwrap(
            WatchStepsDateMath.sameLocalTime(onDayContaining: dayBefore, timeOf: springForward, calendar: calendar)
        )
        XCTAssertEqual(calendar.component(.hour, from: sameSpringTime), 9)
        XCTAssertEqual(calendar.component(.minute, from: sameSpringTime), 30)
        XCTAssertEqual(springForward.timeIntervalSince(sameSpringTime), 23 * 3_600)

        let fallBack = try XCTUnwrap(localDate("2027-11-07", hour: 9, minute: 30, calendar: calendar))
        let fallBefore = try XCTUnwrap(localDate("2027-11-06", hour: 9, minute: 30, calendar: calendar))
        let sameFallTime = try XCTUnwrap(
            WatchStepsDateMath.sameLocalTime(onDayContaining: fallBefore, timeOf: fallBack, calendar: calendar)
        )
        XCTAssertEqual(fallBack.timeIntervalSince(sameFallTime), 25 * 3_600)

        let missingReference = try XCTUnwrap(localDate("2027-03-13", hour: 2, minute: 30, calendar: calendar))
        XCTAssertNil(
            WatchStepsDateMath.sameLocalTime(
                onDayContaining: springForward,
                timeOf: missingReference,
                calendar: calendar
            )
        )
    }

    func testMidnightInvalidatesYesterdayStepsAndGlance() async throws {
        let calendar = makeCalendar("America/Los_Angeles")
        let now = makeDate("2027-01-11", hour: 20, calendar: calendar)
        let glance = WatchDailyGlanceSnapshot(
            localDate: "2027-01-11",
            recoveryPercent: 84,
            sleepMinutes: 452,
            liftCompletion: .completed,
            stretchCompletion: .completed
        )
        let snapshot = makeSnapshot(now: now, calendar: calendar, dailyGlance: glance)
        let querying = TestStepCountQuerying { start, _ in
            calendar.isDate(start, inSameDayAs: now) ? 2_418 : 2_100
        }
        let timeline = await makeSource(snapshot: snapshot, querying: querying).timeline(
            at: now,
            calendar: calendar,
            locale: locale
        )
        let midnight = try XCTUnwrap(WatchLocalDate.nextMidnight(after: now, calendar: calendar))
        let midnightEntry = try XCTUnwrap(timeline.entries.first(where: { $0.date == midnight }))
        let midnightSteps = try XCTUnwrap(midnightEntry.stepsContent)
        XCTAssertNil(midnightSteps.steps)
        XCTAssertNil(midnightSteps.formattedSteps)
        XCTAssertNil(midnightSteps.usualStepsAtTime)
        XCTAssertNil(midnightSteps.recoveryText)
        XCTAssertNil(midnightSteps.sleepText)
        XCTAssertNil(midnightSteps.goalText)
        XCTAssertEqual(midnightSteps.accessibilityLabel, "Steps unavailable.")
        XCTAssertEqual(
            timeline.refreshDate,
            now.addingTimeInterval(WatchStepsComplicationPolicy.refreshInterval)
        )
    }

    func testPhaseBoundaryEntriesSwitchBottomRow() async throws {
        let calendar = makeCalendar("America/Los_Angeles")
        let now = makeDate("2027-01-11", hour: 10, calendar: calendar)
        let glance = WatchDailyGlanceSnapshot(
            localDate: "2027-01-11",
            recoveryPercent: 84,
            sleepMinutes: 452,
            liftCompletion: .completed,
            stretchCompletion: .notCompleted
        )
        let snapshot = makeSnapshot(now: now, calendar: calendar, dailyGlance: glance)
        let querying = TestStepCountQuerying { _, _ in 2_418 }
        let timeline = await makeSource(snapshot: snapshot, querying: querying).timeline(
            at: now,
            calendar: calendar,
            locale: locale
        )

        let noon = try XCTUnwrap(calendar.date(bySettingHour: 12, minute: 0, second: 0, of: now))
        let evening = try XCTUnwrap(calendar.date(bySettingHour: 18, minute: 0, second: 0, of: now))
        let noonEntry = try XCTUnwrap(timeline.entries.first(where: { $0.date == noon }))
        let eveningEntry = try XCTUnwrap(timeline.entries.first(where: { $0.date == evening }))
        XCTAssertEqual(noonEntry.stepsContent?.phase, .afternoon)
        XCTAssertEqual(eveningEntry.stepsContent?.phase, .evening)
        XCTAssertEqual(eveningEntry.stepsContent?.goalText, "7,582 to goal")
        XCTAssertEqual(timeline.entries.map(\.date), timeline.entries.map(\.date).sorted())
    }

    func testStaleGlanceDateIsNeverShownToday() async throws {
        let calendar = makeCalendar("America/Los_Angeles")
        let now = makeDate("2027-01-11", hour: 10, calendar: calendar)
        let stale = WatchDailyGlanceSnapshot(
            localDate: "2027-01-10",
            recoveryPercent: 84,
            sleepMinutes: 452,
            liftCompletion: .completed,
            stretchCompletion: .completed
        )
        let snapshot = makeSnapshot(now: now, calendar: calendar, dailyGlance: stale)
        let querying = TestStepCountQuerying { _, _ in 2_418 }
        let timeline = await makeSource(snapshot: snapshot, querying: querying).timeline(
            at: now,
            calendar: calendar,
            locale: locale
        )
        let steps = try XCTUnwrap(try XCTUnwrap(timeline.entries.first).stepsContent)
        XCTAssertNil(steps.recoveryText)
        XCTAssertNil(steps.sleepText)
        XCTAssertEqual(steps.liftCompletion, .unavailable)
        XCTAssertEqual(steps.stretchCompletion, .unavailable)
        XCTAssertEqual(steps.accessibilityLabel, "2,418 steps.")
    }

    func testCircularTimelineDoesNotReadHealthKit() async throws {
        let calendar = makeCalendar("America/New_York")
        let now = makeDate("2027-01-11", hour: 10, calendar: calendar)
        let query = TestStepCountQuerying { _, _ in 4_000 }
        let source = BradOSWatchComplicationSource(
            store: StepsPresentationStore(result: .empty),
            stepsReader: WatchHealthKitStepsReader(querying: query)
        )
        let timeline = await source.timeline(at: now, calendar: calendar, locale: locale, includeSteps: false)
        XCTAssertTrue(query.requests.isEmpty)
        XCTAssertNil(try XCTUnwrap(timeline.entries.first).stepsContent)
    }

    func testActiveSessionTakesPriorityOverSteps() async throws {
        let calendar = makeCalendar("America/Los_Angeles")
        let now = makeDate("2027-01-11", hour: 10, calendar: calendar)
        let activeStates: [(WatchActiveProgress, Date)] = [
            (.pendingSet, now),
            (.allSetsFinished, now),
            (.pendingSet, now.addingTimeInterval(-20 * 60))
        ]
        let expectedSymbols = ["dumbbell.fill", "checkmark.circle.fill", "questionmark.circle.fill"]
        for (index, state) in activeStates.enumerated() {
            let (progress, verifiedAt) = state
            let active = WatchActiveSnapshot(
                scopeToken: "scope-1",
                revision: 2,
                workoutId: "workout-1",
                status: .active,
                startedAt: now.addingTimeInterval(-30 * 60),
                verifiedAt: verifiedAt,
                dayName: "Upper body",
                exercise: WatchActiveExerciseSnapshot(
                    progress: progress,
                    exerciseId: "bench",
                    exerciseName: "Bench Press",
                    nextSetId: progress == .pendingSet ? "set-2" : nil,
                    nextSetNumber: progress == .pendingSet ? 2 : nil,
                    totalSets: 3
                )
            )
            let snapshot = makeSnapshot(
                now: now,
                calendar: calendar,
                active: active,
                dailyGlance: WatchDailyGlanceSnapshot(localDate: "2027-01-11", recoveryPercent: 84)
            )
            let querying = TestStepCountQuerying { _, _ in 2_418 }
            let timeline = await makeSource(snapshot: snapshot, querying: querying).timeline(
                at: now,
                calendar: calendar,
                locale: locale
            )
            let initial = try XCTUnwrap(timeline.entries.first)
            XCTAssertNil(initial.stepsContent)
            XCTAssertTrue(querying.requests.isEmpty)
            XCTAssertEqual(initial.content.symbolName, expectedSymbols[index])
        }
    }

    func testPrivacyRedactionHidesStepsMetricsAndTapURL() throws {
        let calendar = makeCalendar("America/Los_Angeles")
        let now = makeDate("2027-01-11", hour: 10, calendar: calendar)
        let entry = WatchComplicationEntry(
            date: now,
            content: WatchComplicationContent(
                symbolName: "dumbbell.fill",
                statusLine: "Next · Today",
                title: "Upper body",
                detailLine: nil,
                circularLabel: "Today",
                accessibilityLabel: "Next activity today, Upper body",
                destinationURL: URL(string: "brados://watch/next?source=lift&id=workout-1&date=2027-01-11&revision=1"),
                restDeadline: nil
            ),
            stepsContent: WatchStepsComplicationContentFactory.make(
                reading: WatchStepsReadingResult(todaySteps: 2_418, usualStepsAtTime: 2_100),
                glance: WatchDailyGlanceSnapshot(localDate: "2027-01-11", recoveryPercent: 84, sleepMinutes: 452),
                date: now,
                calendar: calendar,
                locale: locale
            )
        )

        XCTAssertEqual(
            entry.accessibilityLabel(for: .accessoryRectangular, isPrivacyRedacted: true),
            "Open BradOS"
        )
        XCTAssertNil(entry.destinationURL(for: .accessoryRectangular, isPrivacyRedacted: true))
        XCTAssertEqual(
            entry.destinationURL(for: .accessoryRectangular, isPrivacyRedacted: false),
            WatchComplicationEntry.paceURL
        )
        XCTAssertEqual(
            entry.destinationURL(for: .accessoryCircular, isPrivacyRedacted: false),
            entry.content.destinationURL
        )
        XCTAssertEqual(
            entry.accessibilityLabel(for: .accessoryCircular, isPrivacyRedacted: false),
            entry.content.accessibilityLabel
        )
        XCTAssertTrue(
            entry.accessibilityLabel(for: .accessoryRectangular, isPrivacyRedacted: false).contains("2,418 steps")
        )

        let active = WatchComplicationEntry(date: now, content: entry.content, stepsContent: nil)
        XCTAssertEqual(
            active.destinationURL(for: .accessoryRectangular, isPrivacyRedacted: false),
            active.content.destinationURL
        )
    }

    func testUnfilledTrackCanShowBaselineTick() {
        let calendar = makeCalendar("America/Los_Angeles")
        let now = makeDate("2027-01-11", hour: 10, calendar: calendar)
        let content = WatchStepsComplicationContentFactory.make(
            reading: WatchStepsReadingResult(todaySteps: 0, usualStepsAtTime: 5_000),
            glance: nil,
            date: now,
            calendar: calendar,
            locale: locale
        )
        XCTAssertEqual(content.fillFraction, 0)
        XCTAssertEqual(content.usualFraction ?? -1, 0.5)
        XCTAssertEqual(content.formattedSteps, "0")
    }

    private func makeSource(
        snapshot: WatchPresentationSnapshot,
        querying: TestStepCountQuerying
    ) -> BradOSWatchComplicationSource {
        BradOSWatchComplicationSource(
            store: StepsPresentationStore(result: .loaded(snapshot)),
            stepsReader: WatchHealthKitStepsReader(querying: querying)
        )
    }

    private func makeSnapshot(
        now: Date,
        calendar: Calendar,
        active: WatchActiveSnapshot? = nil,
        dailyGlance: WatchDailyGlanceSnapshot? = nil
    ) -> WatchPresentationSnapshot {
        let elapsed = active.map {
            WatchElapsedSnapshot(
                workoutId: $0.workoutId,
                startedAt: $0.startedAt,
                status: .active,
                revision: $0.revision
            )
        }
        return WatchPresentationSnapshot(
            scopeToken: "scope-1",
            generatedAt: now,
            active: active,
            elapsed: elapsed,
            rest: .empty,
            dailyGlance: dailyGlance
        )
    }

    private func makeCalendar(_ identifier: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: identifier) ?? .current
        calendar.locale = locale
        return calendar
    }

    private func makeDate(_ localDate: String, hour: Int, calendar: Calendar) -> Date {
        let day = WatchLocalDate.date(from: localDate, calendar: calendar) ?? Date()
        return calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day) ?? day
    }

    private func localDate(
        _ localDate: String,
        hour: Int,
        minute: Int,
        calendar: Calendar
    ) -> Date? {
        let day = WatchLocalDate.date(from: localDate, calendar: calendar)
        return day.flatMap { calendar.date(bySettingHour: hour, minute: minute, second: 0, of: $0) }
    }
}

final class TestStepCountQuerying: WatchStepCountQuerying, @unchecked Sendable {
    let isAvailable: Bool
    private let handler: (Date, Date) -> Int?
    private(set) var requests: [WatchStepInterval] = []

    init(isAvailable: Bool = true, handler: @escaping (Date, Date) -> Int? = { _, _ in nil }) {
        self.isAvailable = isAvailable
        self.handler = handler
    }

    func cumulativeSteps(from start: Date, to end: Date) async -> Int? {
        requests.append(WatchStepInterval(start: start, end: end))
        return handler(start, end)
    }
}

final class StepsPresentationStore: WatchPresentationStoring, @unchecked Sendable {
    private let result: WatchPresentationStoreReadResult

    init(result: WatchPresentationStoreReadResult) {
        self.result = result
    }

    func read() -> WatchPresentationStoreReadResult { result }
    func write(_ snapshot: WatchPresentationSnapshot) -> Bool { true }
    func clear() -> Bool { true }
}
