import XCTest

#if os(iOS)
@MainActor
enum FactoryQA {
    static func relaunch(_ app: XCUIApplication) {
        app.terminate()
        app.launchEnvironment = [
            "BRAD_OS_API_URL": "http://127.0.0.1:18221/api/dev",
            "BRAD_OS_OTEL_BASE_URL": "http://127.0.0.1:18224",
            "BRAD_OS_SKIP_SYSTEM_PROMPTS": "1"
        ]
        app.launch()
    }

    static func control(_ query: XCUIElementQuery, named name: String) throws -> XCUIElement {
        let matches = query.matching(identifier: name)
        guard matches.firstMatch.waitForExistence(timeout: 8), matches.count == 1 else {
            throw Failure("accessibility", name)
        }
        let element = matches.element
        guard element.wait(for: \.isHittable, toEqual: true, timeout: 8) else {
            throw Failure("accessibility", name)
        }
        return element
    }

    static func navigate(to destination: XCUIElement, via action: () throws -> XCUIElement) throws {
        if destination.waitForExistence(timeout: 1) { return }
        try action().tap()
        guard destination.waitForExistence(timeout: 10) else {
            throw Failure("navigation", destination.identifier)
        }
    }

    static func replace(_ field: XCUIElement, with text: String) throws {
        field.tap()
        if let current = field.value as? String, current != field.placeholderValue, !current.isEmpty {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        field.typeText(text)
        let value = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", text), object: field)
        guard XCTWaiter.wait(for: [value], timeout: 3) == .completed else {
            throw Failure("text_entry", field.identifier)
        }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ step: String, _ name: String) {
            errorDescription = "FACTORY_QA/\(step) \(name)"
        }
    }
}
#endif
