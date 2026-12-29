import Foundation

struct TelemetryTraceContext: Codable, Equatable, Sendable {
    let traceId: String
    let spanId: String
    let traceFlags: String
    let traceState: String?

    var traceparent: String {
        "00-\(traceId)-\(spanId)-\(traceFlags)"
    }

    init?(
        traceId: String,
        spanId: String,
        traceFlags: String = "01",
        traceState: String? = nil
    ) {
        guard TelemetryTraceValidation.isValidTraceId(traceId),
              TelemetryTraceValidation.isValidSpanId(spanId),
              TelemetryTraceValidation.isValidTraceFlags(traceFlags) else {
            return nil
        }
        self.traceId = traceId
        self.spanId = spanId
        self.traceFlags = traceFlags
        self.traceState = TelemetryTraceValidation.sanitizeTraceState(traceState)
    }

    init(
        validatedTraceId traceId: String,
        spanId: String,
        traceFlags: String = "01",
        traceState: String? = nil
    ) {
        self.traceId = traceId
        self.spanId = spanId
        self.traceFlags = traceFlags
        self.traceState = TelemetryTraceValidation.sanitizeTraceState(traceState)
    }

    func child(traceState: String? = nil) -> TelemetryTraceContext {
        TelemetryTraceContext(
            validatedTraceId: traceId,
            spanId: Self.randomHex(byteCount: 8),
            traceFlags: traceFlags,
            traceState: traceState ?? self.traceState
        )
    }

    static func randomHex(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        repeat {
            for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        } while bytes.allSatisfy { $0 == 0 }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func parse(traceparent: String, tracestate: String? = nil) -> TelemetryTraceContext? {
        let parts = traceparent.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "00" else { return nil }
        return TelemetryTraceContext(
            traceId: String(parts[1]),
            spanId: String(parts[2]),
            traceFlags: String(parts[3]),
            traceState: tracestate
        )
    }

    static func generate(traceState: String? = nil) -> TelemetryTraceContext? {
        var traceBytes = [UInt8](repeating: 0, count: 16)
        var spanBytes = [UInt8](repeating: 0, count: 8)
        repeat {
            for index in traceBytes.indices { traceBytes[index] = UInt8.random(in: 0...255) }
        } while traceBytes.allSatisfy { $0 == 0 }
        repeat {
            for index in spanBytes.indices { spanBytes[index] = UInt8.random(in: 0...255) }
        } while spanBytes.allSatisfy { $0 == 0 }
        let traceId = traceBytes.map { String(format: "%02x", $0) }.joined()
        let spanId = spanBytes.map { String(format: "%02x", $0) }.joined()
        return TelemetryTraceContext(traceId: traceId, spanId: spanId, traceFlags: "01", traceState: traceState)
    }
}

struct TelemetrySpanLink: Codable, Equatable, Sendable {
    let traceId: String
    let spanId: String
    let traceState: String?
    let attributes: TelemetryAttributes

    init?(
        traceContext: TelemetryTraceContext,
        attributes: TelemetryAttributes = TelemetryAttributes()
    ) {
        guard let validated = attributes.validated() else { return nil }
        self.traceId = traceContext.traceId
        self.spanId = traceContext.spanId
        self.traceState = traceContext.traceState
        self.attributes = validated
    }

    init(traceId: String, spanId: String, traceState: String?, attributes: TelemetryAttributes = TelemetryAttributes()) {
        self.traceId = traceId
        self.spanId = spanId
        self.traceState = traceState
        self.attributes = attributes
    }
}

struct TelemetrySpanDescriptor: Equatable, Sendable {
    let name: TelemetrySpanName
    let kind: TelemetrySpanKind
    let attributes: TelemetryAttributes
    let traceparent: String?
    let tracestate: String?
    let links: [TelemetrySpanLink]

    init(
        name: TelemetrySpanName,
        kind: TelemetrySpanKind = .internal,
        attributes: TelemetryAttributes = TelemetryAttributes(),
        parent: TelemetryTraceContext? = nil,
        traceparent: String? = nil,
        tracestate: String? = nil,
        links: [TelemetrySpanLink] = []
    ) {
        self.name = name
        self.kind = kind
        self.attributes = attributes
        self.traceparent = parent?.traceparent ?? traceparent
        self.tracestate = parent?.traceState ?? tracestate
        self.links = links
    }
}

protocol TelemetrySpanHandle: AnyObject {
    var traceContext: TelemetryTraceContext? { get }
    func setAttributes(_ attributes: TelemetryAttributes)
    func setOutcome(_ outcome: TelemetryOutcome, errorCategory: TelemetryErrorCategory?)
    func addEvent(_ name: TelemetryEventName, attributes: TelemetryAttributes)
    func end()
}

extension TelemetrySpanHandle {
    func setOutcome(_ outcome: TelemetryOutcome, errorCategory: TelemetryErrorCategory? = nil) {
        setOutcome(outcome, errorCategory: errorCategory)
    }

    func addEvent(_ name: TelemetryEventName) {
        addEvent(name, attributes: TelemetryAttributes())
    }
}

protocol TelemetrySink: AnyObject {
    func startSpan(_ descriptor: TelemetrySpanDescriptor) -> TelemetrySpanHandle
    func recordEvent(
        _ name: TelemetryEventName,
        attributes: TelemetryAttributes,
        traceContext: TelemetryTraceContext?
    )
    func count(_ name: TelemetryMetricName, value: Int, attributes: TelemetryAttributes)
    func recordDuration(_ name: TelemetryMetricName, durationMs: Double, attributes: TelemetryAttributes)
    func flush()
    func shutdown()
}

extension TelemetrySink {
    func flush() {}
    func shutdown() {}
}

final class NoopTelemetrySpanHandle: TelemetrySpanHandle {
    let traceContext: TelemetryTraceContext? = nil

    func setAttributes(_ attributes: TelemetryAttributes) {}
    func setOutcome(_ outcome: TelemetryOutcome, errorCategory: TelemetryErrorCategory?) {}
    func addEvent(_ name: TelemetryEventName, attributes: TelemetryAttributes) {}
    func end() {}
}

final class NoopTelemetrySink: TelemetrySink {
    func startSpan(_ descriptor: TelemetrySpanDescriptor) -> TelemetrySpanHandle {
        NoopTelemetrySpanHandle()
    }

    func recordEvent(
        _ name: TelemetryEventName,
        attributes: TelemetryAttributes,
        traceContext: TelemetryTraceContext?
    ) {}

    func count(_ name: TelemetryMetricName, value: Int, attributes: TelemetryAttributes) {}
    func recordDuration(_ name: TelemetryMetricName, durationMs: Double, attributes: TelemetryAttributes) {}
}

enum Telemetry {
    private static let lock = NSLock()
    private static var installedSink: TelemetrySink = NoopTelemetrySink()

    static var sink: TelemetrySink {
        lock.withLock { installedSink }
    }

    static func install(_ sink: TelemetrySink) {
        lock.withLock { installedSink = sink }
    }

    static func reset() {
        install(NoopTelemetrySink())
    }

    static func startSpan(_ descriptor: TelemetrySpanDescriptor) -> TelemetrySpanHandle {
        sink.startSpan(descriptor)
    }

    static func recordEvent(
        _ name: TelemetryEventName,
        attributes: TelemetryAttributes = TelemetryAttributes(),
        traceContext: TelemetryTraceContext? = nil
    ) {
        sink.recordEvent(name, attributes: attributes, traceContext: traceContext)
    }

    static func count(_ name: TelemetryMetricName, value: Int = 1, attributes: TelemetryAttributes = TelemetryAttributes()) {
        sink.count(name, value: value, attributes: attributes)
    }

    static func recordDuration(
        _ name: TelemetryMetricName,
        durationMs: Double,
        attributes: TelemetryAttributes = TelemetryAttributes()
    ) {
        sink.recordDuration(name, durationMs: durationMs, attributes: attributes)
    }

    static func flush() {
        sink.flush()
    }

    static func shutdown() {
        sink.shutdown()
    }
}
