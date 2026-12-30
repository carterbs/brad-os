import Foundation
@testable import Brad_OS_Watch

final class WatchOfflineTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ date: Date = WatchOfflineTestFixtures.baseDate) {
        self.current = date
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }

    var provider: @Sendable () -> Date {
        { [self] in now() }
    }
}

@MainActor
final class TestWatchOfflineTransport: WatchOfflineTransport {
    var isPhoneReachable: Bool = false
    var durableMessages: [[String: Any]] = []
    var updateMessages: [[String: Any]] = []
    var replyProvider: (([String: Any]) -> [String: Any]?)?

    func sendDurable(_ message: [String: Any]) async -> [String: Any]? {
        durableMessages.append(message)
        return replyProvider?(message)
    }

    func sendUpdate(_ message: [String: Any]) {
        updateMessages.append(message)
    }

    func lastData(forKey key: String, in messages: [[String: Any]]) -> Data? {
        messages.compactMap { $0[key] as? Data }.last
    }
}

@MainActor
final class TestWatchHealthEffectExecutor: WatchHealthEffectExecuting {
    var auth: WatchHealthAuthorization = .authorized
    var requestedAuthorization: WatchHealthAuthorization?
    var hasRecorded = false
    var startError: WatchHealthEffectExecutionError?
    var finishError: WatchHealthEffectExecutionError?
    var startCalls: [(workoutId: String, startedAt: Date)] = []
    var finishCalls: [(workoutId: String, startedAt: Date, endedAt: Date)] = []
    var activeWorkouts: Set<String> = []

    func authorizationStatus() -> WatchHealthAuthorization {
        auth
    }

    func requestAuthorization() async -> WatchHealthAuthorization {
        if let requestedAuthorization {
            auth = requestedAuthorization
        }
        return auth
    }

    func isSessionActive(workoutId: String) -> Bool {
        activeWorkouts.contains(workoutId)
    }

    func hasRecordedWorkout(workoutId: String) async -> Bool {
        hasRecorded
    }

    func startWorkout(workoutId: String, startedAt: Date) async throws {
        startCalls.append((workoutId, startedAt))
        if let startError {
            throw startError
        }
        activeWorkouts.insert(workoutId)
    }

    func finishWorkout(workoutId: String, startedAt: Date, endedAt: Date) async throws {
        finishCalls.append((workoutId, startedAt, endedAt))
        activeWorkouts.remove(workoutId)
        if let finishError {
            throw finishError
        }
        hasRecorded = true
    }
}

@MainActor
struct WatchOfflineControllerHarness {
    let store: OfflineWorkoutStore
    let storeStorage: OfflineWorkoutMemoryStorage
    let metadataStorage: OfflineWorkoutMemoryStorage
    let metadata: WatchOfflineLocalMetadataStore
    let health: TestWatchHealthEffectExecutor
    let transport: TestWatchOfflineTransport
    let controller: WatchOfflineWorkoutController
    let clock: WatchOfflineTestClock

    static func make(
        scope: OfflineWorkoutScope?,
        deviceId: String = "watch-device",
        storeStorage: OfflineWorkoutMemoryStorage = OfflineWorkoutMemoryStorage(),
        metadataStorage: OfflineWorkoutMemoryStorage = OfflineWorkoutMemoryStorage(),
        health: TestWatchHealthEffectExecutor? = nil,
        transport: TestWatchOfflineTransport? = nil,
        clock: WatchOfflineTestClock = WatchOfflineTestClock()
    ) -> WatchOfflineControllerHarness {
        let store = OfflineWorkoutStore(
            scope: scope,
            localDeviceId: deviceId,
            storage: storeStorage,
            replayPolicy: OfflineWorkoutReplayPolicy(
                baseDelay: 10,
                maxDelay: 60,
                jitterFraction: 0,
                maxBatchSize: 20
            ),
            nowProvider: clock.provider,
            jitterProvider: { _ in 0.5 }
        )
        let metadata = WatchOfflineLocalMetadataStore(storage: metadataStorage, now: { clock.now() })
        let health = health ?? TestWatchHealthEffectExecutor()
        let transport = transport ?? TestWatchOfflineTransport()
        let controller = WatchOfflineWorkoutController(
            store: store,
            localMetadata: metadata,
            healthExecutor: health,
            localDeviceId: deviceId,
            transport: transport,
            now: { clock.now() }
        )
        return WatchOfflineControllerHarness(
            store: store,
            storeStorage: storeStorage,
            metadataStorage: metadataStorage,
            metadata: metadata,
            health: health,
            transport: transport,
            controller: controller,
            clock: clock
        )
    }
}
