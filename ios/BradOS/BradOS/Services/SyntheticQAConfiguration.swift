import Foundation

/// Build-embedded switch for the isolated, offline synthetic simulator scenario.
enum SyntheticQAConfiguration {
    static var isEnabled: Bool {
        #if DEBUG && targetEnvironment(simulator)
        Bundle.main.object(forInfoDictionaryKey: "SyntheticQAMode") as? String == "YES"
        #else
        false
        #endif
    }
}
