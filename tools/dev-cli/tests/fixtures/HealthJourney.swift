// factory-vm: Fixture {"kind":"health","score":78}
import XCTest

final class HealthJourney: XCTestCase {
    @MainActor
    func testRecoveryReadbackAndProfile() async throws {
        continueAfterFailure = false
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:18221/api/dev/health-sync/recovery?date=2026-02-09"))
        let (data, response) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let recovery = try JSONDecoder().decode(Response.self, from: data).data
        XCTAssertEqual(recovery.score, 78)
        XCTAssertEqual(recovery.hrvMs, 42)
        XCTAssertEqual(recovery.rhrBpm, 52)
        let app = XCUIApplication(bundleIdentifier: "com.bradcarter.brad-os")
        FactoryQA.relaunch(app)
        try FactoryQA.navigate(to: app.staticTexts["Strava"]) {
            try FactoryQA.control(app.buttons, named: "Profile")
        }
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "profile-after-recovery-seed"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private struct Response: Decodable {
        struct Recovery: Decodable {
            let score: Int
            let hrvMs: Int
            let rhrBpm: Int
        }
        let data: Recovery
    }
}
