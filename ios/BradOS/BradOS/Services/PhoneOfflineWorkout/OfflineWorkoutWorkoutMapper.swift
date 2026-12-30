import Foundation
import BradOSCore

/// Converts immutable package data and the shared local projection into the phone UI model.
enum OfflineWorkoutWorkoutMapper {
    static func pendingWorkout(
        from package: OfflineWorkoutPackage,
        planDayName: String? = nil,
        durationWeeks: Int? = nil
    ) -> Workout {
        let exercises = package.exercises
            .sorted { lhs, rhs in
                lhs.order == rhs.order ? lhs.exerciseId < rhs.exerciseId : lhs.order < rhs.order
            }
            .map { exercise in
                let sets = exercise.sets
                    .sorted { $0.setNumber < $1.setNumber }
                    .map { set in
                        WorkoutSet(
                            id: set.id,
                            workoutId: package.workoutId,
                            exerciseId: exercise.exerciseId,
                            setNumber: set.setNumber,
                            targetReps: set.targetReps,
                            targetWeight: set.targetWeight,
                            status: .pending
                        )
                    }
                return WorkoutExercise(
                    exerciseId: exercise.exerciseId,
                    exerciseName: exercise.name,
                    sets: sets,
                    totalSets: sets.count,
                    completedSets: 0,
                    restSeconds: exercise.restSeconds,
                    warmupSets: mapWarmups(exercise.warmupSets)
                )
            }
        var workout = Workout(
            id: package.workoutId,
            mesocycleId: package.mesocycleId,
            planDayId: package.planDayId,
            weekNumber: package.weekNumber,
            scheduledDate: scheduledDate(from: package),
            status: .pending,
            exercises: exercises,
            planDayName: planDayName ?? "Workout"
        )
        workout.durationWeeks = durationWeeks
        return workout
    }

    static func workout(
        from snapshot: OfflineWorkoutAttemptSnapshot,
        package: OfflineWorkoutPackage,
        planDayName: String? = nil,
        durationWeeks: Int? = nil
    ) -> Workout {
        let projection = snapshot.projection
        let exercises = projection.exercises.map { exercise in
            let sets = exercise.activeSets
                .sorted { $0.setNumber < $1.setNumber }
                .map { set in
                    WorkoutSet(
                        id: set.id,
                        workoutId: package.workoutId,
                        exerciseId: exercise.exerciseId,
                        setNumber: set.setNumber,
                        targetReps: set.targetReps,
                        targetWeight: set.targetWeight,
                        actualReps: set.actualReps,
                        actualWeight: set.actualWeight,
                        status: mapSetStatus(set.status)
                    )
                }
            return WorkoutExercise(
                exerciseId: exercise.exerciseId,
                exerciseName: exercise.name,
                sets: sets,
                totalSets: sets.count,
                completedSets: sets.filter { $0.status == .completed }.count,
                restSeconds: exercise.restSeconds,
                warmupSets: mapWarmups(exercise.warmupSets)
            )
        }
        var workout = Workout(
            id: package.workoutId,
            mesocycleId: package.mesocycleId,
            planDayId: package.planDayId,
            weekNumber: package.weekNumber,
            scheduledDate: scheduledDate(from: package),
            status: mapWorkoutStatus(projection.status, endedAt: projection.endedAt),
            startedAt: projection.startedAt,
            completedAt: projection.endedAt,
            exercises: exercises,
            planDayName: planDayName ?? "Workout"
        )
        workout.durationWeeks = durationWeeks
        return workout
    }

    private static func mapWarmups(_ warmups: [OfflineWorkoutWarmupSet]) -> [WarmupSet] {
        warmups
            .sorted { $0.warmupNumber < $1.warmupNumber }
            .map { warmup in
                WarmupSet(
                    warmupNumber: warmup.warmupNumber,
                    targetReps: warmup.targetReps,
                    targetWeight: warmup.targetWeight
                )
            }
    }

    private static func mapSetStatus(_ status: OfflineWorkoutSetStatus) -> SetStatus {
        switch status {
        case .pending: return .pending
        case .completed: return .completed
        case .skipped: return .skipped
        }
    }

    private static func mapWorkoutStatus(
        _ status: OfflineWorkoutAttemptStatus,
        endedAt: Date?
    ) -> WorkoutStatus {
        switch status {
        case .active:
            return .inProgress
        case .completedLocally, .completedSynced, .superseded:
            return .completed
        case .needsReview:
            return endedAt == nil ? .inProgress : .completed
        }
    }

    private static func scheduledDate(from package: OfflineWorkoutPackage) -> Date {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: package.scheduledLocalDate) ?? package.generatedAt
    }
}
