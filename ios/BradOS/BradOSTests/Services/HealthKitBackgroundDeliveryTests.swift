import Foundation
import HealthKit
import Testing
@testable import Brad_OS
import BradOSCore

private final class RecordingHealthKitObserverExecutor: HealthKitObserverExecuting {
    private(set) var executedQueries: [HKQuery] = []

    func execute(_ query: HKQuery) {
        executedQueries.append(query)
    }
}

@Suite @MainActor
struct HealthKitBackgroundDeliveryTests {
    @Test
    func wakePromptUsesThisSyncOnlyAndDoesNotWaitForTheNetwork() async throws {
        let store = try #require(makeHealthSyncDefaults())
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let now = try #require(Calendar.current.date(bySettingHour: 8, minute: 15, second: 0, of: Date()))
        let manager = ControlledHealthKitManager(now: { now })
        let history = ControlledHistorySync()
        var prompts: [MorningPrompt] = []
        var hasSleep = true
        let service = HealthKitSyncService(
            healthKitManager: manager,
            userDefaults: store.defaults,
            syntheticQAEnabled: false,
            recoveryDataLoader: { _ in
                if hasSleep { manager.lastNightSleep = (now.addingTimeInterval(-900), 7) }
                return (testRecovery(score: 79), nil)
            },
            historySyncRunner: { await history.run(isBackground: $0) },
            recoveryUploader: { _, _ in
                #expect(prompts.count == 1)
                throw URLError(.notConnectedToInternet)
            }
        )
        service.onMorningPrompt = { prompts.append($0) }
        await service.syncForBackground()
        #expect(prompts.first?.score == 79)
        hasSleep = false
        await service.sync()
        #expect(prompts.count == 1)
    }

    @Test
    func registersAllObserversBeforeReturning() {
        let executor = RecordingHealthKitObserverExecutor()
        let manager = HealthKitManager(observerExecutor: executor, syntheticQAEnabled: false)

        manager.registerBackgroundObservers {}

        #expect(executor.executedQueries.count == 4)
        #expect(manager.registeredBackgroundObserverCount == 4)
    }

    @Test
    func observerRegistrationIsIdempotent() {
        let executor = RecordingHealthKitObserverExecutor()
        let manager = HealthKitManager(observerExecutor: executor, syntheticQAEnabled: false)

        manager.registerBackgroundObservers {}
        manager.registerBackgroundObservers {}

        #expect(executor.executedQueries.count == 4)
        #expect(manager.registeredBackgroundObserverCount == 4)
    }

    @Test
    func readinessLoadJoinsForegroundSyncAndObserverWaitsForIt() async {
        await assertReadinessLoadWaitsForSharedSync(leader: .foreground)
    }

    @Test
    func readinessLoadJoinsObserverSyncAndForegroundWaitsForIt() async {
        await assertReadinessLoadWaitsForSharedSync(leader: .observer)
    }

    @Test
    func readinessLoadWaitsForManualMetricThenStartsFullSync() async {
        guard let store = makeHealthSyncDefaults() else {
            Issue.record("Could not create isolated Health sync defaults")
            return
        }
        defer { store.defaults.removePersistentDomain(forName: store.name) }

        let gate = AsyncAPICallGate()
        let manager = ControlledHealthKitManager()
        manager.weightGate = gate
        let recoveryData = ControlledRecoveryData()
        let history = ControlledHistorySync()
        let upload = ControlledRecoveryUpload()
        let service = makeHealthSyncService(
            manager: manager,
            recoveryData: recoveryData,
            history: history,
            defaults: store.defaults,
            upload: upload
        )
        let manualSync = Task { await service.forceSyncWeight() }
        #expect(await gate.waitUntilAllStarted(timeoutNanoseconds: 1_000_000_000))

        var fetchCount = 0
        let stale = testRecovery(score: 31)
        let fresh = testRecovery(score: 86)
        let readinessLoad = Task {
            await ReadinessRecoveryLoader.load(
                previousRecovery: stale,
                synchronize: { await service.sync() },
                fetch: {
                    fetchCount += 1
                    return upload.didFinish ? fresh : stale
                }
            )
        }

        await Task.yield()
        #expect(fetchCount == 0)
        #expect(recoveryData.foregroundReads == 0)

        await gate.releaseAll()
        await manualSync.value
        let result = await readinessLoad.value

        #expect(fetchCount == 1)
        #expect(result.recovery == fresh)
        #expect(result.status == .loaded)
        #expect(recoveryData.foregroundReads == 1)
        #expect(upload.uploadCount == 1)
    }

    @Test
    func failedFullSyncReleasesCallersPreservesDateAndAllowsRetry() async {
        guard let store = makeHealthSyncDefaults() else {
            Issue.record("Could not create isolated Health sync defaults")
            return
        }
        defer { store.defaults.removePersistentDomain(forName: store.name) }

        let gate = AsyncAPICallGate()
        let manager = ControlledHealthKitManager()
        let recoveryData = ControlledRecoveryData()
        let history = ControlledHistorySync()
        history.shouldFail = true
        let upload = ControlledRecoveryUpload(gate: gate, failuresRemaining: 1)
        let service = makeHealthSyncService(
            manager: manager,
            recoveryData: recoveryData,
            history: history,
            defaults: store.defaults,
            upload: upload
        )
        let lastSuccessfulSync = Date(timeIntervalSince1970: 100)
        service.lastSyncDate = lastSuccessfulSync

        let foreground = Task { await service.sync() }
        #expect(await gate.waitUntilAllStarted(timeoutNanoseconds: 1_000_000_000))

        var observerCompleted = false
        let observer = Task {
            await service.syncForBackground()
            observerCompleted = true
        }
        await Task.yield()
        #expect(!observerCompleted)

        await gate.releaseAll()
        await foreground.value
        await observer.value

        #expect(observerCompleted)
        #expect(!service.isSyncing)
        #expect(service.lastSyncDate == lastSuccessfulSync)
        #expect(service.latestReport.recovery == .failed(.upload))
        #expect(service.latestReport.weight == .failed(.query))
        #expect(service.latestReport.localIssue(for: .recovery) == "Recovery sync: Upload failed")
        #expect(upload.uploadCount == 1)

        history.shouldFail = false
        await service.sync()

        #expect(upload.uploadCount == 2)
        #expect(service.lastSyncDate.map { $0 > lastSuccessfulSync } == true)
        #expect(service.latestReport.canAdvanceLastSync)
    }

    @Test
    func partialRecoveryFailureKeepsRetryDateAndReportsOnlyObservedFailure() async {
        guard let store = makeHealthSyncDefaults() else {
            Issue.record("Could not create isolated Health sync defaults")
            return
        }
        defer { store.defaults.removePersistentDomain(forName: store.name) }

        let manager = ControlledHealthKitManager()
        let recoveryData = ControlledRecoveryData()
        let history = ControlledHistorySync()
        let upload = ControlledRecoveryUpload(failuresRemaining: 1)
        let service = makeHealthSyncService(
            manager: manager,
            recoveryData: recoveryData,
            history: history,
            defaults: store.defaults,
            upload: upload
        )
        let lastSuccessfulSync = Date(timeIntervalSince1970: 200)
        service.lastSyncDate = lastSuccessfulSync

        await service.sync()

        #expect(service.lastSyncDate == lastSuccessfulSync)
        #expect(service.latestReport.recovery == .failed(.upload))
        #expect(service.latestReport.hrv == .noVisibleSamples)
        #expect(service.latestReport.localIssue(for: .recovery) == "Recovery sync: Upload failed")
        #expect(service.latestReport.localIssue(for: .hrv) == nil)
        #expect(upload.uploadCount == 1)
    }

    @Test
    func unavailableAndNoVisibleSamplesStayDistinctFromSetup() async {
        guard let store = makeHealthSyncDefaults() else {
            Issue.record("Could not create isolated Health sync defaults")
            return
        }
        defer { store.defaults.removePersistentDomain(forName: store.name) }

        let manager = ControlledHealthKitManager()
        manager.healthDataAvailable = false
        let recoveryData = ControlledRecoveryData()
        let history = ControlledHistorySync()
        let upload = ControlledRecoveryUpload()
        let service = makeHealthSyncService(
            manager: manager,
            recoveryData: recoveryData,
            history: history,
            defaults: store.defaults,
            upload: upload
        )

        await service.sync()
        #expect(service.latestReport.recovery == .unavailable)
        #expect(service.latestReport.localIssue(for: .recovery) == "Recovery sync: Health data is unavailable on this device")
        #expect(upload.uploadCount == 0)

        manager.healthDataAvailable = true
        recoveryData.noVisibleSamples = true
        await service.sync()

        #expect(service.latestReport.recovery == .noVisibleSamples)
        #expect(service.latestReport.localIssue(for: .recovery) == nil)
        #expect(upload.uploadCount == 0)
    }

    @Test
    func readinessRefreshFailureRetainsSavedRecoveryValues() async {
        let previous = testRecovery(score: 42)
        let result = await ReadinessRecoveryLoader.load(
            previousRecovery: previous,
            synchronize: {},
            fetch: { throw URLError(.timedOut) }
        )

        #expect(result.recovery == previous)
        #expect(result.status == .failed)
    }

    private func assertReadinessLoadWaitsForSharedSync(leader: SyncLeader) async {
        guard let store = makeHealthSyncDefaults() else {
            Issue.record("Could not create isolated Health sync defaults")
            return
        }
        defer { store.defaults.removePersistentDomain(forName: store.name) }

        let gate = AsyncAPICallGate()
        let manager = ControlledHealthKitManager()
        let recoveryData = ControlledRecoveryData()
        let history = ControlledHistorySync()
        let upload = ControlledRecoveryUpload(gate: gate)
        let service = makeHealthSyncService(
            manager: manager,
            recoveryData: recoveryData,
            history: history,
            defaults: store.defaults,
            upload: upload
        )
        let firstSync: Task<Void, Never>
        if leader == .foreground {
            firstSync = Task { await service.sync() }
        } else {
            firstSync = Task { await service.syncForBackground() }
        }
        #expect(await gate.waitUntilAllStarted(timeoutNanoseconds: 1_000_000_000))

        var fetchCount = 0
        var competingSyncCompleted = false
        let stale = testRecovery(score: 31)
        let fresh = testRecovery(score: 86)
        let readinessLoad = Task {
            await ReadinessRecoveryLoader.load(
                previousRecovery: stale,
                synchronize: { await service.sync() },
                fetch: {
                    fetchCount += 1
                    return upload.didFinish ? fresh : stale
                }
            )
        }
        let competingSync = Task {
            if leader == .foreground {
                await service.syncForBackground()
            } else {
                await service.sync()
            }
            competingSyncCompleted = true
        }

        await Task.yield()
        #expect(fetchCount == 0)
        #expect(!competingSyncCompleted)
        #expect(service.isSyncing)

        await gate.releaseAll()
        await firstSync.value
        await competingSync.value
        let result = await readinessLoad.value

        #expect(competingSyncCompleted)
        #expect(fetchCount == 1)
        #expect(result.recovery == fresh)
        #expect(result.status == .loaded)
        #expect(upload.uploadCount == 1)
        #expect(recoveryData.foregroundReads == (leader == .foreground ? 1 : 0))
        #expect(recoveryData.backgroundReads == (leader == .observer ? 1 : 0))
        #expect(history.foregroundRuns == (leader == .foreground ? 1 : 0))
        #expect(history.backgroundRuns == (leader == .observer ? 1 : 0))
    }
}

private enum SyncLeader: Equatable {
    case foreground
    case observer
}

private struct HealthSyncDefaults {
    let name: String
    let defaults: UserDefaults
}

@MainActor
private final class ControlledHealthKitManager: HealthKitManager {
    var healthDataAvailable = true
    var weightGate: AsyncAPICallGate?

    override var isHealthDataAvailable: Bool { healthDataAvailable }

    override func refreshAuthorizationSetupStatus() async -> HealthDataSetupStatus {
        .requestCompleted
    }

    override func fetchWeightHistory(days: Int) async throws -> [WeightReading] {
        if let weightGate {
            await weightGate.markStarted()
            await weightGate.waitUntilReleased()
        }
        return []
    }
}

@MainActor
private final class ControlledRecoveryData {
    var noVisibleSamples = false
    private(set) var foregroundReads = 0
    private(set) var backgroundReads = 0

    func load(isBackground: Bool) async throws -> (RecoveryData, RecoveryBaseline?) {
        if isBackground {
            backgroundReads += 1
        } else {
            foregroundReads += 1
        }
        guard !noVisibleSamples else { throw HealthKitError.noData }
        return (testRecovery(score: isBackground ? 76 : 75), nil)
    }
}

@MainActor
private final class ControlledHistorySync {
    var shouldFail = false
    private(set) var foregroundRuns = 0
    private(set) var backgroundRuns = 0

    func run(isBackground: Bool) async -> HealthSyncReport {
        if isBackground {
            backgroundRuns += 1
        } else {
            foregroundRuns += 1
        }
        let outcome: HealthSyncOutcome = shouldFail ? .failed(.query) : .noVisibleSamples
        return HealthSyncReport(
            weight: outcome,
            hrv: outcome,
            rhr: outcome,
            sleep: outcome
        )
    }
}

@MainActor
private final class ControlledRecoveryUpload {
    private let gate: AsyncAPICallGate?
    private var failuresRemaining: Int
    private(set) var uploadCount = 0
    private(set) var didFinish = false

    init(gate: AsyncAPICallGate? = nil, failuresRemaining: Int = 0) {
        self.gate = gate
        self.failuresRemaining = failuresRemaining
    }

    func upload() async throws {
        uploadCount += 1
        if let gate {
            await gate.markStarted()
            await gate.waitUntilReleased()
        }
        if failuresRemaining > 0 {
            failuresRemaining -= 1
            throw URLError(.badServerResponse)
        }
        didFinish = true
    }
}

@MainActor
private func makeHealthSyncService(
    manager: ControlledHealthKitManager,
    recoveryData: ControlledRecoveryData,
    history: ControlledHistorySync,
    defaults: UserDefaults,
    upload: ControlledRecoveryUpload
) -> HealthKitSyncService {
    HealthKitSyncService(
        healthKitManager: manager,
        userDefaults: defaults,
        syntheticQAEnabled: false,
        recoveryDataLoader: { isBackground in
            try await recoveryData.load(isBackground: isBackground)
        },
        historySyncRunner: { isBackground in
            await history.run(isBackground: isBackground)
        },
        recoveryUploader: { _, _ in try await upload.upload() }
    )
}

private func makeHealthSyncDefaults() -> HealthSyncDefaults? {
    let name = "HealthKitSyncServiceTests.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: name) else { return nil }
    defaults.removePersistentDomain(forName: name)
    return HealthSyncDefaults(name: name, defaults: defaults)
}

private func testRecovery(score: Int) -> RecoveryData {
    RecoveryData(
        date: Date(timeIntervalSince1970: 1_700_000_000),
        hrvMs: 50,
        hrvVsBaseline: 0,
        rhrBpm: 55,
        rhrVsBaseline: 0,
        sleepHours: 7,
        sleepEfficiency: 90,
        deepSleepPercent: 20,
        score: score,
        state: .ready
    )
}
