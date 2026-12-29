import Foundation
import Testing
@testable import BradOSCore

@Suite("Watch presentation read model")
struct WatchPresentationReadModelTests {
    private let calendar = WatchTestSupport.calendar("America/New_York")

    @Test("A11: confirmed active workout outranks the future schedule and uses the pending set")
    func activeOutranksSchedule() throws {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 18, calendar: calendar)
        let started = now.addingTimeInterval(-18 * 60)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift-fri", date: "2027-01-15", title: "Upper body")]
        )
        let active = WatchTestSupport.active(startedAt: started, verifiedAt: now)
        let snapshot = WatchTestSupport.snapshot(schedule: schedule, active: active, generatedAt: now)
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: snapshot,
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        #expect(presentation.headerText == "Resume · 18 min")
        #expect(presentation.titleText == "Cable row")
        #expect(presentation.detailText == "Set 2 of 3")
        #expect(presentation.route == .resume(
            workoutID: "workout-1",
            exerciseID: "row",
            setID: "row-set-2",
            revision: 100
        ))
        guard case .active(let activePresentation) = presentation.state else {
            Issue.record("Expected active state")
            return
        }
        #expect(activePresentation.elapsedMinutes == 18)
        #expect(activePresentation.nextSetId == "row-set-2")
        #expect(activePresentation.nextSetNumber == 2)
        #expect(activePresentation.totalSets == 3)

        let updated = WatchTestSupport.active(
            startedAt: started,
            verifiedAt: now.addingTimeInterval(60),
            nextSetId: "row-set-3",
            nextSetNumber: 3,
            revision: 101
        )
        let updatedPresentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(
                schedule: schedule,
                active: updated,
                generatedAt: now.addingTimeInterval(60)
            ),
            context: WatchTestSupport.context(now: now.addingTimeInterval(60), calendar: calendar)
        )
        #expect(updatedPresentation.detailText == "Set 3 of 3")
        guard case let .resume(_, _, setID, _) = updatedPresentation.route else {
            Issue.record("Expected a resume route")
            return
        }
        #expect(setID == "row-set-3")
    }

    @Test("A12: a current rest timer overrides the active summary")
    func validRestOverridesActive() throws {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 1, calendar: calendar)
        let restStart = now
        let restNow = now.addingTimeInterval(12)
        let active = WatchTestSupport.active(
            startedAt: now.addingTimeInterval(-60),
            verifiedAt: now,
            completedExerciseId: "row",
            completedSetNumber: 1,
            restGeneration: 7
        )
        let rest = WatchTestSupport.rest(
            revision: 7,
            startedAt: restStart,
            targetSeconds: 60,
            exerciseId: "row",
            setNumber: 1
        )
        let snapshot = WatchTestSupport.snapshot(
            active: active,
            rest: rest,
            generatedAt: now
        )
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: snapshot,
            context: WatchTestSupport.context(now: restNow, calendar: calendar)
        )
        #expect(presentation.headerText == "Rest · 0:48")
        #expect(presentation.titleText == "Cable row")
        #expect(presentation.detailText == "Set 2 next")
        guard case .resting(let activePresentation) = presentation.state else {
            Issue.record("Expected resting state")
            return
        }
        #expect(activePresentation.restRemainingSeconds == 48)
        #expect(activePresentation.restDeadline == rest.timer?.deadline)
        #expect(activePresentation.restRevision == 7)
        #expect(presentation.route == .resume(
            workoutID: "workout-1",
            exerciseID: "row",
            setID: "row-set-2",
            revision: 100
        ))
    }

    @Test("A12: rest expiry clamps to zero and never counts up")
    func restExpiryReturnsToActive() throws {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 1, calendar: calendar)
        let active = WatchTestSupport.active(
            startedAt: now.addingTimeInterval(-60),
            verifiedAt: now,
            completedExerciseId: "row",
            completedSetNumber: 1,
            restGeneration: 7
        )
        let rest = WatchTestSupport.rest(revision: 7, startedAt: now, targetSeconds: 60)
        let deadline = try #require(rest.timer?.deadline)
        let atDeadline = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(active: active, rest: rest, generatedAt: now),
            context: WatchTestSupport.context(now: deadline, calendar: calendar)
        )
        let afterDeadline = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(active: active, rest: rest, generatedAt: now),
            context: WatchTestSupport.context(now: deadline.addingTimeInterval(5), calendar: calendar)
        )

        #expect(atDeadline.headerText == "Resume · 2 min")
        #expect(afterDeadline.headerText == "Resume · 2 min")
        #expect(atDeadline.detailText == "Set 2 of 3")
        #expect(!atDeadline.headerText.contains("-"))
        #expect(!(atDeadline.detailText ?? "").contains("-"))
        guard case .active(let atDeadlineActive) = atDeadline.state else {
            Issue.record("Rest should return to active at the deadline")
            return
        }
        guard case .active = afterDeadline.state else {
            Issue.record("Expired rest must not remain resting")
            return
        }
        #expect(atDeadlineActive.elapsedMinutes == 2)
        #expect(atDeadlineActive.restDeadline == nil)
        #expect(atDeadlineActive.restRemainingSeconds == nil)
        #expect(atDeadlineActive.restRevision == nil)
    }

    @Test("A12: mismatched, replayed, obsolete, and tombstoned rest never overlays the workout")
    func invalidRestDoesNotOverlay() {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 1, calendar: calendar)
        let active = WatchTestSupport.active(
            startedAt: now.addingTimeInterval(-60),
            verifiedAt: now,
            completedExerciseId: "row",
            completedSetNumber: 1,
            restGeneration: 7
        )
        let context = WatchTestSupport.context(now: now.addingTimeInterval(12), calendar: calendar)

        let wrongWorkout = WatchTestSupport.rest(
            revision: 8,
            workoutId: "workout-old",
            startedAt: now,
            targetSeconds: 60
        )
        let obsoleteRevision = WatchTestSupport.rest(revision: 6, startedAt: now, targetSeconds: 60)
        let mismatchedSet = WatchTestSupport.rest(
            revision: 7,
            startedAt: now,
            targetSeconds: 60,
            exerciseId: "bench",
            setNumber: 2
        )
        let tombstone = WatchRestSnapshot(revision: 9, timer: nil)
        let startedBeforeWorkout = WatchTestSupport.rest(
            revision: 8,
            startedAt: now.addingTimeInterval(-120),
            targetSeconds: 60
        )

        for rest in [wrongWorkout, obsoleteRevision, mismatchedSet, tombstone, startedBeforeWorkout] {
            let presentation = WatchPresentationReadModel.resolve(
                snapshot: WatchTestSupport.snapshot(active: active, rest: rest, generatedAt: now),
                context: context
            )
            guard case .active = presentation.state else {
                Issue.record("Invalid rest should not produce resting state")
                continue
            }
        }

        let newerRest = WatchTestSupport.rest(
            revision: 8,
            startedAt: now,
            targetSeconds: 60,
            exerciseId: "row",
            setNumber: 2
        )
        let newerPresentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(active: active, rest: newerRest, generatedAt: now),
            context: context
        )
        guard case .resting = newerPresentation.state else {
            Issue.record("A newer rest generation should be accepted")
            return
        }
    }

    @Test("Complete workout outranks rest and opens the completion destination")
    func completeWorkoutState() throws {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 18, calendar: calendar)
        let active = WatchTestSupport.active(
            startedAt: now.addingTimeInterval(-18 * 60),
            verifiedAt: now,
            progress: .allSetsFinished,
            exerciseId: nil,
            exerciseName: nil,
            nextSetId: nil,
            nextSetNumber: nil,
            totalSets: nil,
            completedExerciseId: "row",
            completedSetNumber: 3,
            restGeneration: 7
        )
        let rest = WatchTestSupport.rest(revision: 7, startedAt: now, targetSeconds: 60, setNumber: 3)
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(active: active, rest: rest, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        #expect(presentation.headerText == "Resume · 18 min")
        #expect(presentation.titleText == "Complete workout")
        #expect(presentation.detailText == "Upper body")
        guard case .completeWorkout = presentation.state else {
            Issue.record("Expected completion state")
            return
        }
        let route = try #require(presentation.route)
        guard case .completion = WatchPresentationRouteResolver.resolve(route, against: presentation) else {
            Issue.record("Expected completion destination")
            return
        }
    }

    @Test("A14: expired remote active state becomes uncertain without local authority")
    func expiredRemoteActiveIsUncertain() {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 18, calendar: calendar)
        let staleVerify = now.addingTimeInterval(-WatchPresentationPolicy.remoteActiveFreshnessTTL - 1)
        let snapshot = WatchTestSupport.snapshot(
            active: WatchTestSupport.active(
                startedAt: staleVerify.addingTimeInterval(-600),
                verifiedAt: staleVerify
            ),
            generatedAt: now
        )
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: snapshot,
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        #expect(presentation.headerText == "Workout status unknown")
        #expect(presentation.titleText == "Open to verify")
        #expect(presentation.route == .resume(
            workoutID: "workout-1",
            exerciseID: nil,
            setID: nil,
            revision: 100
        ))
        guard case .uncertainActive = presentation.state else {
            Issue.record("Expected uncertain active state")
            return
        }
    }

    @Test("A14: contradictory active evidence is uncertain and never logs stale sets")
    func contradictoryActiveIsUncertain() {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 18, calendar: calendar)
        let active = WatchTestSupport.active(startedAt: now.addingTimeInterval(-600), verifiedAt: now)
        let otherElapsed = WatchElapsedSnapshot(
            workoutId: "workout-2",
            startedAt: now.addingTimeInterval(-300),
            status: .active,
            revision: 200
        )
        let differentID = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(
                active: active,
                elapsed: otherElapsed,
                generatedAt: now
            ),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        guard case .uncertainActive = differentID.state else {
            Issue.record("Expected contradictory workout IDs to be uncertain")
            return
        }

        let conflictingStart = WatchElapsedSnapshot(
            workoutId: "workout-1",
            startedAt: now.addingTimeInterval(-300),
            status: .active,
            revision: 201
        )
        let differentStart = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(
                active: active,
                elapsed: conflictingStart,
                generatedAt: now
            ),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        guard case .uncertainActive = differentStart.state else {
            Issue.record("Expected contradictory start times to be uncertain")
            return
        }
    }

    @Test("A14: matching local authority proves a long workout and supplies local details")
    func localAuthorityExtendsActiveValidity() {
        let now = WatchTestSupport.date("2027-01-11", hour: 11, minute: 0, calendar: calendar)
        let started = now.addingTimeInterval(-60 * 60)
        let expiredRemote = WatchTestSupport.active(
            startedAt: started,
            verifiedAt: now.addingTimeInterval(-3_600),
            exerciseId: "stale",
            exerciseName: "Stale Move",
            nextSetId: "stale-set",
            nextSetNumber: 9,
            totalSets: 9
        )
        let authority = WatchLocalWorkoutAuthority(
            workoutId: "workout-1",
            startedAt: started,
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
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(active: expiredRemote, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar, localAuthority: authority)
        )
        #expect(presentation.headerText == "Resume · 60 min")
        #expect(presentation.titleText == "Cable row")
        #expect(presentation.detailText == "Set 2 of 3")
        #expect(presentation.route == .resume(
            workoutID: "workout-1",
            exerciseID: "row",
            setID: "row-set-2",
            revision: 100
        ))
    }

    @Test("A14: local session without context hides stale remote exercise details")
    func localAuthorityWithoutContextShowsGenericResume() {
        let now = WatchTestSupport.date("2027-01-11", hour: 11, minute: 0, calendar: calendar)
        let started = now.addingTimeInterval(-60 * 60)
        let expiredRemote = WatchTestSupport.active(
            startedAt: started,
            verifiedAt: now.addingTimeInterval(-3_600),
            exerciseId: "stale",
            exerciseName: "Stale Move",
            nextSetId: "stale-set",
            nextSetNumber: 9,
            totalSets: 9
        )
        let authority = WatchLocalWorkoutAuthority(
            workoutId: "workout-1",
            startedAt: started,
            isWorkoutActive: true,
            capturedAt: now,
            exercise: nil
        )
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(active: expiredRemote, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar, localAuthority: authority)
        )
        #expect(presentation.titleText == "Upper body")
        #expect(presentation.detailText == nil)
        #expect(!presentation.accessibilityText.contains("Stale Move"))
        #expect(!presentation.accessibilityText.contains("Set 9"))
        guard case .active(let activePresentation) = presentation.state else {
            Issue.record("Expected generic active state")
            return
        }
        #expect(activePresentation.exerciseName == nil)
        #expect(activePresentation.nextSetId == nil)
    }

    @Test("A14: missing or future elapsed anchors omit the duration")
    func missingAndFutureStartOmitDuration() {
        let now = WatchTestSupport.date("2027-01-11", hour: 11, minute: 0, calendar: calendar)
        let noStart = WatchTestSupport.active(startedAt: nil, verifiedAt: now)
        let missingPresentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(active: noStart, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        #expect(missingPresentation.headerText == "Resume")
        #expect(missingPresentation.titleText == "Cable row")

        let futureStart = WatchTestSupport.active(
            startedAt: now.addingTimeInterval(300),
            verifiedAt: now
        )
        let futurePresentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(active: futureStart, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        #expect(futurePresentation.headerText == "Resume")
        guard case .active(let futureActive) = futurePresentation.state else {
            Issue.record("Expected active state")
            return
        }
        #expect(futureActive.elapsedMinutes == nil)
    }

    @Test("Priority 0: redaction overrides active, rest, and schedule copy")
    func redactionPriority() {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 1, calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift", date: "2027-01-11", title: "Secret plan")]
        )
        let active = WatchTestSupport.active(
            startedAt: now.addingTimeInterval(-60),
            verifiedAt: now,
            exerciseName: "Cable row",
            completedExerciseId: "row",
            completedSetNumber: 1,
            restGeneration: 7
        )
        let rest = WatchTestSupport.rest(revision: 7, startedAt: now, targetSeconds: 60)
        let snapshot = WatchTestSupport.snapshot(
            schedule: schedule,
            active: active,
            rest: rest,
            generatedAt: now
        )
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: snapshot,
            context: WatchTestSupport.context(now: now, calendar: calendar, redacted: true)
        )
        #expect(presentation.isPrivacyRedacted)
        #expect(presentation.headerText == "Brad OS")
        #expect(presentation.titleText == "Open BradOS")
        #expect(presentation.detailText == nil)
        #expect(presentation.route == nil)
        #expect(presentation.timelineDates.isEmpty)
        #expect(!presentation.accessibilityText.contains("Cable"))
        #expect(!presentation.accessibilityText.contains("Secret"))
        guard case .redacted = presentation.state else {
            Issue.record("Expected redacted state")
            return
        }
    }

    @Test("Privacy: persisted snapshot contains no biometric or credential fields")
    func snapshotContainsNoSensitiveFields() throws {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 1, calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift", date: "2027-01-11", title: "Upper body")]
        )
        let snapshot = WatchTestSupport.snapshot(
            schedule: schedule,
            active: WatchTestSupport.active(startedAt: now, verifiedAt: now),
            rest: WatchTestSupport.rest(revision: 1, startedAt: now, targetSeconds: 60),
            generatedAt: now
        )
        let data = try JSONEncoder().encode(snapshot)
        let json = try #require(String(data: data, encoding: .utf8)).lowercased()
        for forbidden in ["heartrate", "calories", "targetweight", "actualweight", "apikey", "accesstoken", "secret"] {
            #expect(!json.contains(forbidden))
        }
    }

    @Test("Timeline precomputes rest end, active expiry, and midnight boundaries")
    func timelineDates() throws {
        let now = WatchTestSupport.date("2027-01-11", hour: 10, minute: 1, calendar: calendar)
        let verifiedAt = now
        let active = WatchTestSupport.active(
            startedAt: now.addingTimeInterval(-60),
            verifiedAt: verifiedAt,
            completedExerciseId: "row",
            completedSetNumber: 1,
            restGeneration: 7
        )
        let rest = WatchTestSupport.rest(revision: 7, startedAt: now, targetSeconds: 60)
        let deadline = try #require(rest.timer?.deadline)
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(active: active, rest: rest, generatedAt: now),
            context: WatchTestSupport.context(now: now.addingTimeInterval(12), calendar: calendar)
        )
        #expect(presentation.timelineDates.contains(deadline))
        #expect(presentation.timelineDates.allSatisfy { $0 > now.addingTimeInterval(12) })

        let activeOnly = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(active: active, generatedAt: now),
            context: WatchTestSupport.context(now: now.addingTimeInterval(12), calendar: calendar)
        )
        let expiry = verifiedAt.addingTimeInterval(WatchPresentationPolicy.remoteActiveFreshnessTTL)
        #expect(activeOnly.timelineDates.contains(expiry))
    }
}
