import Foundation
import Testing
import WatchConnectivity
import BradOSCore
@testable import Brad_OS

final class MockOfflineWorkoutAPIClient: OfflineWorkoutAPIClientProtocol, @unchecked Sendable {
    struct SubmitCall: Sendable {
        let workoutId: String
        let operations: [OfflineWorkoutOperation]
        let expectedRevision: Int
        let preparedPackage: ServerOfflineWorkoutPackage?
    }

    private let lock = NSLock()
    private var scheduleResult: Result<[Workout], Error> = .success([])
    private var prepareResult: Result<PreparedOfflineWorkout, Error> = .failure(
        APIError.internalError("prepare not configured")
    )
    private var submitHandler: ((String, [OfflineWorkoutOperation], Int) throws -> OfflineWorkoutOperationsResponse)?
    private var receiptResult: Result<OfflineWorkoutReceipt, Error> = .failure(
        APIError.notFound("receipt not configured")
    )
    private var scheduleCalls: [(startDate: String, endDate: String)] = []
    private var prepareCalls: [String] = []
    private var submitCalls: [SubmitCall] = []

    func setScheduleResult(_ result: Result<[Workout], Error>) {
        lock.lock()
        scheduleResult = result
        lock.unlock()
    }

    func setPrepareResult(_ result: Result<PreparedOfflineWorkout, Error>) {
        lock.lock()
        prepareResult = result
        lock.unlock()
    }

    func setSubmitHandler(
        _ handler: @escaping (String, [OfflineWorkoutOperation], Int) throws -> OfflineWorkoutOperationsResponse
    ) {
        lock.lock()
        submitHandler = handler
        lock.unlock()
    }

    func setReceiptResult(_ result: Result<OfflineWorkoutReceipt, Error>) {
        lock.lock()
        receiptResult = result
        lock.unlock()
    }

    func recordedScheduleCalls() -> [(startDate: String, endDate: String)] {
        withLock { scheduleCalls }
    }

    func recordedPrepareCalls() -> [String] {
        withLock { prepareCalls }
    }

    func recordedSubmitCalls() -> [SubmitCall] {
        withLock { submitCalls }
    }

    func getOfflineWorkoutSchedule(startDate: String, endDate: String) async throws -> [Workout] {
        let result = withLock {
            scheduleCalls.append((startDate, endDate))
            return scheduleResult
        }
        return try result.get()
    }

    func prepareOfflineWorkout(
        id: String,
        timeZone: String,
        scope: OfflineWorkoutScope
    ) async throws -> PreparedOfflineWorkout {
        let result = withLock {
            prepareCalls.append(id)
            return prepareResult
        }
        return try result.get()
    }

    func submitOfflineOperations(
        workoutId: String,
        operations: [OfflineWorkoutOperation],
        scope: OfflineWorkoutScope,
        preparedPackage: ServerOfflineWorkoutPackage?,
        expectedRevision: Int
    ) async throws -> OfflineWorkoutOperationsResponse {
        for operation in operations {
            _ = try ServerOfflineWorkoutMapper.operation(
                operation, scope: scope, preparedPackage: preparedPackage, expectedRevision: expectedRevision
            )
        }
        let handler = withLock {
            submitCalls.append(SubmitCall(
                workoutId: workoutId,
                operations: operations,
                expectedRevision: expectedRevision,
                preparedPackage: preparedPackage
            ))
            return submitHandler
        }
        guard let handler else {
            throw APIError.internalError("submit handler not configured")
        }
        return try handler(workoutId, operations, expectedRevision)
    }

    func getOfflineOperation(
        workoutId: String,
        operationId: String,
        scope: OfflineWorkoutScope
    ) async throws -> OfflineWorkoutReceipt {
        try withLock { receiptResult }.get()
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

@MainActor
final class MockPhoneWorkoutHealthRecorder: PhoneWorkoutHealthRecording {
    struct Call: Equatable {
        let workoutId: String
        let startedAt: Date
        let endedAt: Date
    }

    var isAvailable = true
    var authorization: PhoneWorkoutHealthAuthorization = .authorized
    var result: Result<Void, Error> = .success(())
    private(set) var calls: [Call] = []

    func authorizationStatus() -> PhoneWorkoutHealthAuthorization {
        authorization
    }

    func requestAuthorization() async throws {}

    func recordWorkout(workoutId: String, startedAt: Date, endedAt: Date) async throws {
        calls.append(Call(workoutId: workoutId, startedAt: startedAt, endedAt: endedAt))
        try result.get()
    }
}

@MainActor
final class CoordinatorTestWatchSession: WatchWorkoutSession {
    var activationState = WCSessionActivationState.notActivated
    var isReachable = false
    let isPaired = true
    let isWatchAppInstalled = true
    var messages: [[String: Any]] = []
    var queuedMessages: [[String: Any]] = []
    var applicationContext: [String: Any] = [:]

    func sendMessage(
        _ message: [String: Any],
        replyHandler: (([String: Any]) -> Void)?,
        errorHandler: ((Error) -> Void)?
    ) {
        messages.append(message)
        replyHandler?(["success": true])
    }

    func updateApplicationContext(_ applicationContext: [String: Any]) throws {
        self.applicationContext = applicationContext
    }

    func queueWorkoutCommand(_ message: [String: Any]) {
        queuedMessages.append(message)
    }
}

@MainActor
struct CoordinatorHarness {
    let scope: OfflineWorkoutScope
    let now: Date
    let store: OfflineWorkoutStore
    let api: MockOfflineWorkoutAPIClient
    let preparedPackageStore: ServerPreparedPackageStore
    let healthEffectStore: PhoneWorkoutHealthEffectStore
    let healthRecorder: MockPhoneWorkoutHealthRecorder
    let coordinator: PhoneOfflineWorkoutCoordinator

    static func make(
        scopeURL: String = "https://api.example.test/api/dev",
        now: Date = Date(timeIntervalSince1970: 1_800_000_000),
        watchController: WatchWorkoutService? = nil,
        healthResult: Result<Void, Error> = .success(())
    ) async throws -> CoordinatorHarness {
        let scope = try OfflineWorkoutTestFixtures.makeScope(scopeURL)
        let store = OfflineWorkoutStore(
            scope: scope,
            localDeviceId: "phone",
            storage: OfflineWorkoutMemoryStorage(),
            nowProvider: { now }
        )
        let api = MockOfflineWorkoutAPIClient()
        let preparedStore = ServerPreparedPackageStore(storage: OfflineWorkoutMemoryStorage())
        let healthStore = PhoneWorkoutHealthEffectStore(storage: OfflineWorkoutMemoryStorage())
        let healthRecorder = MockPhoneWorkoutHealthRecorder()
        healthRecorder.result = healthResult
        let coordinator = PhoneOfflineWorkoutCoordinator(
            store: store,
            apiClient: api,
            preparedPackageStore: preparedStore,
            healthRecorder: healthRecorder,
            healthEffectStore: healthStore,
            watchController: watchController,
            localDeviceId: "phone",
            nowProvider: { now },
            automaticallyRetries: false
        )
        await coordinator.activate(scope: scope)
        return CoordinatorHarness(
            scope: scope,
            now: now,
            store: store,
            api: api,
            preparedPackageStore: preparedStore,
            healthEffectStore: healthStore,
            healthRecorder: healthRecorder,
            coordinator: coordinator
        )
    }

    @discardableResult
    func seedPackage(
        workoutId: String = "workout-a",
        packageId: String = "package-a-1234"
    ) async throws -> PreparedOfflineWorkout {
        let prepared = try OfflineWorkoutTestFixtures.makePrepared(
            scope: scope,
            now: now,
            workoutId: workoutId,
            packageId: packageId
        )
        api.setPrepareResult(.success(prepared))
        let cached = try await coordinator.prepareAndCache(
            workoutId: workoutId,
            timeZone: "America/New_York",
            scope: scope
        )
        await coordinator.refreshFromStore()
        return cached
    }

    func makeWatchHandoff(package: OfflineWorkoutPackage) async throws -> OfflineWorkoutHandoffTransfer {
        let watchStore = OfflineWorkoutStore(
            scope: scope,
            localDeviceId: "watch",
            storage: OfflineWorkoutMemoryStorage(),
            nowProvider: { now }
        )
        _ = try await watchStore.storePackage(package)
        let started = try await watchStore.startAttempt(workoutId: package.workoutId)
        let handoff = try await watchStore.beginHandoff(
            attemptId: started.snapshot.attempt.attemptId,
            toDeviceId: coordinator.localDeviceId
        )
        return try await watchStore.handoffTransfer(
            handoffId: handoff.handoffId,
            attemptId: started.snapshot.attempt.attemptId
        )
    }

    func configureAcceptingServer() {
        api.setSubmitHandler(OfflineWorkoutTestFixtures.acceptingSubmitHandler(now: now))
    }
}

enum OfflineWorkoutTestFixtures {
    static func makeScope(_ urlString: String) throws -> OfflineWorkoutScope {
        let baseURL = try #require(URL(string: urlString))
        return try #require(OfflineWorkoutScope(
            installationId: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
            apiBaseURL: baseURL,
            pairingEpoch: "pairing-a"
        ))
    }

    static func makeServerPackage(
        now: Date,
        workoutId: String = "workout-a",
        packageId: String = "package-a-1234",
        targetReps: Int = 8
    ) -> ServerOfflineWorkoutPackage {
        ServerOfflineWorkoutPackage(
            protocolVersion: 1,
            schemaVersion: 1,
            packageId: packageId,
            sourceRevision: "source-rev-1234",
            generatedAt: now,
            expiresAt: now.addingTimeInterval(14 * 24 * 60 * 60),
            revision: 0,
            workoutId: workoutId,
            status: "pending",
            mesocycleId: "meso-a",
            planDayId: "day-a",
            weekNumber: 2,
            durationWeeks: 7,
            scheduledDate: "2026-12-29",
            timeZone: "America/New_York",
            planDayName: "Lower A",
            exercises: [
                ServerOfflineWorkoutExercise(
                    exerciseId: "bench",
                    exerciseName: "Bench Press",
                    order: 0,
                    restSeconds: 120,
                    warmupSets: [
                        ServerOfflineWorkoutWarmup(warmupNumber: 1, targetWeight: 40, targetReps: 8)
                    ],
                    sets: [
                        ServerOfflineWorkoutSet(
                            setId: "bench-1",
                            setNumber: 1,
                            targetWeight: 100,
                            targetReps: targetReps,
                            status: "pending",
                            actualWeight: nil,
                            actualReps: nil
                        )
                    ]
                )
            ]
        )
    }

    static func makePrepared(
        scope: OfflineWorkoutScope,
        now: Date,
        workoutId: String = "workout-a",
        packageId: String = "package-a-1234"
    ) throws -> PreparedOfflineWorkout {
        let serverPackage = makeServerPackage(now: now, workoutId: workoutId, packageId: packageId)
        let sharedPackage = try ServerOfflineWorkoutMapper.sharedPackage(
            from: serverPackage,
            scope: scope
        )
        return PreparedOfflineWorkout(
            package: sharedPackage,
            serverPackage: serverPackage,
            serverScope: ServerOfflineWorkoutMapper.serverScope(from: scope)
        )
    }

    static func makeScheduleWorkout(
        workoutId: String = "workout-a",
        now: Date,
        status: WorkoutStatus = .pending
    ) -> Workout {
        Workout(
            id: workoutId,
            mesocycleId: "meso-a",
            planDayId: "day-a",
            weekNumber: 2,
            scheduledDate: now,
            status: status,
            planDayName: "Lower A"
        )
    }

    static func acceptingSubmitHandler(
        now: Date
    ) -> (String, [OfflineWorkoutOperation], Int) throws -> OfflineWorkoutOperationsResponse {
        { workoutId, operations, expectedRevision in
            guard let operation = operations.first else {
                throw APIError.validation("No operation supplied")
            }
            let revision = expectedRevision + 1
            let effects: [OfflineWorkoutEffectReceipt] = operation.kind == .complete
                ? [OfflineWorkoutEffectReceipt(
                    effectId: "effect-\(operation.operationId)",
                    kind: .progression,
                    status: .completed,
                    mandatory: true,
                    completedAt: now
                )]
                : []
            let receipt = OfflineWorkoutReceipt(
                operationId: operation.operationId,
                workoutId: workoutId,
                attemptId: operation.attemptId,
                status: .accepted,
                serverRevision: revision,
                acceptedAt: now,
                effects: effects,
                isTerminal: operation.kind == .complete
            )
            return OfflineWorkoutOperationsResponse(
                workoutId: workoutId,
                attemptId: operation.attemptId,
                serverRevision: revision,
                results: [
                    OfflineWorkoutOperationResult(
                        operationId: operation.operationId,
                        status: .accepted,
                        receipt: receipt,
                        errorCode: nil,
                        errorMessage: nil
                    )
                ]
            )
        }
    }
}
