import Foundation

struct WatchTelemetrySpanEvent: Codable, Equatable, Sendable {
    let timeUnixNano: String
    let name: TelemetryEventName
    let attributes: TelemetryAttributes
}

struct WatchTelemetrySpanLink: Codable, Equatable, Sendable {
    let traceId: String
    let spanId: String
    let traceState: String?
    let attributes: TelemetryAttributes

    init(traceContext: TelemetryTraceContext, attributes: TelemetryAttributes = TelemetryAttributes()) {
        self.traceId = traceContext.traceId
        self.spanId = traceContext.spanId
        self.traceState = traceContext.traceState
        self.attributes = attributes.validated() ?? TelemetryAttributes()
    }

    init(traceId: String, spanId: String, traceState: String?, attributes: TelemetryAttributes = TelemetryAttributes()) {
        self.traceId = traceId
        self.spanId = spanId
        self.traceState = TelemetryTraceValidation.sanitizeTraceState(traceState)
        self.attributes = attributes.validated() ?? TelemetryAttributes()
    }
}

struct WatchTelemetrySpanRecord: Codable, Equatable, Sendable {
    let name: TelemetrySpanName
    let kind: TelemetrySpanKind
    let traceId: String
    let spanId: String
    let parentSpanId: String?
    let traceState: String?
    let flags: Int?
    let startTimeUnixNano: String
    let endTimeUnixNano: String
    let attributes: TelemetryAttributes
    let events: [WatchTelemetrySpanEvent]
    let links: [WatchTelemetrySpanLink]
    let statusCode: Int
}

struct WatchTelemetryLogRecord: Codable, Equatable, Sendable {
    let timeUnixNano: String
    let severityText: String
    let eventName: TelemetryEventName
    let attributes: TelemetryAttributes
    let traceId: String?
    let spanId: String?
    let flags: Int?
}

enum WatchTelemetryMetricKind: String, Codable, Equatable, Sendable {
    case count
    case duration
}

struct WatchTelemetryMetricRecord: Codable, Equatable, Sendable {
    let timeUnixNano: String
    let name: TelemetryMetricName
    let kind: WatchTelemetryMetricKind
    let value: Double
    let attributes: TelemetryAttributes
}

struct WatchTelemetryBatch: Codable, Equatable, Sendable {
    static let currentVersion = 1
    static let maxEncodedBytes = 32 * 1024
    static let maxRecords = 100
    static let maxPerSignal = 50
    static let maxBatchAgeNanos: Int64 = 5 * 60 * 1_000_000_000
    static let maxFutureSkewNanos: Int64 = 5 * 60 * 1_000_000_000

    let version: Int
    let service: TelemetryService
    let sentAtUnixNano: String
    let expiresAtUnixNano: String
    let simulatorUDID: String?
    let simulatorName: String?
    let spans: [WatchTelemetrySpanRecord]
    let logs: [WatchTelemetryLogRecord]
    let metrics: [WatchTelemetryMetricRecord]

    var recordCount: Int { spans.count + logs.count + metrics.count }

    func validated(nowUnixNano: Int64) -> Bool {
        guard version == Self.currentVersion,
              service == .watch,
              let sentAt = Int64(sentAtUnixNano),
              let expiresAt = Int64(expiresAtUnixNano),
              sentAt >= 0, expiresAt > sentAt,
              expiresAt >= nowUnixNano,
              sentAt <= nowUnixNano + Self.maxFutureSkewNanos,
              recordCount <= Self.maxRecords,
              spans.count <= Self.maxPerSignal,
              logs.count <= Self.maxPerSignal,
              metrics.count <= Self.maxPerSignal else {
            return false
        }
        if let simulatorUDID, !TelemetryValidation.isValidResourceIdentifier(simulatorUDID) { return false }
        if let simulatorName, !TelemetryValidation.isValidSimulatorName(simulatorName) { return false }
        return spans.allSatisfy(Self.isValidSpan)
            && logs.allSatisfy(Self.isValidLog)
            && metrics.allSatisfy(Self.isValidMetric)
    }

    static func decode(from data: Data, nowUnixNano: Int64) -> WatchTelemetryBatch? {
        guard !data.isEmpty, data.count <= maxEncodedBytes else { return nil }
        guard let batch = try? TelemetryOTLP.decode(WatchTelemetryBatch.self, from: data),
              batch.validated(nowUnixNano: nowUnixNano) else {
            return nil
        }
        return batch
    }

    func otlpPayloads(resource: TelemetryResourceAttributes, scopeVersion: String?) -> WatchOTLPPayloads {
        let spansPayload = spans.isEmpty ? nil : TelemetryOTLP.tracesPayload(
            spans: spans.map(Self.otlpSpan),
            resource: resource,
            scopeName: resource.service.rawValue,
            scopeVersion: scopeVersion,
            includeLocalOnly: resource.deploymentEnvironment == .qa
        )
        let logsPayload = logs.isEmpty ? nil : TelemetryOTLP.logsPayload(
            records: logs.map(Self.otlpLog),
            resource: resource,
            scopeName: resource.service.rawValue,
            scopeVersion: scopeVersion,
            includeLocalOnly: resource.deploymentEnvironment == .qa
        )
        let metricsPayload = metrics.isEmpty ? nil : TelemetryOTLP.metricsPayload(
            metrics: Self.otlpMetrics(metrics),
            resource: resource,
            scopeName: resource.service.rawValue,
            scopeVersion: scopeVersion,
            includeLocalOnly: resource.deploymentEnvironment == .qa
        )
        return WatchOTLPPayloads(traces: spansPayload, logs: logsPayload, metrics: metricsPayload)
    }

    private static func isValidSpan(_ span: WatchTelemetrySpanRecord) -> Bool {
        guard TelemetryNameAllowlist.isAllowedSpanName(span.name, for: .watch),
              TelemetryTraceValidation.isValidTraceId(span.traceId),
              TelemetryTraceValidation.isValidSpanId(span.spanId),
              span.parentSpanId.map(TelemetryTraceValidation.isValidSpanId) ?? true,
              let start = Int64(span.startTimeUnixNano),
              let end = Int64(span.endTimeUnixNano),
              start >= 0, end >= start,
              span.attributes.validated() != nil,
              (0...2).contains(span.statusCode),
              span.events.count <= 8,
              span.links.count <= 8 else {
            return false
        }
        if let flags = span.flags, !(0...65_535).contains(flags) { return false }
        let eventsValid = span.events.allSatisfy { event in
            TelemetryNameAllowlist.isAllowedEventName(event.name, for: .watch)
                && (Int64(event.timeUnixNano) ?? -1) >= 0
                && event.attributes.validated() != nil
        }
        let linksValid = span.links.allSatisfy { link in
            TelemetryTraceValidation.isValidTraceId(link.traceId)
                && TelemetryTraceValidation.isValidSpanId(link.spanId)
                && link.attributes.validated() != nil
        }
        return eventsValid && linksValid
    }

    private static func isValidLog(_ record: WatchTelemetryLogRecord) -> Bool {
        guard TelemetryNameAllowlist.isAllowedEventName(record.eventName, for: .watch),
              TelemetrySeverity.from(severityText: record.severityText) != nil,
              let time = Int64(record.timeUnixNano), time >= 0,
              record.attributes.validated() != nil else {
            return false
        }
        if let traceId = record.traceId, !TelemetryTraceValidation.isValidTraceId(traceId) { return false }
        if let spanId = record.spanId, !TelemetryTraceValidation.isValidSpanId(spanId) { return false }
        if let flags = record.flags, !(0...65_535).contains(flags) { return false }
        return true
    }

    private static func isValidMetric(_ record: WatchTelemetryMetricRecord) -> Bool {
        guard TelemetryNameAllowlist.isAllowedMetricName(record.name, for: .watch),
              let time = Int64(record.timeUnixNano), time >= 0,
              record.value.isFinite, record.value >= 0,
              record.attributes.validated() != nil else {
            return false
        }
        if record.kind == .count, record.value.rounded() != record.value { return false }
        return true
    }

    private static func otlpSpan(_ span: WatchTelemetrySpanRecord) -> TelemetryOTLPSpan {
        TelemetryOTLPSpan(
            traceId: span.traceId,
            spanId: span.spanId,
            traceState: TelemetryTraceValidation.sanitizeTraceState(span.traceState),
            parentSpanId: span.parentSpanId,
            flags: span.flags,
            name: span.name.rawValue,
            kind: span.kind.otlpCode,
            startTimeUnixNano: span.startTimeUnixNano,
            endTimeUnixNano: span.endTimeUnixNano,
            attributes: span.attributes.otlpAttributes(),
            events: span.events.map { event in
                TelemetryOTLPSpanEvent(
                    timeUnixNano: event.timeUnixNano,
                    name: event.name.rawValue,
                    attributes: event.attributes.otlpAttributes()
                )
            },
            links: span.links.map { link in
                TelemetryOTLPSpanLink(
                    traceId: link.traceId,
                    spanId: link.spanId,
                    traceState: TelemetryTraceValidation.sanitizeTraceState(link.traceState),
                    attributes: link.attributes.otlpAttributes()
                )
            },
            status: TelemetryOTLPSpanStatus(code: span.statusCode)
        )
    }

    private static func otlpLog(_ record: WatchTelemetryLogRecord) -> TelemetryOTLPLogRecord {
        let severity = TelemetrySeverity.from(severityText: record.severityText) ?? .info
        return TelemetryOTLPLogRecord(
            timeUnixNano: record.timeUnixNano,
            observedTimeUnixNano: nil,
            severityNumber: severity.number,
            severityText: severity.rawValue,
            body: TelemetryOTLPAnyValue(stringValue: record.eventName.rawValue),
            attributes: record.attributes.otlpAttributes(),
            traceId: record.traceId,
            spanId: record.spanId,
            eventName: record.eventName.rawValue,
            flags: record.flags
        )
    }

    private static func otlpMetrics(_ records: [WatchTelemetryMetricRecord]) -> [TelemetryOTLPMetric] {
        var grouped: [String: (name: TelemetryMetricName, kind: WatchTelemetryMetricKind, points: [TelemetryOTLPNumberDataPoint])] = [:]
        for record in records {
            let key = "\(record.name.rawValue)|\(record.kind.rawValue)"
            var entry = grouped[key] ?? (name: record.name, kind: record.kind, points: [])
            let point = TelemetryOTLPNumberDataPoint(
                attributes: record.attributes.otlpAttributes(),
                startTimeUnixNano: nil,
                timeUnixNano: record.timeUnixNano,
                asInt: record.kind == .count ? String(Int64(record.value.rounded())) : nil,
                asDouble: record.kind == .duration ? record.value : nil
            )
            entry.points.append(point)
            grouped[key] = entry
        }
        return grouped.values
            .sorted { $0.name.rawValue < $1.name.rawValue }
            .map { entry in
                TelemetryOTLPMetric(
                    name: entry.name.rawValue,
                    unit: "1",
                    sum: TelemetryOTLPSum(
                        aggregationTemporality: 1,
                        isMonotonic: entry.kind == .count,
                        dataPoints: entry.points
                    ),
                    histogram: nil
                )
            }
    }
}

struct WatchOTLPPayloads: Equatable, Sendable {
    let traces: TelemetryOTLPTracesPayload?
    let logs: TelemetryOTLPLogsPayload?
    let metrics: TelemetryOTLPMetricsPayload?
}
