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

    static var isOfflineModeEnabled: Bool {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.environment["BRAD_OS_SYNTHETIC_OFFLINE"] == "1"
        #else
        false
        #endif
    }
}
