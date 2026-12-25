import XCTest

final class Explore: XCTestCase {
    struct Command: Decodable {
        let operation: String
        let element: String?
        let direction: String?
        let label: String?
        let text: String?
    }

    enum Failure: Error { case invalidInput }

    @MainActor
    func testExplore() throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.bradcarter.brad-os")
        app.activate()
        let folder = FileManager.default.temporaryDirectory
        let deadline = ProcessInfo.processInfo.systemUptime + 240
        var index = 0
        while ProcessInfo.processInfo.systemUptime < deadline {
            let request = folder.appendingPathComponent("request-\(index).json")
            guard let data = try? Data(contentsOf: request) else {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
                continue
            }
            try FileManager.default.removeItem(at: request)
            let command = try JSONDecoder().decode(Command.self, from: data)
            var errorMessage = ""
            do {
                switch command.operation {
                case "inspect": break
                case "tap":
                    let label = try XCTUnwrap(command.label)
                    let query: XCUIElementQuery
                    switch command.element {
                    case "button": query = app.buttons
                    case "static_text": query = app.staticTexts
                    case "text_field": query = app.textFields
                    case "cell": query = app.cells
                    default: throw Failure.invalidInput
                    }
                    try FactoryQA.control(query, named: label).tap()
                case "type":
                    let field = try FactoryQA.control(app.textFields, named: XCTUnwrap(command.label))
                    try FactoryQA.replace(field, with: XCTUnwrap(command.text))
                case "swipe":
                    switch command.direction {
                    case "up": app.swipeUp()
                    case "down": app.swipeDown()
                    case "left": app.swipeLeft()
                    case "right": app.swipeRight()
                    default: throw Failure.invalidInput
                    }
                case "stop": throw Failure.invalidInput
                default: XCTFail("Unsupported operation"); return
                }
            } catch {
                errorMessage = "Action failed. Inspect visible controls before retrying.\n"
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
            let image = app.screenshot()
            try image.pngRepresentation.write(to: folder.appendingPathComponent("image-\(index).png"), options: .atomic)
            try Data((errorMessage + app.debugDescription).utf8.prefix(65536)).write(to: folder.appendingPathComponent("tree-\(index).txt"), options: .atomic)
            index += 1
        }
        XCTFail("Exploration ended")
    }
}
