import Foundation
import Testing
@testable import Brad_OS

@Suite("Telemetry contract")
struct TelemetryContractTests {
    @Test("HTTP route normalization mirrors the API allowlist")
    func routeNormalization() {
        let comparisons = "/api/dev/exercises/previous-sessions"
        #expect(TelemetryRoute.normalizeHTTPRoute(rawPath: comparisons) == comparisons)
        #expect(TelemetryRoute.normalizeHTTPRoute(rawPath: "/api/dev/exercises/123?token=secret") == "/api/dev/exercises/{id}")
        #expect(TelemetryRoute.normalizeHTTPRoute(rawPath: "/api/dev/health-sync/hrv?days=30") == "/api/dev/health-sync/hrv")
        #expect(TelemetryRoute.normalizeHTTPRoute(rawPath: "/api/dev/workouts/abc/sets/def#frag") == "/api/dev/workouts/{id}/sets/{id}")
        #expect(TelemetryRoute.normalizeHTTPRoute(rawPath: "/api/prod/mealplans/session-id/critique") == "/api/prod/mealplans/{id}/critique")
        #expect(TelemetryRoute.normalizeHTTPRoute(rawPath: "/api/dev/unknown/abc") == "/api/dev/{id}/{id}")
        #expect(TelemetryRoute.normalizeHTTPRoute(rawPath: "/not-api/dev/health") == nil)
        #expect(TelemetryRoute.normalizeHTTPRoute(rawPath: "/api/dev/health") == "/api/dev/health")

        #expect(TelemetryRoute.isAllowedHTTPRoute("/api/dev/health"))
        #expect(TelemetryRoute.isAllowedHTTPRoute("/api/dev/exercises/{id}"))
        #expect(!TelemetryRoute.isAllowedHTTPRoute("/api/dev/exercises/123"))
        #expect(!TelemetryRoute.isAllowedHTTPRoute("/api/dev/health?x=1"))
        #expect(!TelemetryRoute.isAllowedHTTPRoute("/api/dev/health#frag"))
        #expect(!TelemetryRoute.isAllowedHTTPRoute("/api/dev//health"))
    }

    @Test("W3C trace context parsing and tracestate vetting")
    func traceContextValidation() throws {
        let traceId = String(repeating: "a", count: 32)
        let spanId = String(repeating: "b", count: 16)
        let context = try #require(TelemetryTraceContext.parse(
            traceparent: "00-\(traceId)-\(spanId)-01",
            tracestate: "brados=abc,evil=drop,brados=dup"
        ))
        #expect(context.traceId == traceId)
        #expect(context.spanId == spanId)
        #expect(context.traceFlags == "01")
        #expect(context.traceState == "brados=abc")
        #expect(context.traceparent == "00-\(traceId)-\(spanId)-01")

        #expect(TelemetryTraceContext.parse(traceparent: "00-\(String(repeating: "0", count: 32))-\(spanId)-01") == nil)
        #expect(TelemetryTraceContext.parse(traceparent: "00-\(traceId)-\(String(repeating: "0", count: 16))-01") == nil)
        #expect(TelemetryTraceContext.parse(traceparent: "01-\(traceId)-\(spanId)-01") == nil)
        #expect(TelemetryTraceContext.parse(traceparent: "00-\(traceId.uppercased())-\(spanId)-01") == nil)
        #expect(TelemetryTraceValidation.sanitizeTraceState("evil=value") == nil)
        #expect(TelemetryTraceValidation.sanitizeTraceState("brados=line\nbreak") == nil)
        #expect(TelemetryTraceValidation.sanitizeTraceState(String(repeating: "a", count: 513)) == nil)
    }

    @Test("Typed attributes enforce allowlisted keys and values")
    func attributesAllowlist() throws {
        let valid = TelemetryAttributes(
            httpRequestMethod: .post,
            httpRoute: "/api/dev/exercises/{id}",
            httpResponseStatusCode: 201,
            apiEnvironment: .dev,
            operation: .write,
            outcome: .success,
            dependency: .appCheck,
            target: .api,
            source: .ios,
            signal: .traces,
            reason: .network
        )
        let validated = try #require(valid.validated())
        let attributes = validated.otlpAttributes()
        let keys = attributes.map(\.key)
        #expect(keys == keys.sorted())
        #expect(keys.allSatisfy { TelemetryAttributeKey(rawValue: $0) != nil })
        #expect(attributes.first(where: { $0.key == "http.response.status_code" })?.value.intValue == "201")
        #expect(attributes.first(where: { $0.key == "http.route" })?.value.stringValue == "/api/dev/exercises/{id}")
        #expect(attributes.first(where: { $0.key == "error.type" }) == nil)

        #expect(TelemetryAttributes(httpRoute: "/api/dev/exercises/123").validated() == nil)
        #expect(TelemetryAttributes(httpRoute: "/api/dev/health?x=1").validated() == nil)
        #expect(TelemetryAttributes(httpResponseStatusCode: 99).validated() == nil)
        #expect(TelemetryAttributes(httpResponseStatusCode: 600).validated() == nil)

        let invalidJSON = Data("{\"http.route\":\"/api/dev/health?token=secret\"}".utf8)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(TelemetryAttributes.self, from: invalidJSON)
        }
    }

    @Test("Span, event, and metric names are service-scoped")
    func serviceNameAllowlists() {
        #expect(TelemetryNameAllowlist.isAllowedSpanName(.httpClientRequest, for: .ios))
        #expect(TelemetryNameAllowlist.isAllowedSpanName(.iosHealthSync, for: .ios))
        #expect(!TelemetryNameAllowlist.isAllowedSpanName(.watchWorkout, for: .ios))
        #expect(TelemetryNameAllowlist.isAllowedSpanName(.watchWorkout, for: .watch))
        #expect(TelemetryNameAllowlist.isAllowedSpanName(.watchRestTimer, for: .watch))
        #expect(!TelemetryNameAllowlist.isAllowedSpanName(.iosAppLaunch, for: .watch))

        #expect(TelemetryNameAllowlist.isAllowedEventName(.iosApiRequestCompleted, for: .ios))
        #expect(TelemetryNameAllowlist.isAllowedEventName(.telemetryExportFailed, for: .ios))
        #expect(TelemetryNameAllowlist.isAllowedEventName(.telemetryQueueDropped, for: .watch))
        #expect(!TelemetryNameAllowlist.isAllowedEventName(.watchWorkoutStarted, for: .ios))
        #expect(!TelemetryNameAllowlist.isAllowedEventName(.iosAppLaunch, for: .watch))

        #expect(TelemetryNameAllowlist.isAllowedMetricName(.bradIosApiRequests, for: .ios))
        #expect(TelemetryNameAllowlist.isAllowedMetricName(.bradTelemetryQueueDropped, for: .watch))
        #expect(!TelemetryNameAllowlist.isAllowedMetricName(.bradWatchWorkouts, for: .ios))
        #expect(!TelemetryNameAllowlist.isAllowedMetricName(.bradIosApiRequests, for: .watch))
    }

    @Test("Local QA and simulator resource attributes are excluded from hosted resources")
    func resourceAttributes() {
        let resource = TelemetryResourceAttributes(
            service: .ios,
            serviceVersion: "1.0.0+2",
            deploymentEnvironment: .qa,
            apiEnvironment: .dev,
            sdkName: "opentelemetry",
            sdkLanguage: "swift",
            sdkVersion: "2.6.0",
            qaSessionId: "qa-session-123",
            simulatorUDID: "SIM-UDID-123",
            simulatorName: "iPhone 17 Pro"
        )
        let localKeys = Set(resource.otlpAttributes(includeLocalOnly: true).map(\.key))
        #expect(localKeys.contains("service.name"))
        #expect(localKeys.contains("service.version"))
        #expect(localKeys.contains("deployment.environment.name"))
        #expect(localKeys.contains("brados.api.environment"))
        #expect(localKeys.contains("brad.qa.session_id"))
        #expect(localKeys.contains("simulator.udid"))
        #expect(localKeys.contains("simulator.name"))
        #expect(localKeys.contains("telemetry.sdk.name"))

        let hostedKeys = Set(resource.otlpAttributes(includeLocalOnly: false).map(\.key))
        #expect(!hostedKeys.contains("brad.qa.session_id"))
        #expect(!hostedKeys.contains("simulator.udid"))
        #expect(!hostedKeys.contains("simulator.name"))
        #expect(hostedKeys.contains("brados.api.environment"))

        let invalid = TelemetryResourceAttributes(
            service: .ios,
            serviceVersion: "bad version!",
            deploymentEnvironment: .development,
            apiEnvironment: nil,
            sdkName: "bad sdk",
            sdkLanguage: nil,
            sdkVersion: nil,
            qaSessionId: "INVALID QA",
            simulatorUDID: "bad udid!",
            simulatorName: "bad\nname"
        )
        let invalidKeys = Set(invalid.otlpAttributes(includeLocalOnly: true).map(\.key))
        #expect(!invalidKeys.contains("brad.qa.session_id"))
        #expect(!invalidKeys.contains("simulator.udid"))
        #expect(!invalidKeys.contains("simulator.name"))
        #expect(!invalidKeys.contains("telemetry.sdk.name"))
        #expect(invalid.otlpAttributes(includeLocalOnly: true).first(where: { $0.key == "service.version" })?.value.stringValue == "unknown")
    }

    @Test("OTLP payloads encode the strict contract shape")
    func otlpPayloadShape() throws {
        let traceId = String(repeating: "a", count: 32)
        let spanId = String(repeating: "b", count: 16)
        let resource = TelemetryResourceAttributes(
            service: .ios,
            serviceVersion: "1.0.0+2",
            deploymentEnvironment: .qa,
            apiEnvironment: .dev,
            sdkName: "opentelemetry",
            sdkLanguage: "swift",
            sdkVersion: "2.6.0",
            qaSessionId: "qa-1",
            simulatorUDID: "UDID-1",
            simulatorName: "iPhone 17 Pro"
        )
        let attributes = TelemetryAttributes(
            httpRequestMethod: .get,
            httpRoute: "/api/dev/workouts/{id}",
            httpResponseStatusCode: 200,
            apiEnvironment: .dev,
            operation: .request,
            outcome: .success,
            target: .api,
            source: .ios
        )
        let span = TelemetryOTLPSpan(
            traceId: traceId,
            spanId: spanId,
            traceState: "brados=test",
            parentSpanId: nil,
            flags: 1,
            name: TelemetrySpanName.httpClientRequest.rawValue,
            kind: TelemetrySpanKind.client.otlpCode,
            startTimeUnixNano: "1700000000000000000",
            endTimeUnixNano: "1700000000005000000",
            attributes: attributes.otlpAttributes(),
            events: [TelemetryOTLPSpanEvent(
                timeUnixNano: "1700000000001000000",
                name: TelemetryEventName.iosApiRequestCompleted.rawValue,
                attributes: attributes.otlpAttributes()
            )],
            links: [TelemetryOTLPSpanLink(
                traceId: traceId,
                spanId: String(repeating: "c", count: 16),
                traceState: "brados=link",
                attributes: []
            )],
            status: TelemetryOTLPSpanStatus(code: 1)
        )
        let tracesPayload = TelemetryOTLP.tracesPayload(
            spans: [span],
            resource: resource,
            scopeName: TelemetryService.ios.rawValue,
            scopeVersion: "1.0.0+2",
            includeLocalOnly: true
        )
        let tracesData = try TelemetryOTLP.encode(tracesPayload)
        let tracesJSON = try #require(JSONSerialization.jsonObject(with: tracesData) as? [String: Any])
        let resourceSpans = try #require(tracesJSON["resourceSpans"] as? [[String: Any]])
        let resourceObject = try #require(resourceSpans.first?["resource"] as? [String: Any])
        let resourceAttrs = try #require(resourceObject["attributes"] as? [[String: Any]])
        let serviceName = resourceAttrs.first(where: { $0["key"] as? String == "service.name" })
        let serviceValue = try #require(serviceName?["value"] as? [String: Any])
        #expect(serviceValue["stringValue"] as? String == "brad-os-ios")
        #expect(resourceAttrs.contains(where: { $0["key"] as? String == "brad.qa.session_id" }))

        let scopeSpans = try #require(resourceSpans.first?["scopeSpans"] as? [[String: Any]])
        let spans = try #require(scopeSpans.first?["spans"] as? [[String: Any]])
        let encodedSpan = try #require(spans.first)
        #expect(encodedSpan["name"] as? String == "http.client.request")
        #expect(encodedSpan["traceId"] as? String == traceId)
        #expect(encodedSpan["spanId"] as? String == spanId)
        #expect(encodedSpan["kind"] as? Int == 3)
        #expect(encodedSpan["startTimeUnixNano"] as? String == "1700000000000000000")
        #expect((encodedSpan["attributes"] as? [[String: Any]])?.contains(where: { $0["key"] as? String == "http.route" }) == true)
        #expect(!String(decoding: tracesData, as: UTF8.self).contains("secret"))

        let log = TelemetryOTLP.logRecord(
            event: .iosApiRequestCompleted,
            attributes: attributes,
            traceContext: TelemetryTraceContext(
                validatedTraceId: traceId,
                spanId: spanId,
                traceFlags: "01",
                traceState: nil
            ),
            time: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let logsData = try TelemetryOTLP.encode(TelemetryOTLP.logsPayload(
            records: [log],
            resource: resource,
            scopeName: TelemetryService.ios.rawValue,
            scopeVersion: "1.0.0+2",
            includeLocalOnly: false
        ))
        let logsJSON = try #require(JSONSerialization.jsonObject(with: logsData) as? [String: Any])
        let resourceLogs = try #require(logsJSON["resourceLogs"] as? [[String: Any]])
        let scopeLogs = try #require(resourceLogs.first?["scopeLogs"] as? [[String: Any]])
        let logRecords = try #require(scopeLogs.first?["logRecords"] as? [[String: Any]])
        let encodedLog = try #require(logRecords.first)
        let body = try #require(encodedLog["body"] as? [String: Any])
        #expect(body["stringValue"] as? String == "ios.api.request.completed")
        #expect(encodedLog["eventName"] as? String == "ios.api.request.completed")
        #expect(encodedLog["severityText"] as? String == "INFO")
        #expect(encodedLog["traceId"] as? String == traceId)
        #expect(encodedLog["spanId"] as? String == spanId)

        let counter = TelemetryOTLP.counterMetric(
            name: .bradIosApiRequests,
            value: 2,
            attributes: attributes,
            timeUnixNano: "1700000000000000000"
        )
        let duration = TelemetryOTLP.durationMetric(
            name: .bradIosApiRequests,
            durationMs: 12.5,
            attributes: attributes,
            timeUnixNano: "1700000000000000000"
        )
        let histogram = TelemetryOTLP.durationMetric(
            name: .bradApiRequestDuration,
            durationMs: 12.5,
            attributes: attributes,
            timeUnixNano: "1700000000000000000"
        )
        let metricsData = try TelemetryOTLP.encode(TelemetryOTLP.metricsPayload(
            metrics: [counter, duration, histogram],
            resource: resource,
            scopeName: TelemetryService.ios.rawValue,
            scopeVersion: "1.0.0+2",
            includeLocalOnly: false
        ))
        let metricsJSON = try #require(JSONSerialization.jsonObject(with: metricsData) as? [String: Any])
        let resourceMetrics = try #require(metricsJSON["resourceMetrics"] as? [[String: Any]])
        let scopeMetrics = try #require(resourceMetrics.first?["scopeMetrics"] as? [[String: Any]])
        let metrics = try #require(scopeMetrics.first?["metrics"] as? [[String: Any]])
        #expect(metrics.count == 3)
        let encodedCounter = try #require(metrics.first(where: { $0["name"] as? String == "brad.ios.api.requests" && $0["sum"] != nil }))
        #expect(encodedCounter["unit"] as? String == "1")
        #expect(encodedCounter["description"] == nil)
        let sum = try #require(encodedCounter["sum"] as? [String: Any])
        #expect(sum["isMonotonic"] as? Bool == true)
        let sumPoints = try #require(sum["dataPoints"] as? [[String: Any]])
        #expect(sumPoints.first?["asInt"] as? String == "2")
        let encodedDuration = try #require(metrics.first(where: { $0["name"] as? String == "brad.ios.api.requests" && ($0["sum"] as? [String: Any])?["isMonotonic"] as? Bool == false }))
        let durationSum = try #require(encodedDuration["sum"] as? [String: Any])
        let durationPoints = try #require(durationSum["dataPoints"] as? [[String: Any]])
        #expect(durationPoints.first?["asDouble"] as? Double == 12.5)
        let encodedHistogram = try #require(metrics.first(where: { $0["name"] as? String == "brad.api.request.duration" }))
        #expect(encodedHistogram["unit"] as? String == "ms")
        #expect(encodedHistogram["histogram"] != nil)
    }

    @Test("Bounded queue enforces limits, expiry, backoff, and retries")
    func boundedQueue() throws {
        var nowMs: Int64 = 1_000
        let configuration = TelemetryQueueConfiguration(
            maxBatches: 2,
            maxBytes: 1_024,
            ttlMs: 1_000,
            maxAttempts: 2,
            backoffBaseMs: 100,
            maxBackoffMs: 200,
            requestTimeoutSeconds: 1,
            batchMaxRecords: 10,
            batchMaxBytes: 512
        )
        let queue = TelemetryBoundedQueue(configuration: configuration, nowMs: { nowMs })
        let payload = Data("payload".utf8)
        #expect(queue.enqueue(signal: .traces, surface: .ios, payload: payload, recordCount: 1))
        #expect(queue.enqueue(signal: .logs, surface: .ios, payload: payload, recordCount: 1))
        #expect(queue.enqueue(signal: .metrics, surface: .ios, payload: payload, recordCount: 1))
        let dropsAfterFull = queue.drainDrops()
        #expect(dropsAfterFull.first?.reason == .queueFull)
        #expect(queue.currentStats.dropped == 1)

        let first = try #require(queue.nextReadyBatch())
        #expect(first.signal == .logs)
        queue.complete(first, result: .retryable(.network))
        #expect(queue.nextReadyBatch() == nil)
        nowMs += 100
        let retried = try #require(queue.nextReadyBatch())
        #expect(retried.attempts == 1)
        queue.complete(retried, result: .retryable(.network))
        #expect(queue.drainDrops().first?.reason == .network)
        #expect(queue.currentStats.dropped == 2)

        nowMs += 1_000
        #expect(queue.nextReadyBatch() == nil)
        #expect(queue.drainDrops().contains(where: { $0.reason == .expired }))
        #expect(!queue.enqueue(signal: .traces, surface: .ios, payload: Data(), recordCount: 1))
        #expect(queue.drainDrops().first?.reason == .invalidPayload)
    }
}
