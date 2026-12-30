import Foundation
import Testing
import WatchConnectivity
import BradOSCore
@testable import Brad_OS

@MainActor
struct WatchWorkoutControllerTests {
    @Test func watchCanJoinAfterWorkoutStarts() throws {
        let session = TestWatchWorkoutSession()
        let defaults = try makeDefaults()
        let controller = WatchWorkoutController(defaults: defaults, session: session)
        var workout = makeWorkout()
        let originalStart = Date(timeIntervalSince1970: 1_800_000_000)
        workout.startedAt = originalStart

        controller.sendWorkoutContext(from: workout)
        workout.planDayName = "Updated workout"
        controller.sendWorkoutContext(from: workout)
        #expect(session.messages.isEmpty)

        session.activationState = .activated
        controller.watchConnectionDidChange()
        let stateData = try #require(session.applicationContext[WCMessageKey.applicationState] as? Data)
        let state = try JSONDecoder().decode(WorkoutApplicationContext.self, from: stateData)
        #expect(state.workoutElapsedState?.isActive == true)

        session.isReachable = true
        controller.watchConnectionDidChange()
        let contextData = try #require(session.messages.compactMap { $0[WCMessageKey.workoutContext] as? Data }.last)
        let context = try JSONDecoder().decode(WatchWorkoutContext.self, from: contextData)
        #expect(context.workoutId == workout.id)
        #expect(context.dayName == "Updated workout")
        let startMessage = try #require(session.messages.last { $0["command"] as? String == "start" })
        let elapsedData = try #require(startMessage["workoutElapsedState"] as? Data)
        let elapsedState = try JSONDecoder().decode(WorkoutElapsedState.self, from: elapsedData)
        #expect(startMessage["workoutId"] as? String == workout.id)
        #expect(elapsedState.workoutId == workout.id)
        #expect(elapsedState.startedAt == originalStart)
        #expect(elapsedState.isActive)
    }

    @Test func reconnectDoesNotRestartACompletedWorkout() throws {
        let session = TestWatchWorkoutSession()
        let controller = WatchWorkoutController(defaults: try makeDefaults(), session: session)
        var workout = makeWorkout()

        controller.sendWorkoutContext(from: workout)
        workout.status = .completed
        controller.sendWorkoutElapsedState(from: workout)

        session.activationState = .activated
        session.isReachable = true
        controller.watchConnectionDidChange()

        #expect(session.messages.allSatisfy { $0["command"] == nil && $0[WCMessageKey.workoutContext] == nil })
        let stateData = try #require(session.applicationContext[WCMessageKey.applicationState] as? Data)
        let state = try JSONDecoder().decode(WorkoutApplicationContext.self, from: stateData)
        #expect(state.workoutElapsedState?.status == .ended)
    }

    @Test func watchCompletionRequiresEveryExerciseToBeFinished() async throws {
        let session = TestWatchWorkoutSession()
        let controller = WatchWorkoutController(defaults: try makeDefaults(), session: session)
        let api = MockAPIClient()
        var workout = makeWorkout()
        workout.exercises = [
            exercise(id: "bench", status: .completed),
            exercise(id: "row", status: .pending)
        ]
        controller.sendWorkoutContext(from: workout)
        api.mockWorkout = workout

        let earlyReply = await controller.workoutCompletionReply(for: workout.id, apiClient: api)
        #expect(earlyReply["success"] as? Bool == false)
        #expect(api.mockWorkout?.status == .inProgress)

        workout.exercises?[1] = exercise(id: "row", status: .completed)
        api.mockWorkout = workout
        #expect(controller.beginSetWrite(workoutId: workout.id, itemId: "row-set"))
        let inFlightReply = await controller.workoutCompletionReply(for: workout.id, apiClient: api)
        #expect(inFlightReply["success"] as? Bool == false)
        #expect(api.mockWorkout?.status == .inProgress)
        controller.endSetWrite(workoutId: workout.id, itemId: "row-set")

        let reply = await controller.workoutCompletionReply(for: workout.id, apiClient: api)
        #expect(reply["success"] as? Bool == true)
        #expect(api.mockWorkout?.status == .completed)
        #expect(controller.completedWorkout?.id == workout.id)
        let stateData = try #require(reply[WCMessageKey.applicationState] as? Data)
        let state = try JSONDecoder().decode(WorkoutApplicationContext.self, from: stateData)
        #expect(state.workoutElapsedState?.status == .ended)
    }

    @Test func failedWatchCompletionLeavesTheWorkoutActiveForRetry() async throws {
        let controller = WatchWorkoutController(defaults: try makeDefaults(), session: TestWatchWorkoutSession())
        let api = MockAPIClient()
        var workout = makeWorkout()
        workout.exercises = [exercise(id: "bench", status: .completed)]
        controller.sendWorkoutContext(from: workout)
        api.mockWorkout = workout
        api.shouldFail = true

        let failedReply = await controller.workoutCompletionReply(for: workout.id, apiClient: api)
        #expect(failedReply["success"] as? Bool == false)
        #expect(api.mockWorkout?.status == .inProgress)
        #expect(controller.completedWorkout == nil)

        api.shouldFail = false
        let retry = await controller.workoutCompletionReply(for: workout.id, apiClient: api)
        #expect(retry["success"] as? Bool == true)
        let duplicate = await controller.workoutCompletionReply(for: workout.id, apiClient: api)
        #expect(duplicate["success"] as? Bool == true)
    }

    @Test func restSyncReplyIncludesCurrentMatchedWorkoutContext() throws {
        let session = TestWatchWorkoutSession()
        session.activationState = .activated
        session.isReachable = true
        let controller = WatchWorkoutController(
            defaults: try makeDefaults(),
            session: session,
            watchPresentation: WatchWorkoutPresentationBridge(scopeTokenProvider: { "scope-1" })
        )
        var workout = makeWorkout()
        workout.exercises = [exercise(id: "bench", status: .pending)]

        controller.sendWorkoutContext(from: workout)
        let reply = controller.makeRestTimerSyncReply()

        let stateData = try #require(reply[WCMessageKey.applicationState] as? Data)
        let state = try JSONDecoder().decode(WorkoutApplicationContext.self, from: stateData)
        #expect(state.workoutElapsedState?.workoutId == workout.id)
        #expect(state.watchActiveSnapshot?.workoutId == workout.id)

        let contextData = try #require(reply[WCMessageKey.workoutContext] as? Data)
        let context = try JSONDecoder().decode(WatchWorkoutContext.self, from: contextData)
        #expect(context.workoutId == workout.id)
        #expect(context.exercises.first?.sets.first?.setId == "bench-set")
        #expect(context.exercises.first?.sets.first?.status == "pending")
        #expect(session.applicationContext[WCMessageKey.workoutContext] == nil)
    }

    @Test func restSyncReplyOmitsContextAfterWorkoutEnds() throws {
        let session = TestWatchWorkoutSession()
        session.activationState = .activated
        let controller = WatchWorkoutController(
            defaults: try makeDefaults(),
            session: session,
            watchPresentation: WatchWorkoutPresentationBridge(scopeTokenProvider: { "scope-1" })
        )
        var workout = makeWorkout()
        workout.exercises = [exercise(id: "bench", status: .pending)]
        controller.sendWorkoutContext(from: workout)
        workout.status = .completed

        controller.sendWorkoutElapsedState(from: workout)
        let reply = controller.makeRestTimerSyncReply()

        let stateData = try #require(reply[WCMessageKey.applicationState] as? Data)
        let state = try JSONDecoder().decode(WorkoutApplicationContext.self, from: stateData)
        #expect(state.workoutElapsedState?.status == .ended)
        #expect(state.watchActiveSnapshot?.status == .ended)
        #expect(reply[WCMessageKey.workoutContext] == nil)
    }

    private func exercise(id: String, status: SetStatus) -> WorkoutExercise {
        let set = WorkoutSet(
            id: "\(id)-set",
            workoutId: "workout",
            exerciseId: id,
            setNumber: 1,
            targetReps: 10,
            targetWeight: 100,
            status: status
        )
        return WorkoutExercise(
            exerciseId: id,
            exerciseName: id,
            sets: [set],
            totalSets: 1,
            completedSets: status == .completed ? 1 : 0,
            restSeconds: 90
        )
    }

    private func makeWorkout() -> Workout {
        Workout(
            id: "workout",
            mesocycleId: "mesocycle",
            planDayId: "plan-day",
            weekNumber: 1,
            scheduledDate: Date(),
            status: .inProgress,
            startedAt: Date(),
            planDayName: "Upper"
        )
    }

    private func makeDefaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: UUID().uuidString))
    }
}

@MainActor
private final class TestWatchWorkoutSession: WatchWorkoutSession {
    var activationState = WCSessionActivationState.notActivated
    var isReachable = false
    let isPaired = true
    let isWatchAppInstalled = true
    var messages: [[String: Any]] = []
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

    var transfers: [[String: Any]] = []

    func queueWorkoutCommand(_ message: [String: Any]) {
        transfers.append(message)
    }
}

@MainActor
struct MorningPromptTransferTests {
    @Test func queuedUntilActivationThenRetriesOnlyFailures() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = try #require(Calendar.current.date(bySettingHour: 7, minute: 30, second: 0, of: Date()))
        let prompt = try #require(MorningPrompt.make(lastSleep: now, hours: 7, score: 78, now: now))
        let relay = MorningRatingRelay(defaults: defaults)
        let session = TestWatchWorkoutSession()
        relay.send(prompt, via: session)
        #expect(session.transfers.isEmpty)
        session.activationState = .activated
        relay.sendPending(via: session, now: now)
        relay.sendPending(via: session, now: now)
        #expect(session.transfers.count == 1)
        let data = try #require(session.transfers.first?[MorningPrompt.key] as? Data)
        #expect(try JSONDecoder().decode(MorningPrompt.self, from: data) == prompt)
        relay.transferFinished(data, failed: true)
        relay.sendPending(via: session, now: now)
        relay.transferFinished(data, failed: false)
        relay.sendPending(via: session, now: now)
        #expect(session.transfers.count == 2)
    }
}

// MARK: - Workout Read Ordering Tests

@MainActor
struct WorkoutReadOrderingTests {
    @Test func lateSuccessfulReadCannotUndoConfirmedSetLog() async throws {
        let fixture = try WorkoutReadOrderingFixture()
        let initialWorkout = fixture.makeWorkout(setStatus: .pending, includeNextSet: true)
        let completedWorkout = fixture.makeWorkout(setStatus: .completed, includeNextSet: true)
        try await fixture.loadInitial(initialWorkout)

        let race = try await fixture.beginSetLogRace(
            delayedRead: .success(initialWorkout),
            completedWorkout: completedWorkout
        )

        #expect(fixture.viewState.workout?.firstSetStatus == .completed)
        let publication = try #require(fixture.publisher.publications.last)
        #expect(publication.workout.firstSetStatus == .completed)
        #expect(publication.restTimerSnapshot.timer?.workoutId == fixture.workoutId)
        #expect(publication.restTimerSnapshot.timer?.exerciseId == "bench")
        #expect(publication.restTimerSnapshot.timer?.setNumber == 1)
        #expect(publication.restTimerSnapshot == fixture.restTimer.latestSnapshot)
        #expect(fixture.latestWatchContext()?.exercises.first?.sets.first?.status == "completed")

        race.oldReadGate.release()
        let delayedResult = await race.oldReadTask.value
        #expect(delayedResult.isSuperseded)
        #expect(fixture.viewState.workout?.firstSetStatus == .completed)
        #expect(fixture.publisher.publications.count == 1)
        #expect(fixture.publisher.unavailableRequests.isEmpty)
        #expect(fixture.latestWatchContext()?.exercises.first?.sets.first?.status == "completed")

        let logCount = fixture.api.logSetCallCount
        let publicationCount = fixture.publisher.publications.count
        await fixture.view.logSet(race.pendingSet, exercise: race.exercise)
        #expect(fixture.api.logSetCallCount == logCount)
        #expect(fixture.publisher.publications.count == publicationCount)
        #expect(fixture.viewState.workout?.firstSetStatus == .completed)
    }

    @Test func lateFailedReadCannotUndoConfirmedSetLog() async throws {
        let fixture = try WorkoutReadOrderingFixture()
        let initialWorkout = fixture.makeWorkout(setStatus: .pending)
        let completedWorkout = fixture.makeWorkout(setStatus: .completed)
        try await fixture.loadInitial(initialWorkout)

        let race = try await fixture.beginSetLogRace(
            delayedRead: .failure(APIError.internalError("delayed read failed")),
            completedWorkout: completedWorkout
        )
        #expect(fixture.viewState.workout?.firstSetStatus == .completed)

        race.oldReadGate.release()
        let delayedResult = await race.oldReadTask.value
        #expect(delayedResult.isSuperseded)
        #expect(fixture.viewState.workout?.firstSetStatus == .completed)
        #expect(fixture.viewState.error == nil)
        #expect(fixture.publisher.publications.count == 1)
        #expect(fixture.publisher.unavailableRequests.isEmpty)
        #expect(fixture.latestWatchContext()?.exercises.first?.sets.first?.status == "completed")
    }

    @Test func reverseOrderReadsKeepOnlyTheLatestSnapshot() async throws {
        let fixture = try WorkoutReadOrderingFixture()
        try await fixture.loadInitial(fixture.makeWorkout(setStatus: .pending))
        fixture.publisher.reset()

        let olderGate = AsyncTestGate()
        fixture.api.enqueueGet(
            .success(fixture.makeWorkout(setStatus: .pending)),
            gate: olderGate
        )
        let olderTask = Task { await fixture.view.refreshVerifiedWorkoutSnapshot() }
        await olderGate.waitUntilStarted()

        let newerGate = AsyncTestGate()
        fixture.api.enqueueGet(
            .success(fixture.makeWorkout(setStatus: .completed)),
            gate: newerGate
        )
        let newerTask = Task { await fixture.view.refreshVerifiedWorkoutSnapshot() }
        await newerGate.waitUntilStarted()

        newerGate.release()
        let newerResult = await newerTask.value
        #expect(newerResult.acceptedWorkout?.firstSetStatus == .completed)
        #expect(fixture.publisher.publications.count == 1)

        olderGate.release()
        let olderResult = await olderTask.value
        #expect(olderResult.isSuperseded)
        #expect(fixture.viewState.workout?.firstSetStatus == .completed)
        #expect(fixture.publisher.publications.count == 1)
        #expect(fixture.publisher.publications.last?.workout.firstSetStatus == .completed)
        #expect(fixture.latestWatchContext()?.exercises.first?.sets.first?.status == "completed")
    }

    @Test func matchingWatchCompletionRejectsAnOlderInProgressRead() async throws {
        let fixture = try WorkoutReadOrderingFixture()
        try await fixture.loadInitial(fixture.makeWorkout(setStatus: .pending))
        fixture.publisher.reset()
        #expect(fixture.restTimer.start(
            workoutId: fixture.workoutId,
            targetSeconds: 60,
            exerciseId: "bench",
            exerciseName: "Bench",
            setNumber: 1
        ))

        let oldReadGate = AsyncTestGate()
        fixture.api.enqueueGet(
            .success(fixture.makeWorkout(setStatus: .pending)),
            gate: oldReadGate
        )
        let oldReadTask = Task { await fixture.view.loadWorkout() }
        await oldReadGate.waitUntilStarted()
        #expect(fixture.viewState.isLoading)

        let completionReadGate = AsyncTestGate()
        let finishedWorkout = fixture.makeWorkout(setStatus: .completed)
        fixture.api.enqueueGet(.success(finishedWorkout), gate: completionReadGate)
        fixture.api.setCompleteWorkoutResult(
            .success(fixture.makeWorkout(setStatus: .completed, status: .completed))
        )
        let completionTask = Task {
            await fixture.controller.workoutCompletionReply(for: fixture.workoutId, apiClient: fixture.api)
        }
        await completionReadGate.waitUntilStarted()
        let reconnectRead = await fixture.view.refreshVerifiedWorkoutSnapshot()
        #expect(reconnectRead.isSuperseded)
        completionReadGate.release()
        let reply = await completionTask.value
        #expect(reply["success"] as? Bool == true)
        let completed = try #require(fixture.controller.completedWorkout)
        fixture.view.showCompletedWorkout(completed)

        #expect(fixture.viewState.workout?.status == .completed)
        #expect(fixture.restTimer.activeState == nil)
        #expect(fixture.publisher.publications.last?.workout.status == .completed)
        #expect(fixture.publisher.publications.last?.restTimerSnapshot.timer == nil)
        #expect(fixture.latestWatchElapsedStatus() == .ended)

        oldReadGate.release()
        await oldReadTask.value
        #expect(!fixture.viewState.isLoading)
        #expect(fixture.viewState.workout?.status == .completed)
        #expect(fixture.publisher.publications.count == 1)
        #expect(fixture.latestWatchElapsedStatus() == .ended)
    }

    @Test func watchCompletionInvalidatesAReadWithoutAViewPresentation() async throws {
        let fixture = try WorkoutReadOrderingFixture()
        let coordinator = fixture.controller.workoutReadCoordinator
        let presentation = coordinator.beginPresentation(for: fixture.workoutId)
        let read = try #require(coordinator.issueRead(
            for: fixture.workoutId,
            presentation: presentation
        ))

        fixture.api.enqueueGet(.success(fixture.makeWorkout(setStatus: .completed)))
        fixture.api.setCompleteWorkoutResult(
            .success(fixture.makeWorkout(setStatus: .completed, status: .completed))
        )
        let reply = await fixture.controller.workoutCompletionReply(
            for: fixture.workoutId,
            apiClient: fixture.api
        )

        #expect(reply["success"] as? Bool == true)
        #expect(!coordinator.isCurrent(read))
    }

    @Test func navigationInvalidationKeepsLoadingOwnedByTheNewerRead() async throws {
        let fixture = try WorkoutReadOrderingFixture()
        try await fixture.loadInitial(fixture.makeWorkout(setStatus: .pending))
        fixture.publisher.reset()

        let staleGate = AsyncTestGate()
        fixture.api.enqueueGet(
            .failure(APIError.internalError("stale read failed")),
            gate: staleGate
        )
        let staleTask = Task { await fixture.view.loadWorkout() }
        await staleGate.waitUntilStarted()

        fixture.view.endWorkoutPresentation()
        _ = fixture.view.ensureWorkoutPresentation()
        let currentGate = AsyncTestGate()
        fixture.api.enqueueGet(
            .success(fixture.makeWorkout(setStatus: .pending)),
            gate: currentGate
        )
        let currentTask = Task { await fixture.view.loadWorkout() }
        await currentGate.waitUntilStarted()

        staleGate.release()
        await staleTask.value
        #expect(fixture.viewState.isLoading)
        #expect(fixture.viewState.error == nil)
        #expect(fixture.publisher.unavailableRequests.isEmpty)

        currentGate.release()
        await currentTask.value
        #expect(!fixture.viewState.isLoading)
        #expect(fixture.viewState.error == nil)
        #expect(fixture.viewState.workout?.firstSetStatus == .pending)
        #expect(fixture.publisher.unavailableRequests.isEmpty)
    }

    @Test func currentFailedReadMarksTheActivityUnavailable() async throws {
        let fixture = try WorkoutReadOrderingFixture()
        try await fixture.loadInitial(fixture.makeWorkout(setStatus: .pending))
        fixture.publisher.reset()

        fixture.api.enqueueGet(.failure(APIError.internalError("current read failed")))
        let refreshResult = await fixture.view.refreshVerifiedWorkoutSnapshot()
        #expect(refreshResult.isFailed)
        #expect(fixture.publisher.unavailableRequests.count == 1)
        #expect(fixture.publisher.unavailableRequests.last?.workoutId == fixture.workoutId)

        fixture.api.enqueueGet(.failure(APIError.internalError("load read failed")))
        await fixture.view.loadWorkout()
        #expect(fixture.viewState.error != nil)
        #expect(!fixture.viewState.isLoading)
        #expect(fixture.publisher.unavailableRequests.count == 2)
        #expect(fixture.viewState.workout?.firstSetStatus == .pending)
    }
}

@MainActor
private final class WorkoutReadOrderingFixture {
    let workoutId: String
    let api: ControllableWorkoutAPIClient
    let session: TestWatchWorkoutSession
    let stateManager: WorkoutStateManager
    let restTimer: RestTimerManager
    let controller: WatchWorkoutController
    let publisher: RecordingWorkoutLiveActivityPublisher
    let viewState: WorkoutViewState
    let view: WorkoutView

    init() throws {
        let workoutId = "workout"
        let api = ControllableWorkoutAPIClient()
        let session = TestWatchWorkoutSession()
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let stateManager = WorkoutStateManager(userDefaults: defaults)
        stateManager.initializeForWorkout(workoutId: workoutId)
        let restTimer = RestTimerManager(
            stateManager: stateManager,
            userDefaults: defaults,
            clock: { Date(timeIntervalSince1970: 1_800_000_000) },
            notificationScheduler: NoopWorkoutReadScheduler(),
            completionCuePlayer: NoopWorkoutReadCuePlayer()
        )
        session.activationState = .activated
        session.isReachable = true
        let publisher = RecordingWorkoutLiveActivityPublisher()
        let stateManagerForCallback = stateManager
        let controller = WatchWorkoutController(
            defaults: defaults,
            session: session,
            onWorkoutCompleted: { completed in
                restTimer.dismiss(forWorkoutId: completed.id)
                stateManagerForCallback.clearState(for: completed.id)
                publisher.scheduleReconciliation(
                    workout: completed,
                    restTimerSnapshot: restTimer.latestSnapshot,
                    verifiedAt: Date()
                )
            }
        )
        let viewState = WorkoutViewState()
        let view = WorkoutView(
            workoutId: workoutId,
            dependencies: WorkoutViewDependencies(
                appState: nil,
                apiClient: api,
                watchWorkoutController: controller,
                stateManager: stateManager,
                restTimer: restTimer,
                liveActivityPublisher: publisher,
                viewState: viewState
            )
        )
        self.workoutId = workoutId
        self.api = api
        self.session = session
        self.stateManager = stateManager
        self.restTimer = restTimer
        self.controller = controller
        self.publisher = publisher
        self.viewState = viewState
        self.view = view
    }

    func loadInitial(_ workout: Workout) async throws {
        api.enqueueGet(.success(workout))
        await view.loadWorkout()
        #expect(viewState.workout?.id == workoutId)
        #expect(!viewState.isLoading)
        publisher.reset()
    }

    func beginSetLogRace(
        delayedRead: Result<Workout, Error>,
        completedWorkout: Workout
    ) async throws -> SetLogReadRace {
        let initialSet = try #require(viewState.workout?.exercises?.first?.sets.first)
        let exercise = try #require(viewState.workout?.exercises?.first)
        let oldReadGate = AsyncTestGate()
        api.enqueueGet(delayedRead, gate: oldReadGate)
        let oldReadTask = Task { await view.refreshVerifiedWorkoutSnapshot() }
        await oldReadGate.waitUntilStarted()

        let verifiedGate = AsyncTestGate()
        api.enqueueGet(.success(completedWorkout), gate: verifiedGate)
        var loggedSet = initialSet
        loggedSet.status = .completed
        loggedSet.actualReps = initialSet.targetReps
        loggedSet.actualWeight = initialSet.targetWeight
        api.setLogSetResult(.success(loggedSet))
        let logTask = Task { await view.logSet(initialSet, exercise: exercise) }
        await verifiedGate.waitUntilStarted()
        verifiedGate.release()
        await logTask.value

        return SetLogReadRace(
            oldReadGate: oldReadGate,
            oldReadTask: oldReadTask,
            pendingSet: initialSet,
            exercise: exercise
        )
    }

    func makeWorkout(
        setStatus: SetStatus,
        status: WorkoutStatus = .inProgress,
        includeNextSet: Bool = false
    ) -> Workout {
        let set = WorkoutSet(
            id: "bench-set-1",
            workoutId: workoutId,
            exerciseId: "bench",
            setNumber: 1,
            targetReps: 10,
            targetWeight: 100,
            actualReps: setStatus == .completed ? 10 : nil,
            actualWeight: setStatus == .completed ? 100 : nil,
            status: setStatus
        )
        let nextSet = WorkoutSet(
            id: "bench-set-2",
            workoutId: workoutId,
            exerciseId: "bench",
            setNumber: 2,
            targetReps: 10,
            targetWeight: 100,
            status: .pending
        )
        let sets = includeNextSet ? [set, nextSet] : [set]
        let exercise = WorkoutExercise(
            exerciseId: "bench",
            exerciseName: "Bench",
            sets: sets,
            totalSets: sets.count,
            completedSets: setStatus == .completed ? 1 : 0,
            restSeconds: 90
        )
        return Workout(
            id: workoutId,
            mesocycleId: "mesocycle",
            planDayId: "plan-day",
            weekNumber: 1,
            scheduledDate: Date(timeIntervalSince1970: 1_799_000_000),
            status: status,
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            exercises: [exercise],
            planDayName: "Upper"
        )
    }

    func latestWatchContext() -> WatchWorkoutContext? {
        guard let data = session.messages
            .compactMap({ $0[WCMessageKey.workoutContext] as? Data })
            .last else { return nil }
        return try? JSONDecoder().decode(WatchWorkoutContext.self, from: data)
    }

    func latestWatchElapsedStatus() -> WorkoutElapsedStatus? {
        guard let data = session.applicationContext[WCMessageKey.applicationState] as? Data,
              let state = try? JSONDecoder().decode(WorkoutApplicationContext.self, from: data) else {
            return nil
        }
        return state.workoutElapsedState?.status
    }
}

@MainActor
private struct SetLogReadRace {
    let oldReadGate: AsyncTestGate
    let oldReadTask: Task<WorkoutRefreshResult, Never>
    let pendingSet: WorkoutSet
    let exercise: WorkoutExercise
}

@MainActor
private final class RecordingWorkoutLiveActivityPublisher: WorkoutLiveActivityPublishing {
    struct Publication {
        let workout: Workout
        let restTimerSnapshot: RestTimerSnapshot
        let verifiedAt: Date
    }

    struct UnavailableRequest {
        let workoutId: String
        let requestedAt: Date
    }

    private(set) var publications: [Publication] = []
    private(set) var unavailableRequests: [UnavailableRequest] = []

    func scheduleReconciliation(
        workout: Workout,
        restTimerSnapshot: RestTimerSnapshot,
        verifiedAt: Date
    ) {
        publications.append(Publication(
            workout: workout,
            restTimerSnapshot: restTimerSnapshot,
            verifiedAt: verifiedAt
        ))
    }

    func scheduleUnavailable(forWorkoutId workoutId: String, requestedAt: Date) {
        unavailableRequests.append(UnavailableRequest(workoutId: workoutId, requestedAt: requestedAt))
    }

    func reset() {
        publications.removeAll()
        unavailableRequests.removeAll()
    }
}

@MainActor
private final class NoopWorkoutReadScheduler: RestTimerNotificationScheduling {
    func schedule(deadline: Date, now: Date, timerID: UUID) {}
    func cancel() {}
    func canMakeSound(completion: @escaping @MainActor (Bool) -> Void) { completion(false) }
}

@MainActor
private final class NoopWorkoutReadCuePlayer: RestTimerCompletionCuePlaying {
    func playCompletionCue() {}
}

private final class AsyncTestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var released = false
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var releasedContinuation: CheckedContinuation<Void, Never>?

    func arriveAndWait() async {
        markStarted()
        await withCheckedContinuation { continuation in
            lock.lock()
            if released {
                lock.unlock()
                continuation.resume()
            } else {
                releasedContinuation = continuation
                lock.unlock()
            }
        }
    }

    func waitUntilStarted() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if started {
                lock.unlock()
                continuation.resume()
            } else {
                startedContinuation = continuation
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        released = true
        let continuation = releasedContinuation
        releasedContinuation = nil
        lock.unlock()
        continuation?.resume()
    }

    private func markStarted() {
        lock.lock()
        started = true
        let continuation = startedContinuation
        startedContinuation = nil
        lock.unlock()
        continuation?.resume()
    }
}

private final class ControllableWorkoutAPIClient: APIClientProtocol, @unchecked Sendable {
    private struct GetResponse {
        let result: Result<Workout, Error>
        let gate: AsyncTestGate?
    }

    private let lock = NSLock()
    private var getResponses: [GetResponse] = []
    private var logSetResult: Result<WorkoutSet, Error> = .failure(unsupported())
    private var completeWorkoutResult: Result<Workout, Error> = .failure(unsupported())
    private var loggedSetCount = 0
    private var workoutGetCount = 0

    var logSetCallCount: Int {
        withLock { loggedSetCount }
    }

    var getWorkoutCallCount: Int {
        withLock { workoutGetCount }
    }

    func enqueueGet(_ result: Result<Workout, Error>, gate: AsyncTestGate? = nil) {
        withLock {
            getResponses.append(GetResponse(result: result, gate: gate))
        }
    }

    func setLogSetResult(_ result: Result<WorkoutSet, Error>) {
        withLock { logSetResult = result }
    }

    func setCompleteWorkoutResult(_ result: Result<Workout, Error>) {
        withLock { completeWorkoutResult = result }
    }

    func getWorkout(id: String) async throws -> Workout {
        let response = withLock { () -> GetResponse? in
            workoutGetCount += 1
            guard !getResponses.isEmpty else { return nil }
            return getResponses.removeFirst()
        }
        guard let response else {
            throw APIError.internalError("No queued getWorkout response")
        }
        if let gate = response.gate {
            await gate.arriveAndWait()
        }
        return try response.result.get()
    }

    func logSet(id: String, actualReps: Int, actualWeight: Double) async throws -> WorkoutSet {
        let result = withLock {
            loggedSetCount += 1
            return logSetResult
        }
        return try result.get()
    }

    func startWorkout(id: String) async throws -> Workout {
        throw Self.unsupported()
    }

    func completeWorkout(id: String) async throws -> Workout {
        let result = withLock { completeWorkoutResult }
        return try result.get()
    }

    func getTodaysWorkout(localDate: String) async throws -> Workout? { throw Self.unsupported() }
    func getWorkoutSchedule(startDate: String, endDate: String) async throws -> [Workout] { throw Self.unsupported() }
    func skipWorkout(id: String) async throws -> Workout { throw Self.unsupported() }
    func skipSet(id: String) async throws -> WorkoutSet { throw Self.unsupported() }
    func unlogSet(id: String) async throws -> WorkoutSet { throw Self.unsupported() }
    func addSet(workoutId: String, exerciseId: String) async throws -> ModifySetCountResult { throw Self.unsupported() }
    func removeSet(workoutId: String, exerciseId: String) async throws -> ModifySetCountResult { throw Self.unsupported() }
    func getExercises() async throws -> [Exercise] { throw Self.unsupported() }
    func getExercise(id: String) async throws -> Exercise { throw Self.unsupported() }
    func createExercise(name: String, weightIncrement: Double) async throws -> Exercise { throw Self.unsupported() }
    func updateExercise(id: String, name: String?, weightIncrement: Double?) async throws -> Exercise { throw Self.unsupported() }
    func deleteExercise(id: String) async throws { throw Self.unsupported() }
    func getExerciseHistory(id: String) async throws -> ExerciseHistory { throw Self.unsupported() }
    func getPreviousExerciseSessions(ids: [String], excludingWorkoutId: String) async throws -> [PreviousExerciseSessionResult] {
        throw Self.unsupported()
    }
    func getPreviousExerciseSession(id: String, excludingWorkoutId: String) async throws -> PreviousExerciseSession? { throw Self.unsupported() }
    func getPlans() async throws -> [Plan] { throw Self.unsupported() }
    func getPlan(id: String) async throws -> Plan { throw Self.unsupported() }
    func createPlan(name: String, durationWeeks: Int) async throws -> Plan { throw Self.unsupported() }
    func updatePlan(id: String, name: String?, durationWeeks: Int?) async throws -> Plan { throw Self.unsupported() }
    func deletePlan(id: String) async throws { throw Self.unsupported() }
    func getPlanDays(planId: String) async throws -> [PlanDay] { throw Self.unsupported() }
    func updatePlanDayExerciseOrder(planId: String, dayId: String, exerciseIds: [String]) async throws -> PlanDayExerciseOrderResult { throw Self.unsupported() }
    func getMesocycles() async throws -> [Mesocycle] { throw Self.unsupported() }
    func getActiveMesocycle() async throws -> Mesocycle? { throw Self.unsupported() }
    func getMesocycle(id: String) async throws -> Mesocycle { throw Self.unsupported() }
    func createMesocycle(planId: String, startDate: Date) async throws -> Mesocycle { throw Self.unsupported() }
    func startMesocycle(id: String) async throws -> Mesocycle { throw Self.unsupported() }
    func completeMesocycle(id: String) async throws -> Mesocycle { throw Self.unsupported() }
    func cancelMesocycle(id: String) async throws -> Mesocycle { throw Self.unsupported() }
    func getStretchSessions() async throws -> [StretchSession] { throw Self.unsupported() }
    func getStretchSession(id: String) async throws -> StretchSession { throw Self.unsupported() }
    func getLatestStretchSession() async throws -> StretchSession? { throw Self.unsupported() }
    func createStretchSession(_ session: StretchSession) async throws -> StretchSession { throw Self.unsupported() }
    func getMeditationSessions() async throws -> [MeditationSession] { throw Self.unsupported() }
    func getLatestMeditationSession() async throws -> MeditationSession? { throw Self.unsupported() }
    func createMeditationSession(_ session: MeditationSession) async throws -> MeditationSession { throw Self.unsupported() }
    func getMeditationStats() async throws -> MeditationStats { throw Self.unsupported() }
    func getCalendarData(year: Int, month: Int, timezoneOffset: Int?) async throws -> CalendarData { throw Self.unsupported() }
    func getIntervalsPlannedRides(startDate: String, endDate: String, forceRefresh: Bool) async throws -> IntervalsPlannedRidesResponse { throw Self.unsupported() }
    func confirmIntervalsPlannedRide(providerId: String, activityId: String, startDate: String, endDate: String) async throws -> IntervalsPlannedRide { throw Self.unsupported() }
    func getBarcodes() async throws -> [Barcode] { throw Self.unsupported() }
    func getBarcode(id: String) async throws -> Barcode { throw Self.unsupported() }
    func createBarcode(_ dto: CreateBarcodeDTO) async throws -> Barcode { throw Self.unsupported() }
    func updateBarcode(id: String, dto: UpdateBarcodeDTO) async throws -> Barcode { throw Self.unsupported() }
    func deleteBarcode(id: String) async throws { throw Self.unsupported() }
    func getIngredients() async throws -> [Ingredient] { throw Self.unsupported() }
    func getRecipes() async throws -> [Recipe] { throw Self.unsupported() }
    func generateMealPlan() async throws -> GenerateMealPlanResponse { throw Self.unsupported() }
    func getMealPlanSession(id: String) async throws -> MealPlanSession { throw Self.unsupported() }
    func critiqueMealPlan(sessionId: String, critique: String) async throws -> CritiqueMealPlanResponse { throw Self.unsupported() }
    func finalizeMealPlan(sessionId: String) async throws { throw Self.unsupported() }
    func getLatestMealPlanSession() async throws -> MealPlanSession? { throw Self.unsupported() }
    func getGuidedMeditationCategories() async throws -> [GuidedMeditationCategoryResponse] { throw Self.unsupported() }
    func getGuidedMeditationScripts(category: String) async throws -> [GuidedMeditationScript] { throw Self.unsupported() }
    func getGuidedMeditationScript(id: String) async throws -> GuidedMeditationScript { throw Self.unsupported() }
    func getStretches() async throws -> [StretchRegionData] { throw Self.unsupported() }
    func getHRVHistory(days: Int) async throws -> [HRVHistoryEntry] { throw Self.unsupported() }
    func getRHRHistory(days: Int) async throws -> [RHRHistoryEntry] { throw Self.unsupported() }
    func getSleepHistory(days: Int) async throws -> [SleepHistoryEntry] { throw Self.unsupported() }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private static func unsupported() -> APIError {
        APIError.internalError("Unsupported test API call")
    }
}

private extension Workout {
    var firstSetStatus: SetStatus? {
        exercises?.first?.sets.first?.status
    }
}

private extension WorkoutRefreshResult {
    var acceptedWorkout: Workout? {
        if case .accepted(let snapshot) = self {
            return snapshot.workout
        }
        return nil
    }

    var isSuperseded: Bool {
        if case .superseded = self {
            return true
        }
        return false
    }

    var isFailed: Bool {
        if case .failed = self {
            return true
        }
        return false
    }
}
