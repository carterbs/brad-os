import Foundation
import Testing
@testable import BradOSCore

@Suite("LiftingLiveActivityState")
struct LiftingLiveActivityStateTests {
    @Test("projects the first confirmed pending set and persisted rest deadline")
    func projectsNextSetDuringRest() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let now = start.addingTimeInterval(125)
        let workout = makeWorkout(startedAt: start, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1, status: .completed),
                makeSet(id: "bench-2", exerciseId: "bench", number: 2, reps: 8, weight: 135),
            ])
        ])
        let timer = RestTimerState(
            workoutId: workout.id,
            startedAt: now,
            targetSeconds: 45,
            exerciseId: "bench",
            setNumber: 1
        )

        let content = LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: timer,
            revision: 7,
            verifiedAt: now,
            showsPrivateDetails: true
        )

        #expect(content?.workoutId == workout.id)
        #expect(content?.startedAt == start)
        #expect(content?.exerciseName == "Bench Press")
        #expect(content?.setNumber == 2)
        #expect(content?.totalSets == 2)
        #expect(content?.targetReps == 8)
        #expect(content?.targetWeight == 135)
        #expect(content?.restDeadline == now.addingTimeInterval(45))
        #expect(content?.freshness == .verified)
        #expect(content?.status == .resting)
    }

    @Test("keeps the latest valid rest after out-of-order set logging")
    func keepsRestAfterOutOfOrderSetLogging() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let verifiedAt = start.addingTimeInterval(120)
        let workout = makeWorkout(startedAt: start, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1, status: .completed),
                makeSet(id: "bench-2", exerciseId: "bench", number: 2, status: .completed),
                makeSet(id: "bench-3", exerciseId: "bench", number: 3, reps: 6, weight: 145),
            ])
        ])
        let timer = RestTimerState(
            workoutId: workout.id,
            startedAt: verifiedAt,
            targetSeconds: 45,
            exerciseId: "bench",
            setNumber: 1
        )
        let latestSnapshot = RestTimerSnapshot(revision: 8, timer: timer)
        let orderedSnapshot = RestTimerSnapshotReducer.apply(
            RestTimerSnapshot(revision: 5, timer: nil),
            to: latestSnapshot
        )

        let content = try #require(LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: orderedSnapshot.timer,
            revision: 8,
            verifiedAt: verifiedAt,
            showsPrivateDetails: true
        ))

        #expect(orderedSnapshot == latestSnapshot)
        #expect(content.status == .resting)
        #expect(content.restDeadline == timer.deadline)
        #expect(content.setNumber == 3)
        #expect(LiftingLiveActivityStateReducer.displayedStatus(
            for: content,
            at: timer.deadline.addingTimeInterval(-1),
            isStale: false
        ) == .resting)
        #expect(LiftingLiveActivityStateReducer.displayedStatus(
            for: content,
            at: timer.deadline,
            isStale: false
        ) == .ready)
    }

    @Test("keeps rest through exercise reordering and selects the new next set")
    func keepsRestThroughExerciseReordering() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let original = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1, status: .completed),
                makeSet(id: "bench-2", exerciseId: "bench", number: 2),
            ]),
            makeExercise(id: "row", name: "Cable Row", sets: [
                makeSet(id: "row-1", exerciseId: "row", number: 1, reps: 12, weight: 80),
            ]),
        ])
        let reordered = makeWorkout(startedAt: now, exercises: Array((original.exercises ?? []).reversed()))
        let timer = RestTimerState(
            workoutId: original.id,
            startedAt: now,
            targetSeconds: 30,
            exerciseId: "bench",
            setNumber: 1
        )

        let content = try #require(LiftingLiveActivityStateReducer.project(
            workout: reordered,
            timer: timer,
            previousWorkout: original,
            revision: 9,
            verifiedAt: now,
            showsPrivateDetails: true
        ))

        #expect(content.status == .resting)
        #expect(content.restDeadline == timer.deadline)
        #expect(content.exerciseId == "row")
        #expect(content.exerciseName == "Cable Row")
        #expect(content.setNumber == 1)
        #expect(LiftingLiveActivityStateReducer.displayedStatus(
            for: content,
            at: timer.deadline,
            isStale: false
        ) == .ready)
    }

    @Test("accepts a newly completed source set despite an earlier completed set in list order")
    func acceptsNewSourceCompletionAfterOutOfOrderLog() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let previous = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1),
                makeSet(id: "bench-2", exerciseId: "bench", number: 2, status: .completed),
                makeSet(id: "bench-3", exerciseId: "bench", number: 3),
            ])
        ])
        let current = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1, status: .completed),
                makeSet(id: "bench-2", exerciseId: "bench", number: 2, status: .completed),
                makeSet(id: "bench-3", exerciseId: "bench", number: 3),
            ])
        ])
        let timer = RestTimerState(
            workoutId: current.id,
            startedAt: now.addingTimeInterval(60),
            targetSeconds: 45,
            exerciseId: "bench",
            setNumber: 1
        )

        #expect(LiftingLiveActivityStateReducer.isRestTimerSuperseded(
            timer,
            after: previous,
            by: current
        ) == false)
        let content = try #require(LiftingLiveActivityStateReducer.project(
            workout: current,
            timer: timer,
            previousWorkout: previous,
            revision: 10,
            verifiedAt: timer.startedAt,
            showsPrivateDetails: true
        ))

        #expect(content.status == .resting)
        #expect(content.restDeadline == timer.deadline)
        #expect(content.setNumber == 3)
    }

    @Test("rejects an older rest when a newer completion has a different source")
    func rejectsRestSupersededByNewCompletion() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let previous = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1, status: .completed),
                makeSet(id: "bench-2", exerciseId: "bench", number: 2),
                makeSet(id: "bench-3", exerciseId: "bench", number: 3),
            ])
        ])
        let current = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1, status: .completed),
                makeSet(id: "bench-2", exerciseId: "bench", number: 2, status: .completed),
                makeSet(id: "bench-3", exerciseId: "bench", number: 3),
            ])
        ])
        let oldTimer = RestTimerState(
            workoutId: current.id,
            startedAt: now,
            targetSeconds: 45,
            exerciseId: "bench",
            setNumber: 1
        )
        let currentTimer = RestTimerState(
            workoutId: current.id,
            startedAt: now.addingTimeInterval(60),
            targetSeconds: 45,
            exerciseId: "bench",
            setNumber: 2
        )

        #expect(LiftingLiveActivityStateReducer.isRestTimerSuperseded(
            oldTimer,
            after: previous,
            by: current
        ))
        #expect(LiftingLiveActivityStateReducer.isRestTimerSuperseded(
            currentTimer,
            after: previous,
            by: current
        ) == false)

        let stale = try #require(LiftingLiveActivityStateReducer.project(
            workout: current,
            timer: oldTimer,
            previousWorkout: previous,
            revision: 11,
            verifiedAt: currentTimer.startedAt,
            showsPrivateDetails: true
        ))
        let replacement = try #require(LiftingLiveActivityStateReducer.project(
            workout: current,
            timer: currentTimer,
            previousWorkout: previous,
            revision: 12,
            verifiedAt: currentTimer.startedAt,
            showsPrivateDetails: true
        ))

        #expect(stale.status == .ready)
        #expect(stale.restDeadline == nil)
        #expect(stale.setNumber == 3)
        #expect(replacement.status == .resting)
        #expect(replacement.restDeadline == currentTimer.deadline)
        #expect(replacement.setNumber == 3)
    }

    @Test("rest expiry stays fresh long enough to display Ready")
    func restExpiryGracePeriod() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let workout = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1, status: .completed),
                makeSet(id: "bench-2", exerciseId: "bench", number: 2),
            ])
        ])
        let timer = RestTimerState(
            workoutId: workout.id,
            startedAt: now,
            targetSeconds: 45,
            exerciseId: "bench",
            setNumber: 1
        )
        let resting = try #require(LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: timer,
            revision: 1,
            verifiedAt: now,
            showsPrivateDetails: true
        ))
        let readyAfterExpiry = try #require(LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: nil,
            revision: 2,
            verifiedAt: timer.deadline,
            showsPrivateDetails: true
        ))
        let unavailable = LiftingLiveActivityStateReducer.marking(
            .unavailable,
            on: resting,
            revision: 3,
            at: timer.deadline
        )

        #expect(LiftingLiveActivityStateReducer.staleDate(for: resting) == timer.deadline.addingTimeInterval(300))
        #expect(LiftingLiveActivityStateReducer.staleDate(for: readyAfterExpiry) == timer.deadline.addingTimeInterval(300))
        #expect(LiftingLiveActivityStateReducer.staleDate(for: unavailable) == nil)
        #expect(LiftingLiveActivityStateReducer.refreshDate(for: resting) == timer.deadline)
        #expect(LiftingLiveActivityStateReducer.refreshDate(for: readyAfterExpiry)
            == LiftingLiveActivityStateReducer.staleDate(for: readyAfterExpiry))
        #expect(LiftingLiveActivityStateReducer.refreshDate(for: unavailable) == nil)
    }

    @Test("publication after rest expiry uses the actual freshness boundary")
    func expiryPublicationUsesFreshnessBoundary() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let workout = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1, status: .completed),
                makeSet(id: "bench-2", exerciseId: "bench", number: 2),
            ])
        ])
        let timer = RestTimerState(
            workoutId: workout.id,
            startedAt: now,
            targetSeconds: 45,
            exerciseId: "bench",
            setNumber: 1
        )
        let content = try #require(LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: timer,
            revision: 1,
            verifiedAt: now,
            showsPrivateDetails: true
        ))
        let freshnessBoundary = try #require(
            LiftingLiveActivityStateReducer.staleDate(for: content)
        )

        #expect(LiftingLiveActivityStateReducer.refreshDate(
            for: content,
            at: timer.deadline.addingTimeInterval(-1)
        ) == timer.deadline)
        #expect(LiftingLiveActivityStateReducer.refreshDate(
            for: content,
            at: timer.deadline
        ) == freshnessBoundary)
        #expect(LiftingLiveActivityStateReducer.refreshDate(
            for: content,
            at: timer.deadline.addingTimeInterval(1)
        ) == freshnessBoundary)
        #expect(freshnessBoundary > timer.deadline)
        #expect(LiftingLiveActivityStateReducer.refreshDate(
            for: content,
            at: freshnessBoundary
        ) == freshnessBoundary)
        #expect(LiftingLiveActivityStateReducer.displayedStatus(
            for: content,
            at: freshnessBoundary.addingTimeInterval(-1),
            isStale: false
        ) == .ready)
        #expect(LiftingLiveActivityStateReducer.displayedStatus(
            for: content,
            at: freshnessBoundary,
            isStale: false
        ) == nil)
        #expect(LiftingLiveActivityStateReducer.refreshDate(for: content) == timer.deadline)
    }

    @Test("rest presentation changes to the confirmed next set at its deadline")
    func displayedStatusTracksAbsoluteDeadline() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let workout = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1, status: .completed),
                makeSet(id: "bench-2", exerciseId: "bench", number: 2),
            ])
        ])
        let timer = RestTimerState(
            workoutId: workout.id,
            startedAt: now,
            targetSeconds: 30,
            exerciseId: "bench",
            setNumber: 1
        )
        let content = try #require(LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: timer,
            revision: 1,
            verifiedAt: now,
            showsPrivateDetails: true
        ))

        #expect(LiftingLiveActivityStateReducer.displayedStatus(
            for: content,
            at: timer.deadline.addingTimeInterval(-1),
            isStale: false
        ) == .resting)
        #expect(LiftingLiveActivityStateReducer.displayedStatus(
            for: content,
            at: timer.deadline,
            isStale: false
        ) == .ready)
        #expect(LiftingLiveActivityStateReducer.displayedStatus(
            for: content,
            at: timer.deadline,
            isStale: true
        ) == .ready)
        #expect(LiftingLiveActivityStateReducer.displayedStatus(
            for: content,
            at: timer.deadline.addingTimeInterval(-1),
            isStale: true
        ) == nil)
        #expect(LiftingLiveActivityStateReducer.displayedStatus(
            for: content,
            at: timer.deadline.addingTimeInterval(301),
            isStale: true
        ) == nil)
    }

    @Test("reapplying privacy preferences does not extend verification freshness")
    func privacyProjectionKeepsVerificationTime() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let verifiedAt = now.addingTimeInterval(-301)
        let workout = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1),
            ])
        ])
        let withDetails = try #require(LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: nil,
            revision: 1,
            verifiedAt: verifiedAt,
            showsPrivateDetails: true
        ))
        let redacted = try #require(LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: nil,
            revision: 2,
            verifiedAt: verifiedAt,
            showsPrivateDetails: false
        ))

        #expect(redacted.verifiedAt == withDetails.verifiedAt)
        #expect(LiftingLiveActivityStateReducer.staleDate(for: redacted)
            == LiftingLiveActivityStateReducer.staleDate(for: withDetails))
        #expect(LiftingLiveActivityStateReducer.displayedStatus(
            for: redacted,
            at: now,
            isStale: false
        ) == nil)
        #expect(redacted.exerciseName == nil)
        #expect(redacted.targetWeight == nil)
    }

    @Test("selects the next exercise after rollover and reports no remaining set")
    func exerciseRolloverAndCompletion() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let workout = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1, status: .completed),
                makeSet(id: "bench-2", exerciseId: "bench", number: 2, status: .completed),
                makeSet(id: "bench-3", exerciseId: "bench", number: 3, status: .completed),
            ]),
            makeExercise(id: "row", name: "Cable Row", sets: [
                makeSet(id: "row-1", exerciseId: "row", number: 1, reps: 12, weight: 80),
            ]),
        ])
        let timer = RestTimerState(
            workoutId: workout.id,
            startedAt: now,
            targetSeconds: 30,
            exerciseId: "bench",
            setNumber: 3
        )

        let next = LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: timer,
            revision: 1,
            verifiedAt: now,
            showsPrivateDetails: true
        )
        let finishedWorkout = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1, status: .completed),
                makeSet(id: "bench-2", exerciseId: "bench", number: 2, status: .completed),
                makeSet(id: "bench-3", exerciseId: "bench", number: 3, status: .completed),
            ]),
            makeExercise(id: "row", name: "Cable Row", sets: [
                makeSet(id: "row-1", exerciseId: "row", number: 1, status: .completed),
            ]),
        ])
        let finishedTimer = RestTimerState(
            workoutId: finishedWorkout.id,
            startedAt: now,
            targetSeconds: 30,
            exerciseId: "row",
            setNumber: 1
        )
        let finished = LiftingLiveActivityStateReducer.project(
            workout: finishedWorkout,
            timer: finishedTimer,
            revision: 2,
            verifiedAt: now,
            showsPrivateDetails: true
        )

        #expect(next?.exerciseName == "Cable Row")
        #expect(next?.setNumber == 1)
        #expect(next?.status == .resting)
        #expect(finished?.hasNextSet == false)
        #expect(finished?.status == .resting)
        #expect(finished?.targetReps == nil)
    }

    @Test("redacts exercise and target details while retaining the read-only rest status")
    func privacyRedaction() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let workout = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "squat", name: "Back Squat", sets: [
                makeSet(id: "squat-1", exerciseId: "squat", number: 1, status: .completed),
                makeSet(id: "squat-2", exerciseId: "squat", number: 2, reps: 5, weight: 225),
            ])
        ])
        let timer = RestTimerState(
            workoutId: workout.id,
            startedAt: now,
            targetSeconds: 60,
            exerciseId: "squat",
            setNumber: 1
        )

        let content = LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: timer,
            revision: 1,
            verifiedAt: now,
            showsPrivateDetails: false
        )

        #expect(content?.showsPrivateDetails == false)
        #expect(content?.exerciseId == nil)
        #expect(content?.exerciseName == nil)
        #expect(content?.targetReps == nil)
        #expect(content?.targetWeight == nil)
        #expect(content?.restDeadline == timer.deadline)
    }

    @Test("ignores a timer for another workout or an unconfirmed source set")
    func rejectsMismatchedAndUnconfirmedTimer() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let completedWorkout = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1, status: .completed),
            ])
        ])
        let pendingWorkout = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1),
            ])
        ])
        let wronglyScopedTimer = RestTimerState(
            workoutId: "another-workout",
            startedAt: now,
            targetSeconds: 30,
            exerciseId: "bench",
            setNumber: 1
        )
        let unconfirmedTimer = RestTimerState(
            workoutId: pendingWorkout.id,
            startedAt: now,
            targetSeconds: 30,
            exerciseId: "bench",
            setNumber: 1
        )

        let wrongWorkout = LiftingLiveActivityStateReducer.project(
            workout: completedWorkout,
            timer: wronglyScopedTimer,
            revision: 1,
            verifiedAt: now,
            showsPrivateDetails: true
        )
        let unconfirmed = LiftingLiveActivityStateReducer.project(
            workout: pendingWorkout,
            timer: unconfirmedTimer,
            revision: 2,
            verifiedAt: now,
            showsPrivateDetails: true
        )

        #expect(wrongWorkout?.status == .allSetsComplete)
        #expect(wrongWorkout?.restDeadline == nil)
        #expect(unconfirmed?.status == .ready)
        #expect(unconfirmed?.restDeadline == nil)
    }

    @Test("ignores a zero-length, nonpositive-interval, or undone-source timer")
    func rejectsInvalidSourceAndInterval() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let workout = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1, status: .completed),
            ])
        ])
        let zeroTimer = RestTimerState(
            workoutId: workout.id,
            startedAt: now,
            targetSeconds: 0,
            exerciseId: "bench",
            setNumber: 1
        )
        let invalidInterval = RestTimerState(
            workoutId: workout.id,
            startedAt: now,
            deadline: now,
            targetSeconds: 30,
            exerciseId: "bench",
            setNumber: 1
        )
        let undoneWorkout = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1),
            ])
        ])
        let validTimer = RestTimerState(
            workoutId: workout.id,
            startedAt: now,
            targetSeconds: 30,
            exerciseId: "bench",
            setNumber: 1
        )

        let zero = LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: zeroTimer,
            revision: 1,
            verifiedAt: now,
            showsPrivateDetails: true
        )
        let invalidIntervalContent = LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: invalidInterval,
            revision: 2,
            verifiedAt: now,
            showsPrivateDetails: true
        )
        let undone = LiftingLiveActivityStateReducer.project(
            workout: undoneWorkout,
            timer: validTimer,
            revision: 3,
            verifiedAt: now,
            showsPrivateDetails: true
        )

        #expect(zero?.status == .allSetsComplete)
        #expect(zero?.restDeadline == nil)
        #expect(invalidIntervalContent?.status == .allSetsComplete)
        #expect(invalidIntervalContent?.restDeadline == nil)
        #expect(undone?.status == .ready)
        #expect(undone?.restDeadline == nil)
    }

    @Test("decodes a version-one Live Activity payload")
    func decodesVersionOnePayload() throws {
        let payload = """
        {
          "workoutId": "workout-v1",
          "revision": 9,
          "freshness": "verified",
          "status": "resting",
          "verifiedAt": 0,
          "startedAt": 0,
          "hasNextSet": true,
          "exerciseId": "bench",
          "exerciseName": "Bench Press",
          "setNumber": 2,
          "totalSets": 3,
          "targetReps": 8,
          "targetWeight": 135,
          "restStartedAt": 10,
          "restDeadline": 55,
          "showsPrivateDetails": true
        }
        """

        let content = try JSONDecoder().decode(
            LiftingLiveActivityContent.self,
            from: Data(payload.utf8)
        )

        #expect(content.workoutId == "workout-v1")
        #expect(content.revision == 9)
        #expect(content.freshness == .verified)
        #expect(content.status == .resting)
        #expect(content.setNumber == 2)
        #expect(content.restDeadline == Date(timeIntervalSinceReferenceDate: 55))
        #expect(content.showsPrivateDetails)
    }

    @Test("clearing and replacing rest uses the latest confirmed timer")
    func restReplacementAndClearing() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let workout = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1, status: .completed),
                makeSet(id: "bench-2", exerciseId: "bench", number: 2, status: .completed),
                makeSet(id: "bench-3", exerciseId: "bench", number: 3, reps: 6, weight: 145),
            ])
        ])
        let replacement = RestTimerState(
            workoutId: workout.id,
            startedAt: now.addingTimeInterval(10),
            targetSeconds: 45,
            exerciseId: "bench",
            setNumber: 2
        )
        let replaced = LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: replacement,
            revision: 4,
            verifiedAt: now.addingTimeInterval(10),
            showsPrivateDetails: true
        )
        let cleared = LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: nil,
            revision: 5,
            verifiedAt: now.addingTimeInterval(11),
            showsPrivateDetails: true
        )

        #expect(replaced?.setNumber == 3)
        #expect(replaced?.restDeadline == replacement.deadline)
        #expect(cleared?.status == .ready)
        #expect(cleared?.restDeadline == nil)
        #expect(cleared?.setNumber == 3)
    }

    @Test("accepts only newer revisions for the same workout")
    func orderedRevisions() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let workout = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1),
            ])
        ])
        let current = try #require(LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: nil,
            revision: 10,
            verifiedAt: now,
            showsPrivateDetails: true
        ))
        let older = try #require(LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: nil,
            revision: 9,
            verifiedAt: now,
            showsPrivateDetails: false
        ))
        let mismatchedWorkout = makeWorkout(id: "other", startedAt: now, exercises: [])
        let mismatched = try #require(LiftingLiveActivityStateReducer.project(
            workout: mismatchedWorkout,
            timer: nil,
            revision: 11,
            verifiedAt: now,
            showsPrivateDetails: true
        ))

        #expect(LiftingLiveActivityStateReducer.apply(older, to: current) == current)
        #expect(LiftingLiveActivityStateReducer.apply(mismatched, to: current) == current)
    }

    @Test("an older verified workout cannot replace newer content with a higher revision")
    func olderVerifiedWorkoutDoesNotReplaceNewerState() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let workout = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1, status: .completed),
                makeSet(id: "bench-2", exerciseId: "bench", number: 2),
            ])
        ])
        let restTimer = RestTimerState(
            workoutId: workout.id,
            startedAt: now,
            targetSeconds: 60,
            exerciseId: "bench",
            setNumber: 1
        )
        let current = try #require(LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: restTimer,
            revision: 20,
            verifiedAt: now,
            showsPrivateDetails: true
        ))
        let olderWorkout = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1),
                makeSet(id: "bench-2", exerciseId: "bench", number: 2),
            ])
        ])
        let outOfOrder = try #require(LiftingLiveActivityStateReducer.project(
            workout: olderWorkout,
            timer: nil,
            revision: 21,
            verifiedAt: now.addingTimeInterval(-1),
            showsPrivateDetails: true
        ))

        #expect(current.status == .resting)
        #expect(outOfOrder.status == .ready)
        #expect(LiftingLiveActivityStateReducer.apply(outOfOrder, to: current) == current)
    }

    @Test("an unavailable state clears details and cannot be revived by an older update")
    func unavailableStateDoesNotFabricateFreshness() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let workout = makeWorkout(startedAt: now, exercises: [
            makeExercise(id: "bench", name: "Bench Press", sets: [
                makeSet(id: "bench-1", exerciseId: "bench", number: 1),
            ])
        ])
        let verified = try #require(LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: nil,
            revision: 3,
            verifiedAt: now,
            showsPrivateDetails: true
        ))
        let unavailable = LiftingLiveActivityStateReducer.marking(.unavailable, on: verified, revision: 4, at: now)

        #expect(unavailable.freshness == .unavailable)
        #expect(unavailable.exerciseName == nil)
        #expect(unavailable.targetWeight == nil)
        #expect(LiftingLiveActivityStateReducer.apply(verified, to: unavailable) == unavailable)
    }

    @Test("completed and skipped workouts remove the Live Activity projection")
    func terminalWorkoutStatesRemoveProjection() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let completed = makeWorkout(
            startedAt: now,
            exercises: [],
            status: .completed
        )
        let skipped = makeWorkout(
            startedAt: now,
            exercises: [],
            status: .skipped
        )

        #expect(LiftingLiveActivityStateReducer.project(
            workout: completed, timer: nil, revision: 1, verifiedAt: now, showsPrivateDetails: true
        ) == nil)
        #expect(LiftingLiveActivityStateReducer.project(
            workout: skipped, timer: nil, revision: 2, verifiedAt: now, showsPrivateDetails: true
        ) == nil)
    }

    @Test("route URLs round-trip only the exact lifting workout identity")
    func exactWorkoutRoute() {
        let url = LiftingWorkoutActivityRoute.url(workoutId: "workout-123")

        #expect(url != nil)
        #expect(url.flatMap(LiftingWorkoutActivityRoute.workoutId(from:)) == "workout-123")
        #expect(URL(string: "brados://lifting/workout").flatMap(LiftingWorkoutActivityRoute.workoutId(from:)) == nil)
        #expect(URL(string: "brados://lifting/workout/one/two").flatMap(LiftingWorkoutActivityRoute.workoutId(from:)) == nil)
        #expect(URL(string: "brados://mealplan").flatMap(LiftingWorkoutActivityRoute.workoutId(from:)) == nil)
    }

    private func makeWorkout(
        id: String = "workout-1",
        startedAt: Date?,
        exercises: [WorkoutExercise],
        status: WorkoutStatus = .inProgress
    ) -> Workout {
        Workout(
            id: id,
            mesocycleId: "mesocycle-1",
            planDayId: "plan-day-1",
            weekNumber: 1,
            scheduledDate: startedAt ?? Date(timeIntervalSince1970: 0),
            status: status,
            startedAt: startedAt,
            exercises: exercises,
            planDayName: "Strength"
        )
    }

    private func makeExercise(
        id: String,
        name: String,
        sets: [WorkoutSet]
    ) -> WorkoutExercise {
        WorkoutExercise(
            exerciseId: id,
            exerciseName: name,
            sets: sets,
            totalSets: sets.count,
            completedSets: sets.filter { $0.status == .completed }.count,
            restSeconds: 45
        )
    }

    private func makeSet(
        id: String,
        exerciseId: String,
        number: Int,
        reps: Int = 10,
        weight: Double = 100,
        status: SetStatus = .pending
    ) -> WorkoutSet {
        WorkoutSet(
            id: id,
            workoutId: "workout-1",
            exerciseId: exerciseId,
            setNumber: number,
            targetReps: reps,
            targetWeight: weight,
            status: status
        )
    }
}
