import Foundation
import WatchConnectivity

enum WatchTelemetryConfiguration {
    static var isEnabled: Bool {
        #if DEBUG
        return true
        #else
        return hostedTelemetryEnabled
        #endif
    }

    static var hostedTelemetryEnabled: Bool {
        if let value = Bundle.main.object(forInfoDictionaryKey: "HostedTelemetryEnabled") as? Bool {
            return value
        }
        if let value = Bundle.main.object(forInfoDictionaryKey: "HostedTelemetryEnabled") as? String {
            let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return normalized == "yes" || normalized == "true" || normalized == "1"
        }
        return false
    }
}

enum WatchTelemetryBootstrap {
    private static let lock = NSLock()
    private static var sink: WatchTelemetrySink?

    static func setup(session: WCSession?) {
        lock.lock()
        defer { lock.unlock() }
        guard sink == nil, WatchTelemetryConfiguration.isEnabled else { return }
        let transport = WCSessionWatchTelemetryTransport(session: session)
        let simulator = simulatorAttributes()
        let created = WatchTelemetrySink(
            transport: transport,
            simulatorUDID: simulator.udid,
            simulatorName: simulator.name
        )
        sink = created
        Telemetry.install(created)
    }

    static func setActiveSession(_ active: Bool) {
        lock.withLock { sink }?.setActiveSession(active)
    }

    static func flush() {
        lock.withLock { sink }?.flush()
    }

    private static func simulatorAttributes() -> (udid: String?, name: String?) {
        #if targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        let udid = environment["SIMULATOR_UDID"].flatMap {
            TelemetryValidation.isValidResourceIdentifier($0) ? $0 : nil
        }
        let name = environment["SIMULATOR_DEVICE_NAME"].flatMap {
            TelemetryValidation.isValidSimulatorName($0) ? $0 : nil
        }
        return (udid, name)
        #else
        return (nil, nil)
        #endif
    }
}

final class WCSessionWatchTelemetryTransport: WatchTelemetryTransport {
    private weak var session: WCSession?

    init(session: WCSession?) {
        self.session = session
    }

    var isReachable: Bool {
        session?.isReachable ?? false
    }

    func sendReachable(_ data: Data, completion: @escaping (Bool) -> Void) {
        guard let session else {
            completion(false)
            return
        }
        let message: [String: Any] = [WCMessageKey.telemetryBatch: data]
        session.sendMessage(
            message,
            replyHandler: { _ in completion(true) },
            errorHandler: { _ in completion(false) }
        )
    }

    func queueUserInfo(_ data: Data) {
        guard let session else { return }
        session.transferUserInfo([WCMessageKey.telemetryBatch: data])
    }
}
