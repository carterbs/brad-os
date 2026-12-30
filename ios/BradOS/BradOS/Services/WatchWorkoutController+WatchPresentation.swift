import Foundation
import BradOSCore

/// Translates phone-side workout and schedule state into the shared Watch presentation envelope.
@MainActor
final class WatchWorkoutPresentationBridge {
    private let scopeTokenProvider: () -> String?
    private let clock: () -> Date
    private let calendar: Calendar

    init(
        scopeTokenProvider: @escaping () -> String? = { MealPlanCacheService.shared.currentScopeToken() },
        clock: @escaping () -> Date = Date.init,
        calendar: Calendar = .current
    ) {
        self.scopeTokenProvider = scopeTokenProvider
        self.clock = clock
        self.calendar = calendar
    }

    func syncScope(on context: WorkoutApplicationContext) -> WorkoutApplicationContext {
        guard let scope = currentScopeToken() else {
            if context.watchScheduleSnapshot == nil
                && context.watchActiveSnapshot == nil
                && context.watchDailyGlanceSnapshot == nil {
                return context
            }
            return context
                .applying(watchPresentationScopeToken: nil)
                .applyingWatchPresentationCleared(true)
        }
        guard context.watchPresentationScopeToken != scope else { return context }
        return context.applying(watchPresentationScopeToken: scope)
    }

    func applyingDailyGlance(
        _ glance: WatchDailyGlanceSnapshot?,
        to context: WorkoutApplicationContext
    ) -> WorkoutApplicationContext {
        guard currentScopeToken() != nil else {
            return context.applying(watchDailyGlanceSnapshot: nil)
        }
        return syncScope(on: context).applying(watchDailyGlanceSnapshot: glance)
    }

    func applyingScheduleEvent(
        _ event: WatchSchedulePublicationEvent,
        to context: WorkoutApplicationContext
    ) -> WorkoutApplicationContext {
        switch event {
        case .clear:
            return context.applyingWatchPresentationCleared(true)
        case .snapshot(let snapshot):
            guard let scope = currentScopeToken(), snapshot.scopeToken == scope else { return context }
            var updated = syncScope(on: context)
            var incoming = snapshot
            if let active = updated.watchActiveSnapshot, active.status == .ended {
                incoming = prune(incoming, terminalWorkoutId: active.workoutId)
            }
            updated = updated.applying(watchScheduleSnapshot: incoming)
            return updated
        }
    }

    func recordingActiveWorkout(
        _ workout: Workout,
        watchContext: WatchWorkoutContext?,
        elapsed: WorkoutElapsedState,
        rest: RestTimerSnapshot,
        in context: WorkoutApplicationContext
    ) -> WorkoutApplicationContext {
        guard let scope = currentScopeToken(),
              elapsed.isActive,
              elapsed.workoutId == workout.id else { return context }
        let date = clock()
        let previousRevision = context.watchActiveSnapshot?.revision ?? 0
        let revision = WatchPresentationRevision.next(at: date, after: previousRevision)
        let restTimer = validRestTimer(from: rest, workoutId: workout.id)
        let active = WatchActiveSnapshot(
            scopeToken: scope,
            revision: revision,
            workoutId: workout.id,
            status: .active,
            startedAt: elapsed.startedAt,
            verifiedAt: date,
            isLocallyAuthoritative: false,
            dayName: watchContext?.dayName ?? workout.planDayName,
            exercise: activeExercise(for: workout),
            completedExerciseId: restTimer?.exerciseId,
            completedSetNumber: restTimer?.setNumber,
            restGeneration: restTimer == nil ? nil : rest.revision
        )
        let updated = syncScope(on: context)
        return updated.applying(watchActiveSnapshot: active)
    }

    func recordingTerminalWorkout(
        _ workout: Workout,
        in context: WorkoutApplicationContext
    ) -> WorkoutApplicationContext {
        guard let scope = currentScopeToken(),
              let elapsed = context.workoutElapsedState,
              elapsed.workoutId == workout.id,
              elapsed.status == .ended else { return context }
        let date = clock()
        let previousRevision = max(
            context.watchActiveSnapshot?.revision ?? 0,
            elapsed.revision
        )
        let active = WatchActiveSnapshot(
            scopeToken: scope,
            revision: WatchPresentationRevision.next(at: date, after: previousRevision),
            workoutId: workout.id,
            status: .ended,
            startedAt: context.watchActiveSnapshot?.startedAt ?? workout.startedAt ?? elapsed.startedAt,
            verifiedAt: date,
            endedAt: date,
            terminalOutcome: terminalOutcome(for: workout.status),
            isLocallyAuthoritative: false,
            dayName: context.watchActiveSnapshot?.dayName ?? workout.planDayName,
            exercise: .unavailable
        )
        var updated = syncScope(on: context)
        updated = updated.applying(watchActiveSnapshot: active)
        if let schedule = updated.watchScheduleSnapshot {
            let pruned = prune(schedule, terminalWorkoutId: workout.id)
            if pruned != schedule {
                updated = updated.applying(watchScheduleSnapshot: pruned)
            }
        }
        if workout.status == .completed {
            updated = recordingLiftCompletion(workout, in: updated)
        }
        return updated
    }

    private func recordingLiftCompletion(
        _ workout: Workout,
        in context: WorkoutApplicationContext
    ) -> WorkoutApplicationContext {
        let now = clock()
        let completedAt = workout.completedAt ?? now
        guard calendar.isDate(completedAt, inSameDayAs: now),
              let localDate = WatchLocalDate.string(from: completedAt, calendar: calendar) else {
            return context
        }
        let existing = context.watchDailyGlanceSnapshot
        let sameDay = existing?.matches(localDate: localDate) == true
        let glance = WatchDailyGlanceSnapshot(
            localDate: localDate,
            recoveryPercent: sameDay ? existing?.recoveryPercent : nil,
            sleepMinutes: sameDay ? existing?.sleepMinutes : nil,
            liftCompletion: .completed,
            stretchCompletion: sameDay ? existing?.stretchCompletion ?? .unavailable : .unavailable
        )
        return context.applying(watchDailyGlanceSnapshot: glance)
    }

    private func currentScopeToken() -> String? {
        let trimmed = scopeTokenProvider()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private func activeExercise(for workout: Workout) -> WatchActiveExerciseSnapshot {
        let exercises = workout.exercises ?? []
        for exercise in exercises {
            guard let set = exercise.sets.first(where: { $0.status == .pending }) else { continue }
            return WatchActiveExerciseSnapshot(
                progress: .pendingSet,
                exerciseId: exercise.exerciseId,
                exerciseName: exercise.exerciseName,
                nextSetId: set.id,
                nextSetNumber: set.setNumber,
                totalSets: max(exercise.totalSets, exercise.sets.count)
            )
        }
        let hasSets = exercises.contains { !$0.sets.isEmpty }
        return hasSets
            ? WatchActiveExerciseSnapshot(progress: .allSetsFinished)
            : .unavailable
    }

    private func validRestTimer(from snapshot: RestTimerSnapshot, workoutId: String) -> RestTimerState? {
        guard let timer = snapshot.timer, timer.workoutId == workoutId else { return nil }
        return timer
    }

    private func terminalOutcome(for status: WorkoutStatus) -> WatchTerminalOutcome {
        switch status {
        case .completed: return .completed
        case .skipped: return .skipped
        case .pending, .inProgress: return .unknown
        }
    }

    private func prune(
        _ snapshot: WatchScheduleSnapshot,
        terminalWorkoutId: String
    ) -> WatchScheduleSnapshot {
        let date = clock()
        let revision = WatchPresentationRevision.next(
            at: date,
            after: snapshot.revision
        )
        return snapshot.removingLiftActivity(
            id: terminalWorkoutId,
            revision: revision,
            generatedAt: date
        )
    }
}

extension WatchWorkoutController: WatchSchedulePublicationReceiving {
    func receiveWatchSchedulePublication(_ event: WatchSchedulePublicationEvent) {
        let updated = watchPresentation.applyingScheduleEvent(event, to: applicationContextState)
        guard updated != applicationContextState else { return }
        applicationContextState = updated
        publishApplicationContext()
    }
}

extension WatchWorkoutController: WatchDailyGlancePublicationReceiving {
    func receiveWatchDailyGlancePublication(_ glance: WatchDailyGlanceSnapshot?) {
        let updated = watchPresentation.applyingDailyGlance(glance, to: applicationContextState)
        guard updated != applicationContextState else { return }
        applicationContextState = updated
        publishApplicationContext()
    }
}
