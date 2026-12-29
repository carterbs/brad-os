import Foundation

struct MockVacationMockState {
    var mockGenerateError: APIError?
    var mockLatestMealPlanSessionByWeek: [String: MealPlanSession] = [:]
    var capturedMealPlanGenerateRequests: [(weekStart: String?, policyRevision: Int?)] = []
    var capturedLatestMealPlanWeekStarts: [String?] = []
    var capturedCritiquePolicyRevisions: [Int?] = []
    var capturedFinalizePolicyRevisions: [Int?] = []
    var mockVacationSnapshot: VacationSnapshot?
    var mockVacationSnapshotError: APIError?
    var mockVacationPreview: VacationPreview?
    var vacationSnapshotHandler: (@Sendable () async throws -> VacationSnapshot)?
    var vacationPreviewHandler: (@Sendable (VacationChangeRequest) async throws -> VacationPreview)?
    var vacationMutationHandler: (@Sendable (VacationMutationRequest) async throws -> VacationSnapshot)?
    var capturedVacationSnapshotRequestCount = 0
    var capturedVacationPreviewChanges: [VacationChangeRequest] = []
    var capturedVacationMutationRequests: [VacationMutationRequest] = []
}

public extension MockAPIClient {
    var mockGenerateError: APIError? {
        get { vacationMockState.mockGenerateError }
        set { vacationMockState.mockGenerateError = newValue }
    }

    var mockLatestMealPlanSessionByWeek: [String: MealPlanSession] {
        get { vacationMockState.mockLatestMealPlanSessionByWeek }
        set { vacationMockState.mockLatestMealPlanSessionByWeek = newValue }
    }

    var capturedMealPlanGenerateRequests: [(weekStart: String?, policyRevision: Int?)] {
        vacationMockState.capturedMealPlanGenerateRequests
    }

    var capturedLatestMealPlanWeekStarts: [String?] {
        vacationMockState.capturedLatestMealPlanWeekStarts
    }

    var capturedCritiquePolicyRevisions: [Int?] {
        vacationMockState.capturedCritiquePolicyRevisions
    }

    var capturedFinalizePolicyRevisions: [Int?] {
        vacationMockState.capturedFinalizePolicyRevisions
    }

    var mockVacationSnapshot: VacationSnapshot? {
        get { vacationMockState.mockVacationSnapshot }
        set { vacationMockState.mockVacationSnapshot = newValue }
    }

    var mockVacationSnapshotError: APIError? {
        get { vacationMockState.mockVacationSnapshotError }
        set { vacationMockState.mockVacationSnapshotError = newValue }
    }

    var mockVacationPreview: VacationPreview? {
        get { vacationMockState.mockVacationPreview }
        set { vacationMockState.mockVacationPreview = newValue }
    }

    var vacationSnapshotHandler: (@Sendable () async throws -> VacationSnapshot)? {
        get { vacationMockState.vacationSnapshotHandler }
        set { vacationMockState.vacationSnapshotHandler = newValue }
    }

    var vacationPreviewHandler: (@Sendable (VacationChangeRequest) async throws -> VacationPreview)? {
        get { vacationMockState.vacationPreviewHandler }
        set { vacationMockState.vacationPreviewHandler = newValue }
    }

    var vacationMutationHandler: (@Sendable (VacationMutationRequest) async throws -> VacationSnapshot)? {
        get { vacationMockState.vacationMutationHandler }
        set { vacationMockState.vacationMutationHandler = newValue }
    }

    var capturedVacationSnapshotRequestCount: Int {
        vacationMockState.capturedVacationSnapshotRequestCount
    }

    var capturedVacationPreviewChanges: [VacationChangeRequest] {
        vacationMockState.capturedVacationPreviewChanges
    }

    var capturedVacationMutationRequests: [VacationMutationRequest] {
        vacationMockState.capturedVacationMutationRequests
    }
}

public extension MockAPIClient {
    func startWorkout(
        id: String,
        allowPaused _: Bool,
        expectedVacationRevision _: Int?
    ) async throws -> Workout {
        try await startWorkout(id: id)
    }

    // MARK: - Dated meal plans

    func generateMealPlan(
        weekStart: String?,
        policyRevision: Int?
    ) async throws -> GenerateMealPlanResponse {
        await simulateDelay()
        try checkForError()
        vacationMockState.capturedMealPlanGenerateRequests.append((weekStart: weekStart, policyRevision: policyRevision))
        if let mockGenerateError { throw mockGenerateError }
        let validatedWeek = weekStart.flatMap { MealPlanWeekDate.isValidMonday($0) ? $0 : nil }
        if let response = mockGenerateResponse {
            return responseWithWeekMetadata(
                response,
                weekStart: validatedWeek,
                policyRevision: policyRevision
            )
        }
        guard let session = mockMealPlanSession else {
            throw APIError.internalError("No mock meal plan session available")
        }
        return GenerateMealPlanResponse(
            sessionId: session.id,
            plan: session.plan,
            weekStart: validatedWeek ?? session.weekStart,
            policyRevision: policyRevision ?? session.policyRevision,
            awayDayIndices: session.awayDayIndices ?? computedAwayDayIndices(for: validatedWeek)
        )
    }

    func getLatestMealPlanSession(weekStart: String?) async throws -> MealPlanSession? {
        await simulateDelay()
        try checkForError()
        vacationMockState.capturedLatestMealPlanWeekStarts.append(weekStart)
        guard let week = weekStart else {
            return mockLatestMealPlanSession ?? mockMealPlanSession
        }
        guard MealPlanWeekDate.isValidMonday(week) else {
            throw APIError.validation("week_start must be a Monday (YYYY-MM-DD)")
        }
        if let exact = mockLatestMealPlanSessionByWeek[week] {
            return exact
        }
        if let latest = mockLatestMealPlanSession, latest.weekStart == week {
            return latest
        }
        return nil
    }

    func critiqueMealPlan(
        sessionId: String,
        critique: String,
        policyRevision: Int?
    ) async throws -> CritiqueMealPlanResponse {
        await simulateDelay()
        try checkForError()
        vacationMockState.capturedCritiquePolicyRevisions.append(policyRevision)
        if let response = mockCritiqueResponse { return response }
        guard let session = mockMealPlanSession else {
            throw APIError.notFound("Meal plan session \(sessionId) not found")
        }
        return CritiqueMealPlanResponse(
            plan: session.plan,
            explanation: "Applied changes based on your feedback.",
            operations: [],
            errors: [],
            weekStart: session.weekStart,
            policyRevision: policyRevision ?? session.policyRevision,
            awayDayIndices: session.awayDayIndices
        )
    }

    func finalizeMealPlan(
        sessionId: String,
        policyRevision: Int?
    ) async throws -> FinalizeMealPlanResponse {
        await simulateDelay()
        try checkForError()
        vacationMockState.capturedFinalizePolicyRevisions.append(policyRevision)
        let session = mockMealPlanSessionsById[sessionId] ?? mockMealPlanSession
        return FinalizeMealPlanResponse(
            finalized: true,
            weekStart: session?.weekStart,
            policyRevision: policyRevision ?? session?.policyRevision,
            awayDayIndices: session?.awayDayIndices
        )
    }

    // MARK: - Vacation policy

    func getVacationSnapshot() async throws -> VacationSnapshot {
        vacationMockState.capturedVacationSnapshotRequestCount += 1
        if let vacationSnapshotHandler {
            return try await vacationSnapshotHandler()
        }
        await simulateDelay()
        try checkForError()
        if let mockVacationSnapshotError { throw mockVacationSnapshotError }
        guard let snapshot = mockVacationSnapshot else {
            throw APIError(code: .vacationUnavailable, message: "Verified vacation policy is unavailable.", statusCode: nil)
        }
        return snapshot
    }

    func previewVacation(_ change: VacationChangeRequest) async throws -> VacationPreview {
        vacationMockState.capturedVacationPreviewChanges.append(change)
        if let vacationPreviewHandler {
            return try await vacationPreviewHandler(change)
        }
        await simulateDelay()
        try checkForError()
        if let preview = mockVacationPreview { return preview }
        throw APIError(code: .vacationUnavailable, message: "Vacation preview is unavailable.", statusCode: nil)
    }

    func mutateVacation(_ request: VacationMutationRequest) async throws -> VacationSnapshot {
        vacationMockState.capturedVacationMutationRequests.append(request)
        if let vacationMutationHandler {
            return try await vacationMutationHandler(request)
        }
        await simulateDelay()
        try checkForError()
        guard let current = mockVacationSnapshot else {
            throw APIError(code: .vacationUnavailable, message: "Verified vacation policy is unavailable.", statusCode: nil)
        }
        let mutated = applyMockVacationMutation(request, to: current)
        vacationMockState.mockVacationSnapshot = mutated
        return mutated
    }

    private func responseWithWeekMetadata(
        _ response: GenerateMealPlanResponse,
        weekStart: String?,
        policyRevision: Int?
    ) -> GenerateMealPlanResponse {
        let week = response.weekStart ?? weekStart
        return GenerateMealPlanResponse(
            sessionId: response.sessionId,
            plan: response.plan,
            weekStart: week,
            policyRevision: response.policyRevision ?? policyRevision,
            awayDayIndices: response.awayDayIndices ?? computedAwayDayIndices(for: week)
        )
    }

    private func computedAwayDayIndices(for weekStart: String?) -> [Int]? {
        guard let weekStart, let snapshot = mockVacationSnapshot else { return nil }
        return snapshot.mealWeekMask(forWeekStarting: weekStart).awayDayIndices
    }

    private func applyMockVacationMutation(
        _ request: VacationMutationRequest,
        to current: VacationSnapshot
    ) -> VacationSnapshot {
        var windows = current.windows
        let revision = current.revision + 1
        switch request.action {
        case .create:
            if let start = request.startDate, let last = request.lastAwayDate {
                windows.append(VacationWindow(
                    id: "mock-window-\(revision)",
                    startDate: start,
                    lastAwayDate: last,
                    scopes: request.scopes ?? [.training, .meals]
                ))
            }
        case .cancel:
            windows.removeAll { $0.id == request.windowId }
        case .update:
            if let index = windows.firstIndex(where: { $0.id == request.windowId }) {
                let existing = windows[index]
                windows[index] = VacationWindow(
                    id: existing.id,
                    startDate: request.startDate ?? existing.startDate,
                    lastAwayDate: request.lastAwayDate ?? existing.lastAwayDate,
                    scopes: request.scopes ?? existing.scopes
                )
            }
        }
        return VacationSnapshot(
            revision: revision,
            planningDate: current.planningDate,
            planningTimeZone: current.planningTimeZone,
            verifiedAt: Date(),
            windows: windows
        )
    }
}
