import Testing
@testable import Brad_OS

@Suite("App version display")
struct AppVersionDisplayTests {
    @Test("formats marketing version and build in parentheses")
    func formatsVersionAndBuild() {
        #expect(AppVersionDisplay.text(version: "2.4.0", build: "17") == "2.4.0 (17)")
    }

    @Test("shows the version when the build is unavailable")
    func showsVersionWithoutBuild() {
        #expect(AppVersionDisplay.text(version: "2.4.0", build: nil) == "2.4.0")
    }

    @Test("shows the build with an unknown version when only the build is available")
    func showsBuildWithUnknownVersion() {
        #expect(AppVersionDisplay.text(version: nil, build: "17") == "Unknown (17)")
    }

    @Test("falls back to Unknown when both values are unavailable or blank")
    func fallsBackWhenValuesAreUnavailable() {
        #expect(AppVersionDisplay.text(version: nil, build: nil) == "Unknown")
        #expect(AppVersionDisplay.text(version: "", build: "   ") == "Unknown")
        #expect(AppVersionDisplay.text(version: "\n", build: nil) == "Unknown")
    }

    @Test("trims surrounding whitespace from bundle values")
    func trimsWhitespace() {
        #expect(AppVersionDisplay.text(version: " 2.4.0\n", build: " 17 ") == "2.4.0 (17)")
        #expect(AppVersionDisplay.text(version: " 2.4.0 ", build: " ") == "2.4.0")
    }
}
