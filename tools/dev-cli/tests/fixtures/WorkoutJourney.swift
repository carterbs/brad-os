// factory-vm: Fixture {"kind":"workout","id":"qa-workout","sets":["first","second","third"],"working":3}
import XCTest

final class WorkoutJourney: XCTestCase {
    @MainActor
    func testWorkingSetsExcludeWarmups() async throws {
        continueAfterFailure = false
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:18221/api/dev/workouts/qa-workout"))
        let (data, response) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        let result = try JSONDecoder().decode(Response.self, from: data)
        let lift = try XCTUnwrap(result.data.exercises.first)
        XCTAssertEqual(lift.sets.map(\.id), ["first", "second", "third"])
        XCTAssertEqual(lift.warmup_sets.count, 2)
        let app = XCUIApplication(bundleIdentifier: "com.bradcarter.brad-os")
        app.activate()
        let strava = app.staticTexts["Strava"]
        try FactoryQA.navigate(to: strava) { try FactoryQA.control(app.buttons, named: "Profile") }
        try FactoryQA.navigate(to: strava) { XCTFail("repeated navigation"); return app }
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "profile-restored"
        capture.lifetime = .keepAlways
        add(capture)
    }

    private struct Response: Decodable {
        struct Workout: Decodable {
            struct Lift: Decodable {
                struct WorkingSet: Decodable { let id: String }
                struct Warmup: Decodable { let warmup_number: Int }
                let sets: [WorkingSet]
                let warmup_sets: [Warmup]
            }
            let exercises: [Lift]
        }
        let data: Workout
    }
}
