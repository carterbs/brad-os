import XCTest
@testable import Brad_OS_Watch

@MainActor
final class WatchMorningCheckInTests: XCTestCase {
    func testAnswerSurvivesRelaunchAndDuplicateWakeCannotPromptAgain() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = try XCTUnwrap(Calendar.current.date(bySettingHour: 8, minute: 15, second: 0, of: Date()))
        let prompt = try XCTUnwrap(MorningPrompt.make(lastSleep: now.addingTimeInterval(-900),
                                                      hours: 7, score: 81, now: now))
        let model = WatchMorningCheckIn(defaults: defaults)
        let payload = try JSONEncoder().encode(prompt)
        var requests = 0
        await model.receive(payload, at: now) { _ in requests += 1 }
        await model.receive(payload, at: now) { _ in requests += 1 }
        XCTAssertEqual(requests, 1)
        model.open(at: now)
        XCTAssertTrue(model.presented)
        model.answer(.good, at: now, session: nil)
        let restored = WatchMorningCheckIn(defaults: defaults)
        await restored.receive(payload, at: now) { _ in requests += 1 }
        restored.open(at: now)
        XCTAssertFalse(restored.presented)
        XCTAssertEqual(requests, 1)
        let rating = try XCTUnwrap(restored.pending.first)
        XCTAssertEqual(rating.rating, .good)
        XCTAssertEqual(rating.morningScore, 81)
        restored.delivered(try JSONEncoder().encode(rating))
        XCTAssertTrue(restored.pending.isEmpty)
    }

    func testDelayedPromptIgnoredAndFailedNotificationCanRetry() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = try XCTUnwrap(Calendar.current.date(bySettingHour: 7, minute: 0, second: 0, of: Date()))
        let prompt = try XCTUnwrap(MorningPrompt.make(lastSleep: now, hours: 6, score: nil, now: now))
        let model = WatchMorningCheckIn(defaults: defaults)
        let payload = try JSONEncoder().encode(prompt)
        var attempts = 0
        await model.receive(payload, at: now.addingTimeInterval(86400)) { _ in XCTFail("stale notification") }
        await model.receive(payload, at: now) { _ in throw URLError(.notConnectedToInternet) }
        await model.receive(payload, at: now) { _ in attempts += 1 }
        XCTAssertEqual(attempts, 1)
    }
}
