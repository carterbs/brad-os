import Foundation
import BradOSCore

protocol CompletedWorkoutSetCorrectionClient {
    func correctCompletedSet(id: String, actualReps: Int, actualWeight: Double) async throws -> WorkoutSet
}

// MARK: - Workouts, Sets, Exercises, Plans, Mesocycles

extension APIClient: CompletedWorkoutSetCorrectionClient {

    // MARK: - Workouts

    /// Compatibility helper for callers that do not have a captured dashboard date.
    /// Dashboard requests pass their device-local date explicitly.
    func getTodaysWorkout() async throws -> Workout? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar.current
        formatter.timeZone = Calendar.current.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return try await getTodaysWorkout(localDate: formatter.string(from: Date()))
    }

    func getTodaysWorkout(localDate: String) async throws -> Workout? {
        try await getOptional(
            "/workouts/today",
            queryItems: [URLQueryItem(name: "date", value: localDate)],
            cacheTTL: CacheTTL.short
        )
    }

    func getWorkoutSchedule(startDate: String, endDate: String) async throws -> [Workout] {
        try await get(
            "/workouts/schedule",
            queryItems: [
                URLQueryItem(name: "startDate", value: startDate),
                URLQueryItem(name: "endDate", value: endDate),
            ],
            cacheTTL: CacheTTL.short
        )
    }

    func getIntervalsPlannedRides(
        startDate: String,
        endDate: String,
        forceRefresh: Bool
    ) async throws -> IntervalsPlannedRidesResponse {
        let plan: IntervalsPlannedRidesResponse = try await get(
            "/cycling/planned-rides",
            queryItems: [
                URLQueryItem(name: "startDate", value: startDate),
                URLQueryItem(name: "endDate", value: endDate),
                URLQueryItem(name: "refresh", value: forceRefresh ? "true" : "false"),
            ],
            cacheTTL: forceRefresh ? nil : CacheTTL.short
        )
        if forceRefresh {
            invalidateCache(matching: "/cycling/planned-rides")
        }
        return plan
    }

    func confirmIntervalsPlannedRide(
        providerId: String,
        activityId: String,
        startDate: String,
        endDate: String
    ) async throws -> IntervalsPlannedRide {
        struct ConfirmBody: Encodable { let activityId: String }
        return try await post(
            "/cycling/planned-rides/\(providerId)/confirm",
            body: ConfirmBody(activityId: activityId),
            queryItems: [
                URLQueryItem(name: "startDate", value: startDate),
                URLQueryItem(name: "endDate", value: endDate),
            ]
        )
    }

    func getWorkout(id: String) async throws -> Workout {
        try await get("/workouts/\(id)")
    }

    func startWorkout(id: String) async throws -> Workout {
        let result: Workout = try await put("/workouts/\(id)/start")
        invalidateCache(matching: "/workouts")
        return result
    }

    func completeWorkout(id: String) async throws -> Workout {
        let result: Workout = try await put("/workouts/\(id)/complete")
        invalidateCache(matching: "/workouts")
        return result
    }

    func skipWorkout(id: String) async throws -> Workout {
        let result: Workout = try await put("/workouts/\(id)/skip")
        invalidateCache(matching: "/workouts")
        return result
    }

    // MARK: - Workout Sets

    func logSet(id: String, actualReps: Int, actualWeight: Double) async throws -> WorkoutSet {
        struct LogSetBody: Encodable {
            let actualReps: Int
            let actualWeight: Double
        }
        let result: WorkoutSet = try await put(
            "/workout-sets/\(id)/log",
            body: LogSetBody(actualReps: actualReps, actualWeight: actualWeight),
            encoder: snakeCaseEncoder
        )
        invalidateCache(matching: "/workouts")
        return result
    }

    func correctCompletedSet(id: String, actualReps: Int, actualWeight: Double) async throws -> WorkoutSet {
        struct CorrectionBody: Encodable {
            let actualReps: Int
            let actualWeight: Double
        }
        let result: WorkoutSet = try await put(
            "/workout-sets/\(id)/correction",
            body: CorrectionBody(actualReps: actualReps, actualWeight: actualWeight),
            encoder: snakeCaseEncoder
        )
        invalidateCache(matching: "/workouts")
        invalidateCache(matching: "/calendar")
        invalidateCache(matching: "/exercises")
        return result
    }

    func skipSet(id: String) async throws -> WorkoutSet {
        let result: WorkoutSet = try await put("/workout-sets/\(id)/skip")
        invalidateCache(matching: "/workouts")
        return result
    }

    func unlogSet(id: String) async throws -> WorkoutSet {
        let result: WorkoutSet = try await put("/workout-sets/\(id)/unlog")
        invalidateCache(matching: "/workouts")
        return result
    }

    func addSet(workoutId: String, exerciseId: String) async throws -> ModifySetCountResult {
        let result: ModifySetCountResult = try await post(
            "/workouts/\(workoutId)/exercises/\(exerciseId)/sets/add",
            body: EmptyBody()
        )
        invalidateCache(matching: "/workouts")
        return result
    }

    func removeSet(workoutId: String, exerciseId: String) async throws -> ModifySetCountResult {
        let result: ModifySetCountResult = try await deleteRequest(
            "/workouts/\(workoutId)/exercises/\(exerciseId)/sets/remove"
        )
        invalidateCache(matching: "/workouts")
        return result
    }

    // MARK: - Exercises

    func getExercises() async throws -> [Exercise] {
        try await get("/exercises")
    }

    func getExercise(id: String) async throws -> Exercise {
        try await get("/exercises/\(id)")
    }

    func createExercise(name: String, weightIncrement: Double = 5.0) async throws -> Exercise {
        struct CreateExerciseBody: Encodable {
            let name: String
            let weightIncrement: Double
        }
        return try await post(
            "/exercises",
            body: CreateExerciseBody(name: name, weightIncrement: weightIncrement),
            encoder: snakeCaseEncoder
        )
    }

    func updateExercise(id: String, name: String? = nil, weightIncrement: Double? = nil) async throws -> Exercise {
        struct UpdateExerciseBody: Encodable {
            let name: String?
            let weightIncrement: Double?
        }
        return try await put(
            "/exercises/\(id)",
            body: UpdateExerciseBody(name: name, weightIncrement: weightIncrement),
            encoder: snakeCaseEncoder
        )
    }

    func deleteExercise(id: String) async throws {
        try await deleteRequest("/exercises/\(id)")
    }

    func getExerciseHistory(id: String) async throws -> ExerciseHistory {
        try await get("/exercises/\(id)/history")
    }

    func getPreviousExerciseSession(
        id: String,
        excludingWorkoutId: String
    ) async throws -> PreviousExerciseSession? {
        try await getOptional(
            "/exercises/\(id)/previous-session",
            queryItems: [URLQueryItem(name: "exclude_workout_id", value: excludingWorkoutId)]
        )
    }

    func getPreviousExerciseSessions(
        ids: [String],
        excludingWorkoutId: String
    ) async throws -> [PreviousExerciseSessionResult] {
        struct RequestBody: Encodable {
            let exerciseIds: [String]
            let excludeWorkoutId: String
        }
        var seen = Set<String>()
        let distinctIds = ids.filter { seen.insert($0).inserted }
        var results: [PreviousExerciseSessionResult] = []
        let batchSize = 100
        for start in stride(from: 0, to: distinctIds.count, by: batchSize) {
            try Task.checkCancellation()
            let remaining = distinctIds[start...]
            let batch = Array(remaining.prefix(batchSize))
            do {
                let rows: [PreviousExerciseSessionResult] = try await post(
                    "/exercises/previous-sessions",
                    body: RequestBody(exerciseIds: batch, excludeWorkoutId: excludingWorkoutId),
                    encoder: snakeCaseEncoder
                )
                results.append(contentsOf: rows)
            } catch let error as APIError where error.statusCode == 404 {
                // Older deployments only expose the single-exercise route. A server
                // error or transport failure must never multiply into many requests.
                results += try await legacyPreviousSessions(ids: Array(remaining), excludingWorkoutId: excludingWorkoutId)
                break
            }
        }
        return results
    }

    private func legacyPreviousSessions(
        ids: [String],
        excludingWorkoutId: String
    ) async throws -> [PreviousExerciseSessionResult] {
        let limit = 4
        var results: [String: PreviousExerciseSessionResult] = [:]
        for start in stride(from: 0, to: ids.count, by: limit) {
            try Task.checkCancellation()
            await withTaskGroup(of: PreviousExerciseSessionResult?.self) { group in
                for id in ids[start...].prefix(limit) {
                    group.addTask {
                        do {
                            let session = try await self.getPreviousExerciseSession(id: id, excludingWorkoutId: excludingWorkoutId)
                            return PreviousExerciseSessionResult(exerciseId: id, session: session)
                        } catch {
                            // Only a successful null response means there is no history.
                            return nil
                        }
                    }
                }
                for await row in group {
                    if let row { results[row.exerciseId] = row }
                }
            }
        }
        try Task.checkCancellation()
        return ids.compactMap { results[$0] }
    }

    // MARK: - Plans

    func getPlans() async throws -> [Plan] {
        try await get("/plans")
    }

    func getPlan(id: String) async throws -> Plan {
        try await get("/plans/\(id)")
    }

    func createPlan(name: String, durationWeeks: Int = 6) async throws -> Plan {
        struct CreatePlanBody: Encodable {
            let name: String
            let durationWeeks: Int
        }
        return try await post(
            "/plans",
            body: CreatePlanBody(name: name, durationWeeks: durationWeeks),
            encoder: snakeCaseEncoder
        )
    }

    func updatePlan(id: String, name: String? = nil, durationWeeks: Int? = nil) async throws -> Plan {
        struct UpdatePlanBody: Encodable {
            let name: String?
            let durationWeeks: Int?
        }
        return try await put(
            "/plans/\(id)",
            body: UpdatePlanBody(name: name, durationWeeks: durationWeeks),
            encoder: snakeCaseEncoder
        )
    }

    func deletePlan(id: String) async throws {
        try await deleteRequest("/plans/\(id)")
    }

    func getPlanDays(planId: String) async throws -> [PlanDay] {
        DebugLogger.info("getPlanDays: fetching days for plan \(planId)", attributes: ["source": "APIClient"])
        let days: [PlanDay] = try await get("/plans/\(planId)/days")
        DebugLogger.info("getPlanDays: got \(days.count) days for plan \(planId)", attributes: ["source": "APIClient"])
        var exerciseNamesById: [String: String] = [:]
        do {
            let exercises = try await getExercises()
            exerciseNamesById = Dictionary(uniqueKeysWithValues: exercises.map { ($0.id, $0.name) })
        } catch {
            DebugLogger.error(
                "getPlanDays: failed to load exercise names: \(error)",
                attributes: ["source": "APIClient"]
            )
        }
        var enrichedDays: [PlanDay] = []
        for var day in days {
            do {
                let dayExercises: [PlanDayExercise] = try await get("/plans/\(planId)/days/\(day.id)/exercises")
                day.exercises = dayExercises.map { dayExercise in
                    var enrichedExercise = dayExercise
                    enrichedExercise.exerciseName = exerciseNamesById[dayExercise.exerciseId]
                        ?? dayExercise.exerciseName
                    return enrichedExercise
                }
                DebugLogger.info("getPlanDays: day \(day.id) has \(dayExercises.count) exercises", attributes: ["source": "APIClient"])
            } catch {
                DebugLogger.error("getPlanDays: FAILED to decode exercises for day \(day.id): \(error)", attributes: ["source": "APIClient"])
                // Continue with empty exercises rather than failing the entire plan
                day.exercises = []
            }
            enrichedDays.append(day)
        }
        return enrichedDays
    }

    func updatePlanDayExerciseOrder(
        planId: String,
        dayId: String,
        exerciseIds: [String]
    ) async throws -> PlanDayExerciseOrderResult {
        struct ExerciseOrderBody: Encodable {
            let exerciseIds: [String]
        }

        let result: PlanDayExerciseOrderResult = try await put(
            "/plans/\(planId)/days/\(dayId)/exercise-order",
            body: ExerciseOrderBody(exerciseIds: exerciseIds),
            encoder: snakeCaseEncoder
        )
        invalidateCache(matching: "/plans")
        invalidateCache(matching: "/workouts")
        return result
    }

    // MARK: - Mesocycles

    func getMesocycles() async throws -> [Mesocycle] {
        try await get("/mesocycles")
    }

    func getActiveMesocycle() async throws -> Mesocycle? {
        try await getOptional("/mesocycles/active")
    }

    func getMesocycle(id: String) async throws -> Mesocycle {
        try await get("/mesocycles/\(id)")
    }

    func createMesocycle(planId: String, startDate: Date) async throws -> Mesocycle {
        struct CreateMesocycleBody: Encodable {
            let planId: String
            let startDate: String
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone.current
        let dateString = formatter.string(from: startDate)
        return try await post(
            "/mesocycles",
            body: CreateMesocycleBody(planId: planId, startDate: dateString),
            encoder: snakeCaseEncoder
        )
    }

    func startMesocycle(id: String) async throws -> Mesocycle {
        try await put("/mesocycles/\(id)/start")
    }

    func completeMesocycle(id: String) async throws -> Mesocycle {
        try await put("/mesocycles/\(id)/complete")
    }

    func cancelMesocycle(id: String) async throws -> Mesocycle {
        try await put("/mesocycles/\(id)/cancel")
    }
}
