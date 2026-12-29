import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@Suite("API client telemetry", .serialized)
struct APIClientTelemetryTests {
    private let baseURL = URL(string: "https://brad-os.web.app/api/dev")!
    private let traceId = String(repeating: "a", count: 32)
    private let spanId = String(repeating: "b", count: 16)

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeClient() -> APIClient {
        APIClient(configuration: APIConfiguration(baseURL: baseURL), session: makeSession())
    }

    @Test("First-party API requests propagate W3C context and record normalized telemetry")
    func propagatesTraceContextAndRecordsTelemetry() async throws {
        let sink = RecordingTelemetrySink()
        Telemetry.install(sink)
        defer {
            Telemetry.reset()
            MockURLProtocol.reset()
        }
        let lock = NSLock()
        var capturedRequest: URLRequest?
        MockURLProtocol.setHandler(forPathPrefix: "/api/dev/workouts/") { request in
            lock.withLock { capturedRequest = request }
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
                throw URLError(.badServerResponse)
            }
            return (response, Data("{\"success\":true,\"data\":\"ok\"}".utf8))
        }

        let result: String = try await makeClient().get(
            "/workouts/123",
            queryItems: [URLQueryItem(name: "token", value: "secret")]
        )
        #expect(result == "ok")

        let request = try #require(lock.withLock { capturedRequest })
        #expect(request.url?.path == "/api/dev/workouts/123")
        #expect(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "token" })?.value == "secret")
        #expect(request.value(forHTTPHeaderField: "traceparent") == "00-\(traceId)-\(spanId)-01")
        #expect(request.value(forHTTPHeaderField: "tracestate") == "brados=test")
        let requestID = try #require(request.value(forHTTPHeaderField: "x-request-id"))
        #expect(UUID(uuidString: requestID) != nil)

        let span = try #require(sink.spans.first(where: { $0.name == .httpClientRequest }))
        #expect(span.kind == .client)
        #expect(span.attributes.httpRoute == "/api/dev/workouts/{id}")
        #expect(span.attributes.httpRequestMethod == .get)
        #expect(span.attributes.apiEnvironment == .dev)
        #expect(span.attributes.operation == .request)
        #expect(span.attributes.target == .api)
        #expect(span.attributes.source == .ios)
        #expect(span.outcome == .success)

        let event = try #require(sink.events.first(where: { $0.name == .iosApiRequestCompleted }))
        #expect(event.attributes.httpResponseStatusCode == 200)
        #expect(event.attributes.httpRoute == "/api/dev/workouts/{id}")
        #expect(event.attributes.outcome == .success)
        #expect(event.traceContext?.traceId == traceId)
        #expect(event.traceContext?.spanId == spanId)
        let eventStrings = event.attributes.otlpAttributes().compactMap(\.value.stringValue)
        #expect(!eventStrings.contains(where: { $0.contains("123") || $0.contains("secret") }))

        let requestCount = try #require(sink.counts.first(where: { $0.name == .bradIosApiRequests }))
        #expect(requestCount.value == 1)
        #expect(requestCount.attributes.httpRoute == "/api/dev/workouts/{id}")
        #expect(!sink.counts.contains(where: { $0.name == .bradIosApiErrors }))
    }

    @Test("HTTP errors record coarse status categories without raw error text")
    func httpErrorTelemetry() async throws {
        let sink = RecordingTelemetrySink()
        Telemetry.install(sink)
        defer {
            Telemetry.reset()
            MockURLProtocol.reset()
        }
        MockURLProtocol.setHandler(forPathPrefix: "/api/dev/workouts/") { request in
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil) else {
                throw URLError(.badServerResponse)
            }
            let body = "{\"success\":false,\"error\":{\"code\":\"INTERNAL_ERROR\",\"message\":\"secret database detail\"}}"
            return (response, Data(body.utf8))
        }

        do {
            let _: String = try await makeClient().get("/workouts/123")
            Issue.record("Expected an API error")
        } catch let error as APIError {
            #expect(error.statusCode == 503)
        }

        let event = try #require(sink.events.first(where: { $0.name == .iosApiRequestCompleted }))
        #expect(event.attributes.httpResponseStatusCode == 503)
        #expect(event.attributes.outcome == .error)
        #expect(event.attributes.errorType == .http5xx)
        let errorCount = try #require(sink.counts.first(where: { $0.name == .bradIosApiErrors }))
        #expect(errorCount.attributes.errorType == .http5xx)
        let serialized = event.attributes.otlpAttributes().compactMap(\.value.stringValue).joined(separator: " ")
        #expect(!serialized.contains("secret"))
        #expect(!serialized.contains("database"))
    }

    @Test("Network errors record coarse network category")
    func networkErrorTelemetry() async throws {
        let sink = RecordingTelemetrySink()
        Telemetry.install(sink)
        defer {
            Telemetry.reset()
            MockURLProtocol.reset()
        }
        MockURLProtocol.setHandler(forPathPrefix: "/api/dev/workouts/") { _ in
            throw URLError(.notConnectedToInternet)
        }

        do {
            let _: String = try await makeClient().get("/workouts/123")
            Issue.record("Expected a network error")
        } catch let error as APIError {
            #expect(error.isNetworkError)
        }

        let event = try #require(sink.events.first(where: { $0.name == .iosApiRequestCompleted }))
        #expect(event.attributes.outcome == .error)
        #expect(event.attributes.errorType == .network)
        #expect(event.attributes.httpResponseStatusCode == nil)
        #expect(sink.counts.contains(where: { $0.name == .bradIosApiErrors && $0.attributes.errorType == .network }))
    }

    @Test("Propagation is scoped to first-party API origins and strips on redirects")
    func propagationScopingAndRedirectStripping() async throws {
        let firstParty = URL(string: "https://brad-os.web.app/api/dev")!
        let sameOrigin = URL(string: "https://brad-os.web.app/api/dev/workouts/123")!
        let crossOrigin = URL(string: "https://evil.example/collect")!
        let telemetry = URL(string: "https://brad-os.web.app/api/dev/telemetry/ios/v1/traces")!
        #expect(TelemetryPropagation.shouldPropagate(from: firstParty, to: sameOrigin))
        #expect(!TelemetryPropagation.shouldPropagate(from: firstParty, to: crossOrigin))
        #expect(!TelemetryPropagation.shouldPropagate(from: firstParty, to: telemetry))

        var request = URLRequest(url: sameOrigin)
        TelemetryPropagation.inject(
            traceContext: TelemetryTraceContext(validatedTraceId: traceId, spanId: spanId, traceFlags: "01", traceState: "brados=test"),
            into: &request,
            apiBaseURL: firstParty
        )
        #expect(request.value(forHTTPHeaderField: "traceparent") == "00-\(traceId)-\(spanId)-01")
        #expect(request.value(forHTTPHeaderField: "tracestate") == "brados=test")
        #expect(request.value(forHTTPHeaderField: "x-request-id") != nil)

        var crossRequest = URLRequest(url: crossOrigin)
        TelemetryPropagation.inject(
            traceContext: TelemetryTraceContext(validatedTraceId: traceId, spanId: spanId, traceFlags: "01", traceState: nil),
            into: &crossRequest,
            apiBaseURL: firstParty
        )
        #expect(crossRequest.value(forHTTPHeaderField: "traceparent") == nil)
        #expect(crossRequest.value(forHTTPHeaderField: "x-request-id") == nil)

        let task = URLSession.shared.dataTask(with: URLRequest(url: sameOrigin))
        let delegate = TelemetryRedirectDelegate(origin: firstParty)
        let response = try #require(HTTPURLResponse(url: sameOrigin, statusCode: 302, httpVersion: nil, headerFields: nil))
        var redirected = crossRequest
        redirected.setValue("00-\(traceId)-\(spanId)-01", forHTTPHeaderField: "traceparent")
        redirected.setValue("brados=test", forHTTPHeaderField: "tracestate")
        redirected.setValue("app-check", forHTTPHeaderField: "X-Firebase-AppCheck")
        redirected.setValue("request-id", forHTTPHeaderField: "x-request-id")
        let stripped = await withCheckedContinuation { continuation in
            delegate.urlSession(
                URLSession.shared,
                task: task,
                willPerformHTTPRedirection: response,
                newRequest: redirected
            ) { continuation.resume(returning: $0) }
        }
        let strippedRequest = try #require(stripped)
        #expect(strippedRequest.value(forHTTPHeaderField: "traceparent") == nil)
        #expect(strippedRequest.value(forHTTPHeaderField: "tracestate") == nil)
        #expect(strippedRequest.value(forHTTPHeaderField: "X-Firebase-AppCheck") == nil)
        #expect(strippedRequest.value(forHTTPHeaderField: "x-request-id") == nil)

        var sameOriginRedirect = URLRequest(url: sameOrigin)
        sameOriginRedirect.setValue("00-\(traceId)-\(spanId)-01", forHTTPHeaderField: "traceparent")
        sameOriginRedirect.setValue("brados=test", forHTTPHeaderField: "tracestate")
        let kept = await withCheckedContinuation { continuation in
            delegate.urlSession(
                URLSession.shared,
                task: task,
                willPerformHTTPRedirection: response,
                newRequest: sameOriginRedirect
            ) { continuation.resume(returning: $0) }
        }
        let keptRequest = try #require(kept)
        #expect(keptRequest.value(forHTTPHeaderField: "traceparent") == "00-\(traceId)-\(spanId)-01")
        #expect(keptRequest.value(forHTTPHeaderField: "tracestate") == "brados=test")
    }

    @Test("API environment and hosted endpoints are derived from the API base URL")
    func apiEnvironmentDerivation() throws {
        #expect(TelemetryValidation.apiEnvironment(from: URL(string: "https://brad-os.web.app/api/dev")!) == .dev)
        #expect(TelemetryValidation.apiEnvironment(from: URL(string: "https://brad-os.web.app/api/prod/")!) == .prod)
        #expect(TelemetryValidation.apiEnvironment(from: URL(string: "https://example.com/other")!) == nil)
        let iosBase = try #require(TelemetryValidation.hostedTelemetryBase(
            apiBaseURL: URL(string: "https://brad-os.web.app/api/dev")!,
            surface: .ios
        ))
        let watchBase = try #require(TelemetryValidation.hostedTelemetryBase(
            apiBaseURL: URL(string: "https://brad-os.web.app/api/prod")!,
            surface: .watch
        ))
        #expect(iosBase.absoluteString == "https://brad-os.web.app/api/dev/telemetry/ios/v1")
        #expect(watchBase.absoluteString == "https://brad-os.web.app/api/prod/telemetry/watch/v1")
    }
}
