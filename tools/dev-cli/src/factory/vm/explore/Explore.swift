import UIKit
import XCTest

final class Explore: XCTestCase {
    struct Command: Decodable {
        let operation: String
        let frame: UInt32?
        let x: Double?
        let y: Double?
        let element: String?
        let direction: String?
        let label: String?
        let text: String?
    }

    struct Step: Decodable {
        let index: UInt32
        let command: Command
    }

    enum Failure: Error { case invalidInput }

    @MainActor
    func testExplore() throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.bradcarter.brad-os")
        app.activate()
        let folder = FileManager.default.temporaryDirectory
        let deadline = ProcessInfo.processInfo.systemUptime + 1_200
        // simctl can report the container before XCTest has finished
        // installing the runner. Signal from inside the actual event loop.
        try Data("ready".utf8).write(to: folder.appendingPathComponent("runner-ready"), options: .atomic)
        var previous: UInt32?
        var targets: [String: Control] = [:]
        while ProcessInfo.processInfo.systemUptime < deadline {
            let request = folder.appendingPathComponent("request.json")
            guard let data = try? Data(contentsOf: request) else {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
                continue
            }
            try FileManager.default.removeItem(at: request)
            let step = try JSONDecoder().decode(Step.self, from: data)
            let index = step.index
            let command = step.command
            if let previous {
                // Only the startup inspection can be retried after a lost response.
                if index == previous && command.operation == "inspect" { continue }
                guard index > previous && index - previous == 1 else { throw Failure.invalidInput }
            } else {
                guard command.operation == "inspect" else { throw Failure.invalidInput }
            }
            guard app.state == .runningForeground else { throw Failure.invalidInput }
            let taps = ["tap", "tap_id", "tap_at"].contains(command.operation)
            let beforeTap = taps ? try Control.visible(in: app.snapshot()) : nil
            var errorMessage = ""
            var tapPoint: CGVector? = nil
            do {
                tapPoint = try perform(command, in: app, index: index, targets: targets)
            } catch {
                errorMessage = "Action failed. Inspect the current screen before sending another action.\n"
            }
            targets = try capture(
                app, index: index, folder: folder, error: errorMessage, beforeTap: beforeTap, tapPoint: tapPoint
            )
            previous = index
        }
        XCTFail("Exploration ended")
    }

    @MainActor
    private func perform(
        _ command: Command, in app: XCUIApplication, index: UInt32, targets: [String: Control]
    ) throws -> CGVector? {
        switch command.operation {
        case "inspect": break
        case "tap_id":
            guard index > 0, command.frame == index - 1, let id = command.label, let target = targets[id] else {
                throw Failure.invalidInput
            }
            return try target.tap(in: app)
        case "tap_at":
            guard let x = command.x, let y = command.y, x > 0, y > 0, x < 1, y < 1 else {
                throw Failure.invalidInput
            }
            app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).tap()
        case "type_focused":
            guard app.keyboards.firstMatch.exists, let text = command.text else {
                throw Failure.invalidInput
            }
            app.typeText(text)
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
        default: throw Failure.invalidInput
        }
        return nil
    }

    @MainActor
    private func capture(
        _ app: XCUIApplication, index: UInt32, folder: URL, error: String,
        beforeTap: [Control]?, tapPoint: CGVector?
    ) throws -> [String: Control] {
        // Bracket the screenshot with cheap, bulk AX snapshots. During a transition
        // discard mismatched geometry instead of pairing pixels with a later tree.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.8))
        for _ in 0..<4 {
            guard app.state == .runningForeground else { throw Failure.invalidInput }
            let before = try Control.visible(in: app.snapshot())
            let png = app.screenshot().pngRepresentation
            let after = try Control.visible(in: app.snapshot())
            guard app.state == .runningForeground else { throw Failure.invalidInput }
            guard before == after else {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
                continue
            }
            guard let pixels = UIImage(data: png)?.cgImage else { throw Failure.invalidInput }
            var notice = error
            if notice.isEmpty, let beforeTap, beforeTap == after {
                notice = "Action unconfirmed. Tap dispatched with no observed accessibility change. "
                    + "Verify the expected behavior before sending another action.\n"
            }
            var tree = Data(notice.utf8)
            var header: [String: Any] = ["frame": index, "width": pixels.width, "height": pixels.height,
                                         "boundsFormat": "x,y,width,height in PNG pixels from top left"]
            if let tapPoint, index > 0 {
                header["tapPoint"] = ["frame": index - 1, "x": tapPoint.dx, "y": tapPoint.dy]
            }
            tree.append(try JSONSerialization.data(withJSONObject: header))
            tree.append(10)
            var targets: [String: Control] = [:]
            for (offset, target) in after.enumerated() {
                let id = "f\(index)-\(offset)"
                let row = try target.row(id: id, width: pixels.width, height: pixels.height)
                guard tree.count + row.count + 1 <= 65536 else { break }
                tree.append(row)
                tree.append(10)
                targets[id] = target
            }
            try png.write(to: folder.appendingPathComponent("image-\(index).png"), options: .atomic)
            try tree.write(to: folder.appendingPathComponent("tree-\(index).txt"), options: .atomic)
            return targets
        }
        throw Failure.invalidInput
    }
}

private struct Control: Equatable {
    let type: XCUIElement.ElementType
    let identifier: String
    let label: String
    let placeholder: String
    let value: String
    let enabled: Bool
    let selected: Bool
    let bounds: CGRect
    let viewport: CGRect

    @MainActor
    init(_ node: XCUIElementSnapshot, viewport: CGRect) {
        type = node.elementType
        identifier = node.identifier
        label = node.label
        placeholder = node.placeholderValue ?? ""
        value = type == .secureTextField ? "" : (node.value as? String ?? "")
        enabled = node.isEnabled
        selected = node.isSelected
        bounds = node.frame
        self.viewport = viewport
    }

    @MainActor
    static func visible(in root: XCUIElementSnapshot) throws -> [Control] {
        let viewport = root.frame
        guard !viewport.isEmpty, !viewport.isInfinite else { throw Explore.Failure.invalidInput }
        var controls: [Control] = []
        var pending = Array(root.children.reversed())
        while let node = pending.popLast() {
            pending.append(contentsOf: node.children.reversed())
            guard !node.frame.isInfinite, !node.frame.intersection(viewport).isEmpty else { continue }
            if node.elementType == .other && node.identifier.isEmpty && node.label.isEmpty { continue }
            controls.append(Control(node, viewport: viewport))
        }
        return controls
    }

    @MainActor
    func tap(in app: XCUIApplication) throws -> CGVector {
        let name = [identifier, label, placeholder].first { !$0.isEmpty }
        guard enabled, let name, app.state == .runningForeground, app.frame == viewport else {
            throw Explore.Failure.invalidInput
        }
        let query = app.descendants(matching: type).matching(identifier: name)
        guard query.count == 1 else { throw Explore.Failure.invalidInput }
        let element = query.element
        guard element.isHittable, try Control(element.snapshot(), viewport: viewport) == self,
              app.state == .runningForeground, app.frame == viewport else { throw Explore.Failure.invalidInput }
        let clipped = bounds.intersection(viewport)
        guard !clipped.isEmpty, !clipped.isInfinite else { throw Explore.Failure.invalidInput }
        let x = (clipped.midX - viewport.minX) / viewport.width
        let y = (clipped.midY - viewport.minY) / viewport.height
        guard x > 0, x < 1, y > 0, y < 1 else { throw Explore.Failure.invalidInput }
        let point = CGVector(dx: x, dy: y)
        app.coordinate(withNormalizedOffset: point).tap()
        return point
    }

    private var role: String {
        switch type {
        case .button: return "button"
        case .staticText: return "static_text"
        case .textField: return "text_field"
        case .textView: return "text_view"
        case .secureTextField: return "secure_text_field"
        case .navigationBar: return "navigation_bar"
        case .cell: return "cell"
        case .switch: return "switch"
        case .slider: return "slider"
        case .image: return "image"
        case .link: return "link"
        case .tabBar: return "tab_bar"
        case .scrollView: return "scroll_view"
        default: return "ax_\(type.rawValue)"
        }
    }

    func row(id: String, width: Int, height: Int) throws -> Data {
        let clipped = bounds.intersection(viewport)
        let sx = CGFloat(width) / viewport.width
        let sy = CGFloat(height) / viewport.height
        let x = max(0, Int(floor((clipped.minX - viewport.minX) * sx)))
        let y = max(0, Int(floor((clipped.minY - viewport.minY) * sy)))
        let right = min(width, Int(ceil((clipped.maxX - viewport.minX) * sx)))
        let bottom = min(height, Int(ceil((clipped.maxY - viewport.minY) * sy)))
        let row: [String: Any] = [
            "id": id, "role": role, "label": String(label.prefix(256)), "identifier": String(identifier.prefix(256)),
            "placeholder": String(placeholder.prefix(256)), "value": String(value.prefix(256)),
            "enabled": enabled, "selected": selected, "bounds": [x, y, right - x, bottom - y]
        ]
        return try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
    }
}
