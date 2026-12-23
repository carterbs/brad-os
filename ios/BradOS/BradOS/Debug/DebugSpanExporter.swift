#if DEBUG && BRAD_OS_FACTORY_OTLP
import Foundation

/// Copies of a span handle share one mutable record and emit it at most once.
final class DebugSpanExporter {
    private let transport: DebugOTLPTransport
    private let name: String
    private let kind: DebugSpanKind
    private let start = DebugOTLPTransport.now()
    private let traceID = DebugSpanExporter.makeID() + DebugSpanExporter.makeID()
    private let spanID = DebugSpanExporter.makeID()
    private let lock = NSLock()
    private var attributes: [String: String]
    private var statusCode = 0
    private var ended = false

    init(transport: DebugOTLPTransport, name: String, kind: DebugSpanKind, attributes: [String: String]) {
        self.transport = transport
        self.name = name
        self.kind = kind
        self.attributes = attributes
    }

    private static func makeID() -> String {
        let hex = String(UInt64.random(in: 1...UInt64.max), radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }

    func setAttribute(key: String, value: String) {
        lock.withLock {
            guard !ended else { return }
            attributes[key] = value
        }
    }

    // The existing local exporter omits event names and error descriptions.
    func addEvent(name _: String) {}

    func setError(_: Error) {
        lock.withLock {
            guard !ended else { return }
            statusCode = 2
        }
    }

    func end() {
        guard let span = lock.withLock({ finish() }) else { return }
        let resourceSpans: [String: Any] = [
            "resource": transport.resource,
            "scopeSpans": [["spans": [span]]]
        ]
        transport.sendSpan(["resourceSpans": [resourceSpans]])
    }

    private func finish() -> [String: Any]? {
        guard !ended else { return nil }
        ended = true
        return [
            "name": name,
            "traceId": traceID,
            "spanId": spanID,
            "startTimeUnixNano": String(start),
            "endTimeUnixNano": String(max(start, DebugOTLPTransport.now())),
            "kind": kind.rawValue,
            "status": ["code": statusCode],
            "attributes": DebugOTLPTransport.attributes(attributes)
        ]
    }
}
#elseif DEBUG
import Foundation
import OpenTelemetryApi
import OpenTelemetrySdk

/// Exports spans to the local collector as JSON over HTTP.
final class DebugSpanExporter: SpanExporter {
    private let endpoint: URL
    private let session: URLSession

    init() {
        self.endpoint = Self.resolveEndpoint()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 5
        config.connectionProxyDictionary = [:]
        self.session = URLSession(configuration: config)
    }

    func export(spans: [SpanData], explicitTimeout: TimeInterval?) -> SpanExporterResultCode {
        guard !spans.isEmpty else { return .success }

        let resourceSpans = buildResourceSpans(from: spans)
        let body: [String: Any] = ["resourceSpans": resourceSpans]

        guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else {
            return .failure
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = jsonData

        // Fire and forget - don't block on network
        session.dataTask(with: request).resume()
        return .success
    }

    func flush(explicitTimeout: TimeInterval?) -> SpanExporterResultCode { .success }
    func shutdown(explicitTimeout: TimeInterval?) {}

    private static func resolveEndpoint() -> URL {
        let defaultBaseURL = "http://localhost:4318"
        let configuredBaseURL = ProcessInfo.processInfo.environment["BRAD_OS_OTEL_BASE_URL"] ?? defaultBaseURL
        let normalizedBaseURL = configuredBaseURL.hasSuffix("/")
            ? String(configuredBaseURL.dropLast())
            : configuredBaseURL

        guard let endpoint = URL(string: "\(normalizedBaseURL)/v1/traces") else {
            fatalError("Invalid BRAD_OS_OTEL_BASE_URL: \(configuredBaseURL)")
        }
        return endpoint
    }

    private func buildResourceSpans(from spans: [SpanData]) -> [[String: Any]] {
        var grouped: [String: (resource: [String: Any], spans: [[String: Any]])] = [:]

        for span in spans {
            let resourceKey = span.resource.attributes.description
            if grouped[resourceKey] == nil {
                let resourceAttrs = span.resource.attributes.map { key, value in
                    ["key": key, "value": ["stringValue": value.description]]
                }
                grouped[resourceKey] = (resource: ["attributes": resourceAttrs], spans: [])
            }

            let spanDict: [String: Any] = [
                "name": span.name,
                "traceId": span.traceId.hexString,
                "spanId": span.spanId.hexString,
                "startTimeUnixNano": String(span.startTime.timeIntervalSince1970 * 1_000_000_000),
                "endTimeUnixNano": String(span.endTime.timeIntervalSince1970 * 1_000_000_000),
                "kind": spanKindToInt(span.kind),
                "status": ["code": statusToInt(span.status)],
                "attributes": span.attributes.map { key, value in
                    ["key": key, "value": ["stringValue": value.description]]
                }
            ]
            grouped[resourceKey]?.spans.append(spanDict)
        }

        return grouped.values.map { entry in
            [
                "resource": entry.resource,
                "scopeSpans": [["spans": entry.spans]]
            ]
        }
    }

    private func spanKindToInt(_ kind: SpanKind) -> Int {
        switch kind {
        case .internal: return 1
        case .server: return 2
        case .client: return 3
        case .producer: return 4
        case .consumer: return 5
        }
    }

    private func statusToInt(_ status: Status) -> Int {
        switch status {
        case .unset: return 0
        case .ok: return 1
        case .error: return 2
        }
    }
}
#endif
