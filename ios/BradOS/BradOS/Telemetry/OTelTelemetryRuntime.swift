#if !(DEBUG && BRAD_OS_FACTORY_OTLP)
import Foundation
import OpenTelemetryApi
import OpenTelemetrySdk

final class OTelTelemetryRuntime: TelemetrySink {
    private let exporter: TelemetryExporter
    private let spanProcessor: BatchSpanProcessor
    private let logProcessor: BatchLogRecordProcessor
    private let tracer: OpenTelemetryApi.Tracer
    private let logger: OpenTelemetryApi.Logger

    init(
        configuration: TelemetryRuntimeConfiguration,
        exporter: TelemetryExporter
    ) {
        self.exporter = exporter
        let resource = Self.otelResource(configuration: configuration)

        let spanExporter = OTelSpanExporter(exporter: exporter, configuration: configuration)
        let spanProcessor = BatchSpanProcessor(
            spanExporter: spanExporter,
            scheduleDelay: 1.0,
            exportTimeout: 5,
            maxQueueSize: 256,
            maxExportBatchSize: 50
        )
        self.spanProcessor = spanProcessor
        let tracerProvider = TracerProviderSdk(resource: resource, spanProcessors: [spanProcessor])
        self.tracer = tracerProvider.get(
            instrumentationName: TelemetryService.ios.rawValue,
            instrumentationVersion: configuration.serviceVersion
        )

        let logExporter = OTelLogExporter(exporter: exporter, configuration: configuration)
        let logProcessor = BatchLogRecordProcessor(
            logRecordExporter: logExporter,
            scheduleDelay: 1.0,
            exportTimeout: 5,
            maxQueueSize: 256,
            maxExportBatchSize: 50
        )
        self.logProcessor = logProcessor
        let loggerProvider = LoggerProviderSdk(resource: resource, logRecordProcessors: [logProcessor])
        self.logger = loggerProvider
            .loggerBuilder(instrumentationScopeName: TelemetryService.ios.rawValue)
            .setInstrumentationVersion(configuration.serviceVersion)
            .build()
    }

    func startSpan(_ descriptor: TelemetrySpanDescriptor) -> TelemetrySpanHandle {
        guard TelemetryNameAllowlist.isAllowedSpanName(descriptor.name, for: .ios),
              let attributes = descriptor.attributes.validated() else {
            return NoopTelemetrySpanHandle()
        }
        let builder = tracer.spanBuilder(spanName: descriptor.name.rawValue)
        builder.setSpanKind(spanKind: OTelMapping.spanKind(descriptor.kind))
        if let parent = parentSpanContext(for: descriptor) {
            builder.setParent(parent)
        } else {
            builder.setNoParent()
        }
        for link in descriptor.links {
            addLink(link, to: builder)
        }
        for (key, value) in OTelMapping.otelAttributes(attributes) {
            builder.setAttribute(key: key, value: value)
        }
        return OTelSpanHandle(span: builder.startSpan())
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
        let builder = logger.logRecordBuilder()
            .setEventName(name.rawValue)
            .setBody(.string(name.rawValue))
            .setSeverity(otelSeverity(for: validated))
            .setAttributes(OTelMapping.otelAttributes(validated))
        if let traceContext, let spanContext = OTelMapping.spanContext(from: traceContext) {
            builder.setSpanContext(spanContext)
        }
        builder.emit()
    }

    func count(_ name: TelemetryMetricName, value: Int, attributes: TelemetryAttributes) {
        exporter.count(name, value: value, attributes: attributes)
    }

    func recordDuration(_ name: TelemetryMetricName, durationMs: Double, attributes: TelemetryAttributes) {
        exporter.recordDuration(name, durationMs: durationMs, attributes: attributes)
    }

    func flush() {
        spanProcessor.forceFlush(timeout: 2)
        _ = logProcessor.forceFlush(explicitTimeout: 2)
        exporter.flush()
    }

    func shutdown() {
        spanProcessor.shutdown()
        _ = logProcessor.shutdown(explicitTimeout: 2)
        exporter.shutdown()
    }

    private func parentSpanContext(for descriptor: TelemetrySpanDescriptor) -> SpanContext? {
        guard let traceparent = descriptor.traceparent,
              let parent = TelemetryTraceContext.parse(traceparent: traceparent, tracestate: descriptor.tracestate) else {
            return nil
        }
        return OTelMapping.spanContext(from: parent)
    }

    private func addLink(_ link: TelemetrySpanLink, to builder: SpanBuilder) {
        let context = TelemetryTraceContext(
            validatedTraceId: link.traceId,
            spanId: link.spanId,
            traceFlags: "01",
            traceState: link.traceState
        )
        guard let spanContext = OTelMapping.spanContext(from: context) else { return }
        builder.addLink(
            spanContext: spanContext,
            attributes: OTelMapping.otelAttributes(link.attributes)
        )
    }

    private func otelSeverity(for attributes: TelemetryAttributes) -> Severity {
        switch TelemetrySeverity.forAttributes(attributes) {
        case .info: return .info
        case .warn: return .warn
        case .error: return .error
        }
    }

    private static func otelResource(configuration: TelemetryRuntimeConfiguration) -> Resource {
        var attributes: [String: AttributeValue] = [:]
        for attribute in configuration.resourceAttributes(for: .ios).otlpAttributes(includeLocalOnly: configuration.isLocal) {
            if let stringValue = attribute.value.stringValue {
                attributes[attribute.key] = .string(stringValue)
            } else if let intString = attribute.value.intValue, let intValue = Int(intString) {
                attributes[attribute.key] = .int(intValue)
            }
        }
        attributes["telemetry.sdk.name"] = .string("opentelemetry")
        attributes["telemetry.sdk.language"] = .string("swift")
        attributes["telemetry.sdk.version"] = .string(Resource.OTEL_SWIFT_SDK_VERSION)
        return Resource(attributes: attributes)
    }
}

private final class OTelSpanHandle: TelemetrySpanHandle {
    private let span: OpenTelemetryApi.Span
    private let context: TelemetryTraceContext?

    init(span: OpenTelemetryApi.Span) {
        self.span = span
        self.context = OTelMapping.traceContext(from: span.context)
    }

    var traceContext: TelemetryTraceContext? { context }

    func setAttributes(_ attributes: TelemetryAttributes) {
        guard let validated = attributes.validated() else { return }
        span.setAttributes(OTelMapping.otelAttributes(validated))
    }

    func setOutcome(_ outcome: TelemetryOutcome, errorCategory: TelemetryErrorCategory?) {
        let attributes = TelemetryAttributes(outcome: outcome, errorType: errorCategory)
        span.setAttributes(OTelMapping.otelAttributes(attributes))
        switch outcome {
        case .success:
            span.status = .ok
        case .error:
            span.status = .error(description: "")
        default:
            span.status = .unset
        }
    }

    func addEvent(_ name: TelemetryEventName, attributes: TelemetryAttributes) {
        guard TelemetryNameAllowlist.isAllowedEventName(name, for: .ios),
              let validated = attributes.validated() else { return }
        span.addEvent(name: name.rawValue, attributes: OTelMapping.otelAttributes(validated))
    }

    func end() {
        span.end()
    }
}
#endif
