import Foundation
import Testing
@testable import BradOSCore

@Suite("Watch presentation routes")
struct WatchPresentationRoutesTests {
    private let calendar = WatchTestSupport.calendar("America/New_York")

    @Test("all v1 routes round-trip through strict URLs")
    func routeRoundTrips() throws {
        let routes: [WatchPresentationRoute] = [
            .next(source: .lift, activityID: "lift-1", localDate: "2027-01-11", snapshotRevision: 42),
            .next(source: .ride, activityID: "ride_2.a~b", localDate: "2027-01-12", snapshotRevision: 43),
            .day(localDate: "2027-01-15", snapshotRevision: 3),
            .resume(workoutID: "workout-1", exerciseID: "row", setID: "row-set-2", revision: 9),
            .resume(workoutID: "workout-1", exerciseID: nil, setID: nil, revision: 10),
            .scheduleStatus(snapshotRevision: 5),
            .scheduleStatus(snapshotRevision: nil)
        ]

        for route in routes {
            let url = try #require(route.url)
            #expect(url.scheme == "brados")
            #expect(url.host == "watch")
            #expect(WatchPresentationRoute(url: url) == route)
        }
    }

    @Test("malformed route shapes and schemes are rejected")
    func rejectsMalformedShapes() {
        let urls = [
            "https://watch/next?source=lift&id=a&date=2027-01-11&revision=1",
            "brados://mealplan/next?source=lift&id=a&date=2027-01-11&revision=1",
            "brados://watch/next?source=lift&id=a&date=2027-01-11&revision=1#fragment",
            "brados://user@watch/next?source=lift&id=a&date=2027-01-11&revision=1",
            "brados://watch:80/next?source=lift&id=a&date=2027-01-11&revision=1",
            "brados://watch/",
            "brados://watch//next?source=lift&id=a&date=2027-01-11&revision=1",
            "brados://watch/next/?source=lift&id=a&date=2027-01-11&revision=1",
            "brados://watch/next/extra?source=lift&id=a&date=2027-01-11&revision=1",
            "brados://watch/unknown?revision=1"
        ]
        for raw in urls {
            guard let url = URL(string: raw) else {
                Issue.record("Fixture failed to parse: \(raw)")
                continue
            }
            #expect(WatchPresentationRoute(url: url) == nil)
        }
    }

    @Test("strict query validation rejects duplicates, unknown keys, and invalid values")
    func rejectsInvalidQueries() {
        let invalidNext = [
            "brados://watch/next?source=lift&id=a&date=2027-01-11",
            "brados://watch/next?source=swim&id=a&date=2027-01-11&revision=1",
            "brados://watch/next?source=lift&id=a&date=2027-01-11&revision=1&revision=2",
            "brados://watch/next?source=lift&id=a&date=2027-02-30&revision=1",
            "brados://watch/next?source=lift&id=a&date=2027-1-1&revision=1",
            "brados://watch/next?source=lift&id=bad%20id&date=2027-01-11&revision=1",
            "brados://watch/next?source=lift&id=bad%2Fid&date=2027-01-11&revision=1",
            "brados://watch/next?source=lift&id=\(String(repeating: "a", count: 257))&date=2027-01-11&revision=1",
            "brados://watch/next?source=lift&id=a&date=2027-01-11&revision=-1",
            "brados://watch/next?source=lift&id=a&date=2027-01-11&revision=abc",
            "brados://watch/next?source=lift&id=a&date=2027-01-11&revision=99999999999999999999",
            "brados://watch/next?source=lift&id=a&date=2027-01-11&revision="
        ]
        for raw in invalidNext {
            #expect(WatchPresentationRoute(url: URL(string: raw) ?? URL(fileURLWithPath: "/")) == nil)
        }

        let invalidOthers = [
            "brados://watch/day?date=2027-01-11",
            "brados://watch/day?date=2027-01-11&revision=1&extra=x",
            "brados://watch/resume?workout=workout-1&exercise=bad%20id&revision=1",
            "brados://watch/resume?workout=workout-1&set=bad%2Fid&revision=1",
            "brados://watch/resume?exercise=row&revision=1",
            "brados://watch/resume?workout=workout-1",
            "brados://watch/status?revision=bad",
            "brados://watch/status?foo=bar"
        ]
        for raw in invalidOthers {
            #expect(WatchPresentationRoute(url: URL(string: raw) ?? URL(fileURLWithPath: "/")) == nil)
        }
    }

    @Test("invalid enum values cannot produce a route URL")
    func invalidRoutesHaveNoURL() {
        #expect(WatchPresentationRoute.next(
            source: .lift,
            activityID: "bad id",
            localDate: "2027-01-11",
            snapshotRevision: 1
        ).url == nil)
        #expect(WatchPresentationRoute.day(localDate: "2027-02-30", snapshotRevision: 1).url == nil)
        #expect(WatchPresentationRoute.resume(
            workoutID: "",
            exerciseID: nil,
            setID: nil,
            revision: 1
        ).url == nil)
    }

    @Test("stale schedule routes revalidate to the current active workout")
    func scheduleRouteDuringActive() throws {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 18, calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift-fri", date: "2027-01-15", title: "Upper body")]
        )
        let active = WatchTestSupport.active(startedAt: now.addingTimeInterval(-18 * 60), verifiedAt: now)
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: schedule, active: active, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        let staleRoute = WatchPresentationRoute.next(
            source: .lift,
            activityID: "lift-fri",
            localDate: "2027-01-15",
            snapshotRevision: 1
        )
        let destination = WatchPresentationRouteResolver.resolve(staleRoute, against: presentation)
        guard case .resume(let activePresentation) = destination else {
            Issue.record("Expected active resume destination")
            return
        }
        #expect(activePresentation.workoutId == "workout-1")
        #expect(activePresentation.nextSetId == "row-set-2")
    }

    @Test("stale next route opens the current next or tied day")
    func scheduleRouteRevalidation() {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [
                WatchTestSupport.item(.lift, id: "lift-a", date: "2027-01-11", title: "Upper body"),
                WatchTestSupport.item(.ride, id: "ride-a", date: "2027-01-11", title: "Endurance ride"),
                WatchTestSupport.item(.lift, id: "lift-b", date: "2027-01-15", title: "Lower body")
            ]
        )
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: schedule, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        let oldNext = WatchPresentationRoute.next(
            source: .lift,
            activityID: "lift-b",
            localDate: "2027-01-15",
            snapshotRevision: 1
        )
        let destination = WatchPresentationRouteResolver.resolve(oldNext, against: presentation)
        guard case .day(let localDate, _, let activities) = destination else {
            Issue.record("Expected current tied day")
            return
        }
        #expect(localDate == "2027-01-11")
        #expect(activities.count == 2)

        let oldDay = WatchPresentationRoute.day(localDate: "2027-01-15", snapshotRevision: 1)
        guard case .day(let currentDate, _, _) = WatchPresentationRouteResolver.resolve(
            oldDay,
            against: presentation
        ) else {
            Issue.record("Expected current tied day destination")
            return
        }
        #expect(currentDate == "2027-01-11")
    }

    @Test("partial cached previews and deleted items revalidate safely")
    func partialRouteRevalidation() {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift-fri", date: "2027-01-15", title: "Upper body")],
            rideStatus: .unauthorized
        )
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: schedule, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        let matching = WatchPresentationRoute.next(
            source: .lift,
            activityID: "lift-fri",
            localDate: "2027-01-15",
            snapshotRevision: schedule.revision
        )
        guard case .next(let cachedActivity) = WatchPresentationRouteResolver.resolve(
            matching,
            against: presentation
        ) else {
            Issue.record("Expected cached known item preview")
            return
        }
        #expect(cachedActivity.freshness == .cached)
        #expect(cachedActivity.item.activityID == "lift-fri")

        let deleted = WatchPresentationRoute.next(
            source: .lift,
            activityID: "deleted-lift",
            localDate: "2027-01-15",
            snapshotRevision: schedule.revision
        )
        #expect(WatchPresentationRouteResolver.resolve(deleted, against: presentation) == .scheduleStatus)

        let day = WatchPresentationRoute.day(localDate: "2027-01-15", snapshotRevision: schedule.revision)
        guard case .day(_, _, let activities) = WatchPresentationRouteResolver.resolve(day, against: presentation) else {
            Issue.record("Expected cached day preview")
            return
        }
        #expect(activities.map(\.item.activityID) == ["lift-fri"])

        let resume = WatchPresentationRoute.resume(
            workoutID: "finished-workout",
            exerciseID: nil,
            setID: nil,
            revision: 1
        )
        #expect(WatchPresentationRouteResolver.resolve(resume, against: presentation) == .scheduleStatus)
    }

    @Test("redacted and uncertain presentations never expose actions")
    func redactedAndUncertainDestinations() {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let schemaSchedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift", date: "2027-01-11", title: "Upper body")]
        )
        let redacted = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: schemaSchedule, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar, redacted: true)
        )
        let route = WatchPresentationRoute.scheduleStatus(snapshotRevision: schemaSchedule.revision)
        #expect(WatchPresentationRouteResolver.resolve(route, against: redacted) == .redacted)

        let expiredActive = WatchTestSupport.active(
            startedAt: now.addingTimeInterval(-1_200),
            verifiedAt: now.addingTimeInterval(-WatchPresentationPolicy.remoteActiveFreshnessTTL - 1)
        )
        let uncertain = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(active: expiredActive, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        guard case .uncertain = WatchPresentationRouteResolver.resolve(route, against: uncertain) else {
            Issue.record("Expected uncertain destination")
            return
        }
    }

    @Test("cold launch restores state before routing and never replays an ended workout")
    func coldLaunchRouting() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try #require(WatchAppGroupPresentationStore(containerURL: directory))
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 18, calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift-fri", date: "2027-01-15", title: "Upper body")]
        )
        let active = WatchTestSupport.active(startedAt: now.addingTimeInterval(-18 * 60), verifiedAt: now)
        let snapshot = WatchTestSupport.snapshot(schedule: schedule, active: active, generatedAt: now)
        #expect(store.write(snapshot))

        let oldResume = try #require(WatchPresentationRoute.resume(
            workoutID: "workout-1",
            exerciseID: "row",
            setID: "row-set-1",
            revision: 1
        ).url)
        let context = WatchTestSupport.context(now: now, calendar: calendar)
        let result = WatchPresentationColdLaunch.resolve(url: oldResume, store: store, context: context)
        #expect(result.isValidRoute)
        guard case .resume(let current) = result.destination else {
            Issue.record("Expected latest active resume after cold launch")
            return
        }
        #expect(current.workoutId == "workout-1")
        #expect(current.nextSetId == "row-set-2")
        #expect(result.presentation.headerText == "Resume · 18 min")

        let duplicate = WatchPresentationColdLaunch.resolve(url: oldResume, store: store, context: context)
        #expect(duplicate == result)
    }

    @Test("cold launch with empty, corrupt, or mismatched scope opens to sync")
    func coldLaunchSafeFallbacks() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try #require(WatchAppGroupPresentationStore(containerURL: directory))
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 18, calendar: calendar)
        let nextURL = try #require(WatchPresentationRoute.next(
            source: .lift,
            activityID: "lift-fri",
            localDate: "2027-01-15",
            snapshotRevision: 1
        ).url)
        let context = WatchTestSupport.context(now: now, calendar: calendar)

        let emptyResult = WatchPresentationColdLaunch.resolve(url: nextURL, store: store, context: context)
        #expect(emptyResult.presentation.headerText == "Open to sync")
        #expect(emptyResult.destination == .scheduleStatus)

        try Data("corrupt".utf8).write(to: store.fileURL)
        let corruptResult = WatchPresentationColdLaunch.resolve(url: nextURL, store: store, context: context)
        #expect(corruptResult.presentation.headerText == "Open to sync")
        #expect(corruptResult.destination == .scheduleStatus)

        let schedule = WatchTestSupport.schedule(
            scopeToken: "scope-old",
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift-fri", date: "2027-01-15", title: "Upper body")]
        )
        #expect(store.write(WatchTestSupport.snapshot(schedule: schedule, scopeToken: "scope-old", generatedAt: now)))
        let mismatch = WatchPresentationColdLaunch.resolve(url: nextURL, store: store, context: context)
        #expect(mismatch.presentation.headerText == "Open to sync")
        #expect(mismatch.destination == .scheduleStatus)
    }

    @Test("cold launch validates malformed URLs without mutating state")
    func coldLaunchMalformedURL() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try #require(WatchAppGroupPresentationStore(containerURL: directory))
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift", date: "2027-01-11", title: "Upper body")]
        )
        let snapshot = WatchTestSupport.snapshot(schedule: schedule, generatedAt: now)
        #expect(store.write(snapshot))
        let badURL = try #require(URL(string: "brados://watch/next?source=lift&id=bad%20id&date=2027-01-11&revision=1"))
        let result = WatchPresentationColdLaunch.resolve(
            url: badURL,
            store: store,
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )

        #expect(!result.isValidRoute)
        #expect(result.route == nil)
        #expect(result.destination == nil)
        #expect(result.presentation.titleText == "Upper body")
        #expect(store.read() == .loaded(snapshot))
    }

    @Test("cold launch on an ended workout resolves to the current next activity")
    func coldLaunchEndedWorkout() throws {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 18, calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [
                WatchTestSupport.item(.lift, id: "workout-1", date: "2027-01-11", title: "Upper body"),
                WatchTestSupport.item(.ride, id: "ride-tue", date: "2027-01-12", title: "Endurance ride")
            ]
        )
        let ended = WatchTestSupport.active(
            status: .ended,
            startedAt: now.addingTimeInterval(-1_800),
            verifiedAt: now,
            endedAt: now,
            outcome: .completed
        )
        let snapshot = WatchTestSupport.snapshot(schedule: schedule, active: ended, generatedAt: now)
        let resumeURL = try #require(WatchPresentationRoute.resume(
            workoutID: "workout-1",
            exerciseID: "row",
            setID: "row-set-2",
            revision: 100
        ).url)
        let result = WatchPresentationColdLaunch.resolve(
            url: resumeURL,
            snapshot: snapshot,
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        guard case .next(let next) = result.destination else {
            Issue.record("Expected updated next activity after completion")
            return
        }
        #expect(next.item.activityID == "ride-tue")
        #expect(result.presentation.headerText == "Next · Tomorrow")
    }

    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-route-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
