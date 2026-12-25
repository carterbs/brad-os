import Foundation
import Testing
@testable import Brad_OS

@Suite("AppBuildProvenance")
struct AppBuildProvenanceTests {
    @Test("reads the running bundle version, build, and verified source commit")
    func readsBundleMetadata() {
        let sourceCommit = String(repeating: "a", count: 40)
        let provenance = AppBuildProvenance(infoDictionary: [
            "CFBundleShortVersionString": "9.8.7",
            "CFBundleVersion": "314",
            "BradOSSourceCommit": sourceCommit
        ])

        #expect(provenance.marketingVersion == "9.8.7")
        #expect(provenance.buildNumber == "314")
        #expect(provenance.sourceCommit == sourceCommit)
        #expect(provenance.sourceDescription == "Verified build-time metadata")
    }

    @Test("missing version and build values stay explicitly unavailable")
    func absentBundleValuesAreUnavailable() {
        let provenance = AppBuildProvenance(infoDictionary: [:])

        #expect(provenance.marketingVersion == "Unavailable")
        #expect(provenance.buildNumber == "Unavailable")
        #expect(provenance.sourceCommit == nil)
        #expect(provenance.sourceDescription == "Unavailable · development build")
    }

    @Test("absent, blank, and malformed source metadata is development provenance")
    func rejectsUnavailableSourceMetadata() {
        let invalidValues: [String?] = [
            nil,
            "",
            "   ",
            "not-a-commit",
            String(repeating: "A", count: 40),
            String(repeating: "a", count: 39)
        ]

        for sourceCommit in invalidValues {
            var infoDictionary: [String: Any] = [
                "CFBundleShortVersionString": "9.8.7",
                "CFBundleVersion": "314"
            ]
            infoDictionary["BradOSSourceCommit"] = sourceCommit
            let provenance = AppBuildProvenance(infoDictionary: infoDictionary)

            #expect(provenance.sourceCommit == nil)
            #expect(provenance.sourceDescription == "Unavailable · development build")
        }
    }
}
