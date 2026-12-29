import Foundation
import Testing
@testable import BradOSCore

@Suite("Watch presentation merge and revisions")
struct WatchPresentationMergeTests {
    private let calendar = WatchTestSupport.calendar("America/New_York")

    @Test("old application-context payloads decode without losing rest or elapsed state")
    func backwardCompatibleDecoding() throws {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, calendar: calendar)
        let elapsed = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: now.addingTimeInterval(-600),
            status: .active,
            revision: 12
        )
        let rest = RestTimerSnapshot(
            revision: 4,
            timer: RestTimerState(
                workoutId: "workout-1",
                startedAt: now,
                targetSeconds: 60,
                exerciseId: "row",
                exerciseName: "Cable row",
                setNumber: 1
            )
        )
        let legacy = LegacyWorkoutApplicationContext(restTimerSnapshot: rest, workoutElapsedState: elapsed)
        let decoded = try JSONDecoder().decode(
            WorkoutApplicationContext.self,
            from: JSONEncoder().encode(legacy)
        )

        #expect(decoded.restTimerSnapshot == rest)
        #expect(decoded.workoutElapsedState == elapsed)
        #expect(decoded.watchPresentationScopeToken == nil)
        #expect(decoded.watchScheduleSnapshot == nil)
        #expect(decoded.watchActiveSnapshot == nil)
        #expect(decoded.watchPresentationIsCleared == false)
    }

    @Test("schedule, active, rest, and elapsed fields survive independent context updates")
    func contextPreservesIndependentFields() throws {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 18, calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift-fri", date: "2027-01-15", title: "Upper body")]
        )
        let active = WatchTestSupport.active(startedAt: now.addingTimeInterval(-1_080), verifiedAt: now)
        let elapsed = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: now.addingTimeInterval(-1_080),
            status: .active,
            revision: 20
        )
        let rest = RestTimerSnapshot(
            revision: 7,
            timer: RestTimerState(
                workoutId: "workout-1",
                startedAt: now,
                targetSeconds: 60,
                exerciseId: "row",
                setNumber: 1
            )
        )

        let context = WorkoutApplicationContext.empty
            .applying(restTimerSnapshot: rest)
            .applying(workoutElapsedState: elapsed)
            .applying(watchPresentationScopeToken: WatchTestSupport.scope)
            .applying(watchActiveSnapshot: active)
            .applying(watchScheduleSnapshot: schedule)

        let withNewerRest = context.applying(
            restTimerSnapshot: RestTimerSnapshot(revision: 8, timer: nil)
        )
        let encoded = try JSONEncoder().encode(withNewerRest)
        let decoded = try JSONDecoder().decode(WorkoutApplicationContext.self, from: encoded)

        #expect(decoded.watchScheduleSnapshot == schedule)
        #expect(decoded.watchActiveSnapshot?.workoutId == "workout-1")
        #expect(decoded.workoutElapsedState == elapsed)
        #expect(decoded.restTimerSnapshot == RestTimerSnapshot(revision: 8, timer: nil))

        let olderSchedule = schedule.replacingRevision(1, generatedAt: now)
        #expect(withNewerRest.applying(watchScheduleSnapshot: olderSchedule).watchScheduleSnapshot == schedule)

        let terminal = WatchTestSupport.active(
            status: .ended,
            startedAt: active.startedAt,
            verifiedAt: now,
            endedAt: now,
            outcome: .completed,
            revision: 101
        )
        let endedContext = context.applying(watchActiveSnapshot: terminal)
        let delayedActive = WatchTestSupport.active(
            startedAt: active.startedAt,
            verifiedAt: now,
            revision: 102
        )
        #expect(endedContext.applying(watchActiveSnapshot: delayedActive).watchActiveSnapshot?.status == .ended)
    }

    @Test("scope changes clear watch presentation and mark the envelope cleared")
    func scopeChangeClearsContext() {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift", date: "2027-01-11")]
        )
        let active = WatchTestSupport.active(startedAt: now, verifiedAt: now)
        let context = WorkoutApplicationContext.empty
            .applying(watchScheduleSnapshot: schedule)
            .applying(watchActiveSnapshot: active)
        let changed = context.applying(watchPresentationScopeToken: "scope-new")

        #expect(changed.watchPresentationScopeToken == "scope-new")
        #expect(changed.watchScheduleSnapshot == nil)
        #expect(changed.watchActiveSnapshot == nil)
        #expect(changed.watchPresentationIsCleared)
    }

    @Test("merger commits schedule and active independently and avoids duplicate changes")
    func mergerIndependentMerge() throws {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 18, calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            revision: 10,
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift-fri", date: "2027-01-15", title: "Upper body")]
        )
        let active = WatchTestSupport.active(startedAt: now.addingTimeInterval(-1_080), verifiedAt: now)
        let rest = WatchTestSupport.rest(revision: 7, startedAt: now, targetSeconds: 60)
        let payload = WatchApplicationContextPayload(
            scopeToken: WatchTestSupport.scope,
            rest: rest,
            elapsed: WatchElapsedSnapshot(
                workoutId: "workout-1",
                startedAt: active.startedAt,
                status: .active,
                revision: 20
            ),
            schedule: schedule,
            active: active
        )

        let first = WatchPresentationMerger.apply(payload, receivedAt: now, to: nil)
        let snapshot = try #require(first.snapshot)
        #expect(first.didChange)
        #expect(snapshot.schedule == schedule)
        #expect(snapshot.active?.workoutId == "workout-1")
        #expect(snapshot.rest.timer?.workoutId == "workout-1")
        #expect(snapshot.active?.restGeneration == 7)
        #expect(snapshot.active?.completedExerciseId == "row")

        let duplicate = WatchPresentationMerger.apply(
            payload,
            receivedAt: now.addingTimeInterval(30),
            to: snapshot
        )
        #expect(!duplicate.didChange)
        #expect(duplicate.snapshot == snapshot)

        let nextSchedule = WatchTestSupport.schedule(
            revision: 11,
            generatedAt: now.addingTimeInterval(60),
            calendar: calendar,
            items: [WatchTestSupport.item(.ride, id: "ride-tue", date: "2027-01-12", title: "Endurance ride")]
        )
        let scheduleOnly = WatchApplicationContextPayload(
            scopeToken: WatchTestSupport.scope,
            rest: .empty,
            elapsed: nil,
            schedule: nextSchedule,
            active: nil
        )
        let afterSchedule = WatchPresentationMerger.apply(
            scheduleOnly,
            receivedAt: now.addingTimeInterval(60),
            to: snapshot
        )
        #expect(afterSchedule.didChange)
        #expect(afterSchedule.snapshot?.schedule == nextSchedule)
        #expect(afterSchedule.snapshot?.active == snapshot.active)
        #expect(afterSchedule.snapshot?.rest == snapshot.rest)

        let updatedActive = WatchTestSupport.active(
            startedAt: active.startedAt,
            verifiedAt: now.addingTimeInterval(61),
            nextSetId: "row-set-3",
            nextSetNumber: 3,
            revision: 101
        )
        let activeOnly = WatchApplicationContextPayload(
            scopeToken: WatchTestSupport.scope,
            rest: .empty,
            elapsed: nil,
            schedule: nil,
            active: updatedActive
        )
        let afterActive = WatchPresentationMerger.apply(
            activeOnly,
            receivedAt: now.addingTimeInterval(61),
            to: try #require(afterSchedule.snapshot)
        )
        #expect(afterActive.snapshot?.schedule == nextSchedule)
        #expect(afterActive.snapshot?.active?.revision == 101)
    }

    @Test("A13: terminal state never revives and later schedule writes cannot roll it back")
    func terminalEvidenceIsSticky() throws {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 18, calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            revision: 10,
            generatedAt: now,
            calendar: calendar,
            items: [
                WatchTestSupport.item(.lift, id: "workout-1", date: "2027-01-11", title: "Upper body"),
                WatchTestSupport.item(.ride, id: "ride-tue", date: "2027-01-12", title: "Endurance ride")
            ]
        )
        let active = WatchTestSupport.active(
            startedAt: now.addingTimeInterval(-1_080),
            verifiedAt: now,
            revision: 100
        )
        let initial = WatchApplicationContextPayload(
            scopeToken: WatchTestSupport.scope,
            schedule: schedule,
            active: active
        )
        let started = try #require(
            WatchPresentationMerger.apply(initial, receivedAt: now, to: nil).snapshot
        )

        let terminal = WatchTestSupport.active(
            status: .ended,
            startedAt: active.startedAt,
            verifiedAt: now.addingTimeInterval(10),
            endedAt: now.addingTimeInterval(10),
            outcome: .completed,
            revision: 101
        )
        let endedResult = WatchPresentationMerger.apply(
            WatchApplicationContextPayload(
                scopeToken: WatchTestSupport.scope,
                schedule: nil,
                active: terminal
            ),
            receivedAt: now.addingTimeInterval(10),
            to: started
        )
        let ended = try #require(endedResult.snapshot)
        #expect(ended.active?.status == .ended)
        #expect(ended.active?.terminalOutcome == .completed)
        #expect(ended.schedule?.items.contains { $0.activityID == "workout-1" } == false)

        let delayedActive = WatchApplicationContextPayload(
            scopeToken: WatchTestSupport.scope,
            schedule: nil,
            active: WatchTestSupport.active(
                startedAt: active.startedAt,
                verifiedAt: now.addingTimeInterval(20),
                revision: 999
            )
        )
        let afterDelayed = try #require(
            WatchPresentationMerger.apply(
                delayedActive,
                receivedAt: now.addingTimeInterval(20),
                to: ended
            ).snapshot
        )
        #expect(afterDelayed.active?.status == .ended)
        #expect(afterDelayed.active?.terminalOutcome == .completed)

        let prunedRevision = try #require(ended.schedule?.revision)
        let staleSchedule = WatchTestSupport.schedule(
            revision: WatchPresentationRevision.next(
                at: now.addingTimeInterval(25),
                after: prunedRevision
            ),
            generatedAt: now.addingTimeInterval(25),
            calendar: calendar,
            items: [
                WatchTestSupport.item(.lift, id: "workout-1", date: "2027-01-11", title: "Upper body"),
                WatchTestSupport.item(.ride, id: "ride-tue", date: "2027-01-12", title: "Endurance ride")
            ]
        )
        let afterSchedule = try #require(
            WatchPresentationMerger.apply(
                WatchApplicationContextPayload(
                    scopeToken: WatchTestSupport.scope,
                    schedule: staleSchedule,
                    active: nil
                ),
                receivedAt: now.addingTimeInterval(25),
                to: afterDelayed
            ).snapshot
        )
        #expect(afterSchedule.active?.status == .ended)
        #expect(afterSchedule.schedule?.items.contains { $0.activityID == "workout-1" } == false)
        #expect(afterSchedule.schedule?.items.contains { $0.activityID == "ride-tue" } == true)
    }

    @Test("A13: a newer workout may start after terminal evidence, but an older one cannot")
    func newWorkoutAfterTerminal() throws {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 18, calendar: calendar)
        let ended = WatchTestSupport.active(
            status: .ended,
            startedAt: now.addingTimeInterval(-1_800),
            verifiedAt: now,
            endedAt: now,
            outcome: .completed,
            revision: 100
        )
        let snapshot = try #require(
            WatchPresentationMerger.apply(
                WatchApplicationContextPayload(
                    scopeToken: WatchTestSupport.scope,
                    active: ended
                ),
                receivedAt: now,
                to: nil
            ).snapshot
        )
        let olderWorkout = WatchTestSupport.active(
            workoutId: "workout-0",
            startedAt: now.addingTimeInterval(-3_600),
            verifiedAt: now,
            revision: 200
        )
        let rejected = try #require(
            WatchPresentationMerger.apply(
                WatchApplicationContextPayload(scopeToken: WatchTestSupport.scope, active: olderWorkout),
                receivedAt: now,
                to: snapshot
            ).snapshot
        )
        #expect(rejected.active?.workoutId == "workout-1")
        #expect(rejected.active?.status == .ended)

        let laterWorkout = WatchTestSupport.active(
            workoutId: "workout-2",
            startedAt: now.addingTimeInterval(300),
            verifiedAt: now.addingTimeInterval(300),
            revision: 300
        )
        let accepted = try #require(
            WatchPresentationMerger.apply(
                WatchApplicationContextPayload(scopeToken: WatchTestSupport.scope, active: laterWorkout),
                receivedAt: now.addingTimeInterval(300),
                to: snapshot
            ).snapshot
        )
        #expect(accepted.active?.workoutId == "workout-2")
        #expect(accepted.active?.status == .active)
    }

    @Test("A12: mismatched or replayed rest cannot leak into a new workout")
    func newWorkoutClearsOldRest() throws {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 18, calendar: calendar)
        let oldRest = WatchTestSupport.rest(
            revision: 7,
            workoutId: "workout-1",
            startedAt: now,
            targetSeconds: 60
        )
        let first = try #require(
            WatchPresentationMerger.apply(
                WatchApplicationContextPayload(
                    scopeToken: WatchTestSupport.scope,
                    rest: oldRest,
                    active: WatchTestSupport.active(startedAt: now, verifiedAt: now)
                ),
                receivedAt: now,
                to: nil
            ).snapshot
        )
        #expect(first.rest.timer?.workoutId == "workout-1")

        let newWorkout = WatchTestSupport.active(
            workoutId: "workout-2",
            startedAt: now.addingTimeInterval(120),
            verifiedAt: now.addingTimeInterval(120),
            revision: 101
        )
        let second = try #require(
            WatchPresentationMerger.apply(
                WatchApplicationContextPayload(
                    scopeToken: WatchTestSupport.scope,
                    rest: oldRest,
                    active: newWorkout
                ),
                receivedAt: now.addingTimeInterval(120),
                to: first
            ).snapshot
        )
        #expect(second.rest.timer == nil)
        #expect(second.rest.revision == 7)
        #expect(second.active?.workoutId == "workout-2")
        #expect(second.active?.completedExerciseId == nil)

        let tombstoneResult = WatchPresentationMerger.apply(
            WatchApplicationContextPayload(
                scopeToken: WatchTestSupport.scope,
                rest: WatchRestSnapshot(revision: 8, timer: nil),
                active: nil
            ),
            receivedAt: now.addingTimeInterval(125),
            to: first
        )
        #expect(tombstoneResult.snapshot?.rest == WatchRestSnapshot(revision: 8, timer: nil))
    }

    @Test("scope changes, clears, and local authority update the persisted cache")
    func scopeClearAndAuthority() throws {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 18, calendar: calendar)
        let scheduleA = WatchTestSupport.schedule(
            revision: 5,
            scopeToken: "scope-a",
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift-a", date: "2027-01-11", title: "A")]
        )
        let snapshotA = try #require(
            WatchPresentationMerger.apply(
                WatchApplicationContextPayload(scopeToken: "scope-a", schedule: scheduleA),
                receivedAt: now,
                to: nil
            ).snapshot
        )
        let scheduleB = WatchTestSupport.schedule(
            revision: 1,
            scopeToken: "scope-b",
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.ride, id: "ride-b", date: "2027-01-12", title: "B")]
        )
        let snapshotB = try #require(
            WatchPresentationMerger.apply(
                WatchApplicationContextPayload(scopeToken: "scope-b", schedule: scheduleB),
                receivedAt: now.addingTimeInterval(10),
                to: snapshotA
            ).snapshot
        )
        #expect(snapshotB.scopeToken == "scope-b")
        #expect(snapshotB.schedule == scheduleB)
        #expect(snapshotB.active == nil)

        let cleared = WatchPresentationMerger.apply(
            WatchApplicationContextPayload(scopeToken: "scope-b", isCleared: true),
            receivedAt: now.addingTimeInterval(20),
            to: snapshotB
        )
        #expect(cleared.snapshot == nil)
        #expect(cleared.didChange)

        let authority = WatchLocalWorkoutAuthority(
            workoutId: "workout-1",
            startedAt: now,
            isWorkoutActive: true,
            capturedAt: now,
            exercise: WatchActiveExerciseSnapshot(
                progress: .pendingSet,
                exerciseId: "row",
                exerciseName: "Cable row",
                nextSetId: "row-set-2",
                nextSetNumber: 2,
                totalSets: 3
            )
        )
        let withAuthority = WatchPresentationMerger.applyingLocalAuthority(
            authority,
            to: snapshotB,
            at: now.addingTimeInterval(30)
        )
        #expect(withAuthority.didChange)
        #expect(withAuthority.snapshot?.localAuthority == authority)
        let repeated = WatchPresentationMerger.applyingLocalAuthority(
            authority,
            to: try #require(withAuthority.snapshot),
            at: now.addingTimeInterval(40)
        )
        #expect(!repeated.didChange)
        let inactive = WatchLocalWorkoutAuthority(
            workoutId: "workout-1",
            startedAt: now,
            isWorkoutActive: false,
            capturedAt: now,
            exercise: nil
        )
        let clearedAuthority = WatchPresentationMerger.applyingLocalAuthority(
            inactive,
            to: try #require(withAuthority.snapshot),
            at: now.addingTimeInterval(50)
        )
        #expect(clearedAuthority.snapshot?.localAuthority == nil)
    }

    @Test("elapsed-only old payloads preserve existing schedule and active presentation")
    func elapsedOnlyPayloadPreservesPresentation() throws {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 18, calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [
                WatchTestSupport.item(.lift, id: "workout-1", date: "2027-01-11", title: "Upper body"),
                WatchTestSupport.item(.ride, id: "ride-tue", date: "2027-01-12", title: "Endurance ride")
            ]
        )
        let active = WatchTestSupport.active(startedAt: now.addingTimeInterval(-1_080), verifiedAt: now)
        let existing = try #require(
            WatchPresentationMerger.apply(
                WatchApplicationContextPayload(
                    scopeToken: WatchTestSupport.scope,
                    schedule: schedule,
                    active: active
                ),
                receivedAt: now,
                to: nil
            ).snapshot
        )
        let oldPayload = WatchApplicationContextPayload(
            elapsed: WatchElapsedSnapshot(
                workoutId: "workout-2",
                startedAt: now.addingTimeInterval(120),
                status: .active,
                revision: 500
            )
        )
        let result = try #require(
            WatchPresentationMerger.apply(
                oldPayload,
                receivedAt: now.addingTimeInterval(120),
                to: existing
            ).snapshot
        )
        #expect(result.schedule == existing.schedule)
        #expect(result.active?.workoutId == "workout-1")
        #expect(result.elapsed?.workoutId == "workout-2")
    }

    @Test("application payload conversion maps rest, elapsed, and scope")
    func payloadConversion() {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, calendar: calendar)
        let rest = RestTimerSnapshot(
            revision: 3,
            timer: RestTimerState(
                workoutId: "workout-1",
                startedAt: now,
                targetSeconds: 45,
                exerciseId: "row",
                exerciseName: "Cable row",
                setNumber: 2
            )
        )
        let elapsed = WorkoutElapsedState(
            workoutId: "workout-1",
            startedAt: now.addingTimeInterval(-120),
            status: .active,
            revision: 9
        )
        let context = WorkoutApplicationContext(
            restTimerSnapshot: rest,
            workoutElapsedState: elapsed,
            watchPresentationScopeToken: WatchTestSupport.scope
        )
        let payload = context.watchPresentationPayload
        #expect(payload.scopeToken == WatchTestSupport.scope)
        #expect(!payload.isCleared)
        #expect(payload.rest.revision == 3)
        #expect(payload.rest.timer?.deadline == rest.timer?.deadline)
        #expect(payload.elapsed?.workoutId == "workout-1")
        #expect(payload.elapsed?.status == .active)
        #expect(payload.elapsed?.revision == 9)
    }
}

private struct LegacyWorkoutApplicationContext: Codable {
    let restTimerSnapshot: RestTimerSnapshot
    let workoutElapsedState: WorkoutElapsedState?
}
