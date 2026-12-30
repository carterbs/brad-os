import XCTest
@testable import Brad_OS_Watch

final class WatchComplicationSourceTests: XCTestCase {
    func testTimelineShowsRestAndReplacesAtDeadline() async throws {
        let fixture = makeFixture(active: true, restDeadline: fixtureNow().addingTimeInterval(60))
        let store = WidgetPresentationStoreSpy(result: .loaded(fixture.snapshot))
        let source = makeSource(store: store)

        let timeline = await source.timeline(
            at: fixture.now,
            calendar: fixture.calendar,
            locale: Locale(identifier: "en_US_POSIX")
        )

        let initial = try XCTUnwrap(timeline.entries.first)
        XCTAssertEqual(initial.content.symbolName, "timer")
        XCTAssertEqual(initial.content.statusLine, "Rest")
        XCTAssertEqual(initial.content.title, "Bench Press")
        XCTAssertEqual(initial.content.detailLine, "Set 3 next")
        XCTAssertEqual(initial.content.circularLabel, "Rest")
        XCTAssertEqual(initial.content.restDeadline, fixture.restDeadline)
        XCTAssertNotNil(initial.content.destinationURL)
        XCTAssertEqual(
            initial.content.accessibilityLabel,
            "Resting. Bench Press. Set 3 next. Tap to open the active workout."
        )

        let deadline = try XCTUnwrap(fixture.restDeadline)
        let afterRest = try XCTUnwrap(timeline.entries.first(where: { $0.date == deadline }))
        XCTAssertEqual(afterRest.content.symbolName, "dumbbell.fill")
        XCTAssertEqual(afterRest.content.statusLine, "Resume · 1 min")
        XCTAssertNil(afterRest.content.restDeadline)
        XCTAssertNil(afterRest.stepsContent)
    }

    func testTimelineMovesNextActivityToEmptyAtMidnight() async throws {
        let fixture = makeFixture(items: [liftItem()], hour: 20)
        let store = WidgetPresentationStoreSpy(result: .loaded(fixture.snapshot))
        let source = makeSource(store: store)

        let timeline = await source.timeline(
            at: fixture.now,
            calendar: fixture.calendar,
            locale: Locale(identifier: "en_US_POSIX")
        )

        let initial = try XCTUnwrap(timeline.entries.first)
        XCTAssertEqual(initial.content.statusLine, "Next · Today")
        XCTAssertEqual(initial.content.title, "Upper body")
        XCTAssertEqual(initial.content.symbolName, "dumbbell.fill")
        XCTAssertEqual(initial.content.circularLabel, "Today")
        let midnight = try XCTUnwrap(WatchLocalDate.nextMidnight(after: fixture.now, calendar: fixture.calendar))
        let nextDay = try XCTUnwrap(timeline.entries.first(where: { $0.date == midnight }))
        XCTAssertEqual(nextDay.content.statusLine, "Nothing scheduled")
        XCTAssertEqual(nextDay.content.title, "Next 14 days")
        XCTAssertNil(nextDay.stepsContent?.steps)
        let scheduleExpiry = fixture.now.addingTimeInterval(WatchPresentationPolicy.scheduleFreshnessTTL)
        let cadence = fixture.now.addingTimeInterval(WatchStepsComplicationPolicy.refreshInterval)
        XCTAssertEqual(timeline.refreshDate, min(cadence, min(midnight, scheduleExpiry)))
    }

    func testMissingSnapshotShowsOpenToSyncWithoutClaimingNext() async throws {
        let store = WidgetPresentationStoreSpy(result: .empty)
        let source = makeSource(store: store)
        let now = fixtureNow()

        let timeline = await source.timeline(
            at: now,
            calendar: fixtureCalendar(),
            locale: Locale(identifier: "en_US_POSIX")
        )

        let initial = try XCTUnwrap(timeline.entries.first)
        XCTAssertEqual(initial.content.statusLine, "Open to sync")
        XCTAssertEqual(initial.content.title, "Schedule unavailable")
        XCTAssertEqual(initial.content.symbolName, "exclamationmark.circle.fill")
        XCTAssertEqual(initial.content.circularLabel, "Sync")
        XCTAssertNotNil(initial.content.destinationURL)
        XCTAssertEqual(store.writeCount, 0)
        XCTAssertEqual(store.clearCount, 0)
    }

    func testPrivacyRedactedContentDropsSensitiveDestinationAndTimer() {
        let fixture = makeFixture(active: true, restDeadline: fixtureNow().addingTimeInterval(60))
        let context = WatchPresentationReadContext(
            now: fixture.now,
            calendar: fixture.calendar,
            locale: Locale(identifier: "en_US_POSIX"),
            isPrivacyRedacted: true
        )
        let presentation = WatchPresentationReadModel.resolve(snapshot: fixture.snapshot, context: context)

        let content = WatchComplicationContentMapper.make(from: presentation, at: fixture.now)

        XCTAssertEqual(content.symbolName, "dumbbell.fill")
        XCTAssertEqual(content.statusLine, "Brad OS")
        XCTAssertEqual(content.title, "Open BradOS")
        XCTAssertNil(content.circularLabel)
        XCTAssertNil(content.destinationURL)
        XCTAssertNil(content.restDeadline)
    }

    private func makeSource(store: WidgetPresentationStoreSpy) -> BradOSWatchComplicationSource {
        BradOSWatchComplicationSource(
            store: store,
            stepsReader: WatchHealthKitStepsReader(
                querying: UnavailableStepCountQuerying()
            )
        )
    }

    private struct Fixture {
        let snapshot: WatchPresentationSnapshot
        let now: Date
        let calendar: Calendar
        let restDeadline: Date?
    }

    private func makeFixture(
        items: [WatchScheduleItem] = [],
        active: Bool = false,
        restDeadline: Date? = nil,
        hour: Int = 10
    ) -> Fixture {
        let calendar = fixtureCalendar()
        let now = fixtureNow(hour: hour)
        let schedule = WatchScheduleSnapshot(
            revision: 1,
            scopeToken: "scope-1",
            generatedAt: now,
            windowStartDate: "2027-01-11",
            windowEndDate: "2027-01-25",
            timeZoneIdentifier: calendar.timeZone.identifier,
            sources: [
                WatchScheduleSourceSnapshot(
                    source: .lifts,
                    status: .fresh,
                    lastSuccessfulSyncAt: now,
                    coveredStartDate: "2027-01-11",
                    coveredEndDate: "2027-01-25"
                ),
                WatchScheduleSourceSnapshot(
                    source: .rides,
                    status: .fresh,
                    lastSuccessfulSyncAt: now,
                    coveredStartDate: "2027-01-11",
                    coveredEndDate: "2027-01-25"
                )
            ],
            items: items
        )
        let activeSnapshot = active ? makeActiveSnapshot(now: now, restDeadline: restDeadline) : nil
        let elapsed = activeSnapshot.map {
            WatchElapsedSnapshot(
                workoutId: $0.workoutId,
                startedAt: $0.startedAt,
                status: .active,
                revision: $0.revision
            )
        }
        let rest: WatchRestSnapshot
        if let restDeadline {
            rest = WatchRestSnapshot(
                revision: 3,
                timer: WatchRestTimer(
                    workoutId: "workout-1",
                    startedAt: now.addingTimeInterval(-30),
                    deadline: restDeadline,
                    targetSeconds: 90,
                    exerciseId: "bench",
                    exerciseName: "Bench Press",
                    setNumber: 2
                )
            )
        } else {
            rest = .empty
        }
        let snapshot = WatchPresentationSnapshot(
            scopeToken: "scope-1",
            generatedAt: now,
            schedule: schedule,
            active: activeSnapshot,
            elapsed: elapsed,
            rest: rest
        )
        return Fixture(snapshot: snapshot, now: now, calendar: calendar, restDeadline: restDeadline)
    }

    private func makeActiveSnapshot(now: Date, restDeadline: Date?) -> WatchActiveSnapshot {
        WatchActiveSnapshot(
            scopeToken: "scope-1",
            revision: 2,
            workoutId: "workout-1",
            status: .active,
            startedAt: now.addingTimeInterval(-30),
            verifiedAt: now,
            dayName: "Upper body",
            exercise: WatchActiveExerciseSnapshot(
                progress: .pendingSet,
                exerciseId: "bench",
                exerciseName: "Bench Press",
                nextSetId: "set-3",
                nextSetNumber: 3,
                totalSets: 3
            ),
            completedExerciseId: restDeadline == nil ? nil : "bench",
            completedSetNumber: restDeadline == nil ? nil : 2,
            restGeneration: restDeadline == nil ? nil : 3
        )
    }

    private func liftItem() -> WatchScheduleItem {
        WatchScheduleItem(
            source: .lift,
            activityID: "workout-1",
            localDate: "2027-01-11",
            title: "Upper body",
            status: .pending
        )
    }

    private func fixtureCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? .current
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    private func fixtureNow(hour: Int = 10) -> Date {
        let calendar = fixtureCalendar()
        let day = WatchLocalDate.date(from: "2027-01-11", calendar: calendar) ?? Date()
        return calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day) ?? day
    }
}

private final class WidgetPresentationStoreSpy: WatchPresentationStoring, @unchecked Sendable {
    private let lock = NSLock()
    private let result: WatchPresentationStoreReadResult
    private(set) var writeCount = 0
    private(set) var clearCount = 0

    init(result: WatchPresentationStoreReadResult) {
        self.result = result
    }

    func read() -> WatchPresentationStoreReadResult {
        result
    }

    func write(_ snapshot: WatchPresentationSnapshot) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        writeCount += 1
        return true
    }

    func clear() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        clearCount += 1
        return true
    }
}

private final class UnavailableStepCountQuerying: WatchStepCountQuerying, @unchecked Sendable {
    let isAvailable = false

    func cumulativeSteps(from start: Date, to end: Date) async -> Int? { nil }
}
