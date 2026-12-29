import Foundation
import Testing
@testable import Brad_OS

@Suite("Telemetry exporter", .serialized)
struct TelemetryExporterTests {
    private final class FakeTelemetryTransport: TelemetryTransport {
        struct Sent {
            let signal: TelemetrySignal
            let surface: TelemetrySurface
            let payload: Data
        }

        private let lock = NSLock()
        private var results: [TelemetryTransportResult]
        private var records: [Sent] = []

        init(results: [TelemetryTransportResult] = [.success]) {
            self.results = results
        }

        var sent: [Sent] { lock.withLock { records } }

        func send(
            signal: TelemetrySignal,
            surface: TelemetrySurface,
            payload: Data,
            completion: @escaping (TelemetryTransportResult) -> Void
        ) {
            let result: TelemetryTransportResult = lock.withLock {
                records.append(Sent(signal: signal, surface: surface, payload: payload))
                return results.isEmpty ? .success : results.removeFirst()
            }
            completion(result)
        }
    }

    private let devAPI = URL(string: "https://brad-os.web.app/api/dev")!
    private let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

    private func localConfiguration() -> TelemetryRuntimeConfiguration {
        TelemetryRuntimeResolver.resolve(TelemetryRuntimeResolutionInput(
            environment: [
                "BRAD_OS_TELEMETRY_ENABLED": "1",
                "BRAD_OS_QA_ID": "qa-local",
                "SIMULATOR_UDID": "SIM-UDID-1",
                "SIMULATOR_DEVICE_NAME": "iPhone 17 Pro"
            ],
            hostedTelemetryEnabled: false,
            apiBaseURL: devAPI,
            serviceVersion: "1.0.0+2",
            isSimulator: true,
            isSyntheticQA: false,
            isDebugBuild: true,
            isFactoryBuild: false
        ))
    }

    private func hostedConfiguration() -> TelemetryRuntimeConfiguration {
        TelemetryRuntimeResolver.resolve(TelemetryRuntimeResolutionInput(
            environment: [:],
            hostedTelemetryEnabled: true,
            apiBaseURL: devAPI,
            serviceVersion: "1.0.0+2",
            isSimulator: false,
            isSyntheticQA: false,
            isDebugBuild: false,
            isFactoryBuild: false
        ))
    }

    private func flush(_ exporter: TelemetryExporter) async {
        await withCheckedContinuation { continuation in
            exporter.flush { continuation.resume() }
        }
    }

    @Test("Enqueue and flush sends payloads and updates stats")
    func enqueueAndFlush() async {
        let transport = FakeTelemetryTransport(results: [.success])
        let exporter = TelemetryExporter(
            configuration: localConfiguration(),
            surface: .ios,
            transport: transport,
            autoFlushDelay: 3_600
        )
        #expect(exporter.enqueue(signal: .traces, payload: Data("trace".utf8), recordCount: 1))
        await flush(exporter)
        #expect(transport.sent.count == 1)
        #expect(transport.sent.first?.signal == .traces)
        #expect(transport.sent.first?.surface == .ios)
        #expect(exporter.snapshotStats().exported == 1)
        #expect(exporter.snapshotStats().queuedBatches == 0)
    }

    @Test("A client count is exported as a delta OTLP metric")
    func countProducesOTLP() async throws {
        let transport = FakeTelemetryTransport()
        let exporter = TelemetryExporter(
            configuration: localConfiguration(),
            surface: .ios,
            transport: transport,
            now: { fixedNow },
            autoFlushDelay: 3_600
        )
        exporter.count(.bradIosApiRequests, value: 3, attributes: TelemetryAttributes(operation: .request))
        await flush(exporter)
        let metric = try #require(transport.sent.first)
        #expect(metric.signal == .metrics)
        let json = try #require(JSONSerialization.jsonObject(with: metric.payload) as? [String: Any])
        let resources = try #require(json["resourceMetrics"] as? [[String: Any]])
        let scopes = try #require(resources.first?["scopeMetrics"] as? [[String: Any]])
        let metrics = try #require(scopes.first?["metrics"] as? [[String: Any]])
        #expect(metrics.first?["name"] as? String == "brad.ios.api.requests")
        let sum = try #require(metrics.first?["sum"] as? [String: Any])
        #expect(sum["aggregationTemporality"] as? Int == 1)
        let points = try #require(sum["dataPoints"] as? [[String: Any]])
        #expect(points.first?["asInt"] as? String == "3")
    }

    @Test("Telemetry intake never follows redirects")
    func telemetryRejectsRedirects() throws {
        let intake = try #require(URL(string: "https://brad-os.web.app/api/prod/telemetry/ios/v1/metrics"))
        let external = try #require(URL(string: "https://example.com/collect"))
        let response = try #require(HTTPURLResponse(url: intake, statusCode: 302, httpVersion: nil, headerFields: nil))
        let session = APIClient.makeTelemetrySession(timeout: 1)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: intake)
        let redirect = URLRequest(url: external)
        var followedRequest: URLRequest? = redirect
        TelemetryExportRedirectDelegate().urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: redirect
        ) { followedRequest = $0 }
        #expect(followedRequest == nil)
    }

    @Test("Disconnected queue retries and reports export failures")
    func disconnectedRetryAndDiagnostics() async throws {
        let transport = FakeTelemetryTransport(results: [
            .retryable(.network),
            .success,
            .success,
            .success
        ])
        let exporter = TelemetryExporter(
            configuration: localConfiguration(),
            surface: .ios,
            transport: transport,
            autoFlushDelay: 3_600
        )
        #expect(exporter.enqueue(signal: .logs, payload: Data("log".utf8), recordCount: 1))
        await flush(exporter)
        #expect(transport.sent.count == 2)
        #expect(exporter.snapshotStats().exported == 1)
        #expect(exporter.snapshotStats().exportFailures == 1)

        await flush(exporter)
        #expect(transport.sent.count == 4)
        let logs = try #require(transport.sent.dropFirst(2).first(where: { $0.signal == .logs }))
        let logsJSON = try #require(JSONSerialization.jsonObject(with: logs.payload) as? [String: Any])
        let resourceLogs = try #require(logsJSON["resourceLogs"] as? [[String: Any]])
        let scopeLogs = try #require(resourceLogs.first?["scopeLogs"] as? [[String: Any]])
        let logRecords = try #require(scopeLogs.first?["logRecords"] as? [[String: Any]])
        let record = try #require(logRecords.first)
        let body = try #require(record["body"] as? [String: Any])
        #expect(body["stringValue"] as? String == "telemetry.export.failed")
        #expect(record["severityText"] as? String == "ERROR")
        let attributes = try #require(record["attributes"] as? [[String: Any]])
        #expect(attributes.contains(where: { $0["key"] as? String == "brados.reason" }))

        let metrics = try #require(transport.sent.dropFirst(2).first(where: { $0.signal == .metrics }))
        let metricsJSON = try #require(JSONSerialization.jsonObject(with: metrics.payload) as? [String: Any])
        let resourceMetrics = try #require(metricsJSON["resourceMetrics"] as? [[String: Any]])
        let scopeMetrics = try #require(resourceMetrics.first?["scopeMetrics"] as? [[String: Any]])
        let metricRecords = try #require(scopeMetrics.first?["metrics"] as? [[String: Any]])
        #expect(metricRecords.contains(where: { $0["name"] as? String == "brad.telemetry.export.failures" }))
    }

    @Test("Queue full drops are reported through queue-drop diagnostics")
    func queueFullDiagnostics() async throws {
        let transport = FakeTelemetryTransport(results: [.success, .success, .success])
        let exporter = TelemetryExporter(
            configuration: localConfiguration(),
            surface: .ios,
            transport: transport,
            queueConfiguration: TelemetryQueueConfiguration(maxBatches: 1, maxBytes: 1_024),
            autoFlushDelay: 3_600
        )
        #expect(exporter.enqueue(signal: .traces, payload: Data("first".utf8), recordCount: 1))
        #expect(exporter.enqueue(signal: .logs, payload: Data("second".utf8), recordCount: 1))
        await flush(exporter)
        let logs = try #require(transport.sent.first(where: { $0.signal == .logs && String(decoding: $0.payload, as: UTF8.self).contains("telemetry.queue.dropped") }))
        let logsJSON = try #require(JSONSerialization.jsonObject(with: logs.payload) as? [String: Any])
        let resourceLogs = try #require(logsJSON["resourceLogs"] as? [[String: Any]])
        let scopeLogs = try #require(resourceLogs.first?["scopeLogs"] as? [[String: Any]])
        let logRecords = try #require(scopeLogs.first?["logRecords"] as? [[String: Any]])
        let attributes = try #require(logRecords.first?["attributes"] as? [[String: Any]])
        let reason = attributes.first(where: { $0["key"] as? String == "brados.reason" })
        #expect((reason?["value"] as? [String: Any])?["stringValue"] as? String == "queue_full")
        #expect(transport.sent.contains(where: { $0.signal == .metrics && String(decoding: $0.payload, as: UTF8.self).contains("brad.telemetry.queue.dropped") }))
    }

    @Test("Expired queue entries are dropped and reported on the next flush")
    func expiredDiagnostics() async throws {
        var now = fixedNow
        let transport = FakeTelemetryTransport(results: [.success, .success, .success])
        let exporter = TelemetryExporter(
            configuration: localConfiguration(),
            surface: .ios,
            transport: transport,
            queueConfiguration: TelemetryQueueConfiguration(ttlMs: 1_000),
            now: { now },
            autoFlushDelay: 3_600
        )
        #expect(exporter.enqueue(signal: .metrics, payload: Data("metric".utf8), recordCount: 1))
        now = now.addingTimeInterval(5)
        await flush(exporter)
        await flush(exporter)
        #expect(transport.sent.contains(where: { $0.signal == .logs && String(decoding: $0.payload, as: UTF8.self).contains("telemetry.queue.dropped") }))
        #expect(transport.sent.contains(where: { $0.signal == .metrics && String(decoding: $0.payload, as: UTF8.self).contains("brad.telemetry.queue.dropped") }))
    }

    @Test("Hosted transport adds App Check and uses intake paths; local uses loopback")
    func transportEndpointsAndAppCheck() async throws {
        defer { MockURLProtocol.reset() }
        let lock = NSLock()
        var captured: [URLRequest] = []
        MockURLProtocol.setHandler(forPathPrefix: "/") { request in
            lock.withLock { captured.append(request) }
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
                throw URLError(.badServerResponse)
            }
            return (response, Data("{}".utf8))
        }
        let session = URLSession(configuration: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MockURLProtocol.self]
            return configuration
        }())
        let hosted = hostedConfiguration()
        let hostedTransport = URLSessionTelemetryTransport(
            configuration: hosted,
            appCheckTokenProvider: { "app-check-token" },
            session: session
        )
        await withCheckedContinuation { continuation in
            hostedTransport.send(signal: .traces, surface: .ios, payload: Data("{}".utf8)) { result in
                #expect(result == .success)
                continuation.resume()
            }
        }
        await withCheckedContinuation { continuation in
            hostedTransport.send(signal: .logs, surface: .watch, payload: Data("{}".utf8)) { result in
                #expect(result == .success)
                continuation.resume()
            }
        }
        let local = localConfiguration()
        let localTransport = URLSessionTelemetryTransport(configuration: local, session: session)
        await withCheckedContinuation { continuation in
            localTransport.send(signal: .metrics, surface: .ios, payload: Data("{}".utf8)) { result in
                #expect(result == .success)
                continuation.resume()
            }
        }
        let requests = lock.withLock { captured }
        #expect(requests.count == 3)
        #expect(requests[0].url?.path == "/api/dev/telemetry/ios/v1/traces")
        #expect(requests[0].value(forHTTPHeaderField: "X-Firebase-AppCheck") == "app-check-token")
        #expect(requests[0].value(forHTTPHeaderField: "traceparent") == nil)
        #expect(requests[1].url?.path == "/api/dev/telemetry/watch/v1/logs")
        #expect(requests[1].value(forHTTPHeaderField: "X-Firebase-AppCheck") == "app-check-token")
        #expect(requests[2].url?.path == "/v1/metrics")
        #expect(requests[2].value(forHTTPHeaderField: "X-Firebase-AppCheck") == nil)
    }

    @Test("Transport status mapping separates retryable and permanent failures")
    func transportStatusMapping() {
        #expect(URLSessionTelemetryTransport.mapStatusCode(200) == .success)
        #expect(URLSessionTelemetryTransport.mapStatusCode(408) == .retryable(.timeout))
        #expect(URLSessionTelemetryTransport.mapStatusCode(429) == .retryable(.http4xx))
        #expect(URLSessionTelemetryTransport.mapStatusCode(503) == .retryable(.http5xx))
        #expect(URLSessionTelemetryTransport.mapStatusCode(400) == .permanent(.http4xx))
        #expect(URLSessionTelemetryTransport.mapStatusCode(403) == .permanent(.http4xx))
        #expect(URLSessionTelemetryTransport.mapStatusCode(302) == .permanent(.network))
    }

    @Test("Watch batch relay preserves identity, timing, links, and watch service")
    func watchBatchRelay() async throws {
        let nowNanos = Int64(fixedNow.timeIntervalSince1970 * 1_000_000_000)
        let traceId = String(repeating: "a", count: 32)
        let spanId = String(repeating: "b", count: 16)
        let parentId = String(repeating: "c", count: 16)
        let linkTraceId = String(repeating: "d", count: 32)
        let linkSpanId = String(repeating: "e", count: 16)
        let batch = WatchTelemetryBatch(
            version: WatchTelemetryBatch.currentVersion,
            service: .watch,
            sentAtUnixNano: String(nowNanos),
            expiresAtUnixNano: String(nowNanos + 60_000_000_000),
            simulatorUDID: "WATCH-SIM-1",
            simulatorName: "Apple Watch Series 11",
            spans: [WatchTelemetrySpanRecord(
                name: .watchWorkout,
                kind: .internal,
                traceId: traceId,
                spanId: spanId,
                parentSpanId: parentId,
                traceState: "brados=watch",
                flags: 1,
                startTimeUnixNano: String(nowNanos - 2_000_000_000),
                endTimeUnixNano: String(nowNanos),
                attributes: TelemetryAttributes(operation: .start, outcome: .success, target: .watch, source: .watch),
                events: [WatchTelemetrySpanEvent(
                    timeUnixNano: String(nowNanos - 1_000_000_000),
                    name: .watchWorkoutStarted,
                    attributes: TelemetryAttributes(operation: .start, outcome: .success, target: .watch, source: .watch)
                )],
                links: [WatchTelemetrySpanLink(
                    traceId: linkTraceId,
                    spanId: linkSpanId,
                    traceState: "brados=link",
                    attributes: TelemetryAttributes(operation: .sync, target: .watch, source: .watch)
                )],
                statusCode: 1
            )],
            logs: [WatchTelemetryLogRecord(
                timeUnixNano: String(nowNanos - 500_000_000),
                severityText: "INFO",
                eventName: .watchConnectivityFailed,
                attributes: TelemetryAttributes(operation: .delivery, outcome: .error, errorType: .network, dependency: .watchConnectivity, target: .iphone, source: .watchConnectivity),
                traceId: traceId,
                spanId: spanId,
                flags: 1
            )],
            metrics: [WatchTelemetryMetricRecord(
                timeUnixNano: String(nowNanos - 500_000_000),
                name: .bradWatchWorkouts,
                kind: .count,
                value: 1,
                attributes: TelemetryAttributes(operation: .start, outcome: .success, target: .watch, source: .watch)
            )]
        )
        let data = try TelemetryOTLP.encode(batch)
        let transport = FakeTelemetryTransport(results: [.success, .success, .success])
        let configuration = localConfiguration()
        let exporter = TelemetryExporter(
            configuration: configuration,
            surface: .watch,
            transport: transport,
            autoFlushDelay: 3_600
        )
        TelemetryBootstrap.relayWatchTelemetry(
            data,
            configuration: configuration,
            exporter: exporter,
            now: fixedNow
        )
        await flush(exporter)
        #expect(transport.sent.map(\.signal) == [.traces, .logs, .metrics])

        let tracesJSON = try #require(JSONSerialization.jsonObject(with: transport.sent[0].payload) as? [String: Any])
        let resourceSpans = try #require(tracesJSON["resourceSpans"] as? [[String: Any]])
        let resourceAttrs = try #require((resourceSpans.first?["resource"] as? [String: Any])?["attributes"] as? [[String: Any]])
        func resourceString(_ key: String) -> String? {
            guard let attribute = resourceAttrs.first(where: { $0["key"] as? String == key }),
                  let value = attribute["value"] as? [String: Any] else {
                return nil
            }
            return value["stringValue"] as? String
        }
        #expect(resourceString("service.name") == "brad-os-watch")
        #expect(resourceString("deployment.environment.name") == "qa")
        #expect(resourceAttrs.contains(where: { $0["key"] as? String == "brad.qa.session_id" }))
        #expect(resourceString("simulator.udid") == "WATCH-SIM-1")
        #expect(resourceString("simulator.name") == "Apple Watch Series 11")
        let scopeSpans = try #require(resourceSpans.first?["scopeSpans"] as? [[String: Any]])
        let scope = try #require(scopeSpans.first?["scope"] as? [String: Any])
        #expect(scope["name"] as? String == "brad-os-watch")
        let spans = try #require(scopeSpans.first?["spans"] as? [[String: Any]])
        let span = try #require(spans.first)
        #expect(span["traceId"] as? String == traceId)
        #expect(span["spanId"] as? String == spanId)
        #expect(span["parentSpanId"] as? String == parentId)
        #expect(span["traceState"] as? String == "brados=watch")
        #expect(span["startTimeUnixNano"] as? String == String(nowNanos - 2_000_000_000))
        #expect(span["endTimeUnixNano"] as? String == String(nowNanos))
        #expect(span["flags"] as? Int == 1)
        #expect((span["events"] as? [[String: Any]])?.first?["name"] as? String == "watch.workout.started")
        let links = try #require(span["links"] as? [[String: Any]])
        #expect(links.first?["traceId"] as? String == linkTraceId)
        #expect(links.first?["spanId"] as? String == linkSpanId)

        let logsJSON = try #require(JSONSerialization.jsonObject(with: transport.sent[1].payload) as? [String: Any])
        let resourceLogs = try #require(logsJSON["resourceLogs"] as? [[String: Any]])
        let logRecords = try #require((resourceLogs.first?["scopeLogs"] as? [[String: Any]])?.first?["logRecords"] as? [[String: Any]])
        let logRecord = try #require(logRecords.first)
        #expect((logRecord["body"] as? [String: Any])?["stringValue"] as? String == "watch.connectivity.failed")
        #expect(logRecord["traceId"] as? String == traceId)
        #expect(logRecord["spanId"] as? String == spanId)

        let metricsJSON = try #require(JSONSerialization.jsonObject(with: transport.sent[2].payload) as? [String: Any])
        let resourceMetrics = try #require(metricsJSON["resourceMetrics"] as? [[String: Any]])
        let metrics = try #require((resourceMetrics.first?["scopeMetrics"] as? [[String: Any]])?.first?["metrics"] as? [[String: Any]])
        let metric = try #require(metrics.first)
        #expect(metric["name"] as? String == "brad.watch.workouts")
        let sum = try #require(metric["sum"] as? [String: Any])
        let points = try #require(sum["dataPoints"] as? [[String: Any]])
        #expect(points.first?["asInt"] as? String == "1")
    }

    @Test("Watch batch validation rejects expired, wrong-service, and invalid records")
    func watchBatchValidation() throws {
        let nowNanos = Int64(fixedNow.timeIntervalSince1970 * 1_000_000_000)
        let traceId = String(repeating: "a", count: 32)
        let spanId = String(repeating: "b", count: 16)
        func makeBatch(
            version: Int = WatchTelemetryBatch.currentVersion,
            service: TelemetryService = .watch,
            sentAt: String? = nil,
            expiresAt: String? = nil,
            spans: [WatchTelemetrySpanRecord]? = nil,
            metrics: [WatchTelemetryMetricRecord]? = nil
        ) -> WatchTelemetryBatch {
            WatchTelemetryBatch(
                version: version,
                service: service,
                sentAtUnixNano: sentAt ?? String(nowNanos),
                expiresAtUnixNano: expiresAt ?? String(nowNanos + 60_000_000_000),
                simulatorUDID: nil,
                simulatorName: nil,
                spans: spans ?? [WatchTelemetrySpanRecord(
                    name: .watchWorkout,
                    kind: .internal,
                    traceId: traceId,
                    spanId: spanId,
                    parentSpanId: nil,
                    traceState: nil,
                    flags: 1,
                    startTimeUnixNano: String(nowNanos - 1_000_000_000),
                    endTimeUnixNano: String(nowNanos),
                    attributes: TelemetryAttributes(operation: .start, target: .watch, source: .watch),
                    events: [],
                    links: [],
                    statusCode: 1
                )],
                logs: [],
                metrics: metrics ?? [WatchTelemetryMetricRecord(
                    timeUnixNano: String(nowNanos),
                    name: .bradWatchWorkouts,
                    kind: .count,
                    value: 1,
                    attributes: TelemetryAttributes(operation: .start, target: .watch, source: .watch)
                )]
            )
        }
        func decode(_ batch: WatchTelemetryBatch) throws -> WatchTelemetryBatch? {
            let data = try TelemetryOTLP.encode(batch)
            return WatchTelemetryBatch.decode(from: data, nowUnixNano: nowNanos)
        }

        let validBatch = try decode(makeBatch())
        #expect(validBatch != nil)
        let expired = try decode(makeBatch(expiresAt: String(nowNanos - 1)))
        let unsupportedVersion = try decode(makeBatch(version: 2))
        let wrongService = try decode(makeBatch(service: .ios))
        #expect(expired == nil)
        #expect(unsupportedVersion == nil)
        #expect(wrongService == nil)

        let badSpan = makeBatch().spans[0]
        let iosSpan = WatchTelemetrySpanRecord(
            name: .iosAppLaunch,
            kind: badSpan.kind,
            traceId: badSpan.traceId,
            spanId: badSpan.spanId,
            parentSpanId: nil,
            traceState: nil,
            flags: 1,
            startTimeUnixNano: badSpan.startTimeUnixNano,
            endTimeUnixNano: badSpan.endTimeUnixNano,
            attributes: badSpan.attributes,
            events: [],
            links: [],
            statusCode: 1
        )
        let iosSpanBatch = try decode(makeBatch(spans: [iosSpan]))
        #expect(iosSpanBatch == nil)

        let badMetric = WatchTelemetryMetricRecord(
            timeUnixNano: String(nowNanos),
            name: .bradIosApiRequests,
            kind: .count,
            value: 1,
            attributes: TelemetryAttributes(operation: .start, target: .watch, source: .watch)
        )
        let badMetricBatch = try decode(makeBatch(metrics: [badMetric]))
        #expect(badMetricBatch == nil)

        let invalidRouteSpan = WatchTelemetrySpanRecord(
            name: .watchWorkout,
            kind: badSpan.kind,
            traceId: badSpan.traceId,
            spanId: badSpan.spanId,
            parentSpanId: nil,
            traceState: nil,
            flags: 1,
            startTimeUnixNano: badSpan.startTimeUnixNano,
            endTimeUnixNano: badSpan.endTimeUnixNano,
            attributes: TelemetryAttributes(httpRoute: "/api/dev/health?token=secret"),
            events: [],
            links: [],
            statusCode: 1
        )
        let invalidRouteBatch = try decode(makeBatch(spans: [invalidRouteSpan]))
        #expect(invalidRouteBatch == nil)

        let tooLarge = Data(repeating: 1, count: WatchTelemetryBatch.maxEncodedBytes + 1)
        #expect(WatchTelemetryBatch.decode(from: tooLarge, nowUnixNano: nowNanos) == nil)
    }

    @Test("Invalid watch relay payloads record queue-drop diagnostics")
    func watchRelayInvalidPayload() async throws {
        let transport = FakeTelemetryTransport(results: [.success, .success])
        let configuration = localConfiguration()
        let exporter = TelemetryExporter(
            configuration: configuration,
            surface: .watch,
            transport: transport,
            autoFlushDelay: 3_600
        )
        TelemetryBootstrap.relayWatchTelemetry(
            Data("not-json".utf8),
            configuration: configuration,
            exporter: exporter,
            now: fixedNow
        )
        await flush(exporter)
        #expect(transport.sent.contains(where: { $0.signal == .logs && String(decoding: $0.payload, as: UTF8.self).contains("telemetry.queue.dropped") }))
    }
}
