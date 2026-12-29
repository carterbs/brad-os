import XCTest
@testable import Brad_OS_Watch

final class WatchPlanPresentationMapperTests: XCTestCase {
    func testNextLiftBuildsPreviewAndDayContent() throws {
        let fixture = makeFixture(items: [liftItem(id: "workout-1", date: "2027-01-11", title: "Upper body")])
        let state = makeRootState(fixture)
        let destination = WatchAppDestination.lift(
            source: "lift",
            activityID: "workout-1",
            localDate: "2027-01-11"
        )

        XCTAssertEqual(state.overview.statusLine, "Next · Today")
        XCTAssertEqual(state.overview.title, "Upper body")
        XCTAssertEqual(state.overview.primaryActionTitle, "View lift")
        XCTAssertEqual(state.overview.primaryDestination, destination)
        XCTAssertFalse(state.overview.isPartial)
        XCTAssertEqual(state.liftPreviews[destination]?.title, "Upper body")
        XCTAssertEqual(state.liftPreviews[destination]?.guidance, "Start this workout on your iPhone.")
        XCTAssertEqual(state.liftPreviews[destination]?.isReadOnly, true)
        XCTAssertEqual(state.dayChoosers["2027-01-11"]?.items.map(\.id), ["lift:workout-1"])
    }

    func testTiedDayBuildsAllItemsAndReadOnlyRidePreview() {
        let fixture = makeFixture(items: [
            liftItem(id: "workout-1", date: "2027-01-11", title: "Upper body"),
            rideItem(id: "ride-1", date: "2027-01-11", title: "Endurance ride")
        ])
        let state = makeRootState(fixture)
        let rideDestination = WatchAppDestination.ride(
            source: "ride",
            activityID: "ride-1",
            localDate: "2027-01-11"
        )

        XCTAssertEqual(state.overview.statusLine, "Next · Today")
        XCTAssertEqual(state.overview.title, "2 activities")
        XCTAssertEqual(state.overview.detailLine, "Lift + ride")
        XCTAssertEqual(state.overview.primaryActionTitle, "Choose activity")
        XCTAssertEqual(state.overview.primaryDestination, .day(localDate: "2027-01-11"))
        XCTAssertEqual(state.dayChoosers["2027-01-11"]?.items.map(\.id), ["lift:workout-1", "ride:ride-1"])
        XCTAssertEqual(state.ridePreviews[rideDestination]?.guidance, "No ride changes can be made on Watch.")
        XCTAssertEqual(state.ridePreviews[rideDestination]?.detailLines, ["90 min", "Planned ride"])
        XCTAssertEqual(state.ridePreviews[rideDestination]?.isReadOnly, true)
    }

    func testPartialScheduleKeepsKnownActivityAndShowsAttention() {
        let fixture = makeFixture(
            items: [liftItem(id: "workout-1", date: "2027-01-11", title: "Upper body")],
            rideStatus: .unauthorized
        )
        let state = makeRootState(fixture)

        XCTAssertEqual(state.overview.statusLine, "Last synced Today")
        XCTAssertEqual(state.overview.title, "Open to refresh")
        XCTAssertEqual(state.overview.detailLine, "Known lift · Today")
        XCTAssertEqual(state.overview.connectionDetail, "Intervals.icu API key expired — update on iPhone")
        XCTAssertEqual(state.overview.primaryDestination, .scheduleStatus)
        XCTAssertTrue(state.overview.isPartial)
        XCTAssertTrue(state.status.sourceLines.contains("Intervals.icu key expired"))
        XCTAssertEqual(state.status.lastSyncedLabel, "Today")
        XCTAssertEqual(state.status.primaryActionTitle, "View cached lift")
        XCTAssertEqual(
            state.status.primaryDestination,
            .lift(source: "lift", activityID: "workout-1", localDate: "2027-01-11")
        )
    }

    func testEmptyScheduleShowsVerifiedHorizonAndSourceStatus() {
        let fixture = makeFixture(items: [])
        let state = makeRootState(fixture)

        XCTAssertEqual(state.overview.statusLine, "Nothing scheduled")
        XCTAssertEqual(state.overview.title, "Next 14 days")
        XCTAssertEqual(state.overview.primaryDestination, .scheduleStatus)
        XCTAssertFalse(state.overview.isPartial)
        XCTAssertEqual(state.status.sourceLines, ["Lifting · Current", "Intervals.icu · Current"])
        XCTAssertEqual(state.status.lastSyncedLabel, "Today")
        XCTAssertEqual(state.status.coverageLabel, "Today – Sun, Jan 24")
        XCTAssertNil(state.status.primaryActionTitle)
        XCTAssertNil(state.status.primaryDestination)
    }

    func testUncertainActiveShowsVerificationState() {
        let now = fixtureNow()
        let active = makeActive(
            verifiedAt: now.addingTimeInterval(-20 * 60)
        )
        let fixture = makeFixture(
            items: [liftItem(id: "workout-1", date: "2027-01-11", title: "Upper body")],
            active: active
        )
        let state = makeRootState(fixture)

        XCTAssertEqual(state.overview.statusLine, "Workout status unknown")
        XCTAssertEqual(state.overview.title, "Open to verify")
        XCTAssertEqual(state.overview.connectionDetail, "Open BradOS on your iPhone to verify.")
        XCTAssertEqual(state.overview.primaryActionTitle, "View status")
        XCTAssertEqual(state.overview.primaryDestination, .scheduleStatus)
        XCTAssertTrue(state.status.detailLines.contains("Open BradOS on your iPhone to verify."))
    }

    private func makeRootState(_ fixture: Fixture) -> WatchPlanRootState {
        let context = WatchPresentationReadContext(
            now: fixture.now,
            calendar: fixture.calendar,
            locale: Locale(identifier: "en_US_POSIX"),
            localAuthority: fixture.snapshot.localAuthority
        )
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: fixture.snapshot,
            context: context
        )
        return WatchPlanPresentationMapper.makeRootState(
            presentation: presentation,
            snapshot: fixture.snapshot,
            now: fixture.now,
            calendar: fixture.calendar,
            locale: Locale(identifier: "en_US_POSIX")
        )
    }

    private struct Fixture {
        let snapshot: WatchPresentationSnapshot
        let now: Date
        let calendar: Calendar
    }

    private func makeFixture(
        items: [WatchScheduleItem],
        rideStatus: WatchScheduleSourceStatus = .fresh,
        active: WatchActiveSnapshot? = nil
    ) -> Fixture {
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
                    status: rideStatus,
                    lastSuccessfulSyncAt: rideStatus == .fresh ? now : nil,
                    coveredStartDate: rideStatus == .fresh ? "2027-01-11" : nil,
                    coveredEndDate: rideStatus == .fresh ? "2027-01-24" : nil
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
            elapsed: elapsed
        )
        return Fixture(snapshot: snapshot, now: now, calendar: calendar)
    }

    private func makeActive(verifiedAt: Date) -> WatchActiveSnapshot {
        let now = fixtureNow()
        return WatchActiveSnapshot(
            scopeToken: "scope-1",
            revision: 2,
            workoutId: "workout-1",
            status: .active,
            startedAt: now.addingTimeInterval(-18 * 60),
            verifiedAt: verifiedAt,
            isLocallyAuthoritative: false,
            dayName: "Upper body",
            exercise: WatchActiveExerciseSnapshot(
                progress: .pendingSet,
                exerciseId: "bench",
                exerciseName: "Bench Press",
                nextSetId: "set-2",
                nextSetNumber: 2,
                totalSets: 3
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
