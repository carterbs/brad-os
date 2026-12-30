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

    @Test("resolved week prefers server week, then cached week, then the legacy update date")
    func resolvedWeekPrecedence() throws {
        let newYork = try calendar(timeZone: "America/New_York")
        let legacyUpdated = try #require(ISO8601DateFormatter().date(from: "2026-07-08T15:00:00Z"))
        let legacy = MealPlanSession(
            id: "legacy-week",
            plan: [],
            mealsSnapshot: [],
            history: [],
            isFinalized: true,
            createdAt: legacyUpdated,
            updatedAt: legacyUpdated
        )

        #expect(legacy.weekStart == nil)
        #expect(legacy.resolvedWeekStart(calendar: newYork) == "2026-07-06")
        #expect(legacy.resolvedWeekStart(cachedWeekStart: "2026-06-29", calendar: newYork) == "2026-06-29")

        let dated = legacy.withWeekMetadata(weekStart: "2026-07-13")
        #expect(dated.resolvedWeekStart(cachedWeekStart: "2026-06-29", calendar: newYork) == "2026-07-13")
    }

    @Test("legacy sessions preserve server away overrides and apply newer policy snapshots")
    func legacySessionVacationMaskPreservesOverrides() throws {
        let newYork = try calendar(timeZone: "America/New_York")
        let updated = try #require(ISO8601DateFormatter().date(from: "2026-07-08T15:00:00Z"))
        let legacy = MealPlanSession(
            id: "legacy-away",
            plan: [],
            mealsSnapshot: [],
            history: [],
            isFinalized: true,
            createdAt: updated,
            updatedAt: updated,
            weekStart: nil,
            policyRevision: 5,
            awayDayIndices: [1, 2]
        )
        let olderSnapshot = VacationSnapshot(
            revision: 4,
            planningDate: "2026-07-08",
            planningTimeZone: "America/New_York",
            verifiedAt: Date(timeIntervalSince1970: 1_800_000_000),
            windows: [VacationWindow(id: "older", startDate: "2026-07-06", lastAwayDate: "2026-07-10", scopes: [.meals])]
        )
        let newerSnapshot = VacationSnapshot(
            revision: 5,
            planningDate: "2026-07-08",
            planningTimeZone: "America/New_York",
            verifiedAt: Date(timeIntervalSince1970: 1_800_000_000),
            windows: [VacationWindow(id: "newer", startDate: "2026-07-06", lastAwayDate: "2026-07-06", scopes: [.meals])]
        )

        let serverOverride = legacy.vacationMask(vacationSnapshot: olderSnapshot, calendar: newYork)
        #expect(serverOverride.weekStart == "2026-07-06")
        #expect(serverOverride.hasVerifiedWeek)
        #expect(serverOverride.awayDayIndices == [1, 2])
        #expect(legacy.vacationMask(vacationSnapshot: nil, calendar: newYork).awayDayIndices == [1, 2])

        let newerPolicy = legacy.vacationMask(vacationSnapshot: newerSnapshot, calendar: newYork)
        #expect(newerPolicy.awayDayIndices == [0])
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
