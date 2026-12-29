import Foundation
@testable import Brad_OS

final class RecordingTelemetrySink: TelemetrySink {
    struct SpanRecord {
        let name: TelemetrySpanName
        let kind: TelemetrySpanKind
        let attributes: TelemetryAttributes
        let events: [TelemetryEventName]
        let outcome: TelemetryOutcome?
        let errorType: TelemetryErrorCategory?
        let traceContext: TelemetryTraceContext?
    }

    struct EventRecord {
        let name: TelemetryEventName
        let attributes: TelemetryAttributes
        let traceContext: TelemetryTraceContext?
    }

    struct MetricRecord {
        let name: TelemetryMetricName
        let value: Double
        let attributes: TelemetryAttributes
    }

    private let lock = NSLock()
    private var spanRecords: [SpanRecord] = []
    private var eventRecords: [EventRecord] = []
    private var countRecords: [MetricRecord] = []
    private var durationRecords: [MetricRecord] = []
    private var flushes = 0
    var deterministicTraceContext: TelemetryTraceContext? = TelemetryTraceContext(
        traceId: String(repeating: "a", count: 32),
        spanId: String(repeating: "b", count: 16),
        traceFlags: "01",
        traceState: "brados=test,evil=drop"
    )

    var spans: [SpanRecord] { lock.withLock { spanRecords } }
    var events: [EventRecord] { lock.withLock { eventRecords } }
    var counts: [MetricRecord] { lock.withLock { countRecords } }
    var durations: [MetricRecord] { lock.withLock { durationRecords } }
    var flushCount: Int { lock.withLock { flushes } }

    func startSpan(_ descriptor: TelemetrySpanDescriptor) -> TelemetrySpanHandle {
        RecordingSpanHandle(sink: self, descriptor: descriptor, traceContext: deterministicTraceContext)
    }

    func recordEvent(
        _ name: TelemetryEventName,
        attributes: TelemetryAttributes,
        traceContext: TelemetryTraceContext?
    ) {
        lock.withLock {
            eventRecords.append(EventRecord(name: name, attributes: attributes, traceContext: traceContext))
        }
    }

    func count(_ name: TelemetryMetricName, value: Int, attributes: TelemetryAttributes) {
        lock.withLock {
            countRecords.append(MetricRecord(name: name, value: Double(value), attributes: attributes))
        }
    }

    func recordDuration(_ name: TelemetryMetricName, durationMs: Double, attributes: TelemetryAttributes) {
        lock.withLock {
            durationRecords.append(MetricRecord(name: name, value: durationMs, attributes: attributes))
        }
    }

    func flush() {
        lock.withLock { flushes += 1 }
    }

    func shutdown() {}

    fileprivate func appendSpan(_ record: SpanRecord) {
        lock.withLock { spanRecords.append(record) }
    }
}

private final class RecordingSpanHandle: TelemetrySpanHandle {
    private weak var sink: RecordingTelemetrySink?
    private let descriptor: TelemetrySpanDescriptor
    private let context: TelemetryTraceContext?
    private let lock = NSLock()
    private var attributes: TelemetryAttributes
    private var events: [TelemetryEventName] = []
    private var outcome: TelemetryOutcome?
    private var errorType: TelemetryErrorCategory?
    private var ended = false

    init(sink: RecordingTelemetrySink, descriptor: TelemetrySpanDescriptor, traceContext: TelemetryTraceContext?) {
        self.sink = sink
        self.descriptor = descriptor
        self.context = traceContext
        self.attributes = descriptor.attributes
    }

    var traceContext: TelemetryTraceContext? { context }

    func setAttributes(_ attributes: TelemetryAttributes) {
        lock.withLock { self.attributes.merge(attributes) }
    }

    func setOutcome(_ outcome: TelemetryOutcome, errorCategory: TelemetryErrorCategory?) {
        lock.withLock {
            self.outcome = outcome
            self.errorType = errorCategory
            attributes.merge(TelemetryAttributes(outcome: outcome, errorType: errorCategory))
        }
    }

    func addEvent(_ name: TelemetryEventName, attributes: TelemetryAttributes) {
        lock.withLock { events.append(name) }
    }

    func end() {
        let record: RecordingTelemetrySink.SpanRecord? = lock.withLock {
            guard !ended else { return nil }
            ended = true
            return RecordingTelemetrySink.SpanRecord(
                name: descriptor.name,
                kind: descriptor.kind,
                attributes: attributes,
                events: events,
                outcome: outcome,
                errorType: errorType,
                traceContext: context
            )
        }
        if let record { sink?.appendSpan(record) }
    }
}
