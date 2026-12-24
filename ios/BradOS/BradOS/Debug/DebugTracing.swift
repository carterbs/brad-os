import Foundation
#if DEBUG && !BRAD_OS_FACTORY_OTLP
import OpenTelemetryApi
#endif

/// Span kind for debug tracing (mirrors OTel SpanKind without requiring OTel import at call sites).
enum DebugSpanKind: Int {
    case `internal` = 1
    case server = 2
    case client = 3
    case producer = 4
    case consumer = 5

    #if DEBUG && !BRAD_OS_FACTORY_OTLP
    var otelKind: OpenTelemetryApi.SpanKind {
        switch self {
        case .client: return .client
        case .server: return .server
        case .producer: return .producer
        case .consumer: return .consumer
        case .internal: return .internal
        }
    }
    #endif
}

/// Handle to an active span. All methods are no-ops in release builds.
struct DebugSpanHandle {
    #if DEBUG
    #if BRAD_OS_FACTORY_OTLP
    typealias Span = DebugSpanExporter
    #else
    typealias Span = OpenTelemetryApi.Span
    #endif
    private let span: Span?

    init(span: Span?) {
        self.span = span
    }
    #else
    init() {}
    #endif

    func setAttribute(key: String, value: String) {
        #if DEBUG
        span?.setAttribute(key: key, value: value)
        #endif
    }

    func addEvent(name: String) {
        #if DEBUG
        span?.addEvent(name: name)
        #endif
    }

    func setError(_ error: Error) {
        #if DEBUG
        #if BRAD_OS_FACTORY_OTLP
        span?.setError(error)
        #else
        span?.status = .error(description: error.localizedDescription)
        #endif
        #endif
    }

    func end() {
        #if DEBUG
        span?.end()
        #endif
    }
}

/// Debug tracing utilities. All methods return no-op handles in release builds.
enum DebugTracing {
    static func startSpan(
        _ name: String,
        kind: DebugSpanKind = .client,
        attributes: [String: String] = [:]
    ) -> DebugSpanHandle {
        #if DEBUG
        #if BRAD_OS_FACTORY_OTLP
        let span = DebugTelemetry.shared.startOTelSpan(name: name, kind: kind, attributes: attributes)
        #else
        let span = DebugTelemetry.shared.startOTelSpan(
            name: name,
            kind: kind.otelKind,
            attributes: attributes
        )
        #endif
        return DebugSpanHandle(span: span)
        #else
        return DebugSpanHandle()
        #endif
    }
}
