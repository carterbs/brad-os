import XCTest

final class WatchWidgetWiringTests: XCTestCase {
    func testInstalledExtensionAndWatchBothDescribeStepAccess() throws {
        let host = Bundle.main
        let plugins = try XCTUnwrap(host.builtInPlugInsURL)
        let widget = try XCTUnwrap(Bundle(url: plugins.appendingPathComponent("Brad OS Watch Widget.appex")))
        let config = try XCTUnwrap(widget.infoDictionary?["NSExtension"] as? [String: Any])
        XCTAssertEqual(config["NSExtensionPointIdentifier"] as? String, "com.apple.widgetkit-extension")
        for bundle in [host, widget] {
            let reason = try XCTUnwrap(bundle.infoDictionary?["NSHealthShareUsageDescription"] as? String)
            XCTAssertTrue(reason.localizedCaseInsensitiveContains("step"))
        }
    }
}
