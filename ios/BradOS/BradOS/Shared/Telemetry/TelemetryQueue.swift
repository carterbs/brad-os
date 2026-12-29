import Foundation

struct TelemetryQueueConfiguration: Equatable, Sendable {
    var maxBatches: Int = 64
    var maxBytes: Int = 512 * 1024
    var ttlMs: Int64 = 5 * 60 * 1000
    var maxAttempts: Int = 3
    var backoffBaseMs: Int64 = 1_000
    var maxBackoffMs: Int64 = 10_000
    var requestTimeoutSeconds: TimeInterval = 5
    var batchMaxRecords: Int = 50
    var batchMaxBytes: Int = 64 * 1024
}

enum TelemetryBatchKind: Equatable, Sendable {
    case data
    case diagnostic
}

struct TelemetryQueuedBatch: Equatable, Sendable {
    let id: UUID
    let signal: TelemetrySignal
    let surface: TelemetrySurface
    let payload: Data
    let recordCount: Int
    let kind: TelemetryBatchKind
    let enqueuedAtMs: Int64
    var attempts: Int
    var nextAttemptAtMs: Int64
}

struct TelemetryQueueDrop: Equatable, Sendable {
    let signal: TelemetrySignal
    let surface: TelemetrySurface
    let reason: TelemetryDropReason
    let kind: TelemetryBatchKind
}

struct TelemetryQueueStats: Equatable, Sendable {
    var enqueued = 0
    var exported = 0
    var dropped = 0
    var queuedBatches = 0
    var queuedBytes = 0
}

enum TelemetryTransportResult: Equatable, Sendable {
    case success
    case retryable(TelemetryDropReason)
    case permanent(TelemetryDropReason)
}

final class TelemetryBoundedQueue {
    private let configuration: TelemetryQueueConfiguration
    private let nowMs: () -> Int64
    private var batches: [TelemetryQueuedBatch] = []
    private var queuedBytes = 0
    private var drops: [TelemetryQueueDrop] = []
    private var stats = TelemetryQueueStats()

    init(
        configuration: TelemetryQueueConfiguration = TelemetryQueueConfiguration(),
        nowMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.configuration = configuration
        self.nowMs = nowMs
    }

    var currentStats: TelemetryQueueStats {
        var snapshot = stats
        snapshot.queuedBatches = batches.count
        snapshot.queuedBytes = queuedBytes
        return snapshot
    }

    var pendingCount: Int { batches.count }
    var pendingBytes: Int { queuedBytes }

    @discardableResult
    func enqueue(
        signal: TelemetrySignal,
        surface: TelemetrySurface,
        payload: Data,
        recordCount: Int,
        kind: TelemetryBatchKind = .data
    ) -> Bool {
        let now = nowMs()
        dropExpired(nowMs: now)
        guard !payload.isEmpty, payload.count <= configuration.maxBytes else {
            recordDrop(signal: signal, surface: surface, reason: .invalidPayload, kind: kind)
            return false
        }
        while batches.count >= configuration.maxBatches || queuedBytes + payload.count > configuration.maxBytes {
            guard !batches.isEmpty else { break }
            let removed = batches.removeFirst()
            queuedBytes -= removed.payload.count
            recordDrop(signal: removed.signal, surface: removed.surface, reason: .queueFull, kind: removed.kind)
        }
        batches.append(
            TelemetryQueuedBatch(
                id: UUID(),
                signal: signal,
                surface: surface,
                payload: payload,
                recordCount: recordCount,
                kind: kind,
                enqueuedAtMs: now,
                attempts: 0,
                nextAttemptAtMs: now
            )
        )
        queuedBytes += payload.count
        stats.enqueued += 1
        return true
    }

    func nextReadyBatch(force: Bool = false) -> TelemetryQueuedBatch? {
        let now = nowMs()
        dropExpired(nowMs: now)
        guard let first = batches.first else { return nil }
        guard force || first.nextAttemptAtMs <= now else { return nil }
        batches.removeFirst()
        queuedBytes -= first.payload.count
        return first
    }

    func complete(_ batch: TelemetryQueuedBatch, result: TelemetryTransportResult) {
        switch result {
        case .success:
            stats.exported += 1
        case .retryable(let reason):
            retryOrDrop(batch, reason: reason)
        case .permanent(let reason):
            recordDrop(signal: batch.signal, surface: batch.surface, reason: reason, kind: batch.kind)
        }
    }

    func drainDrops() -> [TelemetryQueueDrop] {
        let drained = drops
        drops.removeAll()
        return drained
    }

    func clear() {
        for batch in batches {
            recordDrop(signal: batch.signal, surface: batch.surface, reason: .expired, kind: batch.kind)
        }
        batches.removeAll()
        queuedBytes = 0
    }

    private func retryOrDrop(_ batch: TelemetryQueuedBatch, reason: TelemetryDropReason) {
        let now = nowMs()
        let attempts = batch.attempts + 1
        if attempts >= configuration.maxAttempts || now - batch.enqueuedAtMs >= configuration.ttlMs {
            let dropReason: TelemetryDropReason = now - batch.enqueuedAtMs >= configuration.ttlMs ? .expired : reason
            recordDrop(signal: batch.signal, surface: batch.surface, reason: dropReason, kind: batch.kind)
            return
        }
        let backoff = min(
            configuration.maxBackoffMs,
            configuration.backoffBaseMs * (1 << Int64(min(attempts - 1, 10)))
        )
        var retried = batch
        retried.attempts = attempts
        retried.nextAttemptAtMs = now + backoff
        batches.insert(retried, at: 0)
        queuedBytes += retried.payload.count
    }

    private func dropExpired(nowMs: Int64) {
        var kept: [TelemetryQueuedBatch] = []
        kept.reserveCapacity(batches.count)
        for batch in batches {
            if nowMs - batch.enqueuedAtMs >= configuration.ttlMs {
                recordDrop(signal: batch.signal, surface: batch.surface, reason: .expired, kind: batch.kind)
            } else {
                kept.append(batch)
            }
        }
        if kept.count != batches.count {
            batches = kept
            queuedBytes = kept.reduce(0) { $0 + $1.payload.count }
        }
    }

    private func recordDrop(
        signal: TelemetrySignal,
        surface: TelemetrySurface,
        reason: TelemetryDropReason,
        kind: TelemetryBatchKind
    ) {
        stats.dropped += 1
        if drops.count < 50 {
            drops.append(TelemetryQueueDrop(signal: signal, surface: surface, reason: reason, kind: kind))
        }
    }
}
