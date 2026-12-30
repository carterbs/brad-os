import XCTest
import WidgetKit
@testable import Brad_OS_Watch

final class WatchPaceRouteTests: XCTestCase {
    func testOnlyIdleRectangularContentOpensThePaceComparison() {
        let idle = WatchComplicationEntry.placeholder(at: Date())
        let url = idle.destinationURL(for: .accessoryRectangular, isPrivacyRedacted: false)
        XCTAssertEqual(url?.absoluteString, "brados://watch/steps")
        XCTAssertNil(idle.destinationURL(for: .accessoryRectangular, isPrivacyRedacted: true))
        XCTAssertEqual(idle.destinationURL(for: .accessoryCircular, isPrivacyRedacted: false), idle.content.destinationURL)
        let active = WatchComplicationEntry(date: idle.date, content: idle.content, stepsContent: nil)
        XCTAssertEqual(
            active.destinationURL(for: .accessoryRectangular, isPrivacyRedacted: false),
            active.content.destinationURL
        )
    }
}
