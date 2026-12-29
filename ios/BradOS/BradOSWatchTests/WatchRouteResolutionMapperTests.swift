import XCTest
@testable import Brad_OS_Watch

final class WatchRouteResolutionMapperTests: XCTestCase {
    func testNextLiftRouteMapsToExactLiftPreview() throws {
        let fixture = makeFixture(items: [liftItem(id: "workout-1", date: "2027-01-11", title: "Upper body")])
        let url = try routeURL(.next(source: .lift, activityID: "workout-1", localDate: "2027-01-11", snapshotRevision: 1))

        let resolution = resolve(url, snapshot: fixture.snapshot)

        XCTAssertEqual(
            resolution?.destination,
            .lift(source: "lift", activityID: "workout-1", localDate: "2027-01-11")
        )
        XCTAssertNil(resolution?.notice)
    }

    func testNextRideRouteMapsToReadOnlyRidePreview() throws {
        let fixture = makeFixture(items: [rideItem(id: "ride-1", date: "2027-01-12", title: "Endurance ride")])
        let url = try routeURL(.next(source: .ride, activityID: "ride-1", localDate: "2027-01-12", snapshotRevision: 1))

        let resolution = resolve(url, snapshot: fixture.snapshot)

        XCTAssertEqual(
            resolution?.destination,
            .ride(source: "ride", activityID: "ride-1", localDate: "2027-01-12")
        )
    }

    func testTiedDayRouteMapsToDayChooser() throws {
        let fixture = makeFixture(items: [
            liftItem(id: "workout-1", date: "2027-01-11", title: "Upper body"),
            rideItem(id: "ride-1", date: "2027-01-11", title: "Endurance ride")
        ])
        let url = try routeURL(.day(localDate: "2027-01-11", snapshotRevision: 1))

        let resolution = resolve(url, snapshot: fixture.snapshot)

        XCTAssertEqual(resolution?.destination, .day(localDate: "2027-01-11"))
    }

    func testNextRouteOnTiedDayOpensDayChooser() throws {
        let fixture = makeFixture(items: [
            liftItem(id: "workout-1", date: "2027-01-11", title: "Upper body"),
            rideItem(id: "ride-1", date: "2027-01-11", title: "Endurance ride")
        ])
        let url = try routeURL(.next(source: .lift, activityID: "workout-1", localDate: "2027-01-11", snapshotRevision: 1))

        let resolution = resolve(url, snapshot: fixture.snapshot)

        XCTAssertEqual(resolution?.destination, .day(localDate: "2027-01-11"))
    }

    func testResumeRouteOpensActiveWorkoutAndIgnoresOldSetIdentity() throws {
        let fixture = makeFixture(
            items: [liftItem(id: "workout-1", date: "2027-01-11", title: "Upper body")],
            active: makeActive(exercise: makePendingExercise())
        )
        let url = try routeURL(.resume(workoutID: "workout-1", exerciseID: "old-ex", setID: "old-set", revision: 1))

        let resolution = resolve(url, snapshot: fixture.snapshot)

        XCTAssertEqual(resolution?.destination, .activeWorkout)
        XCTAssertNil(resolution?.notice)
    }

    func testResumeRouteDuringRestStillOpensActiveWorkout() throws {
        let fixture = makeFixture(
            items: [liftItem(id: "workout-1", date: "2027-01-11", title: "Upper body")],
            active: makeActive(exercise: makePendingExercise()),
            rest: makeRest()
        )
        let url = try routeURL(.resume(workoutID: "workout-1", exerciseID: "bench", setID: "set-2", revision: 2))

        let resolution = resolve(url, snapshot: fixture.snapshot)

        XCTAssertEqual(resolution?.destination, .activeWorkout)
    }

    func testOldResumeAfterCompletionShowsCurrentNextWithNotice() throws {
        let fixture = makeFixture(items: [liftItem(id: "workout-2", date: "2027-01-12", title: "Lower body")])
        let url = try routeURL(.resume(workoutID: "workout-1", exerciseID: nil, setID: nil, revision: 2))

        let resolution = resolve(url, snapshot: fixture.snapshot)

        XCTAssertEqual(
            resolution?.destination,
            .lift(source: "lift", activityID: "workout-2", localDate: "2027-01-12")
        )
        XCTAssertEqual(resolution?.notice, "That workout has ended. Showing the current state.")
    }

    func testStaleNextRouteShowsUpdatedActivityWithNotice() throws {
        let fixture = makeFixture(items: [liftItem(id: "workout-2", date: "2027-01-12", title: "Lower body")])
        let url = try routeURL(.next(source: .lift, activityID: "workout-1", localDate: "2027-01-11", snapshotRevision: 1))

        let resolution = resolve(url, snapshot: fixture.snapshot)

        XCTAssertEqual(
            resolution?.destination,
            .lift(source: "lift", activityID: "workout-2", localDate: "2027-01-12")
        )
        XCTAssertEqual(resolution?.notice, "That activity changed. Showing the current next activity.")
    }

    func testMalformedRouteReturnsNil() {
        let fixture = makeFixture(items: [])
        let url = URL(string: "brados://watch/next?source=lift&id=bad%20id&date=2027-01-11&revision=1")

        XCTAssertNil(resolve(url, snapshot: fixture.snapshot))
    }

    func testScheduleStatusRouteMapsToStatus() throws {
        let fixture = makeFixture(items: [])
        let url = try routeURL(.scheduleStatus(snapshotRevision: 1))

        let resolution = resolve(url, snapshot: fixture.snapshot)

        XCTAssertEqual(resolution?.destination, .scheduleStatus)
    }

    func testResumeRouteWithoutSnapshotShowsVerificationNotice() throws {
        let url = try routeURL(.resume(workoutID: "workout-1", exerciseID: nil, setID: nil, revision: 1))

        let resolution = WatchRouteResolutionMapper.resolve(
            url: url,
            snapshot: nil,
            now: fixtureNow(),
            calendar: fixtureCalendar(),
            locale: Locale(identifier: "en_US_POSIX")
        )

        XCTAssertEqual(resolution?.destination, .scheduleStatus)
        XCTAssertEqual(
            resolution?.notice,
            "Workout status unavailable. Open BradOS on your iPhone to verify."
        )
    }

    func testUncertainActiveRouteMapsToVerificationStatus() throws {
        let staleVerifiedAt = try XCTUnwrap(fixtureNow().addingTimeInterval(-20 * 60))
        let fixture = makeFixture(
            items: [liftItem(id: "workout-1", date: "2027-01-11", title: "Upper body")],
            active: makeActive(exercise: makePendingExercise(), verifiedAt: staleVerifiedAt)
        )
        let url = try routeURL(.resume(workoutID: "workout-1", exerciseID: "bench", setID: "set-2", revision: 1))

        let resolution = resolve(url, snapshot: fixture.snapshot)

        XCTAssertEqual(resolution?.destination, .scheduleStatus)
        XCTAssertEqual(resolution?.notice, "Workout status unknown. Open BradOS on your iPhone to verify.")
    }

    private func resolve(_ url: URL?, snapshot: WatchPresentationSnapshot) -> WatchRouteResolution? {
        guard let url else { return nil }
        return WatchRouteResolutionMapper.resolve(
            url: url,
            snapshot: snapshot,
            now: fixtureNow(),
            calendar: fixtureCalendar(),
            locale: Locale(identifier: "en_US_POSIX")
        )
    }

    private func routeURL(_ route: WatchPresentationRoute) throws -> URL {
        try XCTUnwrap(route.url)
    }

    private func makeFixture(
        items: [WatchScheduleItem],
        active: WatchActiveSnapshot? = nil,
        rest: WatchRestSnapshot = .empty
    ) -> (snapshot: WatchPresentationSnapshot, now: Date) {
        let now = fixtureNow()
        let calendar = fixtureCalendar()
        let schedule = WatchScheduleSnapshot(
            revision: 1,
            scopeToken: "scope-1",
            generatedAt: now,
            windowStartDate: "2027-01-11",
            windowEndDate: "2027-01-24",
            timeZoneIdentifier: calendar.timeZone.identifier,
            sources: [
                WatchScheduleSourceSnapshot(
                    source: .lifts,
                    status: .fresh,
                    lastSuccessfulSyncAt: now,
                    coveredStartDate: "2027-01-11",
                    coveredEndDate: "2027-01-24"
                ),
                WatchScheduleSourceSnapshot(
                    source: .rides,
                    status: .fresh,
                    lastSuccessfulSyncAt: now,
                    coveredStartDate: "2027-01-11",
                    coveredEndDate: "2027-01-24"
                )
            ],
            items: items
        )
        let elapsed = active.map {
            WatchElapsedSnapshot(
                workoutId: $0.workoutId,
                startedAt: $0.startedAt,
                status: $0.status,
                revision: $0.revision
            )
        }
        let snapshot = WatchPresentationSnapshot(
            scopeToken: "scope-1",
            generatedAt: now,
            schedule: schedule,
            active: active,
            elapsed: elapsed,
            rest: rest
        )
        return (snapshot, now)
    }

    private func makeActive(
        exercise: WatchActiveExerciseSnapshot,
        verifiedAt: Date? = nil
    ) -> WatchActiveSnapshot {
        let now = fixtureNow()
        return WatchActiveSnapshot(
            scopeToken: "scope-1",
            revision: 2,
            workoutId: "workout-1",
            status: .active,
            startedAt: now.addingTimeInterval(-18 * 60),
            verifiedAt: verifiedAt ?? now,
            isLocallyAuthoritative: false,
            dayName: "Upper body",
            exercise: exercise,
            completedExerciseId: "bench",
            completedSetNumber: 2,
            restGeneration: 3
        )
    }

    private func makePendingExercise() -> WatchActiveExerciseSnapshot {
        WatchActiveExerciseSnapshot(
            progress: .pendingSet,
            exerciseId: "bench",
            exerciseName: "Bench Press",
            nextSetId: "set-3",
            nextSetNumber: 3,
            totalSets: 3
        )
    }

    private func makeRest() -> WatchRestSnapshot {
        let now = fixtureNow()
        return WatchRestSnapshot(
            revision: 3,
            timer: WatchRestTimer(
                workoutId: "workout-1",
                startedAt: now.addingTimeInterval(-30),
                deadline: now.addingTimeInterval(60),
                targetSeconds: 90,
                exerciseId: "bench",
                exerciseName: "Bench Press",
                setNumber: 2
            )
        )
    }

    private func liftItem(id: String, date: String, title: String) -> WatchScheduleItem {
        WatchScheduleItem(
            source: .lift,
            activityID: id,
            localDate: date,
            title: title,
            status: .pending
        )
    }

    private func rideItem(id: String, date: String, title: String) -> WatchScheduleItem {
        WatchScheduleItem(
            source: .ride,
            activityID: id,
            localDate: date,
            title: title,
            status: .planned,
            durationMinutes: 90
        )
    }

    private func fixtureCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? .current
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    private func fixtureNow() -> Date {
        let calendar = fixtureCalendar()
        let day = WatchLocalDate.date(from: "2027-01-11", calendar: calendar) ?? Date()
        return calendar.date(bySettingHour: 10, minute: 0, second: 0, of: day) ?? day
    }
}
