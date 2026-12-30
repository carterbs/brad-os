import Foundation

/// Protocol for API client operations
/// Enables dependency injection for testing and previews
public protocol APIClientProtocol: ExerciseEquipmentSetupAPI, Sendable {
    // MARK: - Workouts

    /// Get today's scheduled workout (nil if none scheduled)
    func getTodaysWorkout(localDate: String) async throws -> Workout?

    /// Get exact pending and in-progress workout identities for local date bounds.
    func getWorkoutSchedule(startDate: String, endDate: String) async throws -> [Workout]

    /// Get a specific workout by ID
    func getWorkout(id: String) async throws -> Workout

    /// Start a workout (sets status to in_progress)
    func startWorkout(id: String) async throws -> Workout

    /// Start a specific workout, optionally confirming a paused vacation plan.
    func startWorkout(
        id: String,
        allowPaused: Bool,
        expectedVacationRevision: Int?
    ) async throws -> Workout

    /// Complete a workout
    func completeWorkout(id: String) async throws -> Workout

    /// Skip a workout
    func skipWorkout(id: String) async throws -> Workout

    // MARK: - Workout Sets

    /// Log a completed set with actual reps and weight
    func logSet(id: String, actualReps: Int, actualWeight: Double) async throws -> WorkoutSet

    /// Skip a set
    func skipSet(id: String) async throws -> WorkoutSet

    /// Unlog a previously logged set (reset to pending)
    func unlogSet(id: String) async throws -> WorkoutSet

    /// Add a set to an exercise in a workout (also adds to future workouts)
    func addSet(workoutId: String, exerciseId: String) async throws -> ModifySetCountResult

    /// Remove the last pending set from an exercise (also removes from future workouts)
    func removeSet(workoutId: String, exerciseId: String) async throws -> ModifySetCountResult

    // MARK: - Exercises

    /// Get all exercises
    func getExercises() async throws -> [Exercise]

    /// Get a specific exercise by ID
    func getExercise(id: String) async throws -> Exercise

    /// Create a new exercise
    func createExercise(name: String, weightIncrement: Double) async throws -> Exercise

    /// Update an existing exercise
    func updateExercise(id: String, name: String?, weightIncrement: Double?) async throws -> Exercise

    /// Delete an exercise
    func deleteExercise(id: String) async throws

    /// Get exercise history
    func getExerciseHistory(id: String) async throws -> ExerciseHistory

    /// Fetch the last logged session for each exercise together, excluding the current workout.
    func getPreviousExerciseSessions(
        ids: [String],
        excludingWorkoutId: String
    ) async throws -> [PreviousExerciseSessionResult]

    /// Get the most recent logged exercise session, excluding the current workout.
    func getPreviousExerciseSession(
        id: String,
        excludingWorkoutId: String
    ) async throws -> PreviousExerciseSession?

    // MARK: - Plans

    /// Get all plans
    func getPlans() async throws -> [Plan]

    /// Get a specific plan by ID
    func getPlan(id: String) async throws -> Plan

    /// Create a new plan
    func createPlan(name: String, durationWeeks: Int) async throws -> Plan

    /// Update an existing plan
    func updatePlan(id: String, name: String?, durationWeeks: Int?) async throws -> Plan

    /// Delete a plan
    func deletePlan(id: String) async throws

    /// Get days for a plan (with exercises populated)
    func getPlanDays(planId: String) async throws -> [PlanDay]

    /// Save an order-only update for the exercises in one plan day.
    func updatePlanDayExerciseOrder(
        planId: String,
        dayId: String,
        exerciseIds: [String]
    ) async throws -> PlanDayExerciseOrderResult

    // MARK: - Mesocycles

    /// Get all mesocycles
    func getMesocycles() async throws -> [Mesocycle]

    /// Get the currently active mesocycle (nil if none)
    func getActiveMesocycle() async throws -> Mesocycle?

    /// Get a specific mesocycle by ID
    func getMesocycle(id: String) async throws -> Mesocycle

    /// Create a new mesocycle from a plan
    func createMesocycle(planId: String, startDate: Date) async throws -> Mesocycle

    /// Start a pending mesocycle
    func startMesocycle(id: String) async throws -> Mesocycle

    /// Complete an active mesocycle
    func completeMesocycle(id: String) async throws -> Mesocycle

    /// Cancel a mesocycle
    func cancelMesocycle(id: String) async throws -> Mesocycle

    // MARK: - Stretch Sessions

    /// Get all stretch sessions
    func getStretchSessions() async throws -> [StretchSession]

    /// Get a specific stretch session by ID
    func getStretchSession(id: String) async throws -> StretchSession

    /// Get the most recent stretch session (nil if none)
    func getLatestStretchSession() async throws -> StretchSession?

    /// Create a new stretch session
    func createStretchSession(_ session: StretchSession) async throws -> StretchSession

    // MARK: - Meditation Sessions

    /// Get all meditation sessions
    func getMeditationSessions() async throws -> [MeditationSession]

    /// Get the most recent meditation session (nil if none)
    func getLatestMeditationSession() async throws -> MeditationSession?

    /// Create a new meditation session
    func createMeditationSession(_ session: MeditationSession) async throws -> MeditationSession

    /// Get meditation statistics
    func getMeditationStats() async throws -> MeditationStats

    // MARK: - Calendar

    /// Get calendar data for a specific month
    func getCalendarData(year: Int, month: Int, timezoneOffset: Int?) async throws -> CalendarData

    /// Read a bounded Intervals.icu planned cycling snapshot.
    func getIntervalsPlannedRides(startDate: String, endDate: String, forceRefresh: Bool) async throws -> IntervalsPlannedRidesResponse

    /// Explicitly link a planned event to an existing canonical BradOS ride.
    func confirmIntervalsPlannedRide(providerId: String, activityId: String, startDate: String, endDate: String) async throws -> IntervalsPlannedRide

    // MARK: - Barcodes

    /// Get all barcodes ordered by sort_order
    func getBarcodes() async throws -> [Barcode]

    /// Get a specific barcode by ID
    func getBarcode(id: String) async throws -> Barcode

    /// Create a new barcode
    func createBarcode(_ dto: CreateBarcodeDTO) async throws -> Barcode

    /// Update an existing barcode
    func updateBarcode(id: String, dto: UpdateBarcodeDTO) async throws -> Barcode

    /// Delete a barcode
    func deleteBarcode(id: String) async throws

    // MARK: - Ingredients

    /// Get all ingredients
    func getIngredients() async throws -> [Ingredient]

    // MARK: - Recipes

    /// Get all recipes
    func getRecipes() async throws -> [Recipe]

    // MARK: - Meal Plans

    /// Generate a new meal plan
    func generateMealPlan() async throws -> GenerateMealPlanResponse

    /// Generate a meal plan for an authoritative Monday week and optional policy revision.
    func generateMealPlan(weekStart: String?, policyRevision: Int?) async throws -> GenerateMealPlanResponse

    /// Get a meal plan session by ID
    func getMealPlanSession(id: String) async throws -> MealPlanSession

    /// Submit a critique to modify the meal plan
    func critiqueMealPlan(sessionId: String, critique: String) async throws -> CritiqueMealPlanResponse

    /// Submit a critique with optional policy revision protection.
    func critiqueMealPlan(
        sessionId: String,
        critique: String,
        policyRevision: Int?
    ) async throws -> CritiqueMealPlanResponse

    /// Finalize a meal plan session
    func finalizeMealPlan(sessionId: String) async throws

    /// Finalize a meal plan session with optional policy revision protection.
    func finalizeMealPlan(sessionId: String, policyRevision: Int?) async throws -> FinalizeMealPlanResponse

    /// Get the most recent meal plan session
    func getLatestMealPlanSession() async throws -> MealPlanSession?

    /// Get the meal plan session authored for an authoritative Monday week.
    func getLatestMealPlanSession(weekStart: String?) async throws -> MealPlanSession?

    // MARK: - Vacations

    /// Read the verified vacation policy snapshot.
    func getVacationSnapshot() async throws -> VacationSnapshot

    /// Preview a vacation change without mutating policy.
    func previewVacation(_ change: VacationChangeRequest) async throws -> VacationPreview

    /// Persist an idempotent vacation mutation and return the canonical snapshot.
    func mutateVacation(_ request: VacationMutationRequest) async throws -> VacationSnapshot

    // MARK: - Guided Meditations

    /// Get all guided meditation categories
    func getGuidedMeditationCategories() async throws -> [GuidedMeditationCategoryResponse]

    /// Get scripts for a specific category
    func getGuidedMeditationScripts(category: String) async throws -> [GuidedMeditationScript]

    /// Get a full guided meditation script with segments and interjections
    func getGuidedMeditationScript(id: String) async throws -> GuidedMeditationScript

    // MARK: - Stretches

    /// Get all stretch regions with embedded stretch definitions
    func getStretches() async throws -> [StretchRegionData]

    // MARK: - Health Sync

    /// Get HRV history entries
    func getHRVHistory(days: Int) async throws -> [HRVHistoryEntry]

    /// Get RHR history entries
    func getRHRHistory(days: Int) async throws -> [RHRHistoryEntry]

    /// Get sleep history entries
    func getSleepHistory(days: Int) async throws -> [SleepHistoryEntry]
}

public extension APIClientProtocol {
    func startWorkout(
        id: String,
        allowPaused _: Bool,
        expectedVacationRevision _: Int?
    ) async throws -> Workout {
        try await startWorkout(id: id)
    }

    func generateMealPlan(weekStart _: String?, policyRevision _: Int?) async throws -> GenerateMealPlanResponse {
        try await generateMealPlan()
    }

    func critiqueMealPlan(
        sessionId: String,
        critique: String,
        policyRevision _: Int?
    ) async throws -> CritiqueMealPlanResponse {
        try await critiqueMealPlan(sessionId: sessionId, critique: critique)
    }

    func finalizeMealPlan(sessionId: String, policyRevision _: Int?) async throws -> FinalizeMealPlanResponse {
        try await finalizeMealPlan(sessionId: sessionId)
        return FinalizeMealPlanResponse(finalized: true)
    }

    func getLatestMealPlanSession(weekStart _: String?) async throws -> MealPlanSession? {
        try await getLatestMealPlanSession()
    }

    func getVacationSnapshot() async throws -> VacationSnapshot {
        throw APIError(code: .vacationUnavailable, message: "Verified vacation policy is unavailable.", statusCode: nil)
    }

    func previewVacation(_: VacationChangeRequest) async throws -> VacationPreview {
        throw APIError(code: .vacationUnavailable, message: "Vacation preview is unavailable.", statusCode: nil)
    }

    func mutateVacation(_: VacationMutationRequest) async throws -> VacationSnapshot {
        throw APIError(code: .vacationUnavailable, message: "Vacation changes are unavailable.", statusCode: nil)
    }
}

/// In-memory workout behavior for previews and tests.
public extension MockAPIClient {
    // MARK: - Exercise comparisons

    func getPreviousExerciseSessions(
        ids: [String],
        excludingWorkoutId: String
    ) async throws -> [PreviousExerciseSessionResult] {
        capturedPreviousExerciseSessionRequests.append((ids, excludingWorkoutId))
        await simulateDelay()
        try checkForError()
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }.map { id in
            let previous = mockPreviousExerciseSessions[id]
            return PreviousExerciseSessionResult(
                exerciseId: id,
                session: previous?.workoutId == excludingWorkoutId ? nil : previous
            )
        }
    }

    func getPreviousExerciseSession(
        id: String,
        excludingWorkoutId: String
    ) async throws -> PreviousExerciseSession? {
        await simulateDelay()
        try checkForError()
        guard let session = mockPreviousExerciseSessions[id],
              session.workoutId != excludingWorkoutId else {
            return nil
        }
        return session
    }

    // MARK: - Workouts

    func getTodaysWorkout(localDate: String) async throws -> Workout? {
        await simulateDelay()
        try checkForError()
        capturedTodayWorkoutDates.append(localDate)
        return mockWorkout
    }

    func getWorkoutSchedule(startDate: String, endDate: String) async throws -> [Workout] {
        await simulateDelay()
        try checkForError()
        capturedWorkoutScheduleRequests.append((startDate: startDate, endDate: endDate))
        return mockWorkoutSchedule
    }

    func getTodaysWorkout() async throws -> Workout? {
        await simulateDelay()
        try checkForError()
        return mockWorkout
    }

    func getWorkout(id: String) async throws -> Workout {
        await simulateDelay()
        try checkForError()
        guard let workout = mockWorkout else {
            throw APIError.notFound("Workout \(id) not found")
        }
        return workout
    }

    func startWorkout(id: String) async throws -> Workout {
        await simulateDelay()
        try checkForError()
        guard var workout = mockWorkout else {
            throw APIError.notFound("Workout \(id) not found")
        }
        workout.status = .inProgress
        workout.startedAt = Date()
        mockWorkout = workout
        return workout
    }

    func completeWorkout(id: String) async throws -> Workout {
        await simulateDelay()
        try checkForError()
        guard var workout = mockWorkout else {
            throw APIError.notFound("Workout \(id) not found")
        }
        workout.status = .completed
        workout.completedAt = Date()
        mockWorkout = workout
        return workout
    }

    func skipWorkout(id: String) async throws -> Workout {
        await simulateDelay()
        try checkForError()
        guard var workout = mockWorkout else {
            throw APIError.notFound("Workout \(id) not found")
        }
        workout.status = .skipped
        mockWorkout = workout
        return workout
    }

    // MARK: - Workout Sets

    func logSet(id: String, actualReps: Int, actualWeight: Double) async throws -> WorkoutSet {
        await simulateDelay()
        try checkForError()
        return WorkoutSet(
            id: id,
            workoutId: "mock-workout-1",
            exerciseId: "mock-exercise-1",
            setNumber: 1,
            targetReps: actualReps,
            targetWeight: actualWeight,
            actualReps: actualReps,
            actualWeight: actualWeight,
            status: .completed
        )
    }

    func skipSet(id: String) async throws -> WorkoutSet {
        await simulateDelay()
        try checkForError()
        return WorkoutSet(
            id: id,
            workoutId: "mock-workout-1",
            exerciseId: "mock-exercise-1",
            setNumber: 1,
            targetReps: 10,
            targetWeight: 100,
            actualReps: nil,
            actualWeight: nil,
            status: .skipped
        )
    }

    func unlogSet(id: String) async throws -> WorkoutSet {
        await simulateDelay()
        try checkForError()
        return WorkoutSet(
            id: id,
            workoutId: "mock-workout-1",
            exerciseId: "mock-exercise-1",
            setNumber: 1,
            targetReps: 10,
            targetWeight: 100,
            actualReps: nil,
            actualWeight: nil,
            status: .pending
        )
    }

    func addSet(workoutId: String, exerciseId: String) async throws -> ModifySetCountResult {
        await simulateDelay()
        try checkForError()
        let newSet = WorkoutSet(
            id: "mock-set-\(UUID().uuidString.prefix(8))",
            workoutId: workoutId,
            exerciseId: exerciseId,
            setNumber: 4,
            targetReps: 10,
            targetWeight: 100,
            actualReps: nil,
            actualWeight: nil,
            status: .pending
        )
        return ModifySetCountResult(
            currentWorkoutSet: newSet,
            futureWorkoutsAffected: 5,
            futureSetsModified: 5
        )
    }

    func removeSet(workoutId: String, exerciseId: String) async throws -> ModifySetCountResult {
        await simulateDelay()
        try checkForError()
        return ModifySetCountResult(
            currentWorkoutSet: nil,
            futureWorkoutsAffected: 5,
            futureSetsModified: 5
        )
    }
}
