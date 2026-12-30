import Foundation

enum TelemetryRoute {
    static let staticSegments: Set<String> = [
        "api", "internal", "tasks", "dev", "prod", "telemetry", "ios", "watch", "cli",
        "health", "exercises", "stretch-sessions", "meditation-sessions", "plans",
        "workouts", "workout-sets", "training", "calendar", "mesocycles", "barcodes",
        "meals", "mealplans", "ingredients", "recipes", "stretches", "guidedMeditations",
        "cycling", "strava", "today-coach", "health-sync", "active", "activities", "add",
        "backfill-streams", "baseline", "batches", "bulk", "by-meal", "calculate", "cancel",
        "categories", "category", "complete", "confirm", "consistency", "correction",
        "critique", "custom", "daily-movement", "data", "days", "default", "definition",
        "disconnect", "ef", "enroll", "exercise-order", "finalize", "ftp", "generate",
        "history", "hrv", "latest", "legacy-activities", "log", "measurements",
        "overnight-vitals", "planned-rides", "previous-session", "previous-sessions", "profile", "recommend",
        "ratings", "recovery", "remove", "reschedule", "revise", "rhr", "schedule", "sets",
        "shopping-list", "skip", "sleep", "start", "stats", "status", "strava-activity",
        "streams", "sync", "today", "tokens", "training-load", "training-reconcile",
        "unlog", "v1", "vo2max", "webhook", "weight", "weight-goal"
    ]

    private static let routeParameterPattern = "^\\{[a-zA-Z][a-zA-Z0-9]*\\}$"

    static func isAllowedHTTPRoute(_ route: String) -> Bool {
        guard !route.isEmpty, route.count <= 160 else { return false }
        guard route.hasPrefix("/"), !route.contains("?"), !route.contains("#") else { return false }
        guard !route.contains("//"), !route.contains("%") else { return false }
        let segments = route.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard segments.count >= 2 else { return false }
        let first = segments[0]
        guard first == "api" || first == "internal" else { return false }
        for segment in segments {
            guard !segment.isEmpty, segment.count <= 64 else { return false }
            if isRouteParameter(segment) { continue }
            guard staticSegments.contains(segment) else { return false }
        }
        if first == "internal" {
            return segments[1] == "tasks" && segments.count >= 4
        }
        return segments[1] == "dev" || segments[1] == "prod" || isRouteParameter(segments[1])
    }

    static func normalizeHTTPRoute(rawPath: String) -> String? {
        let pathname = rawPath.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? ""
        guard pathname.hasPrefix("/") else { return nil }
        let segments = pathname.split(separator: "/").map(String.init)
        guard !segments.isEmpty else { return nil }
        let normalized = segments.enumerated().map { index, segment -> String in
            if staticSegments.contains(segment) { return segment }
            if index == 0 { return segment }
            if index == 1, segments[0] == "api", segment == "dev" || segment == "prod" {
                return segment
            }
            return "{id}"
        }
        let route = "/" + normalized.joined(separator: "/")
        return isAllowedHTTPRoute(route) ? route : nil
    }

    private static func isRouteParameter(_ segment: String) -> Bool {
        segment.range(of: routeParameterPattern, options: .regularExpression) != nil
    }
}

enum TelemetryTraceValidation {
    private static let traceParentPattern = "^00-([a-f0-9]{32})-([a-f0-9]{16})-([a-f0-9]{2})$"
    private static let traceStateKeyPattern = "^[a-z][a-z0-9_*/-]{0,255}$"
    private static let traceStateValuePattern = "^[ -~]{0,255}$"
    private static let allowedTraceStateKeys: Set<String> = ["brados"]

    static func isValidTraceId(_ value: String) -> Bool {
        value.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil && !value.allSatisfy { $0 == "0" }
    }

    static func isValidSpanId(_ value: String) -> Bool {
        value.range(of: "^[a-f0-9]{16}$", options: .regularExpression) != nil && !value.allSatisfy { $0 == "0" }
    }

    static func isValidTraceFlags(_ value: String) -> Bool {
        value.range(of: "^[a-f0-9]{2}$", options: .regularExpression) != nil
    }

    static func isValidTraceParent(_ value: String) -> Bool {
        guard let match = firstMatch(traceParentPattern, in: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              match.count == 4 else {
            return false
        }
        return isValidTraceId(match[1]) && isValidSpanId(match[2]) && isValidTraceFlags(match[3])
    }

    static func sanitizeTraceState(_ header: String?) -> String? {
        guard let header, !header.isEmpty, header.count <= 512 else { return nil }
        var entries: [String] = []
        var seenKeys: Set<String> = []
        for rawEntry in header.split(separator: ",", omittingEmptySubsequences: false) {
            let entry = rawEntry.trimmingCharacters(in: .whitespaces)
            guard let separator = entry.firstIndex(of: "="), separator != entry.startIndex else { continue }
            let key = String(entry[..<separator])
            let value = String(entry[entry.index(after: separator)...])
            guard key.range(of: traceStateKeyPattern, options: .regularExpression) != nil,
                  value.range(of: traceStateValuePattern, options: .regularExpression) != nil,
                  allowedTraceStateKeys.contains(key),
                  !seenKeys.contains(key) else {
                continue
            }
            seenKeys.insert(key)
            entries.append("\(key)=\(value)")
            if entries.count >= 8 { break }
        }
        return entries.isEmpty ? nil : entries.joined(separator: ",")
    }

    private static func firstMatch(_ pattern: String, in value: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        guard let match = regex.firstMatch(in: value, range: range) else { return nil }
        return (0..<match.numberOfRanges).map { index in
            guard let matchRange = Range(match.range(at: index), in: value) else { return "" }
            return String(value[matchRange])
        }
    }
}

enum TelemetryNameAllowlist {
    static func isAllowedSpanName(_ name: TelemetrySpanName, for service: TelemetryService) -> Bool {
        switch service {
        case .api:
            return [.httpServerRequest, .httpClientRequest, .firestoreOperation, .externalDependency, .internalTask].contains(name)
        case .cli:
            return [.cliCommand, .httpClientRequest].contains(name)
        case .ios:
            return [.iosAppLaunch, .httpClientRequest, .iosHealthSync, .iosWorkout, .iosMealplan].contains(name)
        case .watch:
            return [.watchWorkout, .watchConnectivity, .watchRestTimer].contains(name)
        }
    }

    static func isAllowedEventName(_ name: TelemetryEventName, for service: TelemetryService) -> Bool {
        if name == .telemetryExportFailed || name == .telemetryQueueDropped { return true }
        switch service {
        case .api: return name.rawValue.hasPrefix("api.")
        case .cli: return name.rawValue.hasPrefix("cli.")
        case .ios: return name.rawValue.hasPrefix("ios.")
        case .watch: return name.rawValue.hasPrefix("watch.")
        }
    }

    static func isAllowedMetricName(_ name: TelemetryMetricName, for service: TelemetryService) -> Bool {
        if name.rawValue.hasPrefix("brad.telemetry.") { return true }
        switch service {
        case .api: return name.rawValue.hasPrefix("brad.api.")
        case .cli: return name.rawValue.hasPrefix("brad.cli.")
        case .ios: return name.rawValue.hasPrefix("brad.ios.")
        case .watch: return name.rawValue.hasPrefix("brad.watch.")
        }
    }

    static func isDurationMetric(_ name: TelemetryMetricName) -> Bool {
        switch name {
        case .bradApiRequestDuration, .bradCliCommandDuration, .bradIosLaunchUsable,
             .bradIosTodayFirstData, .bradIosTodayLastData, .bradIosTodaySettled:
            return true
        default:
            return false
        }
    }
}

enum TelemetryValidation {
    private static let resourceIdentifierPattern = "^[A-Za-z0-9._@:+-]{1,64}$"
    private static let qaSessionPattern = "^[a-z0-9-]{1,64}$"
    private static let simulatorNamePattern = "^[A-Za-z0-9 ()._-]{1,64}$"
    private static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]

    static func isValidServiceVersion(_ value: String) -> Bool {
        value.range(of: resourceIdentifierPattern, options: .regularExpression) != nil
    }

    static func isValidResourceIdentifier(_ value: String) -> Bool {
        value.range(of: resourceIdentifierPattern, options: .regularExpression) != nil
    }

    static func isValidQASessionId(_ value: String) -> Bool {
        value.range(of: qaSessionPattern, options: .regularExpression) != nil
    }

    static func isValidSimulatorName(_ value: String) -> Bool {
        value.range(of: simulatorNamePattern, options: .regularExpression) != nil
    }

    static func isLoopbackURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        guard url.query == nil, url.fragment == nil else { return false }
        guard let host = url.host?.lowercased(), loopbackHosts.contains(host) else { return false }
        return true
    }

    static func normalizeLocalOTLPBase(_ raw: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        guard let url = URL(string: raw), isLoopbackURL(url) else { return nil }
        return trimTrailingSlash(url)
    }

    static func trimTrailingSlash(_ url: URL) -> URL {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: true)
        var path = components?.path ?? ""
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        components?.path = path
        return components?.url ?? url
    }

    static func apiEnvironment(from apiBaseURL: URL) -> TelemetryApiEnvironment? {
        let path = trimTrailingSlash(apiBaseURL).path
        if path.hasSuffix("/api/dev") { return .dev }
        if path.hasSuffix("/api/prod") { return .prod }
        return nil
    }

    static func hostedTelemetryBase(apiBaseURL: URL, surface: TelemetrySurface) -> URL? {
        guard apiEnvironment(from: apiBaseURL) != nil else { return nil }
        guard let scheme = apiBaseURL.scheme?.lowercased(), scheme == "https" || (scheme == "http" && isLoopbackURL(apiBaseURL)) else {
            return nil
        }
        return trimTrailingSlash(apiBaseURL)
            .appendingPathComponent("telemetry")
            .appendingPathComponent(surface.rawValue)
            .appendingPathComponent("v1")
    }
}

struct TelemetryResourceAttributes: Equatable, Sendable {
    let service: TelemetryService
    let serviceVersion: String
    let deploymentEnvironment: TelemetryDeploymentEnvironment
    let apiEnvironment: TelemetryApiEnvironment?
    let sdkName: String?
    let sdkLanguage: String?
    let sdkVersion: String?
    let qaSessionId: String?
    let simulatorUDID: String?
    let simulatorName: String?

    func otlpAttributes(includeLocalOnly: Bool) -> [TelemetryOTLPAttribute] {
        var pairs: [(String, String)] = [
            ("service.name", service.rawValue),
            ("service.version", TelemetryValidation.isValidServiceVersion(serviceVersion) ? serviceVersion : "unknown"),
            ("deployment.environment.name", deploymentEnvironment.rawValue)
        ]
        if let apiEnvironment {
            pairs.append(("brados.api.environment", apiEnvironment.rawValue))
        }
        if let sdkName, TelemetryValidation.isValidResourceIdentifier(sdkName) {
            pairs.append(("telemetry.sdk.name", sdkName))
        }
        if let sdkLanguage, TelemetryValidation.isValidResourceIdentifier(sdkLanguage) {
            pairs.append(("telemetry.sdk.language", sdkLanguage))
        }
        if let sdkVersion, TelemetryValidation.isValidResourceIdentifier(sdkVersion) {
            pairs.append(("telemetry.sdk.version", sdkVersion))
        }
        if includeLocalOnly {
            if let qaSessionId, TelemetryValidation.isValidQASessionId(qaSessionId) {
                pairs.append(("brad.qa.session_id", qaSessionId))
            }
            if let simulatorUDID, TelemetryValidation.isValidResourceIdentifier(simulatorUDID) {
                pairs.append(("simulator.udid", simulatorUDID))
            }
            if let simulatorName, TelemetryValidation.isValidSimulatorName(simulatorName) {
                pairs.append(("simulator.name", simulatorName))
            }
        }
        return pairs
            .sorted { $0.0 < $1.0 }
            .map { TelemetryOTLPAttribute(key: $0.0, value: TelemetryOTLPAnyValue(stringValue: $0.1)) }
    }
}

enum TelemetryAttributeOTLPValidation {
    static func validate(key: String, value: TelemetryAttributeValue) -> TelemetryOTLPAttribute? {
        guard let attributeKey = TelemetryAttributeKey(rawValue: key) else { return nil }
        switch value {
        case .int(let intValue):
            guard attributeKey == .httpResponseStatusCode, (100...599).contains(intValue) else { return nil }
            return TelemetryOTLPAttribute(key: key, value: TelemetryOTLPAnyValue(intValue: intValue))
        case .string(let stringValue):
            guard !stringValue.isEmpty, stringValue.count <= 160, isValidString(attributeKey: attributeKey, value: stringValue) else {
                return nil
            }
            return TelemetryOTLPAttribute(key: key, value: TelemetryOTLPAnyValue(stringValue: stringValue))
        }
    }

    private static func isValidString(attributeKey: TelemetryAttributeKey, value: String) -> Bool {
        switch attributeKey {
        case .httpRequestMethod: return TelemetryHttpMethod(rawValue: value) != nil
        case .httpRoute: return TelemetryRoute.isAllowedHTTPRoute(value)
        case .httpResponseStatusCode: return false
        case .apiEnvironment: return TelemetryApiEnvironment(rawValue: value) != nil
        case .operation: return TelemetryOperation(rawValue: value) != nil
        case .outcome: return TelemetryOutcome(rawValue: value) != nil
        case .errorType: return TelemetryErrorCategory(rawValue: value) != nil
        case .dependency: return TelemetryDependency(rawValue: value) != nil
        case .target: return TelemetryTarget(rawValue: value) != nil
        case .source: return TelemetrySource(rawValue: value) != nil
        case .command: return TelemetryCliCommand(rawValue: value) != nil
        case .signal: return TelemetrySignal(rawValue: value) != nil
        case .reason: return TelemetryDropReason(rawValue: value) != nil
        }
    }
}

enum TelemetryErrorMapping {
    static func outcome(for error: Error) -> TelemetryOutcome {
        if error is CancellationError { return .cancelled }
        if let urlError = error as? URLError, urlError.code == .cancelled { return .cancelled }
        return .error
    }

    static func category(for error: Error, fallback: TelemetryErrorCategory = .unknown) -> TelemetryErrorCategory {
        if error is DecodingError { return .decoding }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut: return .timeout
            case .notConnectedToInternet, .cannotConnectToHost, .networkConnectionLost,
                 .dnsLookupFailed, .cannotFindHost, .secureConnectionFailed, .serverCertificateUntrusted:
                return .network
            default:
                return fallback
            }
        }
        return fallback
    }

    static func outcome(forStatusCode statusCode: Int) -> TelemetryOutcome {
        (200...299).contains(statusCode) ? .success : .error
    }

    static func category(forStatusCode statusCode: Int) -> TelemetryErrorCategory? {
        if (400...499).contains(statusCode) { return .http4xx }
        if (500...599).contains(statusCode) { return .http5xx }
        return nil
    }
}
