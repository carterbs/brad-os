#if !(DEBUG && BRAD_OS_FACTORY_OTLP)
import Foundation
import OpenTelemetryApi
import OpenTelemetrySdk

enum OTelMapping {
    static func spanKind(_ kind: TelemetrySpanKind) -> OpenTelemetryApi.SpanKind {
        switch kind {
        case .internal: return .internal
        case .server: return .server
        case .client: return .client
        case .producer: return .producer
        case .consumer: return .consumer
        }
    }

    static func otlpStatusCode(_ status: Status) -> Int {
        switch status {
        case .unset: return 0
        case .ok: return 1
        case .error: return 2
        }
    }

    static func status(forCode code: Int) -> Status {
        switch code {
        case 1: return .ok
        case 2: return .error(description: "")
        default: return .unset
        }
    }

    static func otelAttributes(_ attributes: TelemetryAttributes) -> [String: AttributeValue] {
        var result: [String: AttributeValue] = [:]
        for attribute in attributes.otlpAttributes() {
            if let stringValue = attribute.value.stringValue {
                result[attribute.key] = .string(stringValue)
            } else if let intString = attribute.value.intValue, let intValue = Int(intString) {
                result[attribute.key] = .int(intValue)
            } else if let doubleValue = attribute.value.doubleValue {
                result[attribute.key] = .double(doubleValue)
            }
        }
        return result
    }

    static func otlpAttributes(_ attributes: [String: AttributeValue]) -> [TelemetryOTLPAttribute]? {
        var result: [TelemetryOTLPAttribute] = []
        for (key, value) in attributes {
            let converted: TelemetryAttributeValue?
            switch value {
            case .string(let stringValue):
                converted = .string(stringValue)
            case .int(let intValue):
                converted = .int(intValue)
            default:
                converted = nil
            }
            guard let converted,
                  let validated = TelemetryAttributeOTLPValidation.validate(key: key, value: converted) else {
                return nil
            }
            result.append(validated)
        }
        return result.sorted { $0.key < $1.key }
    }

    static func traceStateString(_ traceState: TraceState) -> String? {
        let raw = traceState.entries.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
        return TelemetryTraceValidation.sanitizeTraceState(raw)
    }

    static func traceState(_ raw: String?) -> TraceState {
        guard let raw = TelemetryTraceValidation.sanitizeTraceState(raw) else { return TraceState() }
        var entries: [TraceState.Entry] = []
        for pair in raw.split(separator: ",") {
            guard let separator = pair.firstIndex(of: "=") else { continue }
            let key = String(pair[..<separator])
            let value = String(pair[pair.index(after: separator)...])
            if let entry = TraceState.Entry(key: key, value: value) {
                entries.append(entry)
            }
        }
        return TraceState(entries: entries) ?? TraceState()
    }

    static func spanContext(from context: TelemetryTraceContext) -> SpanContext? {
        let traceId = TraceId(fromHexString: context.traceId)
        let spanId = SpanId(fromHexString: context.spanId)
        guard traceId.isValid, spanId.isValid else { return nil }
        return SpanContext.createFromRemoteParent(
            traceId: traceId,
            spanId: spanId,
            traceFlags: TraceFlags(fromHexString: context.traceFlags),
            traceState: traceState(context.traceState)
        )
    }

    static func traceContext(from context: SpanContext) -> TelemetryTraceContext? {
        guard context.isValid else { return nil }
        return TelemetryTraceContext(
            traceId: context.traceId.hexString,
            spanId: context.spanId.hexString,
            traceFlags: context.traceFlags.hexString,
            traceState: traceStateString(context.traceState)
        )
    }
}

final class OTelSpanExporter: SpanExporter, @unchecked Sendable {
    private let exporter: TelemetryExporter
    private let configuration: TelemetryRuntimeConfiguration

    init(exporter: TelemetryExporter, configuration: TelemetryRuntimeConfiguration) {
        self.exporter = exporter
        self.configuration = configuration
    }

    func export(spans: [SpanData], explicitTimeout: TimeInterval?) -> SpanExporterResultCode {
        let mapped = spans.compactMap(Self.mapSpan)
        guard !mapped.isEmpty else { return .success }
        let resource = configuration.resourceAttributes(for: .ios)
        let payload = TelemetryOTLP.tracesPayload(
            spans: mapped,
            resource: resource,
            scopeName: TelemetryService.ios.rawValue,
            scopeVersion: configuration.serviceVersion,
            includeLocalOnly: configuration.isLocal
        )
        guard let data = try? TelemetryOTLP.encode(payload) else { return .failure }
        return exporter.enqueue(signal: .traces, payload: data, recordCount: mapped.count) ? .success : .failure
    }

    func flush(explicitTimeout: TimeInterval?) -> SpanExporterResultCode {
        exporter.flush()
        return .success
    }

    func shutdown(explicitTimeout: TimeInterval?) {}

    private static func mapSpan(_ span: SpanData) -> TelemetryOTLPSpan? {
        guard let name = TelemetrySpanName(rawValue: span.name),
              TelemetryNameAllowlist.isAllowedSpanName(name, for: .ios),
              let attributes = OTelMapping.otlpAttributes(span.attributes) else {
            return nil
        }
        return buildSpan(span, name: name, attributes: attributes, traceState: OTelMapping.traceStateString(span.traceState))
    }

    private static func buildSpan(
        _ span: SpanData,
        name: TelemetrySpanName,
        attributes: [TelemetryOTLPAttribute],
        traceState: String?
    ) -> TelemetryOTLPSpan? {
        let events = span.events.compactMap(Self.mapEvent)
        let links = span.links.compactMap(Self.mapLink)
        let startNanos = Int64(TelemetryOTLP.unixNano(span.startTime)) ?? 0
        let endNanos = max(startNanos, Int64(TelemetryOTLP.unixNano(span.endTime)) ?? 0)
        return TelemetryOTLPSpan(
            traceId: span.traceId.hexString,
            spanId: span.spanId.hexString,
            traceState: traceState,
            parentSpanId: span.parentSpanId?.hexString,
            flags: Int(span.traceFlags.byte),
            name: name.rawValue,
            kind: spanKindCode(span.kind),
            startTimeUnixNano: String(startNanos),
            endTimeUnixNano: String(endNanos),
            attributes: attributes,
            events: events,
            links: links,
            status: TelemetryOTLPSpanStatus(code: OTelMapping.otlpStatusCode(span.status))
        )
    }

    private static func mapEvent(_ event: SpanData.Event) -> TelemetryOTLPSpanEvent? {
        guard let name = TelemetryEventName(rawValue: event.name),
              TelemetryNameAllowlist.isAllowedEventName(name, for: .ios),
              let attributes = OTelMapping.otlpAttributes(event.attributes) else {
            return nil
        }
        return TelemetryOTLPSpanEvent(
            timeUnixNano: TelemetryOTLP.unixNano(event.timestamp),
            name: name.rawValue,
            attributes: attributes
        )
    }

    private static func mapLink(_ link: SpanData.Link) -> TelemetryOTLPSpanLink? {
        guard link.context.isValid,
              let attributes = OTelMapping.otlpAttributes(link.attributes) else {
            return nil
        }
        return TelemetryOTLPSpanLink(
            traceId: link.context.traceId.hexString,
            spanId: link.context.spanId.hexString,
            traceState: OTelMapping.traceStateString(link.context.traceState),
            attributes: attributes
        )
    }

    private static func spanKindCode(_ kind: OpenTelemetryApi.SpanKind) -> Int {
        switch kind {
        case .internal: return 1
        case .server: return 2
        case .client: return 3
        case .producer: return 4
        case .consumer: return 5
        }
    }
}

final class OTelLogExporter: LogRecordExporter, @unchecked Sendable {
    private let exporter: TelemetryExporter
    private let configuration: TelemetryRuntimeConfiguration

    init(exporter: TelemetryExporter, configuration: TelemetryRuntimeConfiguration) {
        self.exporter = exporter
        self.configuration = configuration
    }

    func export(logRecords: [ReadableLogRecord], explicitTimeout: TimeInterval?) -> ExportResult {
        let mapped = logRecords.compactMap(Self.mapRecord)
        guard !mapped.isEmpty else { return .success }
        let resource = configuration.resourceAttributes(for: .ios)
        let payload = TelemetryOTLP.logsPayload(
            records: mapped,
            resource: resource,
            scopeName: TelemetryService.ios.rawValue,
            scopeVersion: configuration.serviceVersion,
            includeLocalOnly: configuration.isLocal
        )
        guard let data = try? TelemetryOTLP.encode(payload) else { return .failure }
        return exporter.enqueue(signal: .logs, payload: data, recordCount: mapped.count) ? .success : .failure
    }

    func forceFlush(explicitTimeout: TimeInterval?) -> ExportResult {
        exporter.flush()
        return .success
    }

    func shutdown(explicitTimeout: TimeInterval?) {}

    private static func mapRecord(_ record: ReadableLogRecord) -> TelemetryOTLPLogRecord? {
        guard case .string(let bodyName)? = record.body,
              let eventName = TelemetryEventName(rawValue: record.eventName ?? bodyName),
              eventName.rawValue == bodyName,
              TelemetryNameAllowlist.isAllowedEventName(eventName, for: .ios),
              let attributes = OTelMapping.otlpAttributes(record.attributes) else {
            return nil
        }
        let severity = severity(for: record.severity)
        let spanContext = record.spanContext.flatMap { $0.isValid ? $0 : nil }
        return TelemetryOTLPLogRecord(
            timeUnixNano: TelemetryOTLP.unixNano(record.timestamp),
            observedTimeUnixNano: record.observedTimestamp.map(TelemetryOTLP.unixNano),
            severityNumber: record.severity?.rawValue,
            severityText: severity.rawValue,
            body: TelemetryOTLPAnyValue(stringValue: eventName.rawValue),
            attributes: attributes,
            traceId: spanContext?.traceId.hexString,
            spanId: spanContext?.spanId.hexString,
            eventName: eventName.rawValue,
            flags: spanContext.map { Int($0.traceFlags.byte) }
        )
    }

    private static func severity(for severity: Severity?) -> TelemetrySeverity {
        switch severity {
        case .error?, .error2?, .error3?, .error4?, .fatal?, .fatal2?, .fatal3?, .fatal4?:
            return .error
        case .warn?, .warn2?, .warn3?, .warn4?:
            return .warn
        default:
            return .info
        }
    }
}
#endif
