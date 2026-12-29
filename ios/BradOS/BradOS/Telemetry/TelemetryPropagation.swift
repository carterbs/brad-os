import Foundation
import BradOSCore

enum TelemetryPropagation {
    static func shouldPropagate(from origin: URL, to destination: URL) -> Bool {
        guard sameOrigin(origin, destination) else { return false }
        return !destination.path.contains("/telemetry/")
    }

    static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let lhsScheme = lhs.scheme?.lowercased(),
              let rhsScheme = rhs.scheme?.lowercased(),
              lhsScheme == rhsScheme,
              let lhsHost = lhs.host?.lowercased(),
              let rhsHost = rhs.host?.lowercased(),
              lhsHost == rhsHost else {
            return false
        }
        return effectivePort(lhs, scheme: lhsScheme) == effectivePort(rhs, scheme: rhsScheme)
    }

    static func inject(
        traceContext: TelemetryTraceContext?,
        into request: inout URLRequest,
        apiBaseURL: URL
    ) {
        guard let url = request.url, shouldPropagate(from: apiBaseURL, to: url) else { return }
        if request.value(forHTTPHeaderField: "x-request-id") == nil {
            request.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "x-request-id")
        }
        guard let traceContext else { return }
        request.setValue(traceContext.traceparent, forHTTPHeaderField: "traceparent")
        if let traceState = TelemetryTraceValidation.sanitizeTraceState(traceContext.traceState) {
            request.setValue(traceState, forHTTPHeaderField: "tracestate")
        } else {
            request.setValue(nil, forHTTPHeaderField: "tracestate")
        }
    }

    static func stripSensitiveHeaders(from request: inout URLRequest) {
        request.setValue(nil, forHTTPHeaderField: "traceparent")
        request.setValue(nil, forHTTPHeaderField: "tracestate")
        request.setValue(nil, forHTTPHeaderField: "X-Firebase-AppCheck")
        request.setValue(nil, forHTTPHeaderField: "x-request-id")
    }

    private static func effectivePort(_ url: URL, scheme: String) -> Int? {
        if let port = url.port { return port }
        switch scheme {
        case "http": return 80
        case "https": return 443
        default: return nil
        }
    }
}

extension TelemetryErrorCategory {
    static func from(apiError: APIError) -> TelemetryErrorCategory {
        switch apiError.code {
        case .notFound:
            return .notFound
        case .validationError, .payloadTooLarge, .reportingTimeZoneMismatch, .weekInPast:
            return .validation
        case .conflict, .staleGeneration, .deletionPending, .mealPlanningPaused, .vacationPolicyConflict, .sessionConflict:
            return .conflict
        case .forbidden, .notEnrolled:
            return .auth
        case .internalError, .vacationUnavailable:
            return .http5xx
        case .networkError:
            return .network
        case .decodingError:
            return .decoding
        case .healthSyncNotConfigured:
            return .configuration
        case .unknown:
            if let statusCode = apiError.statusCode,
               let category = TelemetryErrorMapping.category(forStatusCode: statusCode) {
                return category
            }
            return .unknown
        }
    }
}
