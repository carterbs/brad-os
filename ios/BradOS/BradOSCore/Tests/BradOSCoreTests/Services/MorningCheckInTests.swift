import XCTest
@testable import BradOSCore

final class MorningCheckInTests: XCTestCase {
    private var calendar: Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = TimeZone(identifier: "America/New_York") ?? .current
        return result
    }

    func testWakeRequiresMorningSleepAndSuppressesNapsAndStaleSamples() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-31T12:10:00Z"))
        func prompt(_ offset: Double, hours: Double = 7) -> MorningPrompt? {
            MorningPrompt.make(lastSleep: now.addingTimeInterval(offset), hours: hours,
                               score: 74, now: now, calendar: calendar)
        }
        let wake = try XCTUnwrap(prompt(-600))
        XCTAssertEqual(wake.date, "2026-12-31")
        XCTAssertEqual(wake.score, 74)
        XCTAssertNil(prompt(-600, hours: 0.5))
        XCTAssertNil(prompt(60))
        XCTAssertNil(prompt(-4 * 3600))
        XCTAssertNil(prompt(-24 * 3600))
        XCTAssertFalse(wake.isCurrent(at: now.addingTimeInterval(6 * 3600), calendar: calendar))
        XCTAssertTrue(wake.isCurrent(at: now, calendar: calendar))
    }

    func testRatingPayloadRoundTripAndLimits() throws {
        let now = Date()
        let answer = MorningRating(date: MorningPrompt.day(now), rating: .excellent,
                                   answeredAt: "2026-12-31T12:20:00Z", morningScore: 91)
        let data = try JSONEncoder().encode(answer)
        XCTAssertEqual(try JSONDecoder().decode(MorningRating.self, from: data), answer)
        XCTAssertEqual(MorningRating.Level.allCases.map(\.rawValue), [1, 2, 3, 4, 5])
        XCTAssertNil(MorningRating.Level(rawValue: 6))
    }
}
