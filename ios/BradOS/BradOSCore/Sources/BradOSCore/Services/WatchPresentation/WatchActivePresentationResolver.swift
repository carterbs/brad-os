import Foundation

enum WatchActivePresentationResolver {
    static func resolve(
        snapshot: WatchPresentationSnapshot,
        schedule: WatchScheduleSnapshot?,
        context: WatchPresentationReadContext
    ) -> WatchPresentation? {
        let active = snapshot.active?.scopeToken == snapshot.scopeToken ? snapshot.active : nil
        let elapsed = snapshot.elapsed
        let rest = snapshot.rest
        let authority = context.localAuthority
        if let contradiction = activeContradiction(active: active, elapsed: elapsed) {
            return uncertainPresentation(contradiction, schedule: schedule, context: context)
        }
        if let active, active.status == .ended { return nil }
        if let elapsed, elapsed.status == .ended { return nil }
        let candidate = active ?? elapsed.map { derivedActive(elapsed: $0, generatedAt: snapshot.generatedAt) }
        guard let candidate else { return nil }
        let trimmedWorkoutId = candidate.workoutId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedWorkoutId.isEmpty else {
            return uncertainPresentation(
                WatchUncertainActivePresentation(workoutId: nil),
                schedule: schedule,
                context: context
            )
        }
        let localMatches = matchesLocalAuthority(authority, active: candidate)
        let remoteFresh = isRemoteActiveFresh(candidate, now: context.now)
        let confirmed = localMatches || remoteFresh || candidate.isLocallyAuthoritative
        guard confirmed else {
            return uncertainPresentation(
                WatchUncertainActivePresentation(
                    workoutId: candidate.workoutId,
                    workoutName: candidate.displayDayName,
                    activeRevision: candidate.revision,
                    lastVerifiedAt: candidate.verifiedAt,
                    hasLocalAuthority: false
                ),
                schedule: schedule,
                context: context
            )
        }
        return confirmedActivePresentation(
            active: candidate,
            rest: rest,
            localAuthority: localMatches ? authority : nil,
            schedule: schedule,
            context: context
        )
    }

    private static func activeContradiction(
        active: WatchActiveSnapshot?,
        elapsed: WatchElapsedSnapshot?
    ) -> WatchUncertainActivePresentation? {
        guard let active, let elapsed else { return nil }
        if active.workoutId != elapsed.workoutId {
            guard active.status == .active || elapsed.status == .active else { return nil }
            return WatchUncertainActivePresentation(
                workoutId: active.status == .active ? active.workoutId : elapsed.workoutId,
                workoutName: active.displayDayName,
                activeRevision: max(active.revision, elapsed.revision),
                lastVerifiedAt: active.verifiedAt,
                hasLocalAuthority: false
            )
        }
        if active.status == .active, elapsed.status == .active,
           let activeStart = active.startedAt, let elapsedStart = elapsed.startedAt,
           activeStart != elapsedStart {
            return WatchUncertainActivePresentation(
                workoutId: active.workoutId,
                workoutName: active.displayDayName,
                activeRevision: max(active.revision, elapsed.revision),
                lastVerifiedAt: active.verifiedAt,
                hasLocalAuthority: false
            )
        }
        return nil
    }

    private static func derivedActive(
        elapsed: WatchElapsedSnapshot,
        generatedAt: Date
    ) -> WatchActiveSnapshot {
        WatchActiveSnapshot(
            scopeToken: "",
            revision: elapsed.revision,
            workoutId: elapsed.workoutId,
            status: elapsed.status,
            startedAt: elapsed.startedAt,
            verifiedAt: generatedAt,
            isLocallyAuthoritative: false,
            exercise: .unavailable
        )
    }

    private static func matchesLocalAuthority(
        _ authority: WatchLocalWorkoutAuthority?,
        active: WatchActiveSnapshot
    ) -> Bool {
        guard let authority, authority.isWorkoutActive, authority.workoutId == active.workoutId else {
            return false
        }
        if let localStart = authority.startedAt, let activeStart = active.startedAt, localStart != activeStart {
            return false
        }
        return true
    }

    private static func isRemoteActiveFresh(_ active: WatchActiveSnapshot, now: Date) -> Bool {
        guard now >= active.verifiedAt else { return false }
        return now.timeIntervalSince(active.verifiedAt) <= WatchPresentationPolicy.remoteActiveFreshnessTTL
    }

    private static func confirmedActivePresentation(
        active: WatchActiveSnapshot,
        rest: WatchRestSnapshot,
        localAuthority: WatchLocalWorkoutAuthority?,
        schedule: WatchScheduleSnapshot?,
        context: WatchPresentationReadContext
    ) -> WatchPresentation {
        let remoteFresh = isRemoteActiveFresh(active, now: context.now)
        let effectiveStart = localAuthority?.startedAt ?? active.startedAt
        let elapsedMinutes = elapsedMinutes(startedAt: effectiveStart, now: context.now)
        let exercise = effectiveExercise(
            active: active,
            localAuthority: localAuthority,
            remoteFresh: remoteFresh
        )
        let activePresentation = WatchActivePresentation(
            workoutId: active.workoutId,
            workoutName: active.displayDayName,
            exerciseId: exercise.exerciseId,
            exerciseName: exercise.displayExerciseName,
            nextSetId: exercise.nextSetId,
            nextSetNumber: exercise.nextSetNumber,
            totalSets: exercise.totalSets,
            elapsedMinutes: elapsedMinutes,
            startedAt: effectiveStart,
            activeRevision: active.revision,
            verifiedAt: localAuthority?.capturedAt ?? active.verifiedAt,
            isResting: false,
            restDeadline: nil,
            restRemainingSeconds: nil,
            restRevision: nil,
            opensCompletion: exercise.progress == .allSetsFinished,
            isConfirmed: true,
            progress: exercise.progress
        )
        if exercise.progress == .allSetsFinished {
            return completeWorkoutPresentation(
                activePresentation: activePresentation,
                schedule: schedule,
                context: context
            )
        }
        if let currentRest = validRest(
            rest,
            active: active,
            confirmed: true,
            now: context.now
        ), let timer = currentRest.timer {
            return restingPresentation(
                activePresentation: activePresentation,
                timer: timer,
                restRevision: currentRest.revision,
                schedule: schedule,
                context: context
            )
        }
        return activeOnlyPresentation(activePresentation, schedule: schedule, context: context)
    }

    private static func effectiveExercise(
        active: WatchActiveSnapshot,
        localAuthority: WatchLocalWorkoutAuthority?,
        remoteFresh: Bool
    ) -> WatchActiveExerciseSnapshot {
        if let localExercise = localAuthority?.exercise { return localExercise }
        if remoteFresh || active.isLocallyAuthoritative { return active.exercise }
        return .unavailable
    }

    private static func elapsedMinutes(startedAt: Date?, now: Date) -> Int? {
        guard let startedAt, startedAt <= now else { return nil }
        return max(0, Int(now.timeIntervalSince(startedAt) / 60))
    }

    private static func validRest(
        _ rest: WatchRestSnapshot,
        active: WatchActiveSnapshot,
        confirmed: Bool,
        now: Date
    ) -> WatchRestSnapshot? {
        guard confirmed, let timer = rest.timer else { return nil }
        guard timer.workoutId == active.workoutId,
              timer.targetSeconds > 0,
              timer.deadline > timer.startedAt else { return nil }
        if let startedAt = active.startedAt, timer.startedAt < startedAt { return nil }
        if let generation = active.restGeneration {
            if rest.revision < generation { return nil }
            if rest.revision == generation, !matchesCompletedSet(timer, active: active) { return nil }
        } else if !matchesCompletedSet(timer, active: active) {
            return nil
        }
        guard timer.remainingSeconds(at: now) > 0 else { return nil }
        return rest
    }

    private static func matchesCompletedSet(_ timer: WatchRestTimer, active: WatchActiveSnapshot) -> Bool {
        guard let completedExercise = active.completedExerciseId,
              let completedSet = active.completedSetNumber else { return true }
        return timer.exerciseId == completedExercise && timer.setNumber == completedSet
    }

    private static func restingPresentation(
        activePresentation: WatchActivePresentation,
        timer: WatchRestTimer,
        restRevision: UInt64,
        schedule: WatchScheduleSnapshot?,
        context: WatchPresentationReadContext
    ) -> WatchPresentation {
        let remaining = max(0, timer.remainingSeconds(at: context.now))
        let presentation = WatchActivePresentation(
            workoutId: activePresentation.workoutId,
            workoutName: activePresentation.workoutName,
            exerciseId: activePresentation.exerciseId,
            exerciseName: activePresentation.exerciseName,
            nextSetId: activePresentation.nextSetId,
            nextSetNumber: activePresentation.nextSetNumber,
            totalSets: activePresentation.totalSets,
            elapsedMinutes: activePresentation.elapsedMinutes,
            startedAt: activePresentation.startedAt,
            activeRevision: activePresentation.activeRevision,
            verifiedAt: activePresentation.verifiedAt,
            isResting: true,
            restDeadline: timer.deadline,
            restRemainingSeconds: remaining,
            restRevision: restRevision,
            opensCompletion: false,
            isConfirmed: true,
            progress: activePresentation.progress
        )
        let copy = WatchPresentationCopy.resting(presentation, remainingSeconds: remaining)
        return WatchPresentation(
            state: .resting(presentation),
            headerText: copy.header,
            titleText: copy.title,
            detailText: copy.detail,
            accessibilityText: copy.accessibility,
            route: resumeRoute(for: presentation),
            timelineDates: WatchPresentationTimeline.dates(
                now: context.now,
                calendar: context.calendar,
                schedule: schedule,
                activeVerifiedAt: presentation.verifiedAt,
                restDeadline: timer.deadline
            ),
            isPrivacyRedacted: false
        )
    }

    private static func activeOnlyPresentation(
        _ activePresentation: WatchActivePresentation,
        schedule: WatchScheduleSnapshot?,
        context: WatchPresentationReadContext
    ) -> WatchPresentation {
        let copy = WatchPresentationCopy.active(activePresentation)
        return WatchPresentation(
            state: .active(activePresentation),
            headerText: copy.header,
            titleText: copy.title,
            detailText: copy.detail,
            accessibilityText: copy.accessibility,
            route: resumeRoute(for: activePresentation),
            timelineDates: WatchPresentationTimeline.dates(
                now: context.now,
                calendar: context.calendar,
                schedule: schedule,
                activeVerifiedAt: activePresentation.verifiedAt,
                restDeadline: nil
            ),
            isPrivacyRedacted: false
        )
    }

    private static func completeWorkoutPresentation(
        activePresentation: WatchActivePresentation,
        schedule: WatchScheduleSnapshot?,
        context: WatchPresentationReadContext
    ) -> WatchPresentation {
        let copy = WatchPresentationCopy.complete(activePresentation)
        let route = WatchPresentationRoute.resume(
            workoutID: activePresentation.workoutId,
            exerciseID: nil,
            setID: nil,
            revision: activePresentation.activeRevision
        )
        return WatchPresentation(
            state: .completeWorkout(activePresentation),
            headerText: copy.header,
            titleText: copy.title,
            detailText: copy.detail,
            accessibilityText: copy.accessibility,
            route: route,
            timelineDates: WatchPresentationTimeline.dates(
                now: context.now,
                calendar: context.calendar,
                schedule: schedule,
                activeVerifiedAt: activePresentation.verifiedAt,
                restDeadline: nil
            ),
            isPrivacyRedacted: false
        )
    }

    private static func resumeRoute(for presentation: WatchActivePresentation) -> WatchPresentationRoute {
        let hasPendingSet = presentation.progress == .pendingSet
        return WatchPresentationRoute.resume(
            workoutID: presentation.workoutId,
            exerciseID: hasPendingSet ? presentation.exerciseId : nil,
            setID: hasPendingSet ? presentation.nextSetId : nil,
            revision: presentation.activeRevision
        )
    }

    private static func uncertainPresentation(
        _ uncertain: WatchUncertainActivePresentation,
        schedule: WatchScheduleSnapshot?,
        context: WatchPresentationReadContext
    ) -> WatchPresentation {
        let copy = WatchPresentationCopy.uncertain(uncertain)
        let route: WatchPresentationRoute
        if let workoutId = uncertain.workoutId,
           WatchScheduleItemValidator.isValidIdentifier(workoutId) {
            route = .resume(
                workoutID: workoutId,
                exerciseID: nil,
                setID: nil,
                revision: uncertain.activeRevision ?? 0
            )
        } else {
            route = .scheduleStatus(snapshotRevision: schedule?.revision)
        }
        return WatchPresentation(
            state: .uncertainActive(uncertain),
            headerText: copy.header,
            titleText: copy.title,
            detailText: copy.detail,
            accessibilityText: copy.accessibility,
            route: route,
            timelineDates: WatchPresentationTimeline.dates(
                now: context.now,
                calendar: context.calendar,
                schedule: schedule,
                activeVerifiedAt: nil,
                restDeadline: nil
            ),
            isPrivacyRedacted: false
        )
    }
}
