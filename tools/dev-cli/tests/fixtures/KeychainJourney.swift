import XCTest

// Disposable offline guest only. Exercise the app's real SecItemAdd and cold read.
final class KeychainJourney: XCTestCase {
    func testSyntheticConnectionSurvivesRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.bradcarter.brad-os")
        app.activate()
        func openConnection() {
            let profile = app.buttons["Profile"]
            let strava = app.staticTexts["Strava"]
            XCTAssertTrue(profile.wait(for: \.isHittable, toEqual: true, timeout: 12))
            profile.tap()
            // A cold simulator can drop the first tap. Retry only on the Today dashboard.
            if !strava.waitForExistence(timeout: 3), app.staticTexts["Activities"].exists, profile.isHittable {
                profile.tap()
            }
            XCTAssertTrue(strava.waitForExistence(timeout: 10))
            strava.tap()
        }
        openConnection()
        let panel = app.buttons["Developer: Inject Tokens"]
        if !panel.isHittable { app.swipeUp() }
        panel.tap()
        for (label, value) in [
            ("Access Token", "synthetic-access"),
            ("Refresh Token", "synthetic-refresh"),
            ("Athlete ID (from profile URL)", "424242")
        ] {
            let field = app.textFields[label]
            field.tap()
            field.typeText(value)
        }
        app.buttons["Inject Tokens"].tap()
        let connected = app.staticTexts["Strava Connected"]
        XCTAssertTrue(connected.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Keychain error: -34018"].exists)
        app.terminate()
        app.launchEnvironment = [
            "BRAD_OS_API_URL": "http://127.0.0.1:18221/api/dev",
            "BRAD_OS_OTEL_BASE_URL": "http://127.0.0.1:18224",
            "BRAD_OS_SKIP_SYSTEM_PROMPTS": "1"
        ]
        app.launch()
        openConnection()
        XCTAssertTrue(connected.waitForExistence(timeout: 10))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "connection-after-relaunch"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
