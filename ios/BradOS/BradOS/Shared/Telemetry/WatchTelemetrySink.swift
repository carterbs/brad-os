import Foundation

struct WatchTelemetrySinkConfiguration: Equatable, Sendable {
    var maxPendingRecords: Int = 100
    var maxPendingAgeSeconds: TimeInterval = 5 * 60
    var maxPerBatch: Int = 25
    var maxBatchBytes: Int = 16 * 1024
    var autoFlushDelay: TimeInterval = 1.0
    var autoFlushEnabled: Bool = true
}

protocol WatchTelemetryTransport: AnyObject {
    var isReachable: Bool { get }
    func sendReachable(_ data: Data, completion: @escaping (Bool) -> Void)
    func queueUserInfo(_ data: Data)
}

final class WatchTelemetrySink: TelemetrySink {
    private enum PendingRecord {
        case span(WatchTelemetrySpanRecord, enqueuedAtMs: Int64)
        case log(WatchTelemetryLogRecord, enqueuedAtMs: Int64)
        case metric(WatchTelemetryMetricRecord, enqueuedAtMs: Int64)

        var enqueuedAtMs: Int64 {
            switch self {
            case .span(_, let time), .log(_, let time), .metric(_, let time):
                return time
            }
        }
    }

    private let transport: WatchTelemetryTransport
    private let configuration: WatchTelemetrySinkConfiguration
    private let now: () -> Date
    private let lock = NSLock()
    private let flushQueue = DispatchQueue(label: "com.bradcarter.brad-os.watch-telemetry")
    private let simulatorUDID: String?
    private let simulatorName: String?
    private var pending: [PendingRecord] = []
    private var pendingDiagnostics: [PendingRecord] = []
    private var isActiveSession = false
    private var isSending = false
    private var isFlushScheduled = false
    private var dropCount = 0
    private var exportFailures = 0

    init(
        transport: WatchTelemetryTransport,
        simulatorUDID: String? = nil,
        simulatorName: String? = nil,
        configuration: WatchTelemetrySinkConfiguration = WatchTelemetrySinkConfiguration(),
        now: @escaping () -> Date = Date.init
    ) {
        self.transport = transport
        self.simulatorUDID = simulatorUDID
        self.simulatorName = simulatorName
        self.configuration = configuration
        self.now = now
    }

    var queueDropCount: Int { lock.withLock { dropCount } }
    var exportFailureCount: Int { lock.withLock { exportFailures } }
    var pendingCount: Int { lock.withLock { pending.count } }

    func setActiveSession(_ active: Bool) {
        lock.withLock { isActiveSession = active }
        if active { scheduleFlush() }
    }

    func startSpan(_ descriptor: TelemetrySpanDescriptor) -> TelemetrySpanHandle {
        guard TelemetryNameAllowlist.isAllowedSpanName(descriptor.name, for: .watch),
              let validated = descriptor.attributes.validated() else {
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
        let links = descriptor.links.compactMap { link -> WatchTelemetrySpanLink? in
            guard TelemetryTraceValidation.isValidTraceId(link.traceId),
                  TelemetryTraceValidation.isValidSpanId(link.spanId) else { return nil }
            return WatchTelemetrySpanLink(
                traceId: link.traceId,
                spanId: link.spanId,
                traceState: TelemetryTraceValidation.sanitizeTraceState(link.traceState),
                attributes: link.attributes.validated() ?? TelemetryAttributes()
            )
        }
        return WatchSpanHandle(
            sink: self,
            descriptor: descriptor,
            attributes: validated,
            context: context,
            parentSpanId: parent?.spanId,
            links: links,
            startTimeUnixNano: TelemetryOTLP.unixNano(now()),
            now: now
        )
    }

    func recordEvent(
        _ name: TelemetryEventName,
        attributes: TelemetryAttributes,
        traceContext: TelemetryTraceContext?
    ) {
        guard TelemetryNameAllowlist.isAllowedEventName(name, for: .watch),
              let validated = attributes.validated() else {
            recordInvalidPayload(signal: .logs)
            return
        }
        let record = WatchTelemetryLogRecord(
            timeUnixNano: TelemetryOTLP.unixNano(now()),
            severityText: TelemetrySeverity.forAttributes(validated).rawValue,
            eventName: name,
            attributes: validated,
            traceId: traceContext?.traceId,
            spanId: traceContext?.spanId,
            flags: traceContext.flatMap { Int($0.traceFlags, radix: 16) }
        )
        enqueue(.log(record, enqueuedAtMs: currentMs()))
    }

    func count(_ name: TelemetryMetricName, value: Int, attributes: TelemetryAttributes) {
        guard TelemetryNameAllowlist.isAllowedMetricName(name, for: .watch),
              let validated = attributes.validated() else {
            recordInvalidPayload(signal: .metrics)
            return
        }
        let record = WatchTelemetryMetricRecord(
            timeUnixNano: TelemetryOTLP.unixNano(now()),
            name: name,
            kind: .count,
            value: Double(max(0, value)),
            attributes: validated
        )
        enqueue(.metric(record, enqueuedAtMs: currentMs()))
    }

    func recordDuration(_ name: TelemetryMetricName, durationMs: Double, attributes: TelemetryAttributes) {
        guard TelemetryNameAllowlist.isAllowedMetricName(name, for: .watch),
              let validated = attributes.validated() else {
            recordInvalidPayload(signal: .metrics)
            return
        }
        let safeDuration = durationMs.isFinite ? max(0, durationMs) : 0
        let record = WatchTelemetryMetricRecord(
            timeUnixNano: TelemetryOTLP.unixNano(now()),
            name: name,
            kind: .duration,
            value: safeDuration,
            attributes: validated
        )
        enqueue(.metric(record, enqueuedAtMs: currentMs()))
    }

    func flush() {
        lock.lock()
        let nowMs = currentMs()
        expireLocked(nowMs: nowMs)
        if isSending || (pending.isEmpty && pendingDiagnostics.isEmpty) {
            lock.unlock()
            return
        }
        if transport.isReachable {
            guard let data = buildBatchLocked(nowMs: nowMs) else {
                lock.unlock()
                return
            }
            isSending = true
            lock.unlock()
            transport.sendReachable(data) { [weak self] success in
                self?.completeSend(data: data, success: success)
            }
            return
        }
        if isActiveSession, let data = buildBatchLocked(nowMs: nowMs) {
            lock.unlock()
            transport.queueUserInfo(data)
            return
        }
        lock.unlock()
    }

    func shutdown() {
        flush()
    }

    func enqueueSpan(_ record: WatchTelemetrySpanRecord) {
        enqueue(.span(record, enqueuedAtMs: currentMs()))
    }

    private func enqueue(_ record: PendingRecord) {
        lock.lock()
        expireLocked(nowMs: currentMs())
        if pending.count >= configuration.maxPendingRecords, !pending.isEmpty {
            pending.removeFirst()
            dropCount += 1
            appendDropDiagnostics(signal: signal(for: record), reason: .queueFull)
        }
        pending.append(record)
        let shouldFlush = pending.count >= configuration.maxPerBatch
        lock.unlock()
        if shouldFlush { flush() } else { scheduleFlush() }
    }

    private func completeSend(data: Data, success: Bool) {
        lock.lock()
        isSending = false
        if success {
            lock.unlock()
            scheduleFlush()
            return
        }
        exportFailures += 1
        appendExportFailureDiagnostics()
        let nowMs = currentMs()
        if let batch = try? TelemetryOTLP.decode(WatchTelemetryBatch.self, from: data) {
            reinsertLocked(batch, nowMs: nowMs)
        } else {
            dropCount += 1
            appendDropDiagnostics(signal: .logs, reason: .invalidPayload)
        }
        let shouldRetry = !pending.isEmpty
        lock.unlock()
        if shouldRetry { scheduleFlush(delay: configuration.autoFlushDelay * 2) }
    }

    private func scheduleFlush(delay: TimeInterval? = nil) {
        guard configuration.autoFlushEnabled else { return }
        let shouldSchedule = lock.withLock { () -> Bool in
            guard !isFlushScheduled else { return false }
            isFlushScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        flushQueue.asyncAfter(deadline: .now() + (delay ?? configuration.autoFlushDelay)) { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.isFlushScheduled = false }
            self.flush()
        }
    }

    private func buildBatchLocked(nowMs: Int64) -> Data? {
        expireLocked(nowMs: nowMs)
        guard !pending.isEmpty || !pendingDiagnostics.isEmpty else { return nil }
        var diagnostics = pendingDiagnostics
        let maxRegular = max(0, configuration.maxPerBatch - diagnostics.count)
        var regular = Array(pending.prefix(maxRegular))
        while !diagnostics.isEmpty || !regular.isEmpty {
            let batch = makeBatch(from: diagnostics + regular)
            if let data = try? TelemetryOTLP.encode(batch), data.count <= configuration.maxBatchBytes {
                pendingDiagnostics.removeFirst(diagnostics.count)
                pending.removeFirst(regular.count)
                return data
            }
            if !regular.isEmpty {
                regular.removeLast()
            } else {
                diagnostics.removeLast()
            }
        }
        dropCount += 1
        appendDropDiagnostics(signal: .logs, reason: .invalidPayload)
        return nil
    }

    private func makeBatch(from records: [PendingRecord]) -> WatchTelemetryBatch {
        var spans: [WatchTelemetrySpanRecord] = []
        var logs: [WatchTelemetryLogRecord] = []
        var metrics: [WatchTelemetryMetricRecord] = []
        for record in records {
            switch record {
            case .span(let value, _): spans.append(value)
            case .log(let value, _): logs.append(value)
            case .metric(let value, _): metrics.append(value)
            }
        }
        let sentAt = TelemetryOTLP.unixNano(now())
        let sentAtMs = currentMs()
        let expiresAt = String(sentAtMs * 1_000_000 + WatchTelemetryBatch.maxBatchAgeNanos)
        return WatchTelemetryBatch(
            version: WatchTelemetryBatch.currentVersion,
            service: .watch,
            sentAtUnixNano: sentAt,
            expiresAtUnixNano: expiresAt,
            simulatorUDID: simulatorUDID,
            simulatorName: simulatorName,
            spans: spans,
            logs: logs,
            metrics: metrics
        )
    }

    private func reinsertLocked(_ batch: WatchTelemetryBatch, nowMs: Int64) {
        let sentAtMs = (Int64(batch.sentAtUnixNano) ?? nowMs * 1_000_000) / 1_000_000
        guard nowMs - sentAtMs < Int64(configuration.maxPendingAgeSeconds * 1000) else {
            dropCount += batch.recordCount
            appendDropDiagnostics(signal: .traces, reason: .expired)
            return
        }
        let restored: [PendingRecord] = batch.spans.map { .span($0, enqueuedAtMs: sentAtMs) }
            + batch.logs.map { .log($0, enqueuedAtMs: sentAtMs) }
            + batch.metrics.map { .metric($0, enqueuedAtMs: sentAtMs) }
        let available = max(0, configuration.maxPendingRecords - pending.count)
        if restored.count > available {
            dropCount += restored.count - available
            appendDropDiagnostics(signal: .traces, reason: .queueFull)
        }
        pending.insert(contentsOf: restored.prefix(available), at: 0)
    }

    private func expireLocked(nowMs: Int64) {
        let ttlMs = Int64(configuration.maxPendingAgeSeconds * 1000)
        let before = pending.count
        pending.removeAll { nowMs - $0.enqueuedAtMs >= ttlMs }
        let expired = before - pending.count
        if expired > 0 {
            dropCount += expired
            appendDropDiagnostics(signal: .traces, reason: .expired)
        }
    }

    private func appendDropDiagnostics(signal: TelemetrySignal, reason: TelemetryDropReason) {
        let attributes = TelemetryAttributes(
            dependency: .watchConnectivity,
            target: .iphone,
            source: .watch,
            signal: signal,
            reason: reason
        )
        let log = WatchTelemetryLogRecord(
            timeUnixNano: TelemetryOTLP.unixNano(now()),
            severityText: TelemetrySeverity.warn.rawValue,
            eventName: .telemetryQueueDropped,
            attributes: attributes,
            traceId: nil,
            spanId: nil,
            flags: nil
        )
        let metric = WatchTelemetryMetricRecord(
            timeUnixNano: TelemetryOTLP.unixNano(now()),
            name: .bradTelemetryQueueDropped,
            kind: .count,
            value: 1,
            attributes: attributes
        )
        appendDiagnostic(.log(log, enqueuedAtMs: currentMs()))
        appendDiagnostic(.metric(metric, enqueuedAtMs: currentMs()))
    }

    private func appendExportFailureDiagnostics() {
        let attributes = TelemetryAttributes(
            dependency: .watchConnectivity,
            target: .iphone,
            source: .watch,
            signal: .logs,
            reason: .network
        )
        let log = WatchTelemetryLogRecord(
            timeUnixNano: TelemetryOTLP.unixNano(now()),
            severityText: TelemetrySeverity.error.rawValue,
            eventName: .telemetryExportFailed,
            attributes: attributes,
            traceId: nil,
            spanId: nil,
            flags: nil
        )
        let metric = WatchTelemetryMetricRecord(
            timeUnixNano: TelemetryOTLP.unixNano(now()),
            name: .bradTelemetryExportFailures,
            kind: .count,
            value: 1,
            attributes: attributes
        )
        appendDiagnostic(.log(log, enqueuedAtMs: currentMs()))
        appendDiagnostic(.metric(metric, enqueuedAtMs: currentMs()))
    }

    private func appendDiagnostic(_ record: PendingRecord) {
        guard pendingDiagnostics.count < 20 else { return }
        pendingDiagnostics.append(record)
    }

    private func recordInvalidPayload(signal: TelemetrySignal) {
        lock.withLock {
            dropCount += 1
            appendDropDiagnostics(signal: signal, reason: .invalidPayload)
        }
    }

    private func currentMs() -> Int64 {
        Int64(now().timeIntervalSince1970 * 1000)
    }

    private func signal(for record: PendingRecord) -> TelemetrySignal {
        switch record {
        case .span: return .traces
        case .log: return .logs
        case .metric: return .metrics
        }
    }
}

private final class WatchSpanHandle: TelemetrySpanHandle {
    private weak var sink: WatchTelemetrySink?
    private let descriptor: TelemetrySpanDescriptor
    private let context: TelemetryTraceContext
    private let parentSpanId: String?
    private let links: [WatchTelemetrySpanLink]
    private let startTimeUnixNano: String
    private let now: () -> Date
    private let lock = NSLock()
    private var attributes: TelemetryAttributes
    private var events: [WatchTelemetrySpanEvent] = []
    private var statusCode = 0
    private var ended = false

    init(
        sink: WatchTelemetrySink,
        descriptor: TelemetrySpanDescriptor,
        attributes: TelemetryAttributes,
        context: TelemetryTraceContext,
        parentSpanId: String?,
        links: [WatchTelemetrySpanLink],
        startTimeUnixNano: String,
        now: @escaping () -> Date
    ) {
        self.sink = sink
        self.descriptor = descriptor
        self.attributes = attributes
        self.context = context
        self.parentSpanId = parentSpanId
        self.links = links
        self.startTimeUnixNano = startTimeUnixNano
        self.now = now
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
        guard TelemetryNameAllowlist.isAllowedEventName(name, for: .watch),
              let validated = attributes.validated() else { return }
        let timestamp = TelemetryOTLP.unixNano(now())
        lock.withLock {
            guard !ended, events.count < 8 else { return }
            events.append(WatchTelemetrySpanEvent(timeUnixNano: timestamp, name: name, attributes: validated))
        }
    }

    func end() {
        guard let sink else { return }
        let record: WatchTelemetrySpanRecord? = lock.withLock {
            guard !ended else { return nil }
            ended = true
            return WatchTelemetrySpanRecord(
                name: descriptor.name,
                kind: descriptor.kind,
                traceId: context.traceId,
                spanId: context.spanId,
                parentSpanId: parentSpanId,
                traceState: context.traceState,
                flags: Int(context.traceFlags, radix: 16),
                startTimeUnixNano: startTimeUnixNano,
                endTimeUnixNano: TelemetryOTLP.unixNano(now()),
                attributes: attributes,
                events: events,
                links: links,
                statusCode: statusCode
            )
        }
        if let record { sink.enqueueSpan(record) }
    }
}
