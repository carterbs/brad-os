import Foundation

struct TelemetryExporterStats: Equatable, Sendable {
    let enqueued: Int
    let exported: Int
    let dropped: Int
    let exportFailures: Int
    let queuedBatches: Int
    let queuedBytes: Int
}

protocol TelemetryTransport: AnyObject {
    func send(
        signal: TelemetrySignal,
        surface: TelemetrySurface,
        payload: Data,
        completion: @escaping (TelemetryTransportResult) -> Void
    )
}

final class URLSessionTelemetryTransport: TelemetryTransport {
    typealias AppCheckTokenProvider = () async throws -> String?

    private let configuration: TelemetryRuntimeConfiguration
    private let appCheckTokenProvider: AppCheckTokenProvider
    private let session: APIClient.TelemetrySession
    private let timeout: TimeInterval

    init(
        configuration: TelemetryRuntimeConfiguration,
        timeout: TimeInterval = 5,
        appCheckTokenProvider: @escaping AppCheckTokenProvider = { nil },
        session: APIClient.TelemetrySession? = nil
    ) {
        self.configuration = configuration
        self.timeout = timeout
        self.appCheckTokenProvider = appCheckTokenProvider
        self.session = session ?? APIClient.makeTelemetrySession(timeout: timeout)
    }

    func send(
        signal: TelemetrySignal,
        surface: TelemetrySurface,
        payload: Data,
        completion: @escaping (TelemetryTransportResult) -> Void
    ) {
        guard let endpoint = TelemetryEndpointResolver.endpoint(
            configuration: configuration,
            signal: signal,
            surface: surface
        ) else {
            completion(.permanent(.configuration))
            return
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = payload
        guard configuration.isHosted else {
            perform(request, completion: completion)
            return
        }
        let baseRequest = request
        Task { [weak self] in
            guard let self else { return }
            do {
                guard let token = try await self.appCheckTokenProvider(), !token.isEmpty else {
                    completion(.permanent(.configuration))
                    return
                }
                var authorized = baseRequest
                authorized.setValue(token, forHTTPHeaderField: "X-Firebase-AppCheck")
                self.perform(authorized, completion: completion)
            } catch {
                completion(self.mapError(error))
            }
        }
    }

    private func perform(
        _ request: URLRequest,
        completion: @escaping (TelemetryTransportResult) -> Void
    ) {
        session.dataTask(with: request) { [weak self] _, response, error in
            if let error {
                completion(self?.mapError(error) ?? .retryable(.network))
                return
            }
            guard let httpResponse = response as? HTTPURLResponse else {
                completion(.retryable(.network))
                return
            }
            completion(Self.mapStatusCode(httpResponse.statusCode))
        }.resume()
    }

    private func mapError(_ error: Error) -> TelemetryTransportResult {
        guard let urlError = error as? URLError else {
            return .retryable(.network)
        }
        switch urlError.code {
        case .timedOut:
            return .retryable(.timeout)
        case .cancelled:
            return .permanent(.network)
        default:
            return .retryable(.network)
        }
    }

    static func mapStatusCode(_ statusCode: Int) -> TelemetryTransportResult {
        switch statusCode {
        case 200...299:
            return .success
        case 408:
            return .retryable(.timeout)
        case 429:
            return .retryable(.http4xx)
        case 400...499:
            return .permanent(.http4xx)
        case 500...599:
            return .retryable(.http5xx)
        default:
            return .permanent(.network)
        }
    }
}

final class TelemetryExporter {
    private struct ExportFailure {
        let signal: TelemetrySignal
        let reason: TelemetryDropReason
    }

    private let configuration: TelemetryRuntimeConfiguration
    private let surface: TelemetrySurface
    private let service: TelemetryService
    private let transport: TelemetryTransport
    private let boundedQueue: TelemetryBoundedQueue
    private let serialQueue = DispatchQueue(label: "com.bradcarter.brad-os.telemetry.exporter")
    private let now: () -> Date
    private let autoFlushDelay: TimeInterval
    private var isDraining = false
    private var isShuttingDown = false
    private var scheduledDrain: DispatchWorkItem?
    private var pendingCompletions: [() -> Void] = []
    private var pendingDiagnostics: [TelemetryQueueDrop] = []
    private var pendingExportFailures: [ExportFailure] = []
    private var exportFailureCount = 0

    init(
        configuration: TelemetryRuntimeConfiguration,
        surface: TelemetrySurface,
        transport: TelemetryTransport,
        queueConfiguration: TelemetryQueueConfiguration = TelemetryQueueConfiguration(),
        now: @escaping () -> Date = Date.init,
        autoFlushDelay: TimeInterval = 0.5
    ) {
        self.configuration = configuration
        self.surface = surface
        self.service = surface == .watch ? .watch : .ios
        self.transport = transport
        self.now = now
        self.autoFlushDelay = autoFlushDelay
        self.boundedQueue = TelemetryBoundedQueue(
            configuration: queueConfiguration,
            nowMs: { Int64(now().timeIntervalSince1970 * 1000) }
        )
    }

    func count(_ name: TelemetryMetricName, value: Int, attributes: TelemetryAttributes) {
        enqueueMetric(name, attributes: attributes) { validated, timestamp in
            TelemetryOTLP.counterMetric(name: name, value: value, attributes: validated, timeUnixNano: timestamp)
        }
    }

    func recordDuration(_ name: TelemetryMetricName, durationMs: Double, attributes: TelemetryAttributes) {
        guard durationMs.isFinite else {
            recordQueueDrop(signal: .metrics, reason: .invalidPayload)
            return
        }
        enqueueMetric(name, attributes: attributes) { validated, timestamp in
            TelemetryOTLP.durationMetric(name: name, durationMs: durationMs, attributes: validated, timeUnixNano: timestamp)
        }
    }

    private func enqueueMetric(
        _ name: TelemetryMetricName,
        attributes: TelemetryAttributes,
        makeMetric: (TelemetryAttributes, String) -> TelemetryOTLPMetric
    ) {
        guard TelemetryNameAllowlist.isAllowedMetricName(name, for: service),
              let validated = attributes.validated() else {
            recordQueueDrop(signal: .metrics, reason: .invalidPayload)
            return
        }
        let metric = makeMetric(validated, TelemetryOTLP.unixNano(now()))
        let payload = TelemetryOTLP.metricsPayload(
            metrics: [metric],
            resource: configuration.resourceAttributes(for: service),
            scopeName: service.rawValue,
            scopeVersion: configuration.serviceVersion,
            includeLocalOnly: configuration.isLocal
        )
        guard let data = try? TelemetryOTLP.encode(payload) else {
            recordQueueDrop(signal: .metrics, reason: .invalidPayload)
            return
        }
        enqueue(signal: .metrics, payload: data, recordCount: 1)
    }

    @discardableResult
    func enqueue(
        signal: TelemetrySignal,
        payload: Data,
        recordCount: Int,
        kind: TelemetryBatchKind = .data
    ) -> Bool {
        serialQueue.sync {
            guard !isShuttingDown else { return false }
            let accepted = boundedQueue.enqueue(
                signal: signal,
                surface: surface,
                payload: payload,
                recordCount: recordCount,
                kind: kind
            )
            collectDropsLocked()
            if accepted, kind == .data {
                scheduleDrainLocked()
            }
            return accepted
        }
    }

    func recordQueueDrop(signal: TelemetrySignal, reason: TelemetryDropReason) {
        serialQueue.sync {
            pendingDiagnostics.append(
                TelemetryQueueDrop(signal: signal, surface: surface, reason: reason, kind: .data)
            )
            scheduleDrainLocked()
        }
    }

    func flush(completion: (() -> Void)? = nil) {
        serialQueue.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            if let completion { self.pendingCompletions.append(completion) }
            self.cancelScheduledDrainLocked()
            self.drainLocked(force: true)
        }
    }

    func shutdown(completion: (() -> Void)? = nil) {
        serialQueue.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            self.isShuttingDown = true
            self.cancelScheduledDrainLocked()
            if let completion { self.pendingCompletions.append(completion) }
            self.drainLocked(force: true)
        }
    }

    func snapshotStats() -> TelemetryExporterStats {
        serialQueue.sync {
            let queueStats = boundedQueue.currentStats
            return TelemetryExporterStats(
                enqueued: queueStats.enqueued,
                exported: queueStats.exported,
                dropped: queueStats.dropped,
                exportFailures: exportFailureCount,
                queuedBatches: queueStats.queuedBatches,
                queuedBytes: queueStats.queuedBytes
            )
        }
    }

    private func drainLocked(force: Bool) {
        guard !isDraining else { return }
        isDraining = true
        sendDiagnosticsLocked { [weak self] in
            self?.sendNextBatchLocked(force: force)
        }
    }

    private func sendDiagnosticsLocked(completion: @escaping () -> Void) {
        let drops = pendingDiagnostics
        let failures = pendingExportFailures
        pendingDiagnostics.removeAll()
        pendingExportFailures.removeAll()
        guard !drops.isEmpty || !failures.isEmpty else {
            completion()
            return
        }
        let payloads = buildDiagnosticPayloads(drops: drops, failures: failures)
        guard !payloads.isEmpty else {
            completion()
            return
        }
        sendDiagnosticPayloadsLocked(payloads, index: 0, completion: completion)
    }

    private func sendDiagnosticPayloadsLocked(
        _ payloads: [(TelemetrySignal, Data)],
        index: Int,
        completion: @escaping () -> Void
    ) {
        guard index < payloads.count else {
            completion()
            return
        }
        let item = payloads[index]
        transport.send(signal: item.0, surface: surface, payload: item.1) { [weak self] result in
            self?.serialQueue.async {
                guard let self else { return }
                if result != .success {
                    self.exportFailureCount += 1
                }
                self.sendDiagnosticPayloadsLocked(payloads, index: index + 1, completion: completion)
            }
        }
    }

    private func sendNextBatchLocked(force: Bool) {
        let nextBatch = boundedQueue.nextReadyBatch(force: force)
        collectDropsLocked()
        guard let batch = nextBatch else {
            finishDrainLocked()
            return
        }
        transport.send(signal: batch.signal, surface: surface, payload: batch.payload) { [weak self] result in
            self?.serialQueue.async {
                self?.handleBatchResultLocked(batch, result: result, force: force)
            }
        }
    }

    private func handleBatchResultLocked(
        _ batch: TelemetryQueuedBatch,
        result: TelemetryTransportResult,
        force: Bool
    ) {
        boundedQueue.complete(batch, result: result)
        if batch.kind == .data {
            switch result {
            case .success:
                break
            case .retryable(let reason), .permanent(let reason):
                exportFailureCount += 1
                pendingExportFailures.append(ExportFailure(signal: batch.signal, reason: reason))
            }
        } else if result != .success {
            exportFailureCount += 1
        }
        collectDropsLocked()
        sendNextBatchLocked(force: force)
    }

    private func finishDrainLocked() {
        isDraining = false
        let completions = pendingCompletions
        pendingCompletions.removeAll()
        completions.forEach { $0() }
        if isShuttingDown {
            boundedQueue.clear()
            pendingDiagnostics.removeAll()
            pendingExportFailures.removeAll()
            return
        }
        if boundedQueue.pendingCount > 0 || !pendingDiagnostics.isEmpty || !pendingExportFailures.isEmpty {
            scheduleDrainLocked(delay: autoFlushDelay)
        }
    }

    private func scheduleDrainLocked(delay: TimeInterval? = nil) {
        guard !isDraining, !isShuttingDown, scheduledDrain == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.serialQueue.async {
                self.scheduledDrain = nil
                self.drainLocked(force: false)
            }
        }
        scheduledDrain = work
        serialQueue.asyncAfter(deadline: .now() + (delay ?? autoFlushDelay), execute: work)
    }

    private func cancelScheduledDrainLocked() {
        scheduledDrain?.cancel()
        scheduledDrain = nil
    }

    private func collectDropsLocked() {
        let drops = boundedQueue.drainDrops()
        guard !drops.isEmpty else { return }
        pendingDiagnostics.append(contentsOf: drops)
        if pendingDiagnostics.count > 50 {
            pendingDiagnostics.removeFirst(pendingDiagnostics.count - 50)
        }
    }

    private func buildDiagnosticPayloads(
        drops: [TelemetryQueueDrop],
        failures: [ExportFailure]
    ) -> [(TelemetrySignal, Data)] {
        let resource = diagnosticResource()
        let scopeVersion = configuration.serviceVersion
        let includeLocalOnly = configuration.isLocal
        var logRecords: [TelemetryOTLPLogRecord] = []
        var metrics: [TelemetryOTLPMetric] = []
        for drop in drops {
            let attributes = diagnosticAttributes(signal: drop.signal, reason: drop.reason)
            logRecords.append(TelemetryOTLP.logRecord(event: .telemetryQueueDropped, attributes: attributes, traceContext: nil, time: now()))
            metrics.append(TelemetryOTLP.counterMetric(name: .bradTelemetryQueueDropped, value: 1, attributes: attributes, timeUnixNano: TelemetryOTLP.unixNano(now())))
        }
        for failure in failures {
            var attributes = diagnosticAttributes(signal: failure.signal, reason: failure.reason)
            attributes.merge(TelemetryAttributes(outcome: .error, errorType: Self.errorCategory(for: failure.reason)))
            logRecords.append(TelemetryOTLP.logRecord(event: .telemetryExportFailed, attributes: attributes, traceContext: nil, time: now()))
            let metricAttributes = diagnosticAttributes(signal: failure.signal, reason: failure.reason)
            metrics.append(TelemetryOTLP.counterMetric(
                name: .bradTelemetryExportFailures,
                value: 1,
                attributes: metricAttributes,
                timeUnixNano: TelemetryOTLP.unixNano(now())
            ))
        }
        var payloads: [(TelemetrySignal, Data)] = []
        if !logRecords.isEmpty {
            let payload = TelemetryOTLP.logsPayload(
                records: logRecords,
                resource: resource,
                scopeName: service.rawValue,
                scopeVersion: scopeVersion,
                includeLocalOnly: includeLocalOnly
            )
            if let data = try? TelemetryOTLP.encode(payload) {
                payloads.append((.logs, data))
            }
        }
        if !metrics.isEmpty {
            let payload = TelemetryOTLP.metricsPayload(
                metrics: metrics,
                resource: resource,
                scopeName: service.rawValue,
                scopeVersion: scopeVersion,
                includeLocalOnly: includeLocalOnly
            )
            if let data = try? TelemetryOTLP.encode(payload) {
                payloads.append((.metrics, data))
            }
        }
        return payloads
    }

    private func diagnosticResource() -> TelemetryResourceAttributes {
        let base = configuration.resourceAttributes(for: service)
        guard surface == .watch else { return base }
        return TelemetryResourceAttributes(
            service: base.service,
            serviceVersion: base.serviceVersion,
            deploymentEnvironment: base.deploymentEnvironment,
            apiEnvironment: base.apiEnvironment,
            sdkName: base.sdkName,
            sdkLanguage: base.sdkLanguage,
            sdkVersion: base.sdkVersion,
            qaSessionId: base.qaSessionId,
            simulatorUDID: nil,
            simulatorName: nil
        )
    }

    private func diagnosticAttributes(signal: TelemetrySignal, reason: TelemetryDropReason) -> TelemetryAttributes {
        let target: TelemetryTarget = configuration.isHosted ? .api : .collector
        let dependency: TelemetryDependency = configuration.isHosted ? .intake : .collector
        return TelemetryAttributes(
            dependency: dependency,
            target: target,
            source: surface == .watch ? .watch : .ios,
            signal: signal,
            reason: reason
        )
    }

    private static func errorCategory(for reason: TelemetryDropReason) -> TelemetryErrorCategory {
        switch reason {
        case .timeout: return .timeout
        case .network: return .network
        case .http4xx: return .http4xx
        case .http5xx: return .http5xx
        case .configuration: return .configuration
        case .invalidPayload: return .validation
        case .queueFull, .expired: return .unknown
        }
    }
}
