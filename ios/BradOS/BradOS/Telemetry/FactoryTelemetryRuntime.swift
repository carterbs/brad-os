#if DEBUG && BRAD_OS_FACTORY_OTLP
import Foundation

final class FactoryTelemetryRuntime: TelemetrySink {
    private let configuration: TelemetryRuntimeConfiguration
    private let exporter: TelemetryExporter
    private let resource: TelemetryResourceAttributes

    init(configuration: TelemetryRuntimeConfiguration, exporter: TelemetryExporter) {
        self.configuration = configuration
        self.exporter = exporter
        self.resource = configuration.resourceAttributes(
            for: .ios,
            sdkName: "brad-os-swift-otlp",
            sdkVersion: "1.0.0"
        )
    }

    func startSpan(_ descriptor: TelemetrySpanDescriptor) -> TelemetrySpanHandle {
        guard TelemetryNameAllowlist.isAllowedSpanName(descriptor.name, for: .ios),
              let attributes = descriptor.attributes.validated() else {
            return NoopTelemetrySpanHandle()
        }
        let parent = descriptor.traceparent.flatMap {
            TelemetryTraceContext.parse(traceparent: $0, tracestate: descriptor.tracestate)
        }
        let context = parent?.child()
            ?? TelemetryTraceContext.generate(traceState: descriptor.tracestate)
            ?? TelemetryTraceContext(
                validatedTraceId: String(repeating: "1", count: 32),
                spanId: String(repeating: "2", count: 16)
            )
        let links = descriptor.links.compactMap { link -> TelemetryOTLPSpanLink? in
            guard TelemetryTraceValidation.isValidTraceId(link.traceId),
                  TelemetryTraceValidation.isValidSpanId(link.spanId) else { return nil }
            return TelemetryOTLPSpanLink(
                traceId: link.traceId,
                spanId: link.spanId,
                traceState: TelemetryTraceValidation.sanitizeTraceState(link.traceState),
                attributes: link.attributes.otlpAttributes()
            )
        }
        return FactorySpanHandle(
            runtime: self,
            descriptor: descriptor,
            attributes: attributes,
            context: context,
            parentSpanId: parent?.spanId,
            links: links,
            startTimeUnixNano: TelemetryOTLP.unixNano(Date())
        )
    }

    func recordEvent(
        _ name: TelemetryEventName,
        attributes: TelemetryAttributes,
        traceContext: TelemetryTraceContext?
    ) {
        guard TelemetryNameAllowlist.isAllowedEventName(name, for: .ios),
              let validated = attributes.validated() else {
            exporter.recordQueueDrop(signal: .logs, reason: .invalidPayload)
            return
        }
        let record = TelemetryOTLP.logRecord(
            event: name,
            attributes: validated,
            traceContext: traceContext,
            time: Date()
        )
        enqueueLogs([record])
    }

    func count(_ name: TelemetryMetricName, value: Int, attributes: TelemetryAttributes) {
        exporter.count(name, value: value, attributes: attributes)
    }

    func recordDuration(_ name: TelemetryMetricName, durationMs: Double, attributes: TelemetryAttributes) {
        exporter.recordDuration(name, durationMs: durationMs, attributes: attributes)
    }

    func flush() {
        exporter.flush()
    }

    func shutdown() {
        exporter.shutdown()
    }

    fileprivate func enqueueSpan(_ span: TelemetryOTLPSpan) {
        let payload = TelemetryOTLP.tracesPayload(
            spans: [span],
            resource: resource,
            scopeName: TelemetryService.ios.rawValue,
            scopeVersion: configuration.serviceVersion,
            includeLocalOnly: configuration.isLocal
        )
        guard let data = try? TelemetryOTLP.encode(payload) else { return }
        exporter.enqueue(signal: .traces, payload: data, recordCount: 1)
    }

    private func enqueueLogs(_ records: [TelemetryOTLPLogRecord]) {
        let payload = TelemetryOTLP.logsPayload(
            records: records,
            resource: resource,
            scopeName: TelemetryService.ios.rawValue,
            scopeVersion: configuration.serviceVersion,
            includeLocalOnly: configuration.isLocal
        )
        guard let data = try? TelemetryOTLP.encode(payload) else { return }
        exporter.enqueue(signal: .logs, payload: data, recordCount: records.count)
    }
}

private final class FactorySpanHandle: TelemetrySpanHandle {
    private weak var runtime: FactoryTelemetryRuntime?
    private let descriptor: TelemetrySpanDescriptor
    private let context: TelemetryTraceContext
    private let parentSpanId: String?
    private let links: [TelemetryOTLPSpanLink]
    private let startTimeUnixNano: String
    private let lock = NSLock()
    private var attributes: TelemetryAttributes
    private var events: [TelemetryOTLPSpanEvent] = []
    private var statusCode = 0
    private var ended = false

    init(
        runtime: FactoryTelemetryRuntime,
        descriptor: TelemetrySpanDescriptor,
        attributes: TelemetryAttributes,
        context: TelemetryTraceContext,
        parentSpanId: String?,
        links: [TelemetryOTLPSpanLink],
        startTimeUnixNano: String
    ) {
        self.runtime = runtime
        self.descriptor = descriptor
        self.attributes = attributes
        self.context = context
        self.parentSpanId = parentSpanId
        self.links = links
        self.startTimeUnixNano = startTimeUnixNano
    }

    var traceContext: TelemetryTraceContext? { context }

    func setAttributes(_ attributes: TelemetryAttributes) {
        lock.withLock {
            guard !ended, let validated = attributes.validated() else { return }
            self.attributes.merge(validated)
        }
    }

    func setOutcome(_ outcome: TelemetryOutcome, errorCategory: TelemetryErrorCategory?) {
        lock.withLock {
            guard !ended else { return }
            attributes.merge(TelemetryAttributes(outcome: outcome, errorType: errorCategory))
            switch outcome {
            case .success: statusCode = 1
            case .error: statusCode = 2
            default: statusCode = 0
            }
        }
    }

    func addEvent(_ name: TelemetryEventName, attributes: TelemetryAttributes) {
        guard TelemetryNameAllowlist.isAllowedEventName(name, for: .ios),
              let validated = attributes.validated() else { return }
        let event = TelemetryOTLPSpanEvent(
            timeUnixNano: TelemetryOTLP.unixNano(Date()),
            name: name.rawValue,
            attributes: validated.otlpAttributes()
        )
        lock.withLock {
            guard !ended, events.count < 8 else { return }
            events.append(event)
        }
    }

    func end() {
        guard let runtime else { return }
        let span: TelemetryOTLPSpan? = lock.withLock {
            guard !ended else { return nil }
            ended = true
            return TelemetryOTLPSpan(
                traceId: context.traceId,
                spanId: context.spanId,
                traceState: context.traceState,
                parentSpanId: parentSpanId,
                flags: Int(context.traceFlags, radix: 16),
                name: descriptor.name.rawValue,
                kind: descriptor.kind.otlpCode,
                startTimeUnixNano: startTimeUnixNano,
                endTimeUnixNano: TelemetryOTLP.unixNano(Date()),
                attributes: attributes.otlpAttributes(),
                events: events,
                links: links,
                status: TelemetryOTLPSpanStatus(code: statusCode)
            )
        }
        if let span { runtime.enqueueSpan(span) }
    }
}
#endif
