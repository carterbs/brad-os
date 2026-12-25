import Foundation

struct AppBuildProvenance {
    let marketingVersion: String
    let buildNumber: String
    let sourceCommit: String?

    init(bundle: Bundle = .main) {
        self.init(infoDictionary: bundle.infoDictionary)
    }

    init(infoDictionary: [String: Any]?) {
        marketingVersion = Self.displayValue(infoDictionary?["CFBundleShortVersionString"] as? String)
        buildNumber = Self.displayValue(infoDictionary?["CFBundleVersion"] as? String)
        sourceCommit = Self.verifiedCommit(infoDictionary?["BradOSSourceCommit"] as? String)
    }

    var sourceDescription: String {
        sourceCommit == nil ? "Unavailable · development build" : "Verified build-time metadata"
    }

    private static func displayValue(_ value: String?) -> String {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return "Unavailable"
        }
        return value
    }

    private static func verifiedCommit(_ value: String?) -> String? {
        guard let value, value.utf8.count == 40,
              value.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else {
            return nil
        }
        return value
    }
}
