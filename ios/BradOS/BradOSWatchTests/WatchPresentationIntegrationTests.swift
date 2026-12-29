import Foundation
import XCTest
@testable import Brad_OS_Watch

@MainActor
final class WatchPresentationIntegrationTests: XCTestCase {
    func testApplicationContextMergesOnceAndReloadsAfterCommit() {
        let presentation = FakeWatchPresentationController()
        let reloader = FakeTimelineReloader()
        let manager = makeManager(presentation: presentation, reloader: reloader)
        let planState = makePlanState()
        presentation.planState = planState
        let context = WorkoutApplicationContext(
            restTimerSnapshot: RestTimerSnapshot(revision: 1, timer: makeRestTimer()),
            workoutElapsedState: makeActiveElapsedState()
        )

        manager.handleApplicationContext(context)

        XCTAssertEqual(presentation.acceptedApplicationContexts, [context])
        XCTAssertEqual(manager.watchPlanState, planState)
        XCTAssertEqual(reloader.reloadCount, 1)
    }

    func testFailedPresentationCommitDoesNotReloadTimeline() {
        let presentation = FakeWatchPresentationController()
        presentation.applicationContextResult = false
        let reloader = FakeTimelineReloader()
        let manager = makeManager(presentation: presentation, reloader: reloader)

        manager.handleApplicationContext(
            WorkoutApplicationContext(
                restTimerSnapshot: RestTimerSnapshot(revision: 1, timer: makeRestTimer()),
                workoutElapsedState: makeActiveElapsedState()
            )
        )

        XCTAssertEqual(reloader.reloadCount, 0)
    }

    func testAcceptedWorkoutContextAndExerciseUpdateMergeAndReload() throws {
        let presentation = FakeWatchPresentationController()
        let reloader = FakeTimelineReloader()
        let manager = makeManager(presentation: presentation, reloader: reloader)
        manager.handleWorkoutElapsedState(makeActiveElapsedState())
        presentation.reset()
        reloader.reset()

        let context = WatchWorkoutContext(
            workoutId: "workout-1",
            dayName: "Push Day",
            exercises: [
                WatchExerciseInfo(
                    exerciseId: "bench",
                    name: "Bench Press",
                    totalSets: 2,
                    completedSets: 0,
                    sets: [
                        WatchSetInfo(setId: "set-1", targetReps: 8, targetWeight: 135, status: "pending"),
                        WatchSetInfo(setId: "set-2", targetReps: 8, targetWeight: 135, status: "pending")
                    ]
                )
            ]
        )
        let data = try JSONEncoder().encode(context)

        XCTAssertTrue(manager.handleDataMessage([WCMessageKey.workoutContext: data]))
        XCTAssertEqual(presentation.acceptedWorkoutContexts, [context])
        XCTAssertEqual(reloader.reloadCount, 1)

        let update = WatchExerciseUpdate(
            exerciseId: "bench",
            setId: "set-1",
            newStatus: "completed",
            completedSets: 1
        )
        manager.applyExerciseUpdate(update)

        XCTAssertEqual(presentation.acceptedWorkoutContexts.count, 2)
        XCTAssertEqual(reloader.reloadCount, 2)
    }

    func testLocalActivityStartAndTerminalPublishCommittedChanges() async throws {
        let presentation = FakeWatchPresentationController()
        let reloader = FakeTimelineReloader()
        let manager = makeManager(presentation: presentation, reloader: reloader)
        let startedAt = Date(timeIntervalSinceNow: -60)
        let state = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: startedAt,
            status: .active,
            revision: 2
        )
        manager.handleWorkoutElapsedState(state)
        presentation.reset()
        reloader.reset()

        try await manager.startWorkout(workoutId: "workout-1")

        XCTAssertEqual(presentation.localActivities.count, 1)
        XCTAssertTrue(presentation.localActivities.first?.isActive == true)
        XCTAssertEqual(presentation.localActivities.first?.workoutId, "workout-1")
        XCTAssertEqual(reloader.reloadCount, 1)

        _ = try await manager.endWorkout()

        XCTAssertEqual(presentation.terminals, ["workout-1"])
        XCTAssertEqual(reloader.reloadCount, 2)
    }

    func testRestTimerAndElapsedStateUseControllerForReload() {
        let presentation = FakeWatchPresentationController()
        let reloader = FakeTimelineReloader()
        let manager = makeManager(presentation: presentation, reloader: reloader)

        manager.handleRestTimerSnapshot(RestTimerSnapshot(revision: 3, timer: makeRestTimer()))
        manager.handleWorkoutElapsedState(makeActiveElapsedState())

        XCTAssertEqual(presentation.acceptedRestSnapshots.map(\.revision), [3])
        XCTAssertEqual(presentation.acceptedElapsedStates.map(\.revision), [1])
        XCTAssertEqual(reloader.reloadCount, 2)
    }

    func testRouteResolutionDelegatesToPresentationController() throws {
        let presentation = FakeWatchPresentationController()
        let planState = makePlanState()
        presentation.planState = planState
        let expected = WatchRouteResolution(
            destination: .lift(source: "lift", activityID: "workout-1", localDate: "2027-01-11"),
            notice: "Showing the current scheduled lift."
        )
        presentation.routeResolution = expected
        let manager = makeManager(presentation: presentation, reloader: FakeTimelineReloader())
        let url = try XCTUnwrap(URL(string: "brados://watch/next?source=lift&id=workout-1"))

        let resolution = manager.resolveWatchRoute(url)

        XCTAssertEqual(resolution, expected)
        XCTAssertEqual(manager.watchPlanState, planState)
        XCTAssertEqual(presentation.resolvedURLs, [url])
    }

    func testReconcilePresentationPublishesRestoredStateAndReloads() {
        let presentation = FakeWatchPresentationController()
        let reloader = FakeTimelineReloader()
        let manager = makeManager(presentation: presentation, reloader: reloader)
        let planState = makePlanState()
        presentation.planState = planState
        presentation.restoreResult = true

        manager.reconcilePresentation()

        XCTAssertEqual(manager.watchPlanState, planState)
        XCTAssertEqual(reloader.reloadCount, 1)
    }

    func testWidgetKindAndAppGroupMatchContract() {
        XCTAssertEqual(WatchPresentationPolicy.widgetKind, "BradOSNextResume")
        XCTAssertEqual(
            WatchPresentationPolicy.appGroupIdentifier,
            "group.com.bradcarter.brad-os.watch.presentation"
        )
    }

    func testPersistedActiveElapsedStateWithoutAuthorityDoesNotShowWorkout() {
        let store = TestPresentationStore()
        let controller = WatchPresentationController(store: store)
        let manager = makeManager(
            presentationController: controller,
            reloader: FakeTimelineReloader()
        )

        manager.handleWorkoutElapsedState(
            WorkoutElapsedState(
                workoutId: "workout-1",
                startedAt: nil,
                status: .active,
                revision: 1
            )
        )

        XCTAssertFalse(manager.hasActiveWorkoutPresentation)
    }

    func testExpiredActiveSnapshotIsUncertainUnlessLiveWatchSessionExists() {
        let now = Date()
        let startedAt = now.addingTimeInterval(-30 * 60)
        let expiredVerifiedAt = now.addingTimeInterval(-20 * 60)
        let active = makeActiveSnapshot(
            status: .active,
            revision: 2,
            startedAt: startedAt,
            verifiedAt: expiredVerifiedAt
        )
        let snapshot = makePresentationSnapshot(
            generatedAt: now,
            active: active,
            elapsed: makeElapsedSnapshot(status: .active, startedAt: startedAt, revision: 2)
        )
        let controller = WatchPresentationController(
            store: TestPresentationStore(result: .loaded(snapshot)),
            clock: { now }
        )
        let manager = makeManager(
            presentationController: controller,
            reloader: FakeTimelineReloader()
        )
        manager.reconcilePresentation()
        manager.workoutContext = makeWorkoutContext(completedSetIDs: [])
        manager.handleWorkoutElapsedState(
            WorkoutElapsedState(
                workoutId: "workout-1",
                startedAt: startedAt,
                status: .active,
                revision: 2
            )
        )

        XCTAssertFalse(manager.hasActiveWorkoutPresentation)
        XCTAssertNil(manager.workoutContext)
        XCTAssertFalse(manager.canRequestSetLog(setId: "set-2", exerciseId: "bench"))

        manager.isWorkoutActive = true

        XCTAssertTrue(manager.hasActiveWorkoutPresentation)
    }

    func testTerminalAuthorityClearsContextAndBlocksControlsEvenWithLiveSession() {
        let now = Date()
        let startedAt = now.addingTimeInterval(-30 * 60)
        let active = makeActiveSnapshot(
            status: .ended,
            revision: 3,
            startedAt: startedAt,
            verifiedAt: now,
            endedAt: now
        )
        let snapshot = makePresentationSnapshot(
            generatedAt: now,
            active: active,
            elapsed: makeElapsedSnapshot(status: .ended, startedAt: startedAt, revision: 3)
        )
        let controller = WatchPresentationController(
            store: TestPresentationStore(result: .loaded(snapshot)),
            clock: { now }
        )
        let manager = makeManager(
            presentationController: controller,
            reloader: FakeTimelineReloader()
        )
        manager.reconcilePresentation()
        manager.isWorkoutActive = true
        manager.workoutContext = makeWorkoutContext(completedSetIDs: ["set-1", "set-2", "set-3"])
        manager.handleWorkoutElapsedState(
            WorkoutElapsedState(
                workoutId: "workout-1",
                startedAt: startedAt,
                status: .ended,
                revision: 3
            )
        )

        XCTAssertFalse(manager.hasActiveWorkoutPresentation)
        XCTAssertNil(manager.workoutContext)
        XCTAssertFalse(manager.canCompleteWorkout)
        XCTAssertFalse(manager.canRequestSetLog(setId: "set-2", exerciseId: "bench"))
    }

    func testRestTimerSyncReplyRecoversCurrentMatchedContextAndRevalidates() throws {
        let now = Date()
        let startedAt = now.addingTimeInterval(-30 * 60)
        let expiredVerifiedAt = now.addingTimeInterval(-20 * 60)
        let staleActive = makeActiveSnapshot(
            status: .active,
            revision: 2,
            startedAt: startedAt,
            verifiedAt: expiredVerifiedAt
        )
        let snapshot = makePresentationSnapshot(
            generatedAt: now,
            active: staleActive,
            elapsed: makeElapsedSnapshot(status: .active, startedAt: startedAt, revision: 2)
        )
        let controller = WatchPresentationController(
            store: TestPresentationStore(result: .loaded(snapshot)),
            clock: { now }
        )
        let manager = makeManager(
            presentationController: controller,
            reloader: FakeTimelineReloader()
        )
        manager.reconcilePresentation()
        manager.handleWorkoutElapsedState(
            WorkoutElapsedState(
                workoutId: "workout-1",
                startedAt: startedAt,
                status: .active,
                revision: 2
            )
        )
        XCTAssertFalse(manager.hasActiveWorkoutPresentation)

        let freshElapsed = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: startedAt,
            status: .active,
            revision: 3
        )
        let freshActive = makeActiveSnapshot(
            status: .active,
            revision: 3,
            startedAt: startedAt,
            verifiedAt: now
        )
        let applicationState = WorkoutApplicationContext(
            workoutElapsedState: freshElapsed,
            watchPresentationScopeToken: "scope-1",
            watchActiveSnapshot: freshActive
        )
        let context = makeWorkoutContext(completedSetIDs: ["set-1"], elapsedState: freshElapsed)
        let reply: [String: Any] = [
            WCMessageKey.applicationState: try JSONEncoder().encode(applicationState),
            WCMessageKey.workoutContext: try JSONEncoder().encode(context)
        ]

        XCTAssertTrue(manager.handleRestTimerSyncReply(reply, at: now))
        XCTAssertEqual(manager.workoutContext?.workoutId, "workout-1")
        XCTAssertTrue(manager.hasActiveWorkoutPresentation)
        XCTAssertTrue(manager.canRequestSetLog(setId: "set-2", exerciseId: "bench"))
        XCTAssertFalse(manager.canRequestSetLog(setId: "set-3", exerciseId: "bench"))
        XCTAssertFalse(manager.canRequestSetLog(setId: "set-2", exerciseId: "row"))
    }

    func testRestTimerSyncReplySupportsLegacyPeerWithoutContext() throws {
        let now = Date()
        let startedAt = now.addingTimeInterval(-10 * 60)
        let active = makeActiveSnapshot(
            status: .active,
            revision: 2,
            startedAt: startedAt,
            verifiedAt: now
        )
        let snapshot = makePresentationSnapshot(
            generatedAt: now,
            active: active,
            elapsed: makeElapsedSnapshot(status: .active, startedAt: startedAt, revision: 2)
        )
        let controller = WatchPresentationController(
            store: TestPresentationStore(result: .loaded(snapshot)),
            clock: { now }
        )
        let manager = makeManager(
            presentationController: controller,
            reloader: FakeTimelineReloader()
        )
        manager.reconcilePresentation()
        manager.handleWorkoutElapsedState(
            WorkoutElapsedState(
                workoutId: "workout-1",
                startedAt: startedAt,
                status: .active,
                revision: 2
            )
        )
        let applicationState = WorkoutApplicationContext(
            workoutElapsedState: WorkoutElapsedState(
                workoutId: "workout-1",
                startedAt: startedAt,
                status: .active,
                revision: 2
            ),
            watchPresentationScopeToken: "scope-1",
            watchActiveSnapshot: active
        )

        XCTAssertTrue(
            manager.handleRestTimerSyncReply(
                [WCMessageKey.applicationState: try JSONEncoder().encode(applicationState)],
                at: now
            )
        )
        XCTAssertNil(manager.workoutContext)
        XCTAssertTrue(manager.hasActiveWorkoutPresentation)
    }

    func testMismatchedReplyContextDoesNotReplaceCurrentWorkoutContext() throws {
        let now = Date()
        let startedAt = now.addingTimeInterval(-10 * 60)
        let active = makeActiveSnapshot(
            status: .active,
            revision: 2,
            startedAt: startedAt,
            verifiedAt: now
        )
        let snapshot = makePresentationSnapshot(
            generatedAt: now,
            active: active,
            elapsed: makeElapsedSnapshot(status: .active, startedAt: startedAt, revision: 2)
        )
        let controller = WatchPresentationController(
            store: TestPresentationStore(result: .loaded(snapshot)),
            clock: { now }
        )
        let manager = makeManager(
            presentationController: controller,
            reloader: FakeTimelineReloader()
        )
        manager.reconcilePresentation()
        manager.handleWorkoutElapsedState(
            WorkoutElapsedState(
                workoutId: "workout-1",
                startedAt: startedAt,
                status: .active,
                revision: 2
            )
        )
        XCTAssertTrue(
            manager.acceptCurrentWorkoutContext(
                makeWorkoutContext(completedSetIDs: []),
                at: now
            )
        )

        let mismatched = makeWorkoutContext(workoutId: "workout-2", completedSetIDs: [])
        XCTAssertFalse(manager.acceptCurrentWorkoutContext(mismatched, at: now))
        XCTAssertEqual(manager.workoutContext?.workoutId, "workout-1")
        XCTAssertEqual(manager.workoutElapsedState?.workoutId, "workout-1")
    }

    func testCompletionControlRequiresConfirmedActiveContext() {
        let now = Date()
        let startedAt = now.addingTimeInterval(-10 * 60)
        let active = makeActiveSnapshot(
            status: .active,
            revision: 2,
            startedAt: startedAt,
            verifiedAt: now
        )
        let snapshot = makePresentationSnapshot(
            generatedAt: now,
            active: active,
            elapsed: makeElapsedSnapshot(status: .active, startedAt: startedAt, revision: 2)
        )
        let controller = WatchPresentationController(
            store: TestPresentationStore(result: .loaded(snapshot)),
            clock: { now }
        )
        let manager = makeManager(
            presentationController: controller,
            reloader: FakeTimelineReloader()
        )
        manager.reconcilePresentation()
        manager.handleWorkoutElapsedState(
            WorkoutElapsedState(
                workoutId: "workout-1",
                startedAt: startedAt,
                status: .active,
                revision: 2
            )
        )
        XCTAssertTrue(
            manager.acceptCurrentWorkoutContext(
                makeWorkoutContext(completedSetIDs: ["set-1", "set-2", "set-3"]),
                at: now
            )
        )

        XCTAssertTrue(manager.canCompleteWorkout)
        XCTAssertFalse(manager.canRequestSetLog(setId: "set-2", exerciseId: "bench"))
    }

    func testRouteResolutionDoesNotStartOrMutateWorkoutState() throws {
        let now = Date()
        let startedAt = now.addingTimeInterval(-10 * 60)
        let active = makeActiveSnapshot(
            status: .active,
            revision: 2,
            startedAt: startedAt,
            verifiedAt: now
        )
        let snapshot = makePresentationSnapshot(
            generatedAt: now,
            active: active,
            elapsed: makeElapsedSnapshot(status: .active, startedAt: startedAt, revision: 2)
        )
        let controller = WatchPresentationController(
            store: TestPresentationStore(result: .loaded(snapshot)),
            clock: { now }
        )
        let manager = makeManager(
            presentationController: controller,
            reloader: FakeTimelineReloader()
        )
        manager.reconcilePresentation()
        manager.handleWorkoutElapsedState(
            WorkoutElapsedState(
                workoutId: "workout-1",
                startedAt: startedAt,
                status: .active,
                revision: 2
            )
        )
        let context = makeWorkoutContext(completedSetIDs: ["set-1"])
        XCTAssertTrue(manager.acceptCurrentWorkoutContext(context, at: now))
        let elapsed = manager.workoutElapsedState
        let url = try XCTUnwrap(
            WatchPresentationRoute.next(
                source: .lift,
                activityID: "workout-1",
                localDate: "2027-01-11",
                snapshotRevision: 1
            ).url
        )

        _ = manager.resolveWatchRoute(url)

        XCTAssertFalse(manager.isWorkoutActive)
        XCTAssertEqual(manager.workoutContext, context)
        XCTAssertEqual(manager.workoutElapsedState, elapsed)
        XCTAssertTrue(manager.canRequestSetLog(setId: "set-2", exerciseId: "bench"))
    }

    private func makeManager(
        presentation: FakeWatchPresentationController,
        reloader: FakeTimelineReloader
    ) -> WorkoutManager {
        WorkoutManager(
            presentationController: presentation,
            timelineReloader: reloader,
            configureSystemIntegrations: false
        )
    }

    private func makeManager(
        presentationController: any WatchPresentationControlling,
        reloader: FakeTimelineReloader
    ) -> WorkoutManager {
        WorkoutManager(
            presentationController: presentationController,
            timelineReloader: reloader,
            configureSystemIntegrations: false
        )
    }

    private func makePresentationSnapshot(
        generatedAt: Date,
        active: WatchActiveSnapshot?,
        elapsed: WatchElapsedSnapshot?
    ) -> WatchPresentationSnapshot {
        WatchPresentationSnapshot(
            scopeToken: "scope-1",
            generatedAt: generatedAt,
            active: active,
            elapsed: elapsed
        )
    }

    private func makeActiveSnapshot(
        status: WatchActiveStatus,
        revision: UInt64,
        startedAt: Date,
        verifiedAt: Date,
        endedAt: Date? = nil
    ) -> WatchActiveSnapshot {
        let isEnded = status == .ended
        return WatchActiveSnapshot(
            scopeToken: "scope-1",
            revision: revision,
            workoutId: "workout-1",
            status: status,
            startedAt: startedAt,
            verifiedAt: verifiedAt,
            endedAt: endedAt,
            terminalOutcome: isEnded ? .completed : nil,
            dayName: "Upper body",
            exercise: isEnded
                ? .unavailable
                : WatchActiveExerciseSnapshot(
                    progress: .pendingSet,
                    exerciseId: "bench",
                    exerciseName: "Bench Press",
                    nextSetId: "set-2",
                    nextSetNumber: 2,
                    totalSets: 3
                )
        )
    }

    private func makeElapsedSnapshot(
        status: WatchActiveStatus,
        startedAt: Date,
        revision: UInt64
    ) -> WatchElapsedSnapshot {
        WatchElapsedSnapshot(
            workoutId: "workout-1",
            startedAt: startedAt,
            status: status,
            revision: revision
        )
    }

    private func makeWorkoutContext(
        workoutId: String = "workout-1",
        completedSetIDs: Set<String>,
        elapsedState: WorkoutElapsedState? = nil
    ) -> WatchWorkoutContext {
        let sets = (1...3).map { index in
            WatchSetInfo(
                setId: "set-\(index)",
                targetReps: 8,
                targetWeight: 135,
                status: completedSetIDs.contains("set-\(index)") ? "completed" : "pending"
            )
        }
        return WatchWorkoutContext(
            workoutId: workoutId,
            dayName: "Upper body",
            exercises: [
                WatchExerciseInfo(
                    exerciseId: "bench",
                    name: "Bench Press",
                    totalSets: 3,
                    completedSets: completedSetIDs.count,
                    sets: sets
                )
            ],
            elapsedState: elapsedState
        )
    }

    private func makeActiveElapsedState() -> WorkoutElapsedState {
        WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            status: .active,
            revision: 1
        )
    }

    private func makeRestTimer() -> RestTimerState {
        RestTimerState(
            workoutId: "workout-1",
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            targetSeconds: 90,
            exerciseId: "bench",
            exerciseName: "Bench Press",
            setNumber: 2
        )
    }

    private func makePlanState() -> WatchPlanRootState {
        let item = WatchPlanItemViewContent(
            id: "lift-workout-1",
            source: "lift",
            activityID: "workout-1",
            localDate: "2027-01-11",
            dateLabel: "Today",
            kind: .lift,
            title: "Upper body",
            detailLine: "45 min",
            durationLabel: nil,
            previewLines: ["Bench Press"],
            connectionDetail: nil,
            destination: .lift(source: "lift", activityID: "workout-1", localDate: "2027-01-11")
        )
        return WatchPlanRootState(
            overview: WatchPlanOverviewViewContent(
                symbolName: "dumbbell.fill",
                statusLine: "Next · Today",
                title: "Upper body",
                detailLine: "45 min",
                connectionDetail: nil,
                primaryActionTitle: "View lift",
                primaryDestination: item.destination,
                isPartial: false
            ),
            dayChoosers: [
                "2027-01-11": WatchDayChooserViewContent(dateLabel: "Today", items: [item])
            ],
            liftPreviews: [
                item.destination: WatchPreviewViewContent(
                    symbolName: "dumbbell.fill",
                    dateLabel: "Today",
                    title: "Upper body",
                    detailLines: ["45 min"],
                    guidance: "Start this workout on your iPhone.",
                    isReadOnly: false
                )
            ],
            ridePreviews: [:],
            status: WatchScheduleStatusViewContent(
                symbolName: "checkmark.circle",
                statusLine: "Schedule current",
                title: "Next 14 days",
                detailLines: [],
                lastSyncedLabel: "Today",
                coverageLabel: "Today – Jan 24",
                sourceLines: ["Lifting · current", "Intervals.icu · current"],
                primaryActionTitle: nil,
                primaryDestination: nil
            )
        )
    }
}

@MainActor
private final class FakeWatchPresentationController: WatchPresentationControlling {
    var planState: WatchPlanRootState?
    var activeWorkoutAuthority: WatchWorkoutAuthority?
    var restoreResult = false
    var applicationContextResult = true
    var workoutContextResult = true
    var restTimerResult = true
    var elapsedStateResult = true
    var localActivityResult = true
    var terminalResult = true
    var routeResolution: WatchRouteResolution?

    private(set) var acceptedApplicationContexts: [WorkoutApplicationContext] = []
    private(set) var acceptedWorkoutContexts: [WatchWorkoutContext] = []
    private(set) var acceptedRestSnapshots: [RestTimerSnapshot] = []
    private(set) var acceptedElapsedStates: [WorkoutElapsedState] = []
    private(set) var localActivities: [LocalActivity] = []
    private(set) var terminals: [String] = []
    private(set) var resolvedURLs: [URL] = []

    struct LocalActivity: Equatable {
        let isActive: Bool
        let workoutId: String?
        let startedAt: Date?
    }

    func reset() {
        acceptedApplicationContexts = []
        acceptedWorkoutContexts = []
        acceptedRestSnapshots = []
        acceptedElapsedStates = []
        localActivities = []
        terminals = []
        resolvedURLs = []
    }

    func restore(at now: Date) -> Bool {
        restoreResult
    }

    func acceptApplicationContext(_ context: WorkoutApplicationContext, at now: Date) -> Bool {
        acceptedApplicationContexts.append(context)
        return applicationContextResult
    }

    func acceptWorkoutContext(_ context: WatchWorkoutContext, at now: Date) -> Bool {
        acceptedWorkoutContexts.append(context)
        return workoutContextResult
    }

    func acceptRestTimerSnapshot(_ snapshot: RestTimerSnapshot, at now: Date) -> Bool {
        acceptedRestSnapshots.append(snapshot)
        return restTimerResult
    }

    func acceptWorkoutElapsedState(_ state: WorkoutElapsedState, at now: Date) -> Bool {
        acceptedElapsedStates.append(state)
        return elapsedStateResult
    }

    func acceptLocalActivity(
        isActive: Bool,
        workoutId: String?,
        startedAt: Date?,
        at now: Date
    ) -> Bool {
        localActivities.append(LocalActivity(isActive: isActive, workoutId: workoutId, startedAt: startedAt))
        return localActivityResult
    }

    func acceptTerminal(workoutId: String?, at now: Date) -> Bool {
        if let workoutId {
            terminals.append(workoutId)
        }
        return terminalResult
    }

    func resolveRoute(_ url: URL, at now: Date) -> WatchRouteResolution? {
        resolvedURLs.append(url)
        return routeResolution
    }
}

@MainActor
private final class FakeTimelineReloader: WatchTimelineReloading {
    private(set) var reloadCount = 0

    func reset() {
        reloadCount = 0
    }

    func reloadNextResumeTimeline() {
        reloadCount += 1
    }
}

private final class TestPresentationStore: WatchPresentationStoring, @unchecked Sendable {
    private var result: WatchPresentationStoreReadResult

    init(result: WatchPresentationStoreReadResult = .empty) {
        self.result = result
    }

    func read() -> WatchPresentationStoreReadResult {
        result
    }

    func write(_ snapshot: WatchPresentationSnapshot) -> Bool {
        result = .loaded(snapshot)
        return true
    }

    func clear() -> Bool {
        result = .empty
        return true
    }
}
