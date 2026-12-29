import Foundation
import Testing
import BradOSCore
@testable import Brad_OS

@MainActor
@Suite("Phone Watch presentation publication")
struct WatchWorkoutPresentationTests {
    private let storageKey = "brad_os_phone_watch_application_context"

    @Test("active workout publication includes pending set and matching rest generation")
    func activeAndRestPublication() throws {
        let now = makeLocalDate("2027-01-11", calendar: makeCalendar())
        let clock = ControllerClock(now)
        let scope = ControllerScope("scope-1")
        let testDefaults = makeDefaults()
        let defaults = testDefaults.defaults
        defer { defaults.removePersistentDomain(forName: testDefaults.suiteName) }
        let controller = makeController(defaults: defaults, scope: scope, clock: clock)
        let workout = makeWorkout(startedAt: now.addingTimeInterval(-18 * 60))
        let rest = RestTimerSnapshot(
            revision: 5,
            timer: RestTimerState(
                workoutId: workout.id,
                startedAt: now,
                targetSeconds: 60,
                exerciseId: "bench",
                exerciseName: "Bench Press",
                setNumber: 1
            )
        )

        controller.sendRestTimerSnapshot(rest)
        controller.sendWorkoutContext(from: workout)

        let context = try #require(readContext(defaults))
        let active = try #require(context.watchActiveSnapshot)
        #expect(active.scopeToken == "scope-1")
        #expect(active.workoutId == workout.id)
        #expect(active.status == .active)
        #expect(active.startedAt == workout.startedAt)
        #expect(active.verifiedAt == now)
        #expect(active.exercise.progress == .pendingSet)
        #expect(active.exercise.exerciseId == "bench")
        #expect(active.exercise.exerciseName == "Bench Press")
        #expect(active.exercise.nextSetId == "bench-2")
        #expect(active.exercise.nextSetNumber == 2)
        #expect(active.exercise.totalSets == 3)
        #expect(active.restGeneration == 5)
        #expect(active.completedExerciseId == "bench")
        #expect(active.completedSetNumber == 1)

        let merged = try #require(
            WatchPresentationMerger.apply(
                context.watchPresentationPayload,
                receivedAt: now,
                to: nil
            ).snapshot
        )
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: merged,
            context: WatchPresentationReadContext(
                now: now.addingTimeInterval(12),
                calendar: makeCalendar(),
                locale: Locale(identifier: "en_US_POSIX"),
                expectedScopeToken: "scope-1"
            )
        )
        #expect(presentation.headerText == "Rest · 0:48")
        #expect(presentation.titleText == "Bench Press")
        #expect(presentation.detailText == "Set 2 next")
    }

    @Test("a fully resolved workout publishes the completion label without logging")
    func completeWorkoutPublication() throws {
        let now = makeLocalDate("2027-01-11", calendar: makeCalendar())
        let testDefaults = makeDefaults()
        let defaults = testDefaults.defaults
        defer { defaults.removePersistentDomain(forName: testDefaults.suiteName) }
        let controller = makeController(
            defaults: defaults,
            scope: ControllerScope("scope-1"),
            clock: ControllerClock(now)
        )
        let workout = makeWorkout(
            startedAt: now.addingTimeInterval(-18 * 60),
            benchTwoStatus: .completed,
            benchThreeStatus: .completed,
            rowStatus: .completed
        )
        controller.sendWorkoutContext(from: workout)

        let context = try #require(readContext(defaults))
        let active = try #require(context.watchActiveSnapshot)
        #expect(active.exercise.progress == .allSetsFinished)
        #expect(active.exercise.nextSetId == nil)

        let merged = try #require(
            WatchPresentationMerger.apply(
                context.watchPresentationPayload,
                receivedAt: now,
                to: nil
            ).snapshot
        )
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: merged,
            context: WatchPresentationReadContext(
                now: now,
                calendar: makeCalendar(),
                locale: Locale(identifier: "en_US_POSIX"),
                expectedScopeToken: "scope-1"
            )
        )
        #expect(presentation.titleText == "Complete workout")
        guard case .completeWorkout = presentation.state else {
            Issue.record("Expected completion presentation")
            return
        }
    }

    @Test("completion publishes terminal evidence, prunes the lift, and cannot be revived")
    func terminalPublicationCannotRevive() throws {
        let now = makeLocalDate("2027-01-11", calendar: makeCalendar())
        let clock = ControllerClock(now)
        let testDefaults = makeDefaults()
        let defaults = testDefaults.defaults
        defer { defaults.removePersistentDomain(forName: testDefaults.suiteName) }
        let controller = makeController(
            defaults: defaults,
            scope: ControllerScope("scope-1"),
            clock: clock
        )
        var workout = makeWorkout(startedAt: now.addingTimeInterval(-18 * 60))
        let schedule = makeSchedule(
            revision: WatchPresentationRevision.next(at: now, after: 0),
            generatedAt: now,
            workout: workout
        )
        WatchSchedulePublicationHub.shared.publish(.snapshot(schedule))
        controller.sendWorkoutContext(from: workout)

        clock.now = now.addingTimeInterval(60)
        workout.status = .completed
        workout.completedAt = clock.now
        controller.sendWorkoutElapsedState(from: workout)

        let context = try #require(readContext(defaults))
        let terminal = try #require(context.watchActiveSnapshot)
        #expect(terminal.status == .ended)
        #expect(terminal.terminalOutcome == .completed)
        #expect(terminal.endedAt == clock.now)
        #expect(context.watchScheduleSnapshot?.items.contains { $0.activityID == workout.id } == false)
        #expect(context.watchScheduleSnapshot?.items.contains { $0.activityID == "ride-next" } == true)
        #expect(context.workoutElapsedState?.status == .ended)

        var inProgress = workout
        inProgress.status = .inProgress
        inProgress.completedAt = nil
        controller.sendWorkoutContext(from: inProgress)

        let afterLateActive = try #require(readContext(defaults))
        #expect(afterLateActive.watchActiveSnapshot?.status == .ended)
        #expect(afterLateActive.watchActiveSnapshot?.terminalOutcome == .completed)

        let merged = try #require(
            WatchPresentationMerger.apply(
                afterLateActive.watchPresentationPayload,
                receivedAt: clock.now,
                to: nil
            ).snapshot
        )
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: merged,
            context: WatchPresentationReadContext(
                now: clock.now,
                calendar: makeCalendar(),
                locale: Locale(identifier: "en_US_POSIX"),
                expectedScopeToken: "scope-1"
            )
        )
        #expect(presentation.headerText == "Next · Tomorrow")
        #expect(presentation.titleText == "Endurance ride")
    }

    @Test("schedule publications preserve active and rest state and reject older revisions")
    func schedulePublicationPreservesActive() throws {
        let now = makeLocalDate("2027-01-11", calendar: makeCalendar())
        let testDefaults = makeDefaults()
        let defaults = testDefaults.defaults
        defer { defaults.removePersistentDomain(forName: testDefaults.suiteName) }
        let controller = makeController(
            defaults: defaults,
            scope: ControllerScope("scope-1"),
            clock: ControllerClock(now)
        )
        let workout = makeWorkout(startedAt: now.addingTimeInterval(-600))
        let rest = RestTimerSnapshot(
            revision: 3,
            timer: RestTimerState(
                workoutId: workout.id,
                startedAt: now,
                targetSeconds: 60,
                exerciseId: "bench",
                setNumber: 1
            )
        )
        controller.sendRestTimerSnapshot(rest)
        controller.sendWorkoutContext(from: workout)

        let calendar = makeCalendar()
        let firstSchedule = WatchScheduleSnapshot(
            revision: 10,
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
                    source: .ride,
                    activityID: "ride-next",
                    localDate: "2027-01-12",
                    title: "Endurance ride",
                    status: .planned
                )
            ]
        )
        WatchSchedulePublicationHub.shared.publish(.snapshot(firstSchedule))
        let withSchedule = try #require(readContext(defaults))
        #expect(withSchedule.watchScheduleSnapshot == firstSchedule)
        #expect(withSchedule.watchActiveSnapshot?.workoutId == workout.id)
        #expect(withSchedule.restTimerSnapshot.revision == 3)

        let older = firstSchedule.replacingRevision(9, generatedAt: now.addingTimeInterval(10))
        WatchSchedulePublicationHub.shared.publish(.snapshot(older))
        #expect(readContext(defaults)?.watchScheduleSnapshot?.revision == 10)

        let newer = firstSchedule.replacingRevision(11, generatedAt: now.addingTimeInterval(20))
        WatchSchedulePublicationHub.shared.publish(.snapshot(newer))
        let afterNewer = try #require(readContext(defaults))
        #expect(afterNewer.watchScheduleSnapshot?.revision == 11)
        #expect(afterNewer.watchActiveSnapshot?.workoutId == workout.id)
        #expect(afterNewer.restTimerSnapshot.revision == 3)
    }

    @Test("scope changes clear persisted watch presentation while preserving elapsed state")
    func scopeChangeClearsPresentation() throws {
        let now = makeLocalDate("2027-01-11", calendar: makeCalendar())
        let testDefaults = makeDefaults()
        let defaults = testDefaults.defaults
        defer { defaults.removePersistentDomain(forName: testDefaults.suiteName) }
        let first = makeController(
            defaults: defaults,
            scope: ControllerScope("scope-1"),
            clock: ControllerClock(now)
        )
        let workout = makeWorkout(startedAt: now.addingTimeInterval(-600))
        first.sendWorkoutContext(from: workout)
        let schedule = makeSchedule(
            revision: WatchPresentationRevision.next(at: now, after: 0),
            generatedAt: now,
            workout: workout
        )
        WatchSchedulePublicationHub.shared.publish(.snapshot(schedule))
        #expect(readContext(defaults)?.watchScheduleSnapshot != nil)

        let second = makeController(
            defaults: defaults,
            scope: ControllerScope("scope-2"),
            clock: ControllerClock(now.addingTimeInterval(30))
        )
        second.publishApplicationContext()
        let context = try #require(readContext(defaults))
        #expect(context.watchPresentationScopeToken == "scope-2")
        #expect(context.watchScheduleSnapshot == nil)
        #expect(context.watchActiveSnapshot == nil)
        #expect(context.watchPresentationIsCleared)
        #expect(context.workoutElapsedState?.workoutId == workout.id)
    }

    @Test("explicit clear removes watch presentation from the application context")
    func clearEvent() throws {
        let now = makeLocalDate("2027-01-11", calendar: makeCalendar())
        let testDefaults = makeDefaults()
        let defaults = testDefaults.defaults
        defer { defaults.removePersistentDomain(forName: testDefaults.suiteName) }
        let controller = makeController(
            defaults: defaults,
            scope: ControllerScope("scope-1"),
            clock: ControllerClock(now)
        )
        let workout = makeWorkout(startedAt: now.addingTimeInterval(-600))
        controller.sendWorkoutContext(from: workout)
        WatchSchedulePublicationHub.shared.publish(.snapshot(makeSchedule(
            revision: WatchPresentationRevision.next(at: now, after: 0),
            generatedAt: now,
            workout: workout
        )))
        WatchSchedulePublicationHub.shared.publish(.clear)

        let context = try #require(readContext(defaults))
        #expect(context.watchScheduleSnapshot == nil)
        #expect(context.watchActiveSnapshot == nil)
        #expect(context.watchPresentationIsCleared)
        let merged = WatchPresentationMerger.apply(
            context.watchPresentationPayload,
            receivedAt: now.addingTimeInterval(1),
            to: nil
        )
        #expect(merged.snapshot == nil)
    }

    private func makeController(
        defaults: UserDefaults,
        scope: ControllerScope,
        clock: ControllerClock
    ) -> WatchWorkoutController {
        WatchWorkoutController(
            defaults: defaults,
            session: nil,
            watchPresentation: WatchWorkoutPresentationBridge(
                scopeTokenProvider: { scope.token },
                clock: { clock.now }
            )
        )
    }

    private func makeWorkout(
        startedAt: Date,
        benchTwoStatus: SetStatus = .pending,
        benchThreeStatus: SetStatus = .pending,
        rowStatus: SetStatus = .pending
    ) -> Workout {
        let bench = WorkoutExercise(
            exerciseId: "bench",
            exerciseName: "Bench Press",
            sets: [
                WorkoutSet(
                    id: "bench-1",
                    workoutId: "workout-1",
                    exerciseId: "bench",
                    setNumber: 1,
                    targetReps: 10,
                    targetWeight: 135,
                    status: .completed
                ),
                WorkoutSet(
                    id: "bench-2",
                    workoutId: "workout-1",
                    exerciseId: "bench",
                    setNumber: 2,
                    targetReps: 10,
                    targetWeight: 135,
                    status: benchTwoStatus
                ),
                WorkoutSet(
                    id: "bench-3",
                    workoutId: "workout-1",
                    exerciseId: "bench",
                    setNumber: 3,
                    targetReps: 10,
                    targetWeight: 135,
                    status: benchThreeStatus
                )
            ],
            totalSets: 3,
            completedSets: benchTwoStatus == .completed ? 2 : 0,
            restSeconds: 90
        )
        let row = WorkoutExercise(
            exerciseId: "row",
            exerciseName: "Cable row",
            sets: [
                WorkoutSet(
                    id: "row-1",
                    workoutId: "workout-1",
                    exerciseId: "row",
                    setNumber: 1,
                    targetReps: 10,
                    targetWeight: 100,
                    status: rowStatus
                )
            ],
            totalSets: 3,
            completedSets: rowStatus == .completed ? 1 : 0,
            restSeconds: 60
        )
        return Workout(
            id: "workout-1",
            mesocycleId: "meso",
            planDayId: "day",
            weekNumber: 1,
            scheduledDate: makeLocalDate("2027-01-11", calendar: makeCalendar()),
            status: .inProgress,
            startedAt: startedAt,
            exercises: [bench, row],
            planDayName: "Upper body"
        )
    }

    private func makeSchedule(
        revision: UInt64,
        generatedAt: Date,
        workout: Workout
    ) -> WatchScheduleSnapshot {
        let calendar = makeCalendar()
        return WatchScheduleSnapshot(
            revision: revision,
            scopeToken: "scope-1",
            generatedAt: generatedAt,
            windowStartDate: "2027-01-11",
            windowEndDate: "2027-01-24",
            timeZoneIdentifier: calendar.timeZone.identifier,
            sources: [
                WatchScheduleSourceSnapshot(
                    source: .lifts,
                    status: .fresh,
                    lastSuccessfulSyncAt: generatedAt,
                    coveredStartDate: "2027-01-11",
                    coveredEndDate: "2027-01-24"
                ),
                WatchScheduleSourceSnapshot(
                    source: .rides,
                    status: .fresh,
                    lastSuccessfulSyncAt: generatedAt,
                    coveredStartDate: "2027-01-11",
                    coveredEndDate: "2027-01-24"
                )
            ],
            items: [
                WatchScheduleItem(
                    source: .lift,
                    activityID: workout.id,
                    localDate: "2027-01-11",
                    title: "Upper body",
                    status: .pending
                ),
                WatchScheduleItem(
                    source: .ride,
                    activityID: "ride-next",
                    localDate: "2027-01-12",
                    title: "Endurance ride",
                    status: .planned,
                    durationMinutes: 45
                )
            ]
        )
    }

    private func makeDefaults() -> TestDefaults {
        let name = "WatchWorkoutPresentationTests-\(UUID().uuidString)"
        return TestDefaults(defaults: UserDefaults(suiteName: name) ?? .standard, suiteName: name)
    }

    private func makeCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York") ?? .current
        return calendar
    }

    private func makeLocalDate(_ localDate: String, calendar: Calendar) -> Date {
        let noon = WatchLocalDate.date(from: localDate, calendar: calendar) ?? Date(timeIntervalSince1970: 1_800_000_000)
        return noon.addingTimeInterval(-3 * 3_600)
    }

    private func readContext(_ defaults: UserDefaults) -> WorkoutApplicationContext? {
        guard let data = defaults.data(forKey: storageKey) else { return nil }
        return try? JSONDecoder().decode(WorkoutApplicationContext.self, from: data)
    }
}

private struct TestDefaults {
    let defaults: UserDefaults
    let suiteName: String
}

private final class ControllerClock {
    var now: Date

    init(_ now: Date) {
        self.now = now
    }
}

private final class ControllerScope {
    var token: String

    init(_ token: String) {
        self.token = token
    }
}
