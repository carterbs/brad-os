#if DEBUG && BRAD_OS_FACTORY_OTLP
import Foundation

/// Emit the string-valued OTLP fields consumed by scripts/otel-collector.
enum DebugLogExporter {
    static func export(
        to transport: DebugOTLPTransport,
        severity: DebugTelemetry.Severity,
        message: String,
        attributes: [String: String]
    ) {
        let record: [String: Any] = [
            "timeUnixNano": String(DebugOTLPTransport.now()),
            "severityText": severity.rawValue,
            "body": ["stringValue": message],
            "attributes": DebugOTLPTransport.attributes(attributes)
        ]
        let resourceLogs: [String: Any] = [
            "resource": transport.resource,
            "scopeLogs": [["logRecords": [record]]]
        ]
        transport.sendLog(["resourceLogs": [resourceLogs]])
    }
}

/// Records are submitted immediately, with no batch timer or dependency on an SDK.
final class DebugOTLPTransport {
    private let session: URLSession
    private let logs: URL
    private let traces: URL
    private let lock = NSLock()
    private var isClosed = false
    let resource: [String: Any]

    init(baseURL: String, resource: [String: String]) {
        let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let logs = URL(string: "\(base)/v1/logs"),
              let traces = URL(string: "\(base)/v1/traces") else {
            fatalError("Invalid BRAD_OS_OTEL_BASE_URL: \(baseURL)")
        }
        self.logs = logs
        self.traces = traces
        self.resource = ["attributes": Self.attributes(resource)]
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 5
        config.connectionProxyDictionary = [:]
        session = URLSession(configuration: config)
    }

    static func attributes(_ values: [String: String]) -> [[String: Any]] {
        values.map { key, value in
            ["key": key, "value": ["stringValue": value]]
        }
    }

    static func now() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000_000_000)
    }

    func sendLog(_ body: [String: Any]) {
        post(body, to: logs)
    }

    func sendSpan(_ body: [String: Any]) {
        post(body, to: traces)
    }

    private func post(_ body: [String: Any], to endpoint: URL) {
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        lock.withLock {
            guard !isClosed else { return }
            session.dataTask(with: request).resume()
        }
    }

    func flush() {
        lock.withLock {
            guard !isClosed else { return }
            session.flush(completionHandler: {})
        }
    }

    func shutdown() {
        lock.withLock {
            guard !isClosed else { return }
            isClosed = true
            session.finishTasksAndInvalidate()
        }
    }
}
#elseif DEBUG
import Foundation
import OpenTelemetrySdk

/// Exports log records to the local collector as JSON over HTTP.
final class DebugLogExporter: LogRecordExporter {
    private let endpoint: URL
    private let session: URLSession

    init() {
        self.endpoint = Self.resolveEndpoint()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 5
        config.connectionProxyDictionary = [:]
        self.session = URLSession(configuration: config)
    }

    func export(logRecords: [ReadableLogRecord], explicitTimeout: TimeInterval?) -> ExportResult {
        guard !logRecords.isEmpty else { return .success }

        let resourceLogs = buildResourceLogs(from: logRecords)
        let body: [String: Any] = ["resourceLogs": resourceLogs]

        guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else {
            return .failure
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = jsonData

        session.dataTask(with: request).resume()
        return .success
    }

    func forceFlush(explicitTimeout: TimeInterval?) -> ExportResult { .success }
    func shutdown(explicitTimeout: TimeInterval?) {}

    private static func resolveEndpoint() -> URL {
        let defaultBaseURL = "http://localhost:4318"
        let configuredBaseURL = ProcessInfo.processInfo.environment["BRAD_OS_OTEL_BASE_URL"] ?? defaultBaseURL
        let normalizedBaseURL = configuredBaseURL.hasSuffix("/")
            ? String(configuredBaseURL.dropLast())
            : configuredBaseURL

        guard let endpoint = URL(string: "\(normalizedBaseURL)/v1/logs") else {
            fatalError("Invalid BRAD_OS_OTEL_BASE_URL: \(configuredBaseURL)")
        }
        return endpoint
    }

    private func buildResourceLogs(from records: [ReadableLogRecord]) -> [[String: Any]] {
        var result: [[String: Any]] = []
        for record in records {
            let resourceAttrs = record.resource.attributes.map { key, value in
                ["key": key, "value": ["stringValue": value.description]]
            }
            let logDict: [String: Any] = [
                "timeUnixNano": String(record.timestamp.timeIntervalSince1970 * 1_000_000_000),
                "severityText": record.severity?.description ?? "INFO",
                "body": ["stringValue": record.body?.description ?? ""],
                "attributes": record.attributes.map { key, value in
                    ["key": key, "value": ["stringValue": value.description]]
                }
            ]
            result.append([
                "resource": ["attributes": resourceAttrs],
                "scopeLogs": [["logRecords": [logDict]]]
            ])
        }
        return result
    }
}
#endif
