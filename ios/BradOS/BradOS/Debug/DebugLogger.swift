import Foundation

/// Console-only debug logger. Telemetry must use the typed Telemetry interface instead.
enum DebugLogger {
    static func info(_ message: String, attributes: [String: String] = [:]) {
        #if DEBUG
        print("[Debug] \(message) \(attributes)")
        #endif
    }

    static func warn(_ message: String, attributes: [String: String] = [:]) {
        #if DEBUG
        print("[Debug][WARN] \(message) \(attributes)")
        #endif
    }

    static func error(_ message: String, error: Error? = nil, attributes: [String: String] = [:]) {
        #if DEBUG
        var attrs = attributes
        if let error = error {
            attrs["error"] = String(describing: error)
        }
        print("[Debug][ERROR] \(message) \(attrs)")
        #endif
    }
}
