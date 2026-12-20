import XCTest

final class FactoryJourneyTests: XCTestCase {
    enum Failure: Error { case invalidJourney, missingElement }

    // The file is generated from public, synthetic commit trailers on the disposable runner.
    @MainActor
    func testJourney() throws {
        continueAfterFailure = false
        let bundle = Bundle(for: FactoryJourneyTests.self)
        let url = try XCTUnwrap(bundle.url(forResource: "Journey", withExtension: "txt"))
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        guard (1...40).contains(lines.count), lines.contains(where: { $0.hasPrefix("expect ") }) else {
            throw Failure.invalidJourney
        }
        let app = XCUIApplication()
        app.launchEnvironment["BRAD_OS_SKIP_SYSTEM_PROMPTS"] = "1"
        app.launch()
        for (index, line) in lines.enumerated() {
            try XCTContext.runActivity(named: "Step \(index + 1)") { activity in
                defer {
                    let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                    capture.name = "screen-\(index + 1)"
                    capture.lifetime = .keepAlways
                    activity.add(capture)
                }
                try perform(String(line), in: app)
            }
        }
    }

    @MainActor
    private func perform(_ line: String, in app: XCUIApplication) throws {
        switch line {
        case "swipeUp": app.swipeUp()
        case "swipeDown": app.swipeDown()
        case "swipeLeft": app.swipeLeft()
        case "swipeRight": app.swipeRight()
        default:
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, parts[1].count <= 160 else { throw Failure.invalidJourney }
            let label = String(parts[1])
            let match = NSPredicate(format: "label == %@ OR identifier == %@", label, label)
            let element = app.descendants(matching: .any).matching(match).firstMatch
            guard element.waitForExistence(timeout: 20) else { throw Failure.missingElement }
            switch parts[0] {
            case "expect": XCTAssertTrue(element.isHittable, "Expected visible element \(label)")
            case "tap": element.tap()
            case "hold": element.press(forDuration: 1)
            default: throw Failure.invalidJourney
            }
        }
    }
}
