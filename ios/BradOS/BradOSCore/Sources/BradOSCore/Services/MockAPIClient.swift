import Foundation

/// Mock API client for SwiftUI previews and unit testing
public final class MockAPIClient: APIClientProtocol, @unchecked Sendable {
    // MARK: - Configuration

    /// Whether the mock should simulate failures
    public var shouldFail = false

    /// Custom error to throw when shouldFail is true
    public var mockError: APIError?

    /// Simulated network delay in seconds
    public var delay: TimeInterval = 0

    // MARK: - Mock Data Storage

    public var mockWorkout: Workout?
    public var mockWorkoutSchedule: [Workout] = []
    public var mockIntervalsPlan = IntervalsPlannedRidesResponse(status: .connected, events: [], lastSuccessfulAt: Date(), isStale: false, message: "Intervals.icu calendar is up to date.")
    public var mockStretchSession: StretchSession?
    public var mockMeditationSession: MeditationSession?
    public var mockExercises: [Exercise] = []
    public var mockPlans: [Plan] = []
    public var mockMesocycles: [Mesocycle] = []
    public var mockActiveMesocycle: Mesocycle?
    public var mockMeditationStats: MeditationStats?
    public var mockExerciseHistory: ExerciseHistory?
    public var mockPreviousExerciseSessions: [String: PreviousExerciseSession] = [:]
    public var calendarDataHandler: (@Sendable () async throws -> CalendarData)?
    public var mockCalendarData: CalendarData?
    public internal(set) var capturedTodayWorkoutDates: [String] = []
    public internal(set) var capturedWorkoutScheduleRequests: [(startDate: String, endDate: String)] = []
    public internal(set) var capturedIntervalsPlanRequests: [(startDate: String, endDate: String, forceRefresh: Bool)] = []
    public var mockBarcodes: [Barcode] = []
    public var mockIngredients: [Ingredient] = []
    public var mockRecipes: [Recipe] = []
    public var mockMealPlanSession: MealPlanSession?
    public var mockMealPlanSessionsById: [String: MealPlanSession] = [:]
    public var mockLatestMealPlanSession: MealPlanSession?
    public var mockGenerateResponse: GenerateMealPlanResponse?
    public var mockCritiqueResponse: CritiqueMealPlanResponse?
    public var mockHRVHistory: [HRVHistoryEntry] = []
    public var mockRHRHistory: [RHRHistoryEntry] = []
    public var mockSleepHistory: [SleepHistoryEntry] = []
    public var mockHealthHistoryStatus = HealthHistorySyncStatus(
        schemaVersion: 1,
        configured: true,
        enrolled: false,
        enabled: false,
        generation: 0,
        reportingTimeZone: nil,
        lastSuccessfulCommitAt: nil,
        deletionPending: false,
        disconnectedAt: nil,
        groups: [:]
    )
    public var mockDailyMovement: [DailyMovementRecord] = []
    public var mockImportedWorkouts: [ImportedWorkoutRecord] = []
    public var mockMeasurements: [DiscreteMeasurementRecord] = []
    public var mockOvernightVitals: [OvernightVitalsRecord] = []
    public var mockLegacyActivities: [LegacyActivityProjection] = []
    public var healthHistoryStatusError: APIError?
    public private(set) var capturedHealthHistoryBatches: [HealthHistoryBatchRequest] = []

    // MARK: - Initialization

    public init() {
        // Set up default mock data
        mockWorkout = Workout.mockTodayWorkout
        mockStretchSession = StretchSession.mockRecentSession
        mockMeditationSession = MeditationSession.mockRecentSession
        mockExercises = Exercise.mockExercises
        mockPlans = Plan.mockPlans
        mockMesocycles = [Mesocycle.mockActiveMesocycle] + Mesocycle.mockCompletedMesocycles
        mockActiveMesocycle = Mesocycle.mockActiveMesocycle
        mockMeditationStats = MeditationStats.mockStats
        mockExerciseHistory = ExerciseHistory.mockHistory
        mockBarcodes = Barcode.mockBarcodes
        mockIngredients = Ingredient.mockIngredients
        mockRecipes = Recipe.mockRecipes
        mockMealPlanSession = MealPlanSession.mockSession
        mockHRVHistory = HRVHistoryEntry.mockEntries
        mockRHRHistory = RHRHistoryEntry.mockEntries
        mockSleepHistory = SleepHistoryEntry.mockEntries
        mockDailyMovement = DailyMovementRecord.mockEntries
        mockImportedWorkouts = ImportedWorkoutRecord.mockEntries
        mockMeasurements = DiscreteMeasurementRecord.mockEntries
        mockOvernightVitals = OvernightVitalsRecord.mockEntries
        mockLegacyActivities = LegacyActivityProjection.mockEntries
    }

    // MARK: - Helper Methods

    func simulateDelay() async {
        if delay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    func checkForError() throws {
        if shouldFail {
            throw mockError ?? APIError.internalError("Mock error for testing")
        }
    }

    // MARK: - Exercises

    public func getExercises() async throws -> [Exercise] {
        await simulateDelay()
        try checkForError()
        return mockExercises
    }

    public func getExercise(id: String) async throws -> Exercise {
        await simulateDelay()
        try checkForError()
        guard let exercise = mockExercises.first(where: { $0.id == id }) else {
            throw APIError.notFound("Exercise \(id) not found")
        }
        return exercise
    }

    public func createExercise(name: String, weightIncrement: Double) async throws -> Exercise {
        await simulateDelay()
        try checkForError()
        let newId = "mock-exercise-\(UUID().uuidString.prefix(8))"
        let exercise = Exercise(
            id: newId,
            name: name,
            weightIncrement: weightIncrement,
            isCustom: true,
            createdAt: Date(),
            updatedAt: Date()
        )
        mockExercises.append(exercise)
        return exercise
    }

    public func updateExercise(id: String, name: String?, weightIncrement: Double?) async throws -> Exercise {
        await simulateDelay()
        try checkForError()
        guard let index = mockExercises.firstIndex(where: { $0.id == id }) else {
            throw APIError.notFound("Exercise \(id) not found")
        }
        var exercise = mockExercises[index]
        if let name = name {
            exercise.name = name
        }
        if let weightIncrement = weightIncrement {
            exercise.weightIncrement = weightIncrement
        }
        exercise.updatedAt = Date()
        mockExercises[index] = exercise
        return exercise
    }

    public func deleteExercise(id: String) async throws {
        await simulateDelay()
        try checkForError()
        mockExercises.removeAll { $0.id == id }
    }

    public func getExerciseHistory(id: String) async throws -> ExerciseHistory {
        await simulateDelay()
        try checkForError()
        guard let history = mockExerciseHistory else {
            throw APIError.notFound("Exercise history not found")
        }
        return history
    }

    // MARK: - Plans

    public func getPlans() async throws -> [Plan] {
        await simulateDelay()
        try checkForError()
        return mockPlans
    }

    public func getPlan(id: String) async throws -> Plan {
        await simulateDelay()
        try checkForError()
        guard let plan = mockPlans.first(where: { $0.id == id }) else {
            throw APIError.notFound("Plan \(id) not found")
        }
        return plan
    }

    public func createPlan(name: String, durationWeeks: Int) async throws -> Plan {
        await simulateDelay()
        try checkForError()
        let newId = "mock-plan-\(UUID().uuidString.prefix(8))"
        let plan = Plan(
            id: newId,
            name: name,
            durationWeeks: durationWeeks,
            createdAt: Date(),
            updatedAt: Date(),
            days: nil
        )
        mockPlans.append(plan)
        return plan
    }

    public func updatePlan(id: String, name: String?, durationWeeks: Int?) async throws -> Plan {
        await simulateDelay()
        try checkForError()
        guard let index = mockPlans.firstIndex(where: { $0.id == id }) else {
            throw APIError.notFound("Plan \(id) not found")
        }
        var plan = mockPlans[index]
        if let name = name {
            plan.name = name
        }
        if let durationWeeks = durationWeeks {
            plan.durationWeeks = durationWeeks
        }
        plan.updatedAt = Date()
        mockPlans[index] = plan
        return plan
    }

    public func deletePlan(id: String) async throws {
        await simulateDelay()
        try checkForError()
        mockPlans.removeAll { $0.id == id }
    }

    public func getPlanDays(planId: String) async throws -> [PlanDay] {
        await simulateDelay()
        try checkForError()
        guard let plan = mockPlans.first(where: { $0.id == planId }) else {
            throw APIError.notFound("Plan \(planId) not found")
        }
        return plan.days ?? []
    }

    public func updatePlanDayExerciseOrder(
        planId: String,
        dayId: String,
        exerciseIds: [String]
    ) async throws -> PlanDayExerciseOrderResult {
        await simulateDelay()
        try checkForError()
        guard let planIndex = mockPlans.firstIndex(where: { $0.id == planId }),
              var days = mockPlans[planIndex].days,
              let dayIndex = days.firstIndex(where: { $0.id == dayId }) else {
            throw APIError.notFound("Plan day \(dayId) not found")
        }

        var exercises = days[dayIndex].exercises ?? []
        let existingIds = exercises.map(\.exerciseId)
        guard Set(exerciseIds).count == exerciseIds.count,
              Set(existingIds).count == existingIds.count,
              exerciseIds.count == existingIds.count,
              Set(exerciseIds) == Set(existingIds) else {
            throw APIError.validation("Exercise order must match the current plan day")
        }

        for (sortOrder, exerciseId) in exerciseIds.enumerated() {
            guard let index = exercises.firstIndex(where: { $0.exerciseId == exerciseId }) else {
                throw APIError.validation("Exercise order must match the current plan day")
            }
            exercises[index].sortOrder = sortOrder
        }
        exercises.sort { $0.sortOrder < $1.sortOrder }
        days[dayIndex].exercises = exercises
        mockPlans[planIndex].days = days
        return PlanDayExerciseOrderResult(id: dayId, workoutIds: [])
    }

    // MARK: - Mesocycles

    public func getMesocycles() async throws -> [Mesocycle] {
        await simulateDelay()
        try checkForError()
        return mockMesocycles
    }

    public func getActiveMesocycle() async throws -> Mesocycle? {
        await simulateDelay()
        try checkForError()
        return mockActiveMesocycle
    }

    public func getMesocycle(id: String) async throws -> Mesocycle {
        await simulateDelay()
        try checkForError()
        guard let mesocycle = mockMesocycles.first(where: { $0.id == id }) else {
            throw APIError.notFound("Mesocycle \(id) not found")
        }
        return mesocycle
    }

    public func createMesocycle(planId: String, startDate: Date) async throws -> Mesocycle {
        await simulateDelay()
        try checkForError()
        let newId = "mock-mesocycle-\(UUID().uuidString.prefix(8))"
        let mesocycle = Mesocycle(
            id: newId,
            planId: planId,
            startDate: startDate,
            currentWeek: 0,
            status: .pending,
            createdAt: Date(),
            updatedAt: Date(),
            planName: mockPlans.first(where: { $0.id == planId })?.name,
            weeks: nil,
            totalWorkouts: 21,
            completedWorkouts: 0
        )
        mockMesocycles.append(mesocycle)
        return mesocycle
    }

    public func startMesocycle(id: String) async throws -> Mesocycle {
        await simulateDelay()
        try checkForError()
        guard let index = mockMesocycles.firstIndex(where: { $0.id == id }) else {
            throw APIError.notFound("Mesocycle \(id) not found")
        }
        var mesocycle = mockMesocycles[index]
        mesocycle.status = .active
        mesocycle.updatedAt = Date()
        mockMesocycles[index] = mesocycle
        mockActiveMesocycle = mesocycle
        return mesocycle
    }

    public func completeMesocycle(id: String) async throws -> Mesocycle {
        await simulateDelay()
        try checkForError()
        guard let index = mockMesocycles.firstIndex(where: { $0.id == id }) else {
            throw APIError.notFound("Mesocycle \(id) not found")
        }
        var mesocycle = mockMesocycles[index]
        mesocycle.status = .completed
        mesocycle.updatedAt = Date()
        mockMesocycles[index] = mesocycle
        if mockActiveMesocycle?.id == id {
            mockActiveMesocycle = nil
        }
        return mesocycle
    }

    public func cancelMesocycle(id: String) async throws -> Mesocycle {
        await simulateDelay()
        try checkForError()
        guard let index = mockMesocycles.firstIndex(where: { $0.id == id }) else {
            throw APIError.notFound("Mesocycle \(id) not found")
        }
        var mesocycle = mockMesocycles[index]
        mesocycle.status = .cancelled
        mesocycle.updatedAt = Date()
        mockMesocycles[index] = mesocycle
        if mockActiveMesocycle?.id == id {
            mockActiveMesocycle = nil
        }
        return mesocycle
    }

    // MARK: - Stretch Sessions

    public func getStretchSessions() async throws -> [StretchSession] {
        await simulateDelay()
        try checkForError()
        if let session = mockStretchSession {
            return [session]
        }
        return []
    }

    public func getLatestStretchSession() async throws -> StretchSession? {
        await simulateDelay()
        try checkForError()
        return mockStretchSession
    }

    public func getStretchSession(id: String) async throws -> StretchSession {
        await simulateDelay()
        try checkForError()
        if let session = mockStretchSession, session.id == id {
            return session
        }
        throw APIError.notFound("Stretch session not found")
    }

    public func createStretchSession(_ session: StretchSession) async throws -> StretchSession {
        await simulateDelay()
        try checkForError()
        mockStretchSession = session
        return session
    }

    // MARK: - Meditation Sessions

    public func getMeditationSessions() async throws -> [MeditationSession] {
        await simulateDelay()
        try checkForError()
        if let session = mockMeditationSession {
            return [session]
        }
        return []
    }

    public func getLatestMeditationSession() async throws -> MeditationSession? {
        await simulateDelay()
        try checkForError()
        return mockMeditationSession
    }

    public func createMeditationSession(_ session: MeditationSession) async throws -> MeditationSession {
        await simulateDelay()
        try checkForError()
        mockMeditationSession = session
        return session
    }

    public func getMeditationStats() async throws -> MeditationStats {
        await simulateDelay()
        try checkForError()
        guard let stats = mockMeditationStats else {
            throw APIError.notFound("Meditation stats not found")
        }
        return stats
    }

    // MARK: - Barcodes

    public func getBarcodes() async throws -> [Barcode] {
        await simulateDelay()
        try checkForError()
        return mockBarcodes
    }

    public func getBarcode(id: String) async throws -> Barcode {
        await simulateDelay()
        try checkForError()
        guard let barcode = mockBarcodes.first(where: { $0.id == id }) else {
            throw APIError.notFound("Barcode \(id) not found")
        }
        return barcode
    }

    public func createBarcode(_ dto: CreateBarcodeDTO) async throws -> Barcode {
        await simulateDelay()
        try checkForError()
        let newId = "mock-barcode-\(UUID().uuidString.prefix(8))"
        let barcode = Barcode(
            id: newId,
            label: dto.label,
            value: dto.value,
            barcodeType: BarcodeType(rawValue: dto.barcodeType) ?? .code128,
            color: dto.color,
            sortOrder: dto.sortOrder,
            createdAt: Date(),
            updatedAt: Date()
        )
        mockBarcodes.append(barcode)
        return barcode
    }

    public func updateBarcode(id: String, dto: UpdateBarcodeDTO) async throws -> Barcode {
        await simulateDelay()
        try checkForError()
        guard let index = mockBarcodes.firstIndex(where: { $0.id == id }) else {
            throw APIError.notFound("Barcode \(id) not found")
        }
        var barcode = mockBarcodes[index]
        if let label = dto.label { barcode.label = label }
        if let value = dto.value { barcode.value = value }
        if let barcodeType = dto.barcodeType, let type = BarcodeType(rawValue: barcodeType) {
            barcode.barcodeType = type
        }
        if let color = dto.color { barcode.color = color }
        if let sortOrder = dto.sortOrder { barcode.sortOrder = sortOrder }
        barcode.updatedAt = Date()
        mockBarcodes[index] = barcode
        return barcode
    }

    public func deleteBarcode(id: String) async throws {
        await simulateDelay()
        try checkForError()
        mockBarcodes.removeAll { $0.id == id }
    }

    // MARK: - Ingredients

    public func getIngredients() async throws -> [Ingredient] {
        await simulateDelay()
        try checkForError()
        return mockIngredients
    }

    // MARK: - Recipes

    public func getRecipes() async throws -> [Recipe] {
        await simulateDelay()
        try checkForError()
        return mockRecipes
    }

    // MARK: - Meal Plans

    public func generateMealPlan() async throws -> GenerateMealPlanResponse {
        await simulateDelay()
        try checkForError()
        if let response = mockGenerateResponse {
            return response
        }
        guard let session = mockMealPlanSession else {
            throw APIError.internalError("No mock meal plan session available")
        }
        return GenerateMealPlanResponse(sessionId: session.id, plan: session.plan)
    }

    public func getMealPlanSession(id: String) async throws -> MealPlanSession {
        await simulateDelay()
        try checkForError()
        if let session = mockMealPlanSessionsById[id] {
            return session
        }
        guard let session = mockMealPlanSession else {
            throw APIError.notFound("Meal plan session \(id) not found")
        }
        return session
    }

    public func critiqueMealPlan(sessionId: String, critique: String) async throws -> CritiqueMealPlanResponse {
        await simulateDelay()
        try checkForError()
        if let response = mockCritiqueResponse {
            return response
        }
        guard let session = mockMealPlanSession else {
            throw APIError.notFound("Meal plan session \(sessionId) not found")
        }
        return CritiqueMealPlanResponse(
            plan: session.plan,
            explanation: "Applied changes based on your feedback.",
            operations: [],
            errors: []
        )
    }

    public func finalizeMealPlan(sessionId: String) async throws {
        await simulateDelay()
        try checkForError()
    }

    public func getLatestMealPlanSession() async throws -> MealPlanSession? {
        await simulateDelay()
        try checkForError()
        return mockLatestMealPlanSession ?? mockMealPlanSession
    }

    // MARK: - Guided Meditations

    public var mockGuidedMeditationCategories: [GuidedMeditationCategoryResponse] = []
    public var mockGuidedMeditationScripts: [GuidedMeditationScript] = []
    public var mockGuidedMeditationScript: GuidedMeditationScript?

    public func getGuidedMeditationCategories() async throws -> [GuidedMeditationCategoryResponse] {
        await simulateDelay()
        try checkForError()
        return mockGuidedMeditationCategories
    }

    public func getGuidedMeditationScripts(category: String) async throws -> [GuidedMeditationScript] {
        await simulateDelay()
        try checkForError()
        return mockGuidedMeditationScripts.filter { $0.category == category }
    }

    public func getGuidedMeditationScript(id: String) async throws -> GuidedMeditationScript {
        await simulateDelay()
        try checkForError()
        if let script = mockGuidedMeditationScript {
            return script
        }
        if let script = mockGuidedMeditationScripts.first(where: { $0.id == id }) {
            return script
        }
        throw APIError.notFound("Guided meditation script \(id) not found")
    }

    // MARK: - Stretches

    public var mockStretchRegions: [StretchRegionData] = []

    public func getStretches() async throws -> [StretchRegionData] {
        await simulateDelay()
        try checkForError()
        return mockStretchRegions
    }

    // MARK: - Calendar

    /// Captured calendar API requests for testing
    public private(set) var capturedCalendarRequests: [(year: Int, month: Int, timezoneOffset: Int?)] = []

    public func getIntervalsPlannedRides(startDate: String, endDate: String, forceRefresh: Bool) async throws -> IntervalsPlannedRidesResponse {
        await simulateDelay()
        try checkForError()
        capturedIntervalsPlanRequests.append((startDate: startDate, endDate: endDate, forceRefresh: forceRefresh))
        return mockIntervalsPlan
    }

    public func confirmIntervalsPlannedRide(providerId: String, activityId: String, startDate: String, endDate: String) async throws -> IntervalsPlannedRide {
        await simulateDelay()
        try checkForError()
        guard let index = mockIntervalsPlan.events.firstIndex(where: { $0.providerId == providerId }) else {
            throw APIError.notFound("Planned ride not found")
        }
        mockIntervalsPlan.events[index].confirmedActivityId = activityId
        return mockIntervalsPlan.events[index]
    }

    public func getCalendarData(year: Int, month: Int, timezoneOffset: Int?) async throws -> CalendarData {
        if let calendarDataHandler { return try await calendarDataHandler() }
        await simulateDelay()
        try checkForError()

        // Capture the request for testing purposes
        capturedCalendarRequests.append((year: year, month: month, timezoneOffset: timezoneOffset))

        if let data = mockCalendarData {
            return data
        }
        // Return empty calendar data as default
        return CalendarData(
            startDate: "\(year)-\(String(format: "%02d", month))-01",
            endDate: "\(year)-\(String(format: "%02d", month))-28",
            days: [:]
        )
    }

    // MARK: - Health Sync

    public func getHRVHistory(days: Int) async throws -> [HRVHistoryEntry] {
        await simulateDelay()
        try checkForError()
        return mockHRVHistory
    }

    public func getRHRHistory(days: Int) async throws -> [RHRHistoryEntry] {
        await simulateDelay()
        try checkForError()
        return mockRHRHistory
    }

    public func getSleepHistory(days: Int) async throws -> [SleepHistoryEntry] {
        await simulateDelay()
        try checkForError()
        return mockSleepHistory
    }
}

// MARK: - Apple Health history

extension MockAPIClient: HealthHistoryAPIProviding {
    public func getHealthHistoryStatus() async throws -> HealthHistorySyncStatus {
        await simulateDelay()
        if let healthHistoryStatusError { throw healthHistoryStatusError }
        try checkForError()
        return mockHealthHistoryStatus
    }

    public func enrollHealthHistory(reportingTimeZone: String) async throws -> HealthHistoryEnrollment {
        await simulateDelay()
        try checkForError()
        mockHealthHistoryStatus = HealthHistorySyncStatus(
            schemaVersion: 1,
            configured: true,
            enrolled: true,
            enabled: true,
            generation: mockHealthHistoryStatus.generation + 1,
            reportingTimeZone: reportingTimeZone,
            lastSuccessfulCommitAt: mockHealthHistoryStatus.lastSuccessfulCommitAt,
            deletionPending: false,
            disconnectedAt: nil,
            groups: mockHealthHistoryStatus.groups
        )
        return HealthHistoryEnrollment(
            generation: mockHealthHistoryStatus.generation,
            reportingTimeZone: reportingTimeZone,
            enabled: true,
            enrolledAt: HealthHistoryDates.instantString(from: Date())
        )
    }

    public func commitHealthHistoryBatch(_ request: HealthHistoryBatchRequest) async throws -> HealthHistoryBatchResponse {
        await simulateDelay()
        try checkForError()
        capturedHealthHistoryBatches.append(request)
        let written = (request.writes?.dailyMovement?.count ?? 0)
            + (request.writes?.workouts?.count ?? 0)
            + (request.writes?.measurements?.count ?? 0)
            + (request.writes?.overnightVitals?.count ?? 0)
        let deleted = (request.deletes?.dailyMovement?.count ?? 0)
            + (request.deletes?.workouts?.count ?? 0)
            + (request.deletes?.measurements?.count ?? 0)
            + (request.deletes?.overnightVitals?.count ?? 0)
        return HealthHistoryBatchResponse(
            committed: true,
            replayed: false,
            requestId: request.requestId,
            generation: request.generation,
            committedAt: HealthHistoryDates.instantString(from: Date()),
            written: written,
            deleted: deleted,
            group: request.progress.map { progress in
                SyncGroupState(
                    group: progress.group,
                    availability: progress.availability,
                    coverageStart: progress.coverageStart,
                    coverageEnd: progress.coverageEnd,
                    lastSuccessfulCommitAt: HealthHistoryDates.instantString(from: Date()),
                    reducerVersion: progress.reducerVersion,
                    progress: progress.progress
                )
            }
        )
    }

    public func getHealthHistoryDailyMovement(
        start: String?,
        end: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HealthHistoryPage<DailyMovementRecord> {
        await simulateDelay()
        if let healthHistoryStatusError { throw healthHistoryStatusError }
        try checkForError()
        let filtered = mockDailyMovement.filter { item in
            (start == nil || item.date >= start!) && (end == nil || item.date <= end!)
                && (cursor == nil || item.date > cursor!)
        }.sorted { $0.date < $1.date }
        let cap = limit ?? 100
        let page = Array(filtered.prefix(cap))
        return HealthHistoryPage(
            items: page,
            nextCursor: filtered.count > cap ? page.last?.date : nil
        )
    }

    public func getHealthHistoryWorkouts(
        start: String?,
        end: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HealthHistoryPage<ImportedWorkoutRecord> {
        await simulateDelay()
        if let healthHistoryStatusError { throw healthHistoryStatusError }
        try checkForError()
        let sorted = mockImportedWorkouts.sorted { $0.startAt < $1.startAt }
        let cap = limit ?? 100
        let page = Array(sorted.prefix(cap))
        return HealthHistoryPage(items: page, nextCursor: sorted.count > cap ? page.last?.startAt : nil)
    }

    public func getHealthHistoryMeasurements(
        recordType: DiscreteMeasurementType?,
        start: String?,
        end: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HealthHistoryPage<DiscreteMeasurementRecord> {
        await simulateDelay()
        if let healthHistoryStatusError { throw healthHistoryStatusError }
        try checkForError()
        let filtered = mockMeasurements.filter { recordType == nil || $0.recordType == recordType }
        let sorted = filtered.sorted { $0.startAt < $1.startAt }
        let cap = limit ?? 100
        let page = Array(sorted.prefix(cap))
        return HealthHistoryPage(items: page, nextCursor: sorted.count > cap ? page.last?.startAt : nil)
    }

    public func getHealthHistoryOvernightVitals(
        start: String?,
        end: String?,
        cursor: String?,
        limit: Int?
    ) async throws -> HealthHistoryPage<OvernightVitalsRecord> {
        await simulateDelay()
        if let healthHistoryStatusError { throw healthHistoryStatusError }
        try checkForError()
        let filtered = mockOvernightVitals.filter { item in
            (start == nil || item.wakeDate >= start!) && (end == nil || item.wakeDate <= end!)
                && (cursor == nil || item.wakeDate > cursor!)
        }.sorted { $0.wakeDate < $1.wakeDate }
        let cap = limit ?? 100
        let page = Array(filtered.prefix(cap))
        return HealthHistoryPage(
            items: page,
            nextCursor: filtered.count > cap ? page.last?.wakeDate : nil
        )
    }

    public func getHealthHistoryLegacyActivities(
        start: String,
        end: String
    ) async throws -> LegacyActivitiesResponse {
        await simulateDelay()
        if let healthHistoryStatusError { throw healthHistoryStatusError }
        try checkForError()
        let filtered = mockLegacyActivities.filter { item in
            guard let date = HealthHistoryDates.parseInstant(item.startAt) else { return false }
            let day = HealthHistoryDates.dayString(from: date, timeZone: .current)
            return day >= start && day <= end
        }
        return LegacyActivitiesResponse(
            legacyOwnerConfigured: !filtered.isEmpty,
            activities: filtered
        )
    }

    public func disconnectHealthHistory(generation: Int) async throws -> HealthHistorySyncStatus {
        await simulateDelay()
        try checkForError()
        mockHealthHistoryStatus = HealthHistorySyncStatus(
            schemaVersion: 1,
            configured: true,
            enrolled: true,
            enabled: false,
            generation: generation + 1,
            reportingTimeZone: mockHealthHistoryStatus.reportingTimeZone,
            lastSuccessfulCommitAt: mockHealthHistoryStatus.lastSuccessfulCommitAt,
            deletionPending: false,
            disconnectedAt: HealthHistoryDates.instantString(from: Date()),
            groups: [:]
        )
        return mockHealthHistoryStatus
    }

    public func deleteHealthHistoryData(generation: Int) async throws -> HealthHistoryDeleteResult {
        await simulateDelay()
        try checkForError()
        mockDailyMovement = []
        mockImportedWorkouts = []
        mockMeasurements = []
        mockOvernightVitals = []
        mockHealthHistoryStatus = HealthHistorySyncStatus(
            schemaVersion: 1,
            configured: true,
            enrolled: true,
            enabled: false,
            generation: generation + 1,
            reportingTimeZone: mockHealthHistoryStatus.reportingTimeZone,
            lastSuccessfulCommitAt: nil,
            deletionPending: false,
            disconnectedAt: mockHealthHistoryStatus.disconnectedAt,
            groups: [:]
        )
        return HealthHistoryDeleteResult(
            deleted: 0,
            deletionPending: false,
            status: mockHealthHistoryStatus
        )
    }
}

// MARK: - Preview Helpers

public extension MockAPIClient {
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

    /// Create a mock client with loading state simulation
    static func withDelay(_ seconds: TimeInterval) -> MockAPIClient {
        let client = MockAPIClient()
        client.delay = seconds
        return client
    }

    /// Create a mock client that always fails
    static func failing(with error: APIError? = nil) -> MockAPIClient {
        let client = MockAPIClient()
        client.shouldFail = true
        client.mockError = error
        return client
    }

    /// Create a mock client with empty data
    static var empty: MockAPIClient {
        let client = MockAPIClient()
        client.mockWorkout = nil
        client.mockStretchSession = nil
        client.mockMeditationSession = nil
        client.mockExercises = []
        client.mockPlans = []
        client.mockMesocycles = []
        client.mockActiveMesocycle = nil
        client.mockBarcodes = []
        client.mockIngredients = []
        client.mockRecipes = []
        client.mockMealPlanSession = nil
        client.mockGenerateResponse = nil
        client.mockCritiqueResponse = nil
        client.mockHRVHistory = []
        client.mockRHRHistory = []
        client.mockSleepHistory = []
        return client
    }
}
