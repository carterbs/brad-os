import Foundation
import XCTest
@testable import BradOSCore

final class MealPlanWidgetRouteTests: XCTestCase {
    func testMondayRouteSurvivesLocalMidnightAndTimezoneChange() throws {
        let losAngeles = try calendar(timeZone: "America/Los_Angeles")
        let tokyo = try calendar(timeZone: "Asia/Tokyo")
        let displayedAt = try date(2026, 7, 6, 23, 59, calendar: losAngeles)
        let session = finalizedSession()
        let route = try XCTUnwrap(
            MealPlanWidgetRoute(sessionId: session.id, displayedAt: displayedAt, calendar: losAngeles)
        )
        let destination = try XCTUnwrap(route.url)
        let parsedRoute = try XCTUnwrap(MealPlanWidgetRoute(url: destination))

        XCTAssertEqual(route.localDate, "2026-07-06")
        XCTAssertEqual(route.dayIndex, 0)
        XCTAssertEqual(MealPlanWidgetRoute.weekdayName(for: displayedAt, calendar: losAngeles), "Monday")
        XCTAssertEqual(parsedRoute, route)

        let justAfterMidnight = try XCTUnwrap(losAngeles.date(byAdding: .minute, value: 2, to: displayedAt))
        let losAngelesComponents = losAngeles.dateComponents([.year, .month, .day], from: justAfterMidnight)
        let tokyoComponents = tokyo.dateComponents([.year, .month, .day], from: justAfterMidnight)
        XCTAssertEqual(losAngelesComponents.year, 2026)
        XCTAssertEqual(losAngelesComponents.month, 7)
        XCTAssertEqual(losAngelesComponents.day, 7)
        XCTAssertEqual(tokyoComponents.year, 2026)
        XCTAssertEqual(tokyoComponents.month, 7)
        XCTAssertEqual(tokyoComponents.day, 7)

        let losAngelesDay = try XCTUnwrap(parsedRoute.resolvedDayIndex(in: session))
        let tokyoDay = try XCTUnwrap(parsedRoute.resolvedDayIndex(in: session))
        XCTAssertEqual(mealNames(in: session, dayIndex: losAngelesDay), ["Monday oats"])
        XCTAssertEqual(mealNames(in: session, dayIndex: tokyoDay), ["Monday oats"])
    }

    func testSundayRouteRemainsSundayAcrossSundayToMondayBoundary() throws {
        let calendar = try calendar(timeZone: "America/Los_Angeles")
        let sundayAt = try date(2026, 7, 12, 23, 59, calendar: calendar)
        let mondayAfterMidnight = try XCTUnwrap(calendar.date(byAdding: .minute, value: 2, to: sundayAt))
        let session = finalizedSession(planDays: [0, 6])
        let route = try XCTUnwrap(
            MealPlanWidgetRoute(sessionId: session.id, displayedAt: sundayAt, calendar: calendar)
        )

        XCTAssertEqual(calendar.component(.weekday, from: mondayAfterMidnight), 2)
        XCTAssertEqual(route.localDate, "2026-07-12")
        XCTAssertEqual(route.resolvedDayIndex(in: session), 6)
        XCTAssertEqual(mealNames(in: session, dayIndex: 6), ["Sunday oats"])
    }

    func testNextLocalMidnightUsesCalendarBoundaryAcrossDaylightSavingTime() throws {
        let calendar = try calendar(timeZone: "America/Los_Angeles")
        let justAfterStartOfTransitionDay = try date(2026, 3, 8, 0, 30, calendar: calendar)
        let nextMidnight = try XCTUnwrap(
            MealPlanWidgetRoute.nextLocalMidnight(after: justAfterStartOfTransitionDay, calendar: calendar)
        )
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: nextMidnight)
        let currentDayStart = calendar.startOfDay(for: justAfterStartOfTransitionDay)

        XCTAssertEqual(components.year, 2026)
        XCTAssertEqual(components.month, 3)
        XCTAssertEqual(components.day, 9)
        XCTAssertEqual(components.hour, 0)
        XCTAssertEqual(components.minute, 0)
        XCTAssertEqual(nextMidnight.timeIntervalSince(currentDayStart), 23 * 60 * 60, accuracy: 0.1)
    }

    func testRepeatedDeliveryGetsANewIdentityForAnOpenMealsView() throws {
        let session = finalizedSession()
        let route = try XCTUnwrap(MealPlanWidgetRoute(localDate: "2026-07-06", sessionId: session.id))
        let firstDelivery = MealPlanWidgetRouteDelivery(route: route)
        let repeatedDelivery = MealPlanWidgetRouteDelivery(route: route)

        XCTAssertEqual(firstDelivery.route, repeatedDelivery.route)
        XCTAssertNotEqual(firstDelivery.id, repeatedDelivery.id)
        XCTAssertEqual(firstDelivery.route?.resolvedDayIndex(in: session), 0)
        XCTAssertEqual(repeatedDelivery.route?.resolvedDayIndex(in: session), 0)
    }

    func testLegacyLinkFallsBackToCurrentDay() throws {
        let legacyURL = try XCTUnwrap(URL(string: "brados://mealplan"))

        XCTAssertNil(MealPlanWidgetRoute(url: legacyURL))
        XCTAssertNil(MealPlanWidgetRouteDelivery(route: MealPlanWidgetRoute(url: legacyURL)).route)
    }

    func testInvalidDateFallsBackToCurrentDay() throws {
        let invalidDateURL = try XCTUnwrap(URL(string: "brados://mealplan?date=2026-02-30&sessionId=plan-1"))

        XCTAssertNil(MealPlanWidgetRoute(localDate: "2026-02-30", sessionId: "plan-1"))
        XCTAssertNil(MealPlanWidgetRoute(url: invalidDateURL))
    }

    func testMissingDayFallsBackToCurrentDay() throws {
        let session = finalizedSession(planDays: [0])
        let route = try XCTUnwrap(MealPlanWidgetRoute(localDate: "2026-07-07", sessionId: session.id))

        XCTAssertNil(route.resolvedDayIndex(in: session))
    }

    func testReplacedSessionFallsBackToCurrentDay() throws {
        let route = try XCTUnwrap(MealPlanWidgetRoute(localDate: "2026-07-06", sessionId: "replaced-session"))
        let loadedSession = finalizedSession(id: "current-session")

        XCTAssertNil(route.resolvedDayIndex(in: loadedSession))
    }

    func testDraftSessionFallsBackToCurrentDay() throws {
        let session = finalizedSession(isFinalized: false)
        let route = try XCTUnwrap(MealPlanWidgetRoute(localDate: "2026-07-06", sessionId: session.id))

        XCTAssertNil(route.resolvedDayIndex(in: session))
    }

    private func finalizedSession(
        id: String = "cached-session",
        planDays: [Int] = [0, 1],
        isFinalized: Bool = true
    ) -> MealPlanSession {
        let mealsByDay = [0: "Monday oats", 1: "Tuesday pancakes", 6: "Sunday oats"]
        let plan = planDays.compactMap { dayIndex -> MealPlanEntry? in
            guard let mealName = mealsByDay[dayIndex] else { return nil }
            return MealPlanEntry(
                dayIndex: dayIndex,
                mealType: .breakfast,
                mealId: "meal-\(dayIndex)",
                mealName: mealName
            )
        }
        let createdAt = Date(timeIntervalSince1970: 1_000)
        return MealPlanSession(
            id: id,
            plan: plan,
            mealsSnapshot: [],
            history: [],
            isFinalized: isFinalized,
            createdAt: createdAt,
            updatedAt: createdAt
        )
    }

    private func mealNames(in session: MealPlanSession, dayIndex: Int) -> [String] {
        session.plan
            .filter { $0.dayIndex == dayIndex }
            .compactMap(\.mealName)
    }

    private func calendar(timeZone identifier: String) throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: identifier))
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    private func date(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int,
        _ minute: Int,
        calendar: Calendar
    ) throws -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        return try XCTUnwrap(calendar.date(from: components))
    }
}
