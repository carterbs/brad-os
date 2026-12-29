import XCTest
@testable import Brad_OS_Watch

@MainActor
final class WatchNavigationModelTests: XCTestCase {
    func testColdLaunchQueuesRouteUntilRestoreAndResolverAreReady() {
        let model = WatchNavigationModel()
        var resolverCalls = 0
        let url = URL(string: "brados://watch/next?source=lift&id=workout-1&date=2027-01-11&revision=7")

        model.open(url)
        XCTAssertEqual(resolverCalls, 0)
        XCTAssertEqual(model.destination, .overview)

        model.configure { _ in
            resolverCalls += 1
            return WatchRouteResolution(destination: .lift(source: "lift", activityID: "workout-1", localDate: "2027-01-11"))
        }
        XCTAssertEqual(resolverCalls, 0)

        model.restore()
        XCTAssertEqual(resolverCalls, 1)
        XCTAssertEqual(
            model.destination,
            .lift(source: "lift", activityID: "workout-1", localDate: "2027-01-11")
        )
    }

    func testBackgroundRouteAppliesImmediatelyAfterRestore() {
        let model = WatchNavigationModel()
        model.configure { _ in
            WatchRouteResolution(destination: .ride(source: "intervals", activityID: "ride-1", localDate: "2027-01-12"))
        }
        model.restore()

        model.open(URL(string: "brados://watch/next?source=intervals&id=ride-1&date=2027-01-12&revision=3"))

        XCTAssertEqual(
            model.destination,
            .ride(source: "intervals", activityID: "ride-1", localDate: "2027-01-12")
        )
    }

    func testMalformedRouteDoesNotChangeDestination() {
        let model = WatchNavigationModel()
        model.configure { _ in nil }
        model.restore()
        model.push(.day(localDate: "2027-01-11"))

        model.open(URL(string: "brados://watch/not-a-route"))

        XCTAssertEqual(model.destination, .day(localDate: "2027-01-11"))
        XCTAssertNil(model.routeNotice)
    }

    func testDuplicateRouteDoesNotDuplicateNavigationPath() {
        let model = WatchNavigationModel()
        let resolution = WatchRouteResolution(destination: .day(localDate: "2027-01-11"))
        model.configure { _ in resolution }
        model.restore()
        let url = URL(string: "brados://watch/day?date=2027-01-11&revision=4")

        model.open(url)
        model.open(url)

        XCTAssertEqual(model.path, [.day(localDate: "2027-01-11")])
    }

    func testDuplicateRouteDoesNotCollapseExistingBackStack() {
        let model = WatchNavigationModel()
        model.configure { _ in
            WatchRouteResolution(
                destination: .lift(source: "lift", activityID: "workout-1", localDate: "2027-01-11")
            )
        }
        model.restore()
        model.push(.day(localDate: "2027-01-11"))
        model.push(.lift(source: "lift", activityID: "workout-1", localDate: "2027-01-11"))

        model.open(URL(string: "brados://watch/next?source=lift&id=workout-1&date=2027-01-11&revision=1"))

        XCTAssertEqual(
            model.path,
            [
                .day(localDate: "2027-01-11"),
                .lift(source: "lift", activityID: "workout-1", localDate: "2027-01-11")
            ]
        )
    }

    func testStaleRouteUsesResolvedFallbackAndNotice() {
        let model = WatchNavigationModel()
        model.configure { _ in
            WatchRouteResolution(
                destination: .overview,
                notice: "That workout has ended. Showing what's next."
            )
        }
        model.restore()

        model.open(URL(string: "brados://watch/resume?workout=workout-1&revision=9"))

        XCTAssertEqual(model.destination, .overview)
        XCTAssertEqual(model.routeNotice, "That workout has ended. Showing what's next.")
        XCTAssertTrue(model.path.isEmpty)
    }

    func testDayChooserTapAppendsExactPreview() {
        let model = WatchNavigationModel()
        model.push(.day(localDate: "2027-01-11"))
        model.push(.lift(source: "lift", activityID: "workout-2", localDate: "2027-01-11"))

        XCTAssertEqual(
            model.path,
            [
                .day(localDate: "2027-01-11"),
                .lift(source: "lift", activityID: "workout-2", localDate: "2027-01-11")
            ]
        )
    }

    func testRouteToActiveWorkoutClearsDetailPath() {
        let model = WatchNavigationModel()
        model.configure { _ in WatchRouteResolution(destination: .activeWorkout) }
        model.restore()
        model.push(.day(localDate: "2027-01-11"))

        model.open(URL(string: "brados://watch/resume?workout=workout-1&revision=10"))

        XCTAssertEqual(model.destination, .overview)
        XCTAssertTrue(model.path.isEmpty)
    }

    func testShowOverviewClearsNotice() {
        let model = WatchNavigationModel()
        model.configure { _ in
            WatchRouteResolution(destination: .overview, notice: "Link expired.")
        }
        model.restore()
        model.open(URL(string: "brados://watch/status"))

        model.showOverview()

        XCTAssertEqual(model.destination, .overview)
        XCTAssertNil(model.routeNotice)
    }
}
