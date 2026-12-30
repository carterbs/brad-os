import Foundation

struct TelemetryOTLPAnyValue: Codable, Equatable, Sendable {
    var stringValue: String?
    var intValue: String?
    var doubleValue: Double?

    init(stringValue: String) {
        self.stringValue = stringValue
    }

    init(intValue: Int) {
        self.intValue = String(intValue)
    }

    init(doubleValue: Double) {
        self.doubleValue = doubleValue
    }

    init(_ value: TelemetryAttributeValue) {
        switch value {
        case .string(let stringValue):
            self.stringValue = stringValue
        case .int(let intValue):
            self.intValue = String(intValue)
        }
    }
}

struct TelemetryOTLPAttribute: Codable, Equatable, Sendable {
    let key: String
    let value: TelemetryOTLPAnyValue
}

struct TelemetryOTLPResource: Codable, Equatable, Sendable {
    let attributes: [TelemetryOTLPAttribute]
}

struct TelemetryOTLPScope: Codable, Equatable, Sendable {
    let name: String?
    let version: String?

    init(name: String, version: String?) {
        self.name = TelemetryValidation.isValidResourceIdentifier(name) ? name : nil
        if let version, TelemetryValidation.isValidResourceIdentifier(version) {
            self.version = version
        } else {
            self.version = nil
        }
    }
}

struct TelemetryOTLPSpanEvent: Codable, Equatable, Sendable {
    let timeUnixNano: String
    let name: String
    let attributes: [TelemetryOTLPAttribute]
}

struct TelemetryOTLPSpanLink: Codable, Equatable, Sendable {
    let traceId: String
    let spanId: String
    let traceState: String?
    let attributes: [TelemetryOTLPAttribute]
}

struct TelemetryOTLPSpanStatus: Codable, Equatable, Sendable {
    let code: Int
}

struct TelemetryOTLPSpan: Codable, Equatable, Sendable {
    let traceId: String
    let spanId: String
    let traceState: String?
    let parentSpanId: String?
    let flags: Int?
    let name: String
    let kind: Int
    let startTimeUnixNano: String
    let endTimeUnixNano: String
    let attributes: [TelemetryOTLPAttribute]
    let events: [TelemetryOTLPSpanEvent]
    let links: [TelemetryOTLPSpanLink]
    let status: TelemetryOTLPSpanStatus
}

struct TelemetryOTLPScopeSpans: Codable, Equatable, Sendable {
    let scope: TelemetryOTLPScope
    let spans: [TelemetryOTLPSpan]
}

struct TelemetryOTLPResourceSpans: Codable, Equatable, Sendable {
    let resource: TelemetryOTLPResource
    let scopeSpans: [TelemetryOTLPScopeSpans]
}

struct TelemetryOTLPTracesPayload: Codable, Equatable, Sendable {
    let resourceSpans: [TelemetryOTLPResourceSpans]
}

struct TelemetryOTLPLogRecord: Codable, Equatable, Sendable {
    let timeUnixNano: String
    let observedTimeUnixNano: String?
    let severityNumber: Int?
    let severityText: String
    let body: TelemetryOTLPAnyValue
    let attributes: [TelemetryOTLPAttribute]
    let traceId: String?
    let spanId: String?
    let eventName: String?
    let flags: Int?
}

struct TelemetryOTLPScopeLogs: Codable, Equatable, Sendable {
    let scope: TelemetryOTLPScope
    let logRecords: [TelemetryOTLPLogRecord]
}

struct TelemetryOTLPResourceLogs: Codable, Equatable, Sendable {
    let resource: TelemetryOTLPResource
    let scopeLogs: [TelemetryOTLPScopeLogs]
}

struct TelemetryOTLPLogsPayload: Codable, Equatable, Sendable {
    let resourceLogs: [TelemetryOTLPResourceLogs]
}

struct TelemetryOTLPNumberDataPoint: Codable, Equatable, Sendable {
    let attributes: [TelemetryOTLPAttribute]
    let startTimeUnixNano: String?
    let timeUnixNano: String
    let asInt: String?
    let asDouble: Double?
}

struct TelemetryOTLPSum: Codable, Equatable, Sendable {
    let aggregationTemporality: Int
    let isMonotonic: Bool
    let dataPoints: [TelemetryOTLPNumberDataPoint]
}

struct TelemetryOTLPHistogramDataPoint: Codable, Equatable, Sendable {
    let attributes: [TelemetryOTLPAttribute]
    let startTimeUnixNano: String?
    let timeUnixNano: String
    let count: String
    let sum: Double?
    let min: Double?
    let max: Double?
    let bucketCounts: [String]
    let explicitBounds: [Double]
}

struct TelemetryOTLPHistogram: Codable, Equatable, Sendable {
    let aggregationTemporality: Int
    let dataPoints: [TelemetryOTLPHistogramDataPoint]
}

struct TelemetryOTLPMetric: Codable, Equatable, Sendable {
    let name: String
    let unit: String
    let sum: TelemetryOTLPSum?
    let histogram: TelemetryOTLPHistogram?
}

struct TelemetryOTLPScopeMetrics: Codable, Equatable, Sendable {
    let scope: TelemetryOTLPScope
    let metrics: [TelemetryOTLPMetric]
}

struct TelemetryOTLPResourceMetrics: Codable, Equatable, Sendable {
    let resource: TelemetryOTLPResource
    let scopeMetrics: [TelemetryOTLPScopeMetrics]
}

struct TelemetryOTLPMetricsPayload: Codable, Equatable, Sendable {
    let resourceMetrics: [TelemetryOTLPResourceMetrics]
}

enum TelemetrySeverity: String, Codable, Equatable, Sendable {
    case info = "INFO"
    case warn = "WARN"
    case error = "ERROR"

    var number: Int {
        switch self {
        case .info: return 9
        case .warn: return 13
        case .error: return 17
        }
    }

    static func forAttributes(_ attributes: TelemetryAttributes) -> TelemetrySeverity {
        if attributes.outcome == .error || attributes.errorType != nil {
            return .error
        }
        switch attributes.outcome {
        case .unavailable, .dropped, .cancelled:
            return .warn
        default:
            return .info
        }
    }

    static func from(severityText: String) -> TelemetrySeverity? {
        switch severityText.uppercased() {
        case "INFO": return .info
        case "WARN": return .warn
        case "ERROR": return .error
        default: return nil
        }
    }
}

enum TelemetryOTLP {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        try JSONEncoder().encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }

    static func unixNano(_ date: Date) -> String {
        String(max(0, Int64(date.timeIntervalSince1970 * 1_000_000_000)))
    }

    static func unixNano(_ nanoseconds: UInt64) -> String {
        String(nanoseconds)
    }

    static func date(fromUnixNano value: String) -> Date? {
        guard let nanoseconds = Int64(value), nanoseconds >= 0 else { return nil }
        return Date(timeIntervalSince1970: Double(nanoseconds) / 1_000_000_000)
    }

    static func otlpResource(_ attributes: TelemetryResourceAttributes, includeLocalOnly: Bool) -> TelemetryOTLPResource {
        TelemetryOTLPResource(attributes: attributes.otlpAttributes(includeLocalOnly: includeLocalOnly))
    }

    static func tracesPayload(
        spans: [TelemetryOTLPSpan],
        resource: TelemetryResourceAttributes,
        scopeName: String,
        scopeVersion: String?,
        includeLocalOnly: Bool
    ) -> TelemetryOTLPTracesPayload {
        TelemetryOTLPTracesPayload(resourceSpans: [
            TelemetryOTLPResourceSpans(
                resource: otlpResource(resource, includeLocalOnly: includeLocalOnly),
                scopeSpans: [
                    TelemetryOTLPScopeSpans(
                        scope: TelemetryOTLPScope(name: scopeName, version: scopeVersion),
                        spans: spans
                    )
                ]
            )
        ])
    }

    static func logsPayload(
        records: [TelemetryOTLPLogRecord],
        resource: TelemetryResourceAttributes,
        scopeName: String,
        scopeVersion: String?,
        includeLocalOnly: Bool
    ) -> TelemetryOTLPLogsPayload {
        TelemetryOTLPLogsPayload(resourceLogs: [
            TelemetryOTLPResourceLogs(
                resource: otlpResource(resource, includeLocalOnly: includeLocalOnly),
                scopeLogs: [
                    TelemetryOTLPScopeLogs(
                        scope: TelemetryOTLPScope(name: scopeName, version: scopeVersion),
                        logRecords: records
                    )
                ]
            )
        ])
    }

    static func metricsPayload(
        metrics: [TelemetryOTLPMetric],
        resource: TelemetryResourceAttributes,
        scopeName: String,
        scopeVersion: String?,
        includeLocalOnly: Bool
    ) -> TelemetryOTLPMetricsPayload {
        TelemetryOTLPMetricsPayload(resourceMetrics: [
            TelemetryOTLPResourceMetrics(
                resource: otlpResource(resource, includeLocalOnly: includeLocalOnly),
                scopeMetrics: [
                    TelemetryOTLPScopeMetrics(
                        scope: TelemetryOTLPScope(name: scopeName, version: scopeVersion),
                        metrics: metrics
                    )
                ]
            )
        ])
    }

    static func counterMetric(
        name: TelemetryMetricName,
        value: Int,
        attributes: TelemetryAttributes,
        timeUnixNano: String,
        startTimeUnixNano: String? = nil
    ) -> TelemetryOTLPMetric {
        let point = TelemetryOTLPNumberDataPoint(
            attributes: attributes.otlpAttributes(),
            startTimeUnixNano: startTimeUnixNano,
            timeUnixNano: timeUnixNano,
            asInt: String(max(0, value)),
            asDouble: nil
        )
        return TelemetryOTLPMetric(
            name: name.rawValue,
            unit: "1",
            sum: TelemetryOTLPSum(aggregationTemporality: 1, isMonotonic: true, dataPoints: [point]),
            histogram: nil
        )
    }

    private static let uxDurationBounds: [Double] = [
        25, 50, 75, 100, 125, 150, 175, 200, 225, 250, 275, 300, 325, 350, 375, 400,
        450, 500, 550, 600, 650, 700, 750, 800, 900, 1_000, 1_250, 1_500, 1_750, 2_000,
        2_500, 3_000, 4_000, 5_000, 7_500, 10_000, 15_000, 30_000, 60_000,
    ]

    static func durationMetric(
        name: TelemetryMetricName,
        durationMs: Double,
        attributes: TelemetryAttributes,
        timeUnixNano: String,
        startTimeUnixNano: String? = nil
    ) -> TelemetryOTLPMetric {
        let safeDuration = durationMs.isFinite ? max(0, durationMs) : 0
        if TelemetryNameAllowlist.isDurationMetric(name) {
            let bounds = name.rawValue.hasPrefix("brad.ios.ux.") ? uxDurationBounds : []
            let bucket = bounds.firstIndex(where: { safeDuration <= $0 }) ?? bounds.count
            var counts = Array(repeating: "0", count: bounds.count + 1)
            counts[bucket] = "1"
            let point = TelemetryOTLPHistogramDataPoint(
                attributes: attributes.otlpAttributes(),
                startTimeUnixNano: startTimeUnixNano,
                timeUnixNano: timeUnixNano,
                count: "1",
                sum: safeDuration,
                min: safeDuration,
                max: safeDuration,
                bucketCounts: counts,
                explicitBounds: bounds
            )
            return TelemetryOTLPMetric(
                name: name.rawValue,
                unit: "ms",
                sum: nil,
                histogram: TelemetryOTLPHistogram(aggregationTemporality: 1, dataPoints: [point])
            )
        }
        let point = TelemetryOTLPNumberDataPoint(
            attributes: attributes.otlpAttributes(),
            startTimeUnixNano: startTimeUnixNano,
            timeUnixNano: timeUnixNano,
            asInt: nil,
            asDouble: safeDuration
        )
        return TelemetryOTLPMetric(
            name: name.rawValue,
            unit: "1",
            sum: TelemetryOTLPSum(aggregationTemporality: 1, isMonotonic: false, dataPoints: [point]),
            histogram: nil
        )
    }

    static func logRecord(
        event: TelemetryEventName,
        attributes: TelemetryAttributes,
        traceContext: TelemetryTraceContext?,
        time: Date = Date()
    ) -> TelemetryOTLPLogRecord {
        let severity = TelemetrySeverity.forAttributes(attributes)
        let validated = attributes.validated() ?? TelemetryAttributes()
        return TelemetryOTLPLogRecord(
            timeUnixNano: unixNano(time),
            observedTimeUnixNano: nil,
            severityNumber: severity.number,
            severityText: severity.rawValue,
            body: TelemetryOTLPAnyValue(stringValue: event.rawValue),
            attributes: validated.otlpAttributes(),
            traceId: traceContext?.traceId,
            spanId: traceContext?.spanId,
            eventName: event.rawValue,
            flags: traceContext.flatMap { Int($0.traceFlags, radix: 16) }
        )
    }
}
