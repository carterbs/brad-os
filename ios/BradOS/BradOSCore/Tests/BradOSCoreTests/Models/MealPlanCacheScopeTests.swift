import Foundation
import Testing
@testable import BradOSCore

@Suite("Meal plan cache scope and dates")
struct MealPlanCacheScopeTests {
    @Test("cache scope is stable for one installation and normalized API environment")
    func scopeIsStableForInstallationAndEnvironment() throws {
        let installId = "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b"
        let firstURL = try #require(URL(string: "https://API.example.test/v1/"))
        let equivalentURL = try #require(URL(string: "https://api.example.test/v1"))
        let otherEnvironmentURL = try #require(URL(string: "https://api.example.test/v2"))
        let first = try #require(MealPlanCacheScope(
            installationIdentifier: installId,
            apiBaseURL: firstURL
        ))
        let equivalent = try #require(MealPlanCacheScope(
            installationIdentifier: installId,
            apiBaseURL: equivalentURL
        ))
        let otherEnvironment = try #require(MealPlanCacheScope(
            installationIdentifier: installId,
            apiBaseURL: otherEnvironmentURL
        ))
        let otherInstallation = try #require(MealPlanCacheScope(
            installationIdentifier: "d476fc9b-2c9e-46a4-bb73-90806b9256d4",
            apiBaseURL: equivalentURL
        ))

        #expect(first == equivalent)
        #expect(first.identifier != otherEnvironment.identifier)
        #expect(first.identifier != otherInstallation.identifier)
    }

    @Test("cache scope rejects invalid or secret-bearing inputs")
    func scopeRejectsInvalidInputs() throws {
        let normalURL = try #require(URL(string: "https://api.example.test"))
        let userInfoBaseURL = try #require(URL(string: "https://user:password@api.example.test"))
        let queryBaseURL = try #require(URL(string: "https://api.example.test?token=private"))
        let invalidIdentifier = MealPlanCacheScope(
            installationIdentifier: "not-an-installation-id",
            apiBaseURL: normalURL
        )
        let userInfoURL = MealPlanCacheScope(
            installationIdentifier: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
            apiBaseURL: userInfoBaseURL
        )
        let queryURL = MealPlanCacheScope(
            installationIdentifier: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
            apiBaseURL: queryBaseURL
        )

        #expect(invalidIdentifier == nil)
        #expect(userInfoURL == nil)
        #expect(queryURL == nil)
    }

    @Test("week start is a stable Monday date across timezone and week boundaries")
    func weekStartIsDateOnlyAndStable() throws {
        let losAngeles = try calendar(timeZone: "America/Los_Angeles")
        let tokyo = try calendar(timeZone: "Asia/Tokyo")
        let sunday = try date(2026, 7, 12, 23, 59, calendar: losAngeles)
        let monday = try #require(losAngeles.date(byAdding: .minute, value: 2, to: sunday))
        let savedWeek = try #require(MealPlanWeekDate.currentWeekStart(for: sunday, calendar: losAngeles))

        #expect(savedWeek == "2026-07-06")
        #expect(MealPlanWeekDate.currentWeekStart(for: monday, calendar: losAngeles) == "2026-07-13")
        #expect(MealPlanWeekDate.currentWeekStart(for: monday, calendar: tokyo) == "2026-07-13")
        #expect(MealPlanWeekDate.isCurrentWeek(savedWeek, at: sunday, calendar: losAngeles))
        #expect(!MealPlanWeekDate.isCurrentWeek(savedWeek, at: monday, calendar: losAngeles))
        #expect(MealPlanWeekDate.isValidMonday(savedWeek))
        #expect(!MealPlanWeekDate.isValidMonday("2026-07-07"))
        #expect(!MealPlanWeekDate.isValidMonday("2026-02-30"))
    }

    private func calendar(timeZone: String) throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: timeZone))
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, calendar: Calendar) throws -> Date {
        try #require(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)))
    }
}
