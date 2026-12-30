import XCTest
import BradOSCore
@testable import Brad_OS

@MainActor
final class MorningRatingRelayTests: XCTestCase {
    func testRetryAfterFailedUploadIsDurableAndKeepsMorningScore() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let relay = MorningRatingRelay(defaults: defaults)
        let data = Data(#"{"date":"2026-12-30","rating":4,"answeredAt":"2026-12-30T12:00:00Z","morningScore":85}"#.utf8)
        relay.accept(data)
        relay.accept(data)
        relay.accept(Data())
        await relay.flush { _ in throw URLError(.notConnectedToInternet) }
        let restored = MorningRatingRelay(defaults: defaults)
        var received: [MorningRating] = []
        await restored.flush { received.append($0) }
        await restored.flush { received.append($0) }
        XCTAssertEqual(received.map(\.rating), [.good])
        XCTAssertEqual(received.first?.morningScore, 85)
    }
}
