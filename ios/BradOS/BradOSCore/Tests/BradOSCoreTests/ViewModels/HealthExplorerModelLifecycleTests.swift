import Foundation
import os
import Testing
@testable import BradOSCore

@Suite("Health explorer tab lifecycle")
@MainActor
struct HealthExplorerModelLifecycleTests {
    @Test("revisiting a fresh tab reuses the prepared presentation across category visits")
    func revisitingHealth() async {
        let (client, model, clock) = makeModel()
        await model.load()
        let first = model.overviewData
        let firstRequest = model.loadRequestID
        clock.withLock { $0.addTimeInterval(2) }
        await model.load()
        #expect(model.loadRequestID == firstRequest)
        #expect(model.overviewData == first)
        #expect(client.capturedTrainingSummaryRequests == 1)

        model.selectedCategory = .body
        await model.load()
        #expect(model.overviewData == first)
        let bodyRequest = model.loadRequestID
        model.selectedCategory = .overview
        await model.load()
        #expect(model.loadRequestID == bodyRequest)
        #expect(model.state == .loaded)
        #expect(model.overviewData == first)
    }

    @Test("stale tab refreshes in place, and the next day expires the old window immediately")
    func expiryAndRollover() async {
        let (client, model, clock) = makeModel()
        await model.load()
        let initial = model.overviewData
        let gate = HealthLoadGate()
        client.mockHealthHistoryStatusHandler = { await gate.request() }
        clock.withLock { $0.addTimeInterval(301) }
        let stale = Task { await model.load() }
        await gate.waitForRequest()
        #expect(model.isRefreshing)
        #expect(model.overviewData == initial)
        await gate.release()
        await stale.value
        #expect(client.capturedTrainingSummaryRequests == 2)

        let nextGate = HealthLoadGate()
        client.mockHealthHistoryStatusHandler = { await nextGate.request() }
        clock.withLock { $0.addTimeInterval(120) }
        let rollover = Task { await model.load() }
        await nextGate.waitForRequest()
        #expect(model.overviewData == nil)
        #expect(model.metricDetails.isEmpty)
        await nextGate.release()
        await rollover.value
        #expect(model.overviewData?.window.current.endDay == "2026-12-30")
        #expect(client.capturedTrainingSummaryRequests == 3)
    }

    @Test("cancelled hidden tab cannot overwrite a newer response or poison the status cache")
    func hiddenTab() async {
        let (client, model, _) = makeModel()
        let gate = HealthLoadGate()
        client.mockHealthHistoryStatusHandler = { await gate.request() }
        let first = Task { await model.load() }
        await gate.waitForRequest()
        model.cancelLoad()
        #expect(!model.isLoading)
        #expect(!model.isRefreshing)
        #expect(model.state == .idle)
        client.mockHealthHistoryStatusHandler = nil
        client.mockHealthHistoryStatus = healthStatus(enabled: false)
        await model.load()
        #expect(model.historyAccessState == .disabled)
        await gate.release()
        await first.value
        #expect(model.historyAccessState == .disabled)
        model.selectedCategory = .body
        await model.load()
        #expect(model.historyAccessState == .disabled)
        #expect(model.state == .loaded)
    }

    @Test("access invalidation removes cached metrics, and sync invalidation refreshes in place")
    func invalidation() async {
        let (client, model, _) = makeModel()
        await model.load()
        let previous = model.overviewData
        model.invalidateSources(accessChanged: false)
        #expect(model.overviewData == previous)
        await model.load()
        #expect(client.capturedTrainingSummaryRequests == 2)
        model.invalidateSources(accessChanged: true)
        #expect(model.historyStatus == nil)
        #expect(model.historyAccessState == .unknown)
        #expect(model.overviewData == nil)
        #expect(model.metricDetails.isEmpty)
        #expect(model.loadedCategories.isEmpty)
        client.mockHealthHistoryStatus = healthStatus(enrolled: false, enabled: false, deletionPending: true)
        await model.load()
        #expect(model.historyAccessState == .deletionPending)
        #expect(client.capturedTrainingSummaryRequests == 3)
    }

    @Test("a pin edit refreshes the overview once without invalidating source records")
    func pinEdits() async {
        let (client, model, _) = makeModel()
        await model.load()
        model.setPins([.steps, .weight])
        await model.load()
        #expect(model.overviewData?.pinnedMetrics.map(\.metricID) == [.steps, .weight])
        #expect(model.detail(for: .steps) != nil)
        #expect(client.capturedTrainingSummaryRequests == 1)
        let revision = model.loadRequestID
        await model.load()
        #expect(model.loadRequestID == revision)
    }

    @Test("health change notifications are client-scoped and access loss clears hidden UI")
    func clientScopedChanges() async {
        let (client, model, _) = makeModel()
        await model.load()
        let first = model.overviewData
        let center = NotificationCenter.default
        center.post(name: .healthHistoryAccessDidChange, object: MockAPIClient.empty)
        center.post(name: .healthExplorerDataDidChange, object: client)
        await drainMainQueue()
        #expect(model.sourceRevision == 1)
        #expect(model.overviewData == first)
        #expect(model.loadedCategories.isEmpty)
        center.post(name: .healthHistoryAccessDidChange, object: client)
        await drainMainQueue()
        #expect(model.sourceRevision == 2)
        #expect(model.overviewData == nil)
        #expect(model.metricDetails.isEmpty)
    }

    @Test("a server access change expires all categories even without a local write")
    func serverAccessChange() async {
        let (client, model, clock) = makeModel()
        model.selectedCategory = .cardio
        await model.load()
        #expect(model.detail(for: .steps) != nil)
        #expect(model.cardioData != nil)
        model.selectedCategory = .overview
        clock.withLock { $0.addTimeInterval(301) }
        client.mockHealthHistoryStatus = healthStatus(enrolled: false, enabled: false, deletionPending: true)
        await model.load()
        #expect(model.historyAccessState == .deletionPending)
        #expect(model.cardioData == nil)
        #expect(model.detail(for: .steps) == nil)
    }

    @Test("loading a different category does not mark retained metric details as fresh")
    func staleDetail() async {
        let (_, model, clock) = makeModel()
        model.selectedCategory = .cardio
        await model.load()
        #expect(model.detail(for: .steps) != nil)
        model.selectedCategory = .overview
        clock.withLock { $0.addTimeInterval(301) }
        await model.load()
        let categoryRequest = model.loadRequestID
        await model.loadMetricDetail(for: .steps)
        #expect(model.loadRequestID > categoryRequest)
        let detailRequest = model.loadRequestID
        await model.loadMetricDetail(for: .steps)
        #expect(model.loadRequestID == detailRequest)
    }

    @Test("parent cancellation clears loading before a noncooperative request returns")
    func parentCancellation() async {
        let (client, model, _) = makeModel()
        let gate = HealthLoadGate()
        client.mockHealthHistoryStatusHandler = { await gate.request() }
        let load = Task { await model.load() }
        await gate.waitForRequest()
        load.cancel()
        await drainMainQueue()
        #expect(!model.isLoading)
        #expect(model.state == .idle)
        await gate.release()
        await load.value
        #expect(model.overviewData == nil)
    }

    @Test("a burst of sync writes produces a single new set of reads")
    func coalescedWrites() async {
        let (client, model, _) = makeModel()
        await model.load()
        var loads: [Task<Void, Never>] = []
        for _ in 0..<4 {
            NotificationCenter.default.post(name: .healthExplorerDataDidChange, object: client)
            await drainMainQueue()
            loads.append(Task { await model.load() })
            await drainMainQueue()
        }
        for load in loads { await load.value }
        #expect(client.capturedTrainingSummaryRequests == 2)
        #expect(model.loadedCategories == [.overview])
    }

    @Test("a reporting time zone change clears incompatible category results")
    func zoneChange() async {
        let (client, model, _) = makeModel()
        await model.load()
        #expect(model.window.current.endDay == "2026-12-29")
        model.selectedCategory = .training
        #expect(model.state == .idle)
        client.mockHealthHistoryStatus = healthStatus(timeZone: "Europe/Paris")
        await model.refresh()
        #expect(model.window.current.endDay == "2026-12-30")
        #expect(model.reportingTimeZone.identifier == "Europe/Paris")
        #expect(model.overviewData == nil)
        #expect(model.trainingData != nil)
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func makeModel() -> (MockAPIClient, HealthExplorerModel, OSAllocatedUnfairLock<Date>) {
        let client = MockAPIClient.empty
        client.mockHealthHistoryStatus = healthStatus()
        let clock = OSAllocatedUnfairLock(initialState: healthInstant("2026-12-30T04:54:00.000Z"))
        let model = HealthExplorerModel(
            apiClient: client,
            userDefaults: MockUserDefaults(),
            timeZone: healthNewYork,
            now: { clock.withLock { $0 } }
        )
        return (client, model, clock)
    }
}

private actor HealthLoadGate {
    private var requested = false
    private var waitForRelease: CheckedContinuation<Void, Never>?
    private var entered: CheckedContinuation<Void, Never>?

    func request() async -> HealthHistorySyncStatus {
        requested = true
        entered?.resume()
        entered = nil
        await withCheckedContinuation { waitForRelease = $0 }
        return healthStatus()
    }

    func waitForRequest() async {
        if !requested { await withCheckedContinuation { entered = $0 } }
    }

    func release() {
        waitForRelease?.resume()
        waitForRelease = nil
    }
}
