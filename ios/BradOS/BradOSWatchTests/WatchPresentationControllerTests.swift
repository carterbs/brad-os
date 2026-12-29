import XCTest
@testable import Brad_OS_Watch

@MainActor
final class WatchPresentationControllerTests: XCTestCase {
    func testRestoreLoadsSnapshotAndBuildsNextPlanState() {
        let fixture = makeFixture()
        let store = InMemoryPresentationStore(result: .loaded(fixture.snapshot))
        let controller = makeController(store: store, fixture: fixture)

        XCTAssertFalse(controller.restore(at: fixture.now))
        XCTAssertEqual(controller.planState?.overview.statusLine, "Next · Today")
        XCTAssertEqual(controller.planState?.overview.title, "Upper body")
    }

    func testApplicationContextMergesScheduleAndWritesAtomically() {
        let fixture = makeFixture()
        let store = InMemoryPresentationStore()
        let controller = makeController(store: store, fixture: fixture)
        let context = makeContext(schedule: fixture.schedule)

        XCTAssertTrue(controller.acceptApplicationContext(context, at: fixture.now))
        XCTAssertEqual(store.writes.count, 1)
        XCTAssertEqual(store.writes.last?.schedule?.items.map(\.activityID), ["workout-1"])
        XCTAssertFalse(controller.acceptApplicationContext(context, at: fixture.now))
        XCTAssertEqual(store.writes.count, 1)
    }

    func testWorkoutContextUsesActualPendingSetIdAndOrdinal() {
        let fixture = makeFixture()
        let store = InMemoryPresentationStore()
        let controller = makeController(store: store, fixture: fixture)
        let activeElapsed = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: fixture.now.addingTimeInterval(-600),
            status: .active,
            revision: 1
        )
        let context = WorkoutApplicationContext(
            workoutElapsedState: activeElapsed,
            watchPresentationScopeToken: "scope-1"
        )
        XCTAssertTrue(controller.acceptApplicationContext(context, at: fixture.now))
        XCTAssertTrue(
            controller.acceptLocalActivity(
                isActive: true,
                workoutId: "workout-1",
                startedAt: activeElapsed.startedAt,
                at: fixture.now
            )
        )

        let firstContext = makeWorkoutContext(completedSetIDs: ["set-1"])
        XCTAssertTrue(controller.acceptWorkoutContext(firstContext, at: fixture.now))
        XCTAssertEqual(store.writes.last?.active?.exercise.nextSetId, "set-2")
        XCTAssertEqual(store.writes.last?.active?.exercise.nextSetNumber, 2)
        XCTAssertEqual(store.writes.last?.active?.exercise.totalSets, 3)
        XCTAssertEqual(store.writes.last?.localAuthority?.exercise?.nextSetId, "set-2")

        let secondContext = makeWorkoutContext(completedSetIDs: ["set-1", "set-2"])
        XCTAssertTrue(controller.acceptWorkoutContext(secondContext, at: fixture.now))
        XCTAssertEqual(store.writes.last?.active?.exercise.nextSetId, "set-3")
        XCTAssertEqual(store.writes.last?.active?.exercise.nextSetNumber, 3)
        XCTAssertEqual(store.writes.last?.localAuthority?.exercise?.nextSetId, "set-3")
    }

    func testTerminalEvidenceEndsWorkoutAndRemovesCompletedLift() throws {
        let fixture = makeFixture()
        let store = InMemoryPresentationStore()
        let controller = makeController(store: store, fixture: fixture)
        let active = makeActiveSnapshot(now: fixture.now)
        let activeElapsed = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: fixture.now.addingTimeInterval(-600),
            status: .active,
            revision: 1
        )
        let context = makeContext(
            schedule: fixture.schedule,
            active: active,
            elapsed: activeElapsed
        )
        XCTAssertTrue(controller.acceptApplicationContext(context, at: fixture.now))
        XCTAssertTrue(
            controller.acceptLocalActivity(
                isActive: true,
                workoutId: "workout-1",
                startedAt: activeElapsed.startedAt,
                at: fixture.now
            )
        )

        XCTAssertTrue(controller.acceptTerminal(workoutId: "workout-1", at: fixture.now.addingTimeInterval(60)))
        let finalSnapshot = try XCTUnwrap(store.writes.last)
        XCTAssertEqual(finalSnapshot.active?.status, .ended)
        XCTAssertNil(finalSnapshot.localAuthority)
        XCTAssertFalse(finalSnapshot.schedule?.items.contains(where: { $0.activityID == "workout-1" }) ?? true)
        XCTAssertEqual(controller.planState?.overview.statusLine, "Nothing scheduled")
    }

    func testScopeChangeClearsPreviousSchedule() {
        let fixture = makeFixture()
        let store = InMemoryPresentationStore()
        let controller = makeController(store: store, fixture: fixture)
        XCTAssertTrue(controller.acceptApplicationContext(makeContext(schedule: fixture.schedule), at: fixture.now))

        let switched = WorkoutApplicationContext(watchPresentationScopeToken: "scope-2")
        XCTAssertTrue(controller.acceptApplicationContext(switched, at: fixture.now))

        XCTAssertEqual(store.writes.last?.scopeToken, "scope-2")
        XCTAssertNil(store.writes.last?.schedule)
    }

    func testPendingLocalActivityAppliesWhenScopedContextArrives() {
        let fixture = makeFixture()
        let store = InMemoryPresentationStore()
        let controller = makeController(store: store, fixture: fixture)

        XCTAssertFalse(
            controller.acceptLocalActivity(
                isActive: true,
                workoutId: "workout-1",
                startedAt: fixture.now,
                at: fixture.now
            )
        )
        XCTAssertTrue(controller.acceptApplicationContext(makeContext(schedule: fixture.schedule), at: fixture.now))

        XCTAssertEqual(store.writes.last?.localAuthority?.workoutId, "workout-1")
    }

    func testTerminalWithoutActiveSnapshotPersistsTombstoneAndRemovesLift() throws {
        let fixture = makeFixture()
        let store = InMemoryPresentationStore()
        let controller = makeController(store: store, fixture: fixture)
        XCTAssertTrue(controller.acceptApplicationContext(makeContext(schedule: fixture.schedule), at: fixture.now))

        XCTAssertTrue(controller.acceptTerminal(workoutId: "workout-1", at: fixture.now.addingTimeInterval(60)))

        let finalSnapshot = try XCTUnwrap(store.writes.last)
        XCTAssertEqual(finalSnapshot.active?.workoutId, "workout-1")
        XCTAssertEqual(finalSnapshot.active?.status, .ended)
        XCTAssertFalse(finalSnapshot.schedule?.items.contains(where: { $0.activityID == "workout-1" }) ?? true)
        XCTAssertEqual(controller.planState?.overview.statusLine, "Nothing scheduled")
    }

    func testApplicationContextRefreshesLocalAuthorityExercise() {
        let fixture = makeFixture()
        let store = InMemoryPresentationStore()
        let controller = makeController(store: store, fixture: fixture)
        let activeElapsed = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: fixture.now.addingTimeInterval(-600),
            status: .active,
            revision: 1
        )
        let initial = makeContext(
            schedule: fixture.schedule,
            active: makeActiveSnapshot(now: fixture.now),
            elapsed: activeElapsed
        )
        XCTAssertTrue(controller.acceptApplicationContext(initial, at: fixture.now))
        XCTAssertTrue(
            controller.acceptLocalActivity(
                isActive: true,
                workoutId: "workout-1",
                startedAt: activeElapsed.startedAt,
                at: fixture.now
            )
        )

        let updatedActive = WatchActiveSnapshot(
            scopeToken: "scope-1",
            revision: 3,
            workoutId: "workout-1",
            status: .active,
            startedAt: activeElapsed.startedAt,
            verifiedAt: fixture.now.addingTimeInterval(5),
            dayName: "Upper body",
            exercise: WatchActiveExerciseSnapshot(
                progress: .pendingSet,
                exerciseId: "bench",
                exerciseName: "Bench Press",
                nextSetId: "set-3",
                nextSetNumber: 3,
                totalSets: 3
            )
        )
        let updated = makeContext(
            schedule: fixture.schedule,
            active: updatedActive,
            elapsed: activeElapsed
        )
        XCTAssertTrue(
            controller.acceptApplicationContext(updated, at: fixture.now.addingTimeInterval(5))
        )

        XCTAssertEqual(store.writes.last?.localAuthority?.exercise?.nextSetId, "set-3")
    }

    func testStaleWorkoutContextCannotReviveTerminalWorkout() throws {
        let fixture = makeFixture()
        let store = InMemoryPresentationStore()
        let controller = makeController(store: store, fixture: fixture)
        let activeElapsed = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: fixture.now.addingTimeInterval(-600),
            status: .active,
            revision: 1
        )
        let context = makeContext(
            schedule: fixture.schedule,
            active: makeActiveSnapshot(now: fixture.now),
            elapsed: activeElapsed
        )
        XCTAssertTrue(controller.acceptApplicationContext(context, at: fixture.now))
        XCTAssertTrue(controller.acceptTerminal(workoutId: "workout-1", at: fixture.now.addingTimeInterval(60)))

        XCTAssertFalse(
            controller.acceptWorkoutContext(
                makeWorkoutContext(completedSetIDs: ["set-1"]),
                at: fixture.now.addingTimeInterval(70)
            )
        )

        let finalSnapshot = try XCTUnwrap(store.writes.last)
        XCTAssertEqual(finalSnapshot.active?.status, .ended)
        XCTAssertFalse(finalSnapshot.schedule?.items.contains(where: { $0.activityID == "workout-1" }) ?? true)
        XCTAssertEqual(controller.planState?.overview.statusLine, "Nothing scheduled")
    }

    func testCorruptStoreClearsAndFallsBackToSafeUnknown() {
        let fixture = makeFixture()
        let store = InMemoryPresentationStore(result: .corrupt)
        let controller = makeController(store: store, fixture: fixture)

        XCTAssertTrue(controller.restore(at: fixture.now))

        XCTAssertEqual(store.clearCount, 1)
        XCTAssertEqual(controller.planState?.overview.statusLine, "First sync")
        XCTAssertEqual(controller.planState?.overview.title, "Open BradOS on iPhone")
    }

    func testRouteRevalidationUsesPersistedSnapshot() throws {
        let fixture = makeFixture()
        let store = InMemoryPresentationStore(result: .loaded(fixture.snapshot))
        let controller = makeController(store: store, fixture: fixture)
        _ = controller.restore(at: fixture.now)
        let url = try XCTUnwrap(
            WatchPresentationRoute.next(
                source: .lift,
                activityID: "workout-1",
                localDate: "2027-01-11",
                snapshotRevision: 1
            ).url
        )

        let resolution = controller.resolveRoute(url, at: fixture.now)

        XCTAssertEqual(
            resolution?.destination,
            .lift(source: "lift", activityID: "workout-1", localDate: "2027-01-11")
        )
    }

    func testWorkoutManagerReloadsOnlyAfterStoreCommitSucceedsAndRetries() {
        let fixture = makeFixture()
        let store = InMemoryPresentationStore()
        store.writeSucceeds = false
        let controller = makeController(store: store, fixture: fixture)
        let reloader = ReloadSpy()
        let manager = WorkoutManager(
            presentationController: controller,
            timelineReloader: reloader,
            configureSystemIntegrations: false
        )
        let context = makeContext(schedule: fixture.schedule)

        manager.handleApplicationContext(context)

        XCTAssertEqual(reloader.reloadCount, 0)
        XCTAssertEqual(manager.watchPlanState?.overview.statusLine, "Next · Today")

        store.writeSucceeds = true
        manager.handleApplicationContext(context)

        XCTAssertEqual(reloader.reloadCount, 1)
        XCTAssertEqual(store.writes.count, 1)
    }

    private func makeController(
        store: InMemoryPresentationStore,
        fixture: Fixture
    ) -> WatchPresentationController {
        WatchPresentationController(
            store: store,
            calendar: fixture.calendar,
            locale: Locale(identifier: "en_US_POSIX"),
            clock: { fixture.now }
        )
    }

    private func makeContext(
        schedule: WatchScheduleSnapshot? = nil,
        active: WatchActiveSnapshot? = nil,
        elapsed: WorkoutElapsedState? = nil
    ) -> WorkoutApplicationContext {
        WorkoutApplicationContext(
            workoutElapsedState: elapsed,
            watchPresentationScopeToken: "scope-1",
            watchScheduleSnapshot: schedule,
            watchActiveSnapshot: active
        )
    }

    private func makeWorkoutContext(completedSetIDs: Set<String>) -> WatchWorkoutContext {
        let sets = (1...3).map { index in
            WatchSetInfo(
                setId: "set-\(index)",
                targetReps: 8,
                targetWeight: 135,
                status: completedSetIDs.contains("set-\(index)") ? "completed" : "pending"
            )
        }
        return WatchWorkoutContext(
            workoutId: "workout-1",
            dayName: "Upper body",
            exercises: [
                WatchExerciseInfo(
                    exerciseId: "bench",
                    name: "Bench Press",
                    totalSets: 3,
                    completedSets: completedSetIDs.count,
                    sets: sets
                )
            ]
        )
    }

    private func makeActiveSnapshot(now: Date) -> WatchActiveSnapshot {
        WatchActiveSnapshot(
            scopeToken: "scope-1",
            revision: 2,
            workoutId: "workout-1",
            status: .active,
            startedAt: now.addingTimeInterval(-600),
            verifiedAt: now,
            dayName: "Upper body",
            exercise: WatchActiveExerciseSnapshot(
                progress: .pendingSet,
                exerciseId: "bench",
                exerciseName: "Bench Press",
                nextSetId: "set-2",
                nextSetNumber: 2,
                totalSets: 3
            )
        )
    }

    private struct Fixture {
        let snapshot: WatchPresentationSnapshot
        let schedule: WatchScheduleSnapshot
        let now: Date
        let calendar: Calendar
    }

    private func makeFixture() -> Fixture {
        let calendar = fixtureCalendar()
        let day = WatchLocalDate.date(from: "2027-01-11", calendar: calendar) ?? Date()
        let now = calendar.date(bySettingHour: 10, minute: 0, second: 0, of: day) ?? day
        let schedule = WatchScheduleSnapshot(
            revision: 1,
            scopeToken: "scope-1",
            generatedAt: now,
            windowStartDate: "2027-01-11",
            windowEndDate: "2027-01-24",
            timeZoneIdentifier: calendar.timeZone.identifier,
            sources: [
                WatchScheduleSourceSnapshot(
                    source: .lifts,
                    status: .fresh,
                    lastSuccessfulSyncAt: now,
                    coveredStartDate: "2027-01-11",
                    coveredEndDate: "2027-01-24"
                ),
                WatchScheduleSourceSnapshot(
                    source: .rides,
                    status: .fresh,
                    lastSuccessfulSyncAt: now,
                    coveredStartDate: "2027-01-11",
                    coveredEndDate: "2027-01-24"
                )
            ],
            items: [
                WatchScheduleItem(
                    source: .lift,
                    activityID: "workout-1",
                    localDate: "2027-01-11",
                    title: "Upper body",
                    status: .pending
                )
            ]
        )
        let snapshot = WatchPresentationSnapshot(
            scopeToken: "scope-1",
            generatedAt: now,
            schedule: schedule
        )
        return Fixture(snapshot: snapshot, schedule: schedule, now: now, calendar: calendar)
    }

    private func fixtureCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? .current
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }
}

@MainActor
private final class ReloadSpy: WatchTimelineReloading {
    private(set) var reloadCount = 0

    func reloadNextResumeTimeline() {
        reloadCount += 1
    }
}

private final class InMemoryPresentationStore: WatchPresentationStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var result: WatchPresentationStoreReadResult
    private(set) var writes: [WatchPresentationSnapshot] = []
    private(set) var clearCount = 0
    var writeSucceeds = true
    var clearSucceeds = true

    init(result: WatchPresentationStoreReadResult = .empty) {
        self.result = result
    }

    func read() -> WatchPresentationStoreReadResult {
        lock.lock()
        defer { lock.unlock() }
        return result
    }

    func write(_ snapshot: WatchPresentationSnapshot) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard writeSucceeds else { return false }
        writes.append(snapshot)
        result = .loaded(snapshot)
        return true
    }

    func clear() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard clearSucceeds else { return false }
        clearCount += 1
        result = .empty
        return true
    }
}
