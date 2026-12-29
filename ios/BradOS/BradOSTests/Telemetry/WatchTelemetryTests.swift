import Foundation
import Testing
import WatchConnectivity
@testable import Brad_OS

// Physical WatchConnectivity delivery requires a paired iPhone and Watch.
// These tests exercise the same sink, batch, validation, and relay code with a simulated transport.
@Suite("Watch telemetry")
struct WatchTelemetryTests {
    private final class FakeWatchTelemetryTransport: WatchTelemetryTransport {
        var isReachable = false
        var sendResult = true
        var reachablePayloads: [Data] = []
        var queuedUserInfoPayloads: [Data] = []

        func sendReachable(_ data: Data, completion: @escaping (Bool) -> Void) {
            reachablePayloads.append(data)
            completion(sendResult)
        }

        func queueUserInfo(_ data: Data) {
            queuedUserInfoPayloads.append(data)
        }
    }

    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        func advance(_ seconds: TimeInterval) {
            now = now.addingTimeInterval(seconds)
        }
    }

    private func makeSink(
        transport: FakeWatchTelemetryTransport,
        clock: Clock,
        configuration: WatchTelemetrySinkConfiguration = WatchTelemetrySinkConfiguration(autoFlushEnabled: false)
    ) -> WatchTelemetrySink {
        WatchTelemetrySink(
            transport: transport,
            simulatorUDID: "WATCH-SIM-1",
            simulatorName: "Apple Watch Series 11",
            configuration: configuration,
            now: { clock.now }
        )
    }

    @Test("Watch sink captures spans, events, counters, and timings")
    func watchSinkCapturesSignals() throws {
        let transport = FakeWatchTelemetryTransport()
        let clock = Clock()
        let sink = makeSink(transport: transport, clock: clock)
        let span = sink.startSpan(TelemetrySpanDescriptor(
            name: .watchWorkout,
            kind: .internal,
            attributes: TelemetryAttributes(operation: .start, target: .watch, source: .watch)
        ))
        let traceContext = try #require(span.traceContext)
        span.addEvent(.watchWorkoutStarted, attributes: TelemetryAttributes(operation: .start, outcome: .success, target: .watch, source: .watch))
        span.setOutcome(.success)
        span.end()
        sink.recordEvent(
            .watchConnectivityFailed,
            attributes: TelemetryAttributes(
                operation: .delivery,
                outcome: .error,
                errorType: .network,
                dependency: .watchConnectivity,
                target: .iphone,
                source: .watchConnectivity
            ),
            traceContext: traceContext
        )
        sink.count(.bradWatchWorkouts, value: 1, attributes: TelemetryAttributes(operation: .start, outcome: .success, target: .watch, source: .watch))
        sink.recordDuration(.bradWatchRestTimerSync, durationMs: 42, attributes: TelemetryAttributes(operation: .sync, outcome: .success, target: .watch, source: .watch))

        transport.isReachable = true
        sink.flush()
        let data = try #require(transport.reachablePayloads.first)
        let batch = try #require(WatchTelemetryBatch.decode(from: data, nowUnixNano: Int64(clock.now.timeIntervalSince1970 * 1_000_000_000)))
        #expect(batch.service == .watch)
        #expect(batch.spans.count == 1)
        #expect(batch.logs.count == 1)
        #expect(batch.metrics.count == 2)
        let spanRecord = try #require(batch.spans.first)
        #expect(spanRecord.name == .watchWorkout)
        #expect(spanRecord.traceId == traceContext.traceId)
        #expect(spanRecord.spanId == traceContext.spanId)
        #expect(spanRecord.events.first?.name == .watchWorkoutStarted)
        #expect(spanRecord.attributes.outcome == .success)
        #expect(batch.logs.first?.eventName == .watchConnectivityFailed)
        #expect(batch.logs.first?.traceId == traceContext.traceId)
        let workoutMetric = batch.metrics.first(where: { $0.name == .bradWatchWorkouts })
        let durationMetric = batch.metrics.first(where: { $0.name == .bradWatchRestTimerSync })
        #expect(workoutMetric?.kind == .count)
        #expect(durationMetric?.kind == .duration)
        #expect(durationMetric?.value == 42)
    }

    @Test("Disconnected active session queues transferUserInfo batches with expiry")
    func disconnectedActiveSessionQueuesUserInfo() throws {
        let transport = FakeWatchTelemetryTransport()
        let clock = Clock()
        let sink = makeSink(transport: transport, clock: clock)
        sink.setActiveSession(true)
        sink.recordEvent(
            .watchWorkoutStarted,
            attributes: TelemetryAttributes(operation: .start, outcome: .success, target: .watch, source: .watch),
            traceContext: nil
        )
        sink.flush()
        #expect(transport.queuedUserInfoPayloads.count == 1)
        let queued = try #require(transport.queuedUserInfoPayloads.first)
        let batch = try #require(WatchTelemetryBatch.decode(from: queued, nowUnixNano: Int64(clock.now.timeIntervalSince1970 * 1_000_000_000)))
        #expect(batch.service == .watch)
        let sentAt = try #require(Int64(batch.sentAtUnixNano))
        let expiresAt = try #require(Int64(batch.expiresAtUnixNano))
        #expect(expiresAt > sentAt)

        sink.setActiveSession(false)
        sink.recordEvent(
            .watchWorkoutEnded,
            attributes: TelemetryAttributes(operation: .end, outcome: .success, target: .watch, source: .watch),
            traceContext: nil
        )
        sink.flush()
        #expect(transport.queuedUserInfoPayloads.count == 1)
        #expect(sink.pendingCount == 1)

        clock.advance(6 * 60)
        sink.flush()
        #expect(sink.pendingCount == 0)
        #expect(sink.queueDropCount == 1)

        transport.isReachable = true
        sink.flush()
        let diagnosticData = try #require(transport.reachablePayloads.last)
        let diagnosticBatch = try #require(WatchTelemetryBatch.decode(from: diagnosticData, nowUnixNano: Int64(clock.now.timeIntervalSince1970 * 1_000_000_000)))
        #expect(diagnosticBatch.logs.contains(where: { $0.eventName == .telemetryQueueDropped && $0.attributes.reason == .expired }))
        #expect(diagnosticBatch.metrics.contains(where: { $0.name == .bradTelemetryQueueDropped && $0.attributes.reason == .expired }))
    }

    @Test("Disconnected inactive queue is bounded and reports queue_full")
    func disconnectedInactiveQueueBounded() throws {
        let transport = FakeWatchTelemetryTransport()
        let clock = Clock()
        let sink = makeSink(
            transport: transport,
            clock: clock,
            configuration: WatchTelemetrySinkConfiguration(maxPendingRecords: 2, autoFlushEnabled: false)
        )
        for _ in 0..<3 {
            sink.recordEvent(
                .watchConnectivityFailed,
                attributes: TelemetryAttributes(operation: .delivery, outcome: .error, errorType: .network, dependency: .watchConnectivity, target: .iphone, source: .watchConnectivity),
                traceContext: nil
            )
        }
        #expect(sink.pendingCount == 2)
        #expect(sink.queueDropCount == 1)

        transport.isReachable = true
        sink.flush()
        let data = try #require(transport.reachablePayloads.first)
        let batch = try #require(WatchTelemetryBatch.decode(from: data, nowUnixNano: Int64(clock.now.timeIntervalSince1970 * 1_000_000_000)))
        #expect(batch.logs.contains(where: { $0.eventName == .telemetryQueueDropped && $0.attributes.reason == .queueFull }))
        #expect(batch.metrics.contains(where: { $0.name == .bradTelemetryQueueDropped && $0.attributes.reason == .queueFull }))
    }

    @Test("Failed reachable send reinserts records and reports export failure")
    func failedReachableSendRetries() throws {
        let transport = FakeWatchTelemetryTransport()
        let clock = Clock()
        transport.isReachable = true
        transport.sendResult = false
        let sink = makeSink(transport: transport, clock: clock)
        sink.recordEvent(
            .watchWorkoutEnded,
            attributes: TelemetryAttributes(operation: .end, outcome: .success, target: .watch, source: .watch),
            traceContext: nil
        )
        sink.flush()
        #expect(transport.reachablePayloads.count == 1)
        #expect(sink.exportFailureCount == 1)
        #expect(sink.pendingCount == 1)

        transport.sendResult = true
        sink.flush()
        #expect(transport.reachablePayloads.count == 2)
        #expect(sink.pendingCount == 0)

        sink.flush()
        let diagnosticData = try #require(transport.reachablePayloads.last)
        let diagnosticBatch = try #require(WatchTelemetryBatch.decode(from: diagnosticData, nowUnixNano: Int64(clock.now.timeIntervalSince1970 * 1_000_000_000)))
        #expect(diagnosticBatch.logs.contains(where: { $0.eventName == .telemetryExportFailed }))
        #expect(diagnosticBatch.metrics.contains(where: { $0.name == .bradTelemetryExportFailures }))
    }

    @Test("Watch spans preserve links to independently scheduled work")
    func watchSpanLinks() throws {
        let transport = FakeWatchTelemetryTransport()
        let clock = Clock()
        let sink = makeSink(transport: transport, clock: clock)
        let workoutSpan = sink.startSpan(TelemetrySpanDescriptor(
            name: .watchWorkout,
            kind: .internal,
            attributes: TelemetryAttributes(operation: .start, target: .watch, source: .watch)
        ))
        let workoutContext = try #require(workoutSpan.traceContext)
        workoutSpan.end()
        let restSpan = sink.startSpan(TelemetrySpanDescriptor(
            name: .watchRestTimer,
            kind: .internal,
            attributes: TelemetryAttributes(operation: .sync, target: .watch, source: .watch),
            links: [try #require(TelemetrySpanLink(traceContext: workoutContext))]
        ))
        restSpan.end()
        transport.isReachable = true
        sink.flush()
        let data = try #require(transport.reachablePayloads.first)
        let batch = try #require(WatchTelemetryBatch.decode(from: data, nowUnixNano: Int64(clock.now.timeIntervalSince1970 * 1_000_000_000)))
        let restRecord = try #require(batch.spans.first(where: { $0.name == .watchRestTimer }))
        #expect(restRecord.links.first?.traceId == workoutContext.traceId)
        #expect(restRecord.links.first?.spanId == workoutContext.spanId)
    }

    @Test("Telemetry WatchConnectivity key is dedicated and old keys are unchanged")
    @MainActor
    func dedicatedMessageKeyAndCompanionCompatibility() {
        let existingKeys = [
            WCMessageKey.workoutContext,
            WCMessageKey.exerciseUpdate,
            WCMessageKey.restTimerEvent,
            WCMessageKey.applicationState,
            WCMessageKey.setLogRequest,
            WCMessageKey.completeWorkoutRequest
        ]
        #expect(WCMessageKey.telemetryBatch == "watchTelemetryBatch")
        #expect(!existingKeys.contains(WCMessageKey.telemetryBatch))

        let controller = WatchWorkoutController(
            defaults: UserDefaults(suiteName: UUID().uuidString) ?? .standard,
            session: FakeWatchSession()
        )
        #expect(controller.handleIncomingTelemetryMessage([WCMessageKey.telemetryBatch: Data("bad".utf8)]))
        #expect(!controller.handleIncomingTelemetryMessage(["heartRate": 150.0]))
        #expect(!controller.handleIncomingTelemetryMessage(["summary": Data()]))
        #expect(controller.currentHeartRate == 0)
        #expect(!controller.isWorkoutActive)
    }
}

@MainActor
private final class FakeWatchSession: WatchWorkoutSession {
    var activationState = WCSessionActivationState.notActivated
    var isReachable = false
    let isPaired = true
    let isWatchAppInstalled = true

    func sendMessage(
        _ message: [String: Any],
        replyHandler: (([String: Any]) -> Void)?,
        errorHandler: ((Error) -> Void)?
    ) {
        replyHandler?(["success": true])
    }

    func updateApplicationContext(_ applicationContext: [String: Any]) throws {}

    func queueWorkoutCommand(_ message: [String: Any]) {}
}
