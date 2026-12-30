import Foundation
import BradOSCore
import FirebaseAppCheck
import FirebaseCore

extension Notification.Name {
    static let healthRecoveryDidChange = Notification.Name("BradOS.healthRecoveryDidChange")
}

/// Empty body for POST/PUT requests that don't need a body
struct EmptyBody: Encodable {}

/// Cache TTL presets for API responses
enum CacheTTL {
    /// 5 minutes — frequently changing data (today's workout, latest sessions)
    static let short: TimeInterval = 300
    /// 15 minutes — moderate change rate (cycling data, recovery, calendar)
    static let medium: TimeInterval = 900
    /// 30 minutes — slow changing data (FTP, health history)
    static let long: TimeInterval = 1800
}

/// In-memory response cache with per-key TTL
final class ResponseCache: @unchecked Sendable {
    struct Entry {
        let data: Data
        let timestamp: Date
        let ttl: TimeInterval
        var isValid: Bool { Date().timeIntervalSince(timestamp) < ttl }
    }

    private var cache: [String: Entry] = [:]
    private let lock = NSLock()

    func get(_ key: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = cache[key], entry.isValid else {
            cache.removeValue(forKey: key)
            return nil
        }
        return entry.data
    }

    func set(_ key: String, data: Data, ttl: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        cache[key] = Entry(data: data, timestamp: Date(), ttl: ttl)
    }

    /// Invalidate all entries whose key contains the given substring
    func invalidate(matching substring: String) {
        lock.lock()
        defer { lock.unlock() }
        cache = cache.filter { !$0.key.contains(substring) }
    }
}

extension APIClient: HealthExplorerResponseCacheInvalidating {
    func invalidateHealthExplorerResponses() {
        // Removing cached reads is not a data change. Do not emit write notifications here.
        for path in ["/health-sync/history", "/health-sync/hrv", "/health-sync/rhr", "/health-sync/sleep"] {
            responseCache.invalidate(matching: path)
        }
    }
}

/// Main API client for Brad OS server
final class APIClient: APIClientProtocol {
    // MARK: - Singleton

    static let shared = APIClient()

    // MARK: - Properties

    let configuration: APIConfiguration
    let session: URLSession
    let decoder: JSONDecoder
    let encoder: JSONEncoder
    /// Encoder that converts camelCase Swift keys to snake_case for workout/exercise/plan/mesocycle endpoints
    let snakeCaseEncoder: JSONEncoder
    let responseCache = ResponseCache()

    // MARK: - Initialization

    init(configuration: APIConfiguration = .default, session: URLSession? = nil) {
        self.configuration = configuration

        // Use a custom session that bypasses proxies for local network access
        if let session = session {
            self.session = session
        } else if SyntheticQAConfiguration.isEnabled || SyntheticQAConfiguration.isOfflineModeEnabled {
            let config = URLSessionConfiguration.ephemeral
            config.connectionProxyDictionary = [:]
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.protocolClasses = [SyntheticFixtureURLProtocol.self]
            self.session = URLSession(configuration: config)
        } else {
            let config = URLSessionConfiguration.default
            config.connectionProxyDictionary = [:]
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: config)
        }

        DebugLogger.info("Initialized with baseURL: \(configuration.baseURL.absoluteString)", attributes: ["source": "APIClient"])

        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let dateString = try container.decode(String.self)
            guard let date = Self.parseDate(dateString) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Cannot decode date from: \(dateString)"
                )
            }
            return date
        }

        self.encoder = JSONEncoder()
        self.encoder.dateEncodingStrategy = .iso8601

        self.snakeCaseEncoder = JSONEncoder()
        self.snakeCaseEncoder.keyEncodingStrategy = .convertToSnakeCase
        self.snakeCaseEncoder.dateEncodingStrategy = .iso8601
    }

    /// Parse a date string trying multiple formats
    private static func parseDate(_ dateString: String) -> Date? {
        let iso8601Fractional = ISO8601DateFormatter()
        iso8601Fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso8601Fractional.date(from: dateString) { return date }

        let iso8601 = ISO8601DateFormatter()
        iso8601.formatOptions = [.withInternetDateTime]
        if let date = iso8601.date(from: dateString) { return date }

        let dateOnly = DateFormatter()
        dateOnly.dateFormat = "yyyy-MM-dd"
        dateOnly.locale = Locale(identifier: "en_US_POSIX")
        dateOnly.timeZone = TimeZone.current
        if let date = dateOnly.date(from: dateString) { return date }

        let sqlite = DateFormatter()
        sqlite.dateFormat = "yyyy-MM-dd HH:mm:ss"
        sqlite.locale = Locale(identifier: "en_US_POSIX")
        sqlite.timeZone = TimeZone(identifier: "UTC")
        if let date = sqlite.date(from: dateString) { return date }

        let sqliteFractional = DateFormatter()
        sqliteFractional.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSS"
        sqliteFractional.locale = Locale(identifier: "en_US_POSIX")
        sqliteFractional.timeZone = TimeZone(identifier: "UTC")
        return sqliteFractional.date(from: dateString)
    }

    // MARK: - Cache Management

    /// Invalidate cached responses matching a URL path substring
    func invalidateCache(matching path: String, historyAccessChanged: Bool = false) {
        responseCache.invalidate(matching: path)
        if path == "/health-sync/recovery" {
            NotificationCenter.default.post(name: .healthRecoveryDidChange, object: self)
        }
        let activityChanged = ["/workouts", "/cycling/activities", "/stretch-sessions", "/meditation-sessions"].contains(path)
        if activityChanged {
            responseCache.invalidate(matching: "/health-sync/history/v1/legacy-activities")
        }
        if path.hasPrefix("/health-sync/") || activityChanged {
            NotificationCenter.default.post(
                name: historyAccessChanged ? .healthHistoryAccessDidChange : .healthExplorerDataDidChange,
                object: self
            )
        }
    }

    // MARK: - Core Request Methods

    /// Perform GET request and decode response, with optional caching
    func get<T: Decodable>(
        _ path: String, queryItems: [URLQueryItem]? = nil,
        cacheTTL: TimeInterval? = nil
    ) async throws -> T {
        let request = try buildRequest(path: path, method: "GET", queryItems: queryItems)
        return try await performRequest(request, cacheTTL: cacheTTL)
    }

    /// Perform GET request that may return null, with optional caching
    func getOptional<T: Decodable>(
        _ path: String, queryItems: [URLQueryItem]? = nil,
        cacheTTL: TimeInterval? = nil
    ) async throws -> T? {
        let request = try buildRequest(path: path, method: "GET", queryItems: queryItems)
        return try await performOptionalRequest(request, cacheTTL: cacheTTL)
    }

    /// Perform POST request with body
    func post<T: Decodable, B: Encodable>(
        _ path: String,
        body: B,
        headers: [String: String]? = nil,
        encoder override: JSONEncoder? = nil,
        queryItems: [URLQueryItem]? = nil
    ) async throws -> T {
        var request = try buildRequest(path: path, method: "POST", queryItems: queryItems)
        request.httpBody = try (`override` ?? encoder).encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let headers {
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }
        return try await performRequest(request)
    }

    /// Perform PUT request with optional body
    func put<T: Decodable>(_ path: String) async throws -> T {
        let request = try buildRequest(path: path, method: "PUT")
        return try await performRequest(request)
    }

    /// Perform PUT request with body
    func put<T: Decodable, B: Encodable>(_ path: String, body: B, encoder override: JSONEncoder? = nil) async throws -> T {
        var request = try buildRequest(path: path, method: "PUT")
        request.httpBody = try (`override` ?? encoder).encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await performRequest(request)
    }

    /// Perform DELETE request (no response body)
    func deleteRequest(_ path: String) async throws {
        let request = try buildRequest(path: path, method: "DELETE")
        let (data, response) = try await performDataTask(for: request)
        try validateResponse(data: data, response: response)
    }

    /// Perform DELETE request with response body
    func deleteRequest<T: Decodable>(_ path: String) async throws -> T {
        let request = try buildRequest(path: path, method: "DELETE")
        return try await performRequest(request)
    }

    /// Perform DELETE request with a JSON body and response body
    func deleteRequest<T: Decodable, B: Encodable>(_ path: String, body: B) async throws -> T {
        var request = try buildRequest(path: path, method: "DELETE")
        request.httpBody = try encoder.encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await performRequest(request)
    }

    // MARK: - Request Building

    func buildRequest(
        path: String, method: String,
        queryItems: [URLQueryItem]? = nil
    ) throws -> URLRequest {
        let fullURL = configuration.baseURL.appendingPathComponent(path)
        var components = URLComponents(url: fullURL, resolvingAgainstBaseURL: true)
        if let queryItems = queryItems, !queryItems.isEmpty {
            components?.queryItems = queryItems
        }

        guard let url = components?.url else {
            throw APIError.unknown("Invalid URL path: \(path)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    // MARK: - Response Handling

    func performDataTask(for request: URLRequest) async throws -> (Data, URLResponse) {
        var request = request
        let method = TelemetryHttpMethod(rawValue: (request.httpMethod ?? "GET").uppercased())
        let span = Telemetry.startSpan(TelemetrySpanDescriptor(
            name: .httpClientRequest,
            kind: .client,
            attributes: telemetryAttributes(for: APIRequestTelemetry(request: request, method: method))
        ))
        TelemetryPropagation.inject(
            traceContext: span.traceContext,
            into: &request,
            apiBaseURL: configuration.baseURL
        )
        await attachAppCheckToken(to: &request)
        do {
            let (data, response) = try await session.data(
                for: request,
                delegate: TelemetryRedirectDelegate(origin: configuration.baseURL)
            )
            let statusCode = (response as? HTTPURLResponse)?.statusCode
            let outcome = statusCode.map(TelemetryErrorMapping.outcome(forStatusCode:)) ?? .success
            let errorType = statusCode.flatMap(TelemetryErrorMapping.category(forStatusCode:))
            let telemetry = APIRequestTelemetry(
                request: request,
                method: method,
                outcome: outcome,
                errorType: errorType,
                statusCode: statusCode,
                traceContext: span.traceContext
            )
            recordAPIRequest(telemetry)
            finishSpan(span, outcome: outcome, errorType: errorType, statusCode: statusCode)
            return (data, response)
        } catch {
            let outcome = TelemetryErrorMapping.outcome(for: error)
            let errorType = TelemetryErrorMapping.category(for: error, fallback: .network)
            let telemetry = APIRequestTelemetry(
                request: request,
                method: method,
                outcome: outcome,
                errorType: errorType,
                statusCode: nil,
                traceContext: span.traceContext
            )
            recordAPIRequest(telemetry)
            finishSpan(span, outcome: outcome, errorType: errorType, statusCode: nil)
            throw APIError.network(error)
        }
    }

    private func attachAppCheckToken(to request: inout URLRequest) async {
        let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let isSyntheticQA = SyntheticQAConfiguration.isEnabled
        let hasFirebaseApp = !isSyntheticQA && FirebaseApp.app() != nil

        // A standalone API may run on localhost while still using the real dev database,
        // so local URLs receive App Check tokens just like hosted URLs.
        if isSyntheticQA || isTestHost || !hasFirebaseApp {
            if isTestHost {
                DebugLogger.info("Skipping App Check in XCTest host", attributes: ["source": "APIClient"])
            } else if isSyntheticQA {
                DebugLogger.info("Skipping App Check in synthetic QA mode", attributes: ["source": "APIClient"])
            } else {
                DebugLogger.warn("Skipping App Check because FirebaseApp is not configured", attributes: ["source": "APIClient"])
            }
            return
        }
        do {
            let token = try await AppCheck.appCheck().token(forcingRefresh: false)
            request.setValue(token.token, forHTTPHeaderField: "X-Firebase-AppCheck")
        } catch {
            // Log warning but continue - server will reject if enforcement is on
            DebugLogger.error("Failed to get App Check token: \(error.localizedDescription)", attributes: ["source": "APIClient"])
        }
    }

    private func finishSpan(
        _ span: TelemetrySpanHandle,
        outcome: TelemetryOutcome,
        errorType: TelemetryErrorCategory?,
        statusCode: Int?
    ) {
        span.setAttributes(TelemetryAttributes(
            httpResponseStatusCode: statusCode,
            outcome: outcome,
            errorType: errorType
        ))
        span.setOutcome(outcome, errorCategory: errorType)
        span.end()
    }

    func performRequest<T: Decodable>(_ request: URLRequest, cacheTTL: TimeInterval? = nil) async throws -> T {
        let cacheKey = request.url?.absoluteString ?? ""

        // Check cache for GET requests
        if cacheTTL != nil, !cacheKey.isEmpty, let cached = responseCache.get(cacheKey) {
            do {
                let apiResponse = try decoder.decode(APIResponse<T>.self, from: cached)
                DebugLogger.info("CACHE HIT \(request.url?.path ?? "")", attributes: ["source": "APIClient"])
                return apiResponse.data
            } catch {
                // Cache decode failed (type mismatch?), fall through to network
            }
        }

        let (data, response) = try await performDataTask(for: request)
        try validateResponse(data: data, response: response)

        // Cache successful GET response
        if let ttl = cacheTTL, !cacheKey.isEmpty, !Task.isCancelled {
            responseCache.set(cacheKey, data: data, ttl: ttl)
        }

        do {
            let apiResponse = try decoder.decode(APIResponse<T>.self, from: data)
            return apiResponse.data
        } catch let decodingError {
            recordDecodingFailure(for: request)
            throw APIError.decoding(decodingError)
        }
    }

    func performOptionalRequest<T: Decodable>(_ request: URLRequest, cacheTTL: TimeInterval? = nil) async throws -> T? {
        let cacheKey = request.url?.absoluteString ?? ""

        // Check cache for GET requests
        if cacheTTL != nil, !cacheKey.isEmpty, let cached = responseCache.get(cacheKey) {
            do {
                let apiResponse = try decoder.decode(APIResponse<T?>.self, from: cached)
                DebugLogger.info("CACHE HIT \(request.url?.path ?? "")", attributes: ["source": "APIClient"])
                return apiResponse.data
            } catch {
                // Cache decode failed, fall through to network
            }
        }

        let (data, response) = try await performDataTask(for: request)
        try validateResponse(data: data, response: response)

        // Cache successful GET response
        if let ttl = cacheTTL, !cacheKey.isEmpty, !Task.isCancelled {
            responseCache.set(cacheKey, data: data, ttl: ttl)
        }

        do {
            // Try to decode as APIResponse<T?>
            let apiResponse = try decoder.decode(APIResponse<T?>.self, from: data)
            return apiResponse.data
        } catch {
            throw APIError.decoding(error)
        }
    }

    func validateResponse(data: Data, response: URLResponse) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw APIError.network(NSError(domain: "APIClient", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Invalid response type"
            ]))
        }

        // Success range
        if (200...299).contains(httpResponse.statusCode) {
            return
        }

        // Try to parse error response
        if let errorResponse = try? decoder.decode(APIErrorResponse.self, from: data) {
            let code = APIErrorCode(rawValue: errorResponse.error.code) ?? .unknown
            throw APIError(
                code: code,
                message: errorResponse.error.message,
                statusCode: httpResponse.statusCode,
                details: errorResponse.error.details
            )
        }

        // Fallback error based on status code
        let message = "Request failed with status \(httpResponse.statusCode)"
        switch httpResponse.statusCode {
        case 404:
            throw APIError.notFound(message)
        case 400:
            throw APIError.validation(message)
        case 409:
            throw APIError.conflict(message)
        case 403:
            throw APIError.forbidden(message)
        case 500...599:
            throw APIError.internalError(message)
        default:
            throw APIError.unknown(message, statusCode: httpResponse.statusCode)
        }
    }

    private struct APIRequestTelemetry {
        let request: URLRequest
        let method: TelemetryHttpMethod?
        var outcome: TelemetryOutcome?
        var errorType: TelemetryErrorCategory?
        var statusCode: Int?
        var traceContext: TelemetryTraceContext?
    }

    private func telemetryAttributes(for telemetry: APIRequestTelemetry) -> TelemetryAttributes {
        TelemetryAttributes(
            httpRequestMethod: telemetry.method,
            httpRoute: TelemetryRoute.normalizeHTTPRoute(rawPath: telemetry.request.url?.path ?? ""),
            httpResponseStatusCode: telemetry.statusCode,
            apiEnvironment: TelemetryValidation.apiEnvironment(from: configuration.baseURL),
            operation: .request,
            outcome: telemetry.outcome,
            errorType: telemetry.errorType,
            target: .api,
            source: .ios
        )
    }

    private func recordAPIRequest(_ telemetry: APIRequestTelemetry) {
        let attributes = telemetryAttributes(for: telemetry)
        Telemetry.recordEvent(.iosApiRequestCompleted, attributes: attributes, traceContext: telemetry.traceContext)
        let metricAttributes = TelemetryAttributes(
            httpRequestMethod: telemetry.method,
            httpRoute: attributes.httpRoute,
            apiEnvironment: attributes.apiEnvironment,
            operation: .request,
            outcome: telemetry.outcome,
            target: .api,
            source: .ios
        )
        Telemetry.count(.bradIosApiRequests, attributes: metricAttributes)
        if telemetry.outcome == .error || telemetry.outcome == .cancelled {
            let errorAttributes = TelemetryAttributes(
                httpRequestMethod: telemetry.method,
                httpRoute: attributes.httpRoute,
                apiEnvironment: attributes.apiEnvironment,
                operation: .request,
                outcome: telemetry.outcome,
                errorType: telemetry.errorType ?? .unknown,
                target: .api,
                source: .ios
            )
            Telemetry.count(.bradIosApiErrors, attributes: errorAttributes)
        }
    }

    private func recordDecodingFailure(for request: URLRequest) {
        let method = TelemetryHttpMethod(rawValue: (request.httpMethod ?? "GET").uppercased())
        let telemetry = APIRequestTelemetry(
            request: request,
            method: method,
            outcome: .error,
            errorType: .decoding,
            statusCode: nil,
            traceContext: nil
        )
        let attributes = telemetryAttributes(for: telemetry)
        Telemetry.recordEvent(.iosApiRequestCompleted, attributes: attributes, traceContext: nil)
        Telemetry.count(.bradIosApiErrors, attributes: TelemetryAttributes(
            httpRequestMethod: method,
            httpRoute: attributes.httpRoute,
            apiEnvironment: attributes.apiEnvironment,
            operation: .request,
            outcome: .error,
            errorType: .decoding,
            target: .api,
            source: .ios
        ))
    }
}

extension APIClient {
    typealias TelemetrySession = URLSession

    static func makeTelemetrySession(timeout: TimeInterval) -> TelemetrySession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.connectionProxyDictionary = [:]
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: TelemetryExportRedirectDelegate(), delegateQueue: nil)
    }
}

final class TelemetryExportRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

final class TelemetryRedirectDelegate: NSObject, URLSessionTaskDelegate {
    private let origin: URL

    init(origin: URL) {
        self.origin = origin
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var redirected = request
        let destination = redirected.url ?? task.originalRequest?.url
        if let destination, !TelemetryPropagation.shouldPropagate(from: origin, to: destination) {
            TelemetryPropagation.stripSensitiveHeaders(from: &redirected)
        }
        completionHandler(redirected)
    }
}
