// swiftlint:disable file_length
import Foundation
import BradOSCore

/// URLProtocol keeps the shared APIClient decoding and request path in use while
/// ensuring synthetic QA requests never reach a hosted or local API.
final class SyntheticFixtureURLProtocol: URLProtocol {
    // These URLProtocol entry points must remain class methods to override Foundation.
    // swiftlint:disable static_over_final_class
    override class func canInit(with request: URLRequest) -> Bool {
        guard let scheme = request.url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }
    // swiftlint:enable static_over_final_class

    override func startLoading() {
        if ProcessInfo.processInfo.environment["BRAD_OS_SYNTHETIC_OFFLINE"] == "1" {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        do {
            let data = try SyntheticFixtureStore.shared.response(for: request)
            guard let url = request.url,
                  let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                  ) else {
                throw URLError(.badServerResponse)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// In-memory scenario state. Constructing a new app process constructs the
/// original fixture again, so mutations never survive an app relaunch.
final class SyntheticFixtureStore: @unchecked Sendable {
    static let shared = SyntheticFixtureStore()

    static let workoutID = "synthetic-workout-1"
    static let sessionID = "synthetic-meal-session"
    static let originalDinnerID = "synthetic-dinner-old"
    static let swappedDinnerID = "synthetic-dinner-new"

    private let lock = NSLock()
    private var workout: Workout
    private var mealSession: MealPlanSession
    private var cyclingSyncStatus: CyclingSyncStatus
    private var previousSessionFailuresRemaining = 0

    private init() {
        workout = Self.makeWorkout()
        mealSession = Self.makeMealSession()
        cyclingSyncStatus = Self.makeCyclingSyncStatus()
    }

    func response(for request: URLRequest) throws -> Data {
        lock.lock()
        defer { lock.unlock() }

        guard let url = request.url else { throw URLError(.badURL) }
        let method = (request.httpMethod ?? "GET").uppercased()
        let path = Self.apiPath(url.path)
        let data = try responseData(method: method, path: path, request: request)
        return try Self.encodeEnvelope(data)
    }

    private func responseData(method: String, path: String, request: URLRequest) throws -> any Encodable {
        if path.hasPrefix("/workouts/") || path.hasPrefix("/workout-sets/") {
            return try workoutResponse(method: method, path: path, request: request)
        }
        if path.hasPrefix("/mealplans/") {
            return try mealPlanResponse(method: method, path: path, request: request)
        }
        if path.hasPrefix("/health-sync/") {
            return try healthResponse(method: method, path: path, request: request)
        }
        if path.hasPrefix("/cycling/") {
            return try cyclingResponse(method: method, path: path)
        }
        return try auxiliaryResponse(method: method, path: path)
    }

    private func workoutResponse(method: String, path: String, request: URLRequest) throws -> any Encodable {
        switch (method, path) {
        case ("GET", "/workouts/today"), ("GET", "/workouts/\(Self.workoutID)"):
            return workout
        case ("PUT", "/workouts/\(Self.workoutID)/start"):
            workout.status = .inProgress
            workout.startedAt = Date()
            return workout
        case ("PUT", "/workouts/\(Self.workoutID)/complete"):
            workout.status = .completed
            workout.completedAt = Date()
            return workout
        case ("PUT", "/workouts/\(Self.workoutID)/skip"):
            workout.status = .skipped
            return workout
        case ("PUT", let route) where route.hasPrefix("/workout-sets/"):
            return try updateSet(request: request, path: route)
        default:
            throw URLError(.unsupportedURL)
        }
    }

    private func mealPlanResponse(method: String, path: String, request: URLRequest) throws -> any Encodable {
        switch (method, path) {
        case ("GET", "/mealplans/latest"), ("GET", "/mealplans/\(Self.sessionID)"):
            return mealSession
        case ("POST", "/mealplans/\(Self.sessionID)/critique"):
            return try swapMeal(request: request)
        case ("POST", "/mealplans/\(Self.sessionID)/finalize"):
            mealSession = Self.copy(mealSession, isFinalized: true)
            return FinalizeMealPlanResponse(finalized: true)
        default:
            throw URLError(.unsupportedURL)
        }
    }

    private func healthResponse(method: String, path: String, request: URLRequest) throws -> any Encodable {
        switch (method, path) {
        case ("GET", "/health-sync/hrv"):
            return Self.hrvHistory()
        case ("GET", "/health-sync/rhr"):
            return [RHRHistoryEntry]()
        case ("GET", "/health-sync/sleep"):
            return Self.sleepHistory()
        case ("GET", "/health-sync/recovery"):
            return Optional<String>.none
        case ("GET", "/health-sync/history/v1/status"):
            return Self.historyStatus()
        case ("GET", "/health-sync/history/v1/daily-movement"):
            return HealthHistoryPage(items: DailyMovementRecord.mockEntries, nextCursor: nil)
        case ("GET", "/health-sync/history/v1/workouts"):
            return HealthHistoryPage(items: ImportedWorkoutRecord.mockEntries, nextCursor: nil)
        case ("GET", "/health-sync/history/v1/measurements"):
            let type = Self.queryValue("recordType", request: request)
                .flatMap(DiscreteMeasurementType.init(rawValue:))
            let items = DiscreteMeasurementRecord.mockEntries.filter { type == nil || $0.recordType == type }
            return HealthHistoryPage(items: items, nextCursor: nil)
        case ("GET", "/health-sync/history/v1/overnight-vitals"):
            return HealthHistoryPage(items: OvernightVitalsRecord.mockEntries, nextCursor: nil)
        case ("GET", "/health-sync/history/v1/legacy-activities"):
            return LegacyActivitiesResponse(
                legacyOwnerConfigured: true,
                activities: LegacyActivityProjection.mockEntries
            )
        case ("POST", "/health-sync/history/v1/enroll"):
            return HealthHistoryEnrollment(
                generation: 1,
                reportingTimeZone: TimeZone.current.identifier,
                enabled: true,
                enrolledAt: ISO8601DateFormatter().string(from: Date())
            )
        case ("POST", "/health-sync/history/v1/disconnect"):
            return Self.historyStatus(enabled: false)
        case ("DELETE", "/health-sync/history/v1/data"):
            return HealthHistoryDeleteResult(
                deleted: 0,
                deletionPending: false,
                status: Self.historyStatus(enabled: false)
            )
        default:
            throw URLError(.unsupportedURL)
        }
    }

    private static func queryValue(_ name: String, request: URLRequest) -> String? {
        guard let url = request.url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return nil
        }
        return components.queryItems?.first(where: { $0.name == name })?.value
    }

    private static func historyStatus(enabled: Bool = true) -> HealthHistorySyncStatus {
        let today = Date()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let end = formatter.string(from: today)
        let start = formatter.string(
            from: Calendar.current.date(byAdding: .day, value: -29, to: today) ?? today
        )
        let commit = ISO8601DateFormatter().string(from: today.addingTimeInterval(-3600))
        let groups: [String: SyncGroupState] = [
            HealthHistoryGroup.dailyMovement.rawValue: SyncGroupState(
                group: .dailyMovement,
                availability: .full,
                coverageStart: start,
                coverageEnd: end,
                lastSuccessfulCommitAt: commit,
                reducerVersion: "health-history-v1",
                progress: "1 windows"
            ),
            HealthHistoryGroup.workouts.rawValue: SyncGroupState(
                group: .workouts,
                availability: .full,
                coverageStart: start,
                coverageEnd: end,
                lastSuccessfulCommitAt: commit,
                reducerVersion: "health-history-v1",
                progress: "1 windows"
            ),
            HealthHistoryGroup.measurements.rawValue: SyncGroupState(
                group: .measurements,
                availability: .partial,
                coverageStart: start,
                coverageEnd: end,
                lastSuccessfulCommitAt: commit,
                reducerVersion: "health-history-v1",
                progress: "1 windows"
            ),
            HealthHistoryGroup.overnightVitals.rawValue: SyncGroupState(
                group: .overnightVitals,
                availability: .partial,
                coverageStart: start,
                coverageEnd: end,
                lastSuccessfulCommitAt: commit,
                reducerVersion: "health-history-v1",
                progress: "1 windows"
            ),
        ]
        return HealthHistorySyncStatus(
            schemaVersion: 1,
            configured: true,
            enrolled: true,
            enabled: enabled,
            generation: 1,
            reportingTimeZone: TimeZone.current.identifier,
            lastSuccessfulCommitAt: commit,
            deletionPending: false,
            disconnectedAt: enabled ? nil : commit,
            groups: groups
        )
    }

    private func cyclingResponse(method: String, path: String) throws -> any Encodable {
        switch (method, path) {
        case ("GET", "/cycling/sync"):
            return cyclingSyncStatus
        case ("POST", "/cycling/sync"):
            let timestamp = ISO8601DateFormatter().string(from: Date())
            cyclingSyncStatus = CyclingSyncStatus(
                lastAttemptAt: timestamp,
                lastOutcome: "success",
                lastError: nil,
                lastSuccessfulImportAt: timestamp,
                historyState: "available"
            )
            return CyclingSyncResponse(
                imported: 2,
                skipped: 1,
                message: "Imported 2 activities, skipped 1 (synthetic fixture)."
            )
        default:
            throw URLError(.unsupportedURL)
        }
    }

    private func auxiliaryResponse(method: String, path: String) throws -> any Encodable {
        switch (method, path) {
        case ("GET", "/stretch-sessions/latest"), ("GET", "/meditation-sessions/latest"):
            return Optional<String>.none
        case ("GET", "/ingredients"):
            return Self.ingredients()
        case ("GET", "/recipes"):
            return Self.recipes()
        case ("GET", "/barcodes"):
            return [String]()
        case ("GET", let route) where route.hasPrefix("/calendar/"):
            return Self.calendarData()
        case ("GET", let route) where route.hasPrefix("/exercises/") && route.hasSuffix("/history"):
            return Self.exerciseHistory(path: route)
        case ("GET", let route) where route.hasPrefix("/exercises/") && route.hasSuffix("/previous-session"):
            if previousSessionFailuresRemaining > 0 {
                previousSessionFailuresRemaining -= 1
                throw URLError(.timedOut)
            }
            return Self.previousExerciseSession(path: route)
        default:
            throw URLError(.unsupportedURL)
        }
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        workout = Self.makeWorkout()
        mealSession = Self.makeMealSession()
        cyclingSyncStatus = Self.makeCyclingSyncStatus()
        previousSessionFailuresRemaining = 0
    }

    func failNextPreviousExerciseSessionRequest() {
        lock.lock()
        defer { lock.unlock() }
        previousSessionFailuresRemaining += 1
    }

    private func updateSet(request: URLRequest, path: String) throws -> WorkoutSet {
        let components = path.split(separator: "/")
        guard components.count == 3,
              components[0] == "workout-sets",
              let exerciseIndex = workout.exercises?.firstIndex(where: { exercise in
                  exercise.sets.contains(where: { $0.id == String(components[1]) })
              }),
              var exercises = workout.exercises,
              let setIndex = exercises[exerciseIndex].sets.firstIndex(where: {
                  $0.id == String(components[1])
              }) else {
            throw URLError(.unsupportedURL)
        }

        let action = String(components[2])
        let oldSet = exercises[exerciseIndex].sets[setIndex]
        let updatedSet: WorkoutSet
        switch action {
        case "log":
            // URLSession can hand URLProtocol a stream even when the client set httpBody.
            guard let data = Self.requestBody(for: request),
                  let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let reps = body["actual_reps"] as? Int,
                  let weight = body["actual_weight"] as? Double else {
                throw URLError(.cannotDecodeContentData)
            }
            updatedSet = WorkoutSet(
                id: oldSet.id,
                workoutId: oldSet.workoutId,
                exerciseId: oldSet.exerciseId,
                setNumber: oldSet.setNumber,
                targetReps: oldSet.targetReps,
                targetWeight: oldSet.targetWeight,
                actualReps: reps,
                actualWeight: weight,
                status: .completed
            )
        case "skip":
            updatedSet = Self.copy(oldSet, status: .skipped)
        case "unlog":
            updatedSet = Self.copy(oldSet, status: .pending)
        default:
            throw URLError(.unsupportedURL)
        }

        exercises[exerciseIndex].sets[setIndex] = updatedSet
        exercises[exerciseIndex].completedSets = exercises[exerciseIndex].sets
            .filter { $0.status == .completed }
            .count
        workout.exercises = exercises
        return updatedSet
    }

    private func swapMeal(request: URLRequest) throws -> CritiqueMealPlanResponse {
        struct CritiqueBody: Decodable { let critique: String }
        guard let body = Self.requestBody(for: request),
              let critique = try? JSONDecoder().decode(CritiqueBody.self, from: body).critique else {
            throw URLError(.cannotDecodeContentData)
        }

        let dayNames = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
        let normalizedCritique = critique.lowercased()
        let dayIndex = dayNames.firstIndex(where: { normalizedCritique.contains($0) })
            ?? (normalizedCritique.contains("today") ? MealPlanDateContext(instant: Date()).dayIndex : 0)
        let mealType = Self.mealType(in: normalizedCritique)
        guard mealType == .dinner else { throw URLError(.unsupportedURL) }
        let mealTrack: MealTrack = normalizedCritique.contains("brad breakfast") ? .adult : .family
        let exactIndex = mealSession.plan.firstIndex(where: {
            $0.dayIndex == dayIndex && $0.mealType == mealType && $0.mealTrack == mealTrack
        })
        let namedIndex = mealSession.plan.firstIndex(where: {
            $0.mealType == mealType && $0.mealTrack == mealTrack
                && $0.mealName.map { normalizedCritique.contains($0.lowercased()) } == true
        })
        guard let matchingIndex = exactIndex ?? namedIndex else { throw URLError(.cannotFindHost) }

        var plan = mealSession.plan
        let previousName = plan[matchingIndex].mealName ?? "the current meal"
        plan[matchingIndex] = MealPlanEntry(
            dayIndex: dayIndex,
            mealTrack: mealTrack,
            mealType: mealType,
            mealId: Self.swappedDinnerID,
            mealName: "Lentil Tomato Pasta"
        )
        let operation = CritiqueOperation(
            dayIndex: dayIndex,
            mealTrack: mealTrack,
            mealType: mealType,
            newMealId: Self.swappedDinnerID
        )
        let history = mealSession.history + [
            ConversationMessage(role: .user, content: critique),
            ConversationMessage(
                role: .assistant,
                content: "Swapped \(previousName) for Lentil Tomato Pasta.",
                operations: [operation]
            ),
        ]
        mealSession = Self.copy(
            mealSession,
            plan: plan,
            history: history,
            isFinalized: mealSession.isFinalized,
            updatedAt: Date()
        )
        return CritiqueMealPlanResponse(
            plan: plan,
            explanation: "Swapped \(previousName) for Lentil Tomato Pasta.",
            operations: [operation],
            errors: []
        )
    }

    private static func mealType(in critique: String) -> MealType {
        if critique.contains("breakfast") { return .breakfast }
        if critique.contains("lunch") { return .lunch }
        return .dinner
    }

    private static func requestBody(for request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }

        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { return nil }
            guard count > 0 else { break }
            body.append(buffer, count: count)
        }
        return body.isEmpty ? nil : body
    }

    private static func apiPath(_ path: String) -> String {
        for prefix in ["/api/dev", "/api/prod"] where path.hasPrefix(prefix) {
            return String(path.dropFirst(prefix.count)).isEmpty
                ? "/"
                : String(path.dropFirst(prefix.count))
        }
        return path
    }

    private static func encodeEnvelope(_ data: any Encodable) throws -> Data {
        struct Envelope: Encodable {
            let success = true
            let data: AnyEncodable
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(Envelope(data: AnyEncodable(data)))
    }
}

extension SyntheticFixtureStore {
    private static func makeCyclingSyncStatus() -> CyclingSyncStatus {
        CyclingSyncStatus(
            lastAttemptAt: nil,
            lastOutcome: nil,
            lastError: nil,
            lastSuccessfulImportAt: nil,
            historyState: "unknown"
        )
    }

    private static func makeWorkout() -> Workout {
        let now = Date()
        let sets = [
            WorkoutSet(
                id: "synthetic-set-1", workoutId: workoutID, exerciseId: "synthetic-bench",
                setNumber: 1, targetReps: 10, targetWeight: 135, actualReps: 10,
                actualWeight: 135, status: .completed
            ),
            WorkoutSet(
                id: "synthetic-set-2", workoutId: workoutID, exerciseId: "synthetic-bench",
                setNumber: 2, targetReps: 10, targetWeight: 135, actualReps: 8,
                actualWeight: 135, status: .completed
            ),
            WorkoutSet(
                id: "synthetic-set-3", workoutId: workoutID, exerciseId: "synthetic-bench",
                setNumber: 3, targetReps: 10, targetWeight: 135, status: .pending
            ),
            WorkoutSet(
                id: "synthetic-set-4", workoutId: workoutID, exerciseId: "synthetic-bench",
                setNumber: 4, targetReps: 10, targetWeight: 135, status: .pending
            ),
            WorkoutSet(
                id: "synthetic-set-5", workoutId: workoutID, exerciseId: "synthetic-bench",
                setNumber: 5, targetReps: 10, targetWeight: 135, status: .pending
            ),
        ]
        let exercise = WorkoutExercise(
            exerciseId: "synthetic-bench",
            exerciseName: "Bench Press",
            sets: sets,
            totalSets: sets.count,
            completedSets: 2,
            restSeconds: 12
        )
        let nextExerciseSets = (1...2).map { number in
            WorkoutSet(
                id: "synthetic-overhead-set-\(number)", workoutId: workoutID, exerciseId: "synthetic-overhead",
                setNumber: number, targetReps: 8, targetWeight: 95, status: .pending
            )
        }
        let nextExercise = WorkoutExercise(
            exerciseId: "synthetic-overhead",
            exerciseName: "Overhead Press",
            sets: nextExerciseSets,
            totalSets: nextExerciseSets.count,
            completedSets: 0,
            restSeconds: 12
        )
        return Workout(
            id: workoutID,
            mesocycleId: "synthetic-meso-1",
            planDayId: "synthetic-day-1",
            weekNumber: 2,
            scheduledDate: now,
            status: .inProgress,
            startedAt: now,
            exercises: [exercise, nextExercise],
            planDayName: "Synthetic Upper"
        )
    }

    private static func makeMealSession() -> MealPlanSession {
        let now = Date()
        let meals = [
            makeMeal(id: "synthetic-breakfast", name: "Scrambled Eggs", type: .breakfast, effort: 2),
            makeMeal(id: "synthetic-lunch", name: "Chicken Caesar Salad", type: .lunch, effort: 3),
            makeMeal(id: originalDinnerID, name: "Chickpea Curry", type: .dinner, effort: 3, prepAhead: true),
            makeMeal(id: swappedDinnerID, name: "Lentil Tomato Pasta", type: .dinner, effort: 2, prepAhead: true),
        ]
        let plan = (0..<7).flatMap { dayIndex in
            [
                MealPlanEntry(
                    dayIndex: dayIndex,
                    mealType: .breakfast,
                    mealId: "synthetic-breakfast",
                    mealName: "Scrambled Eggs"
                ),
                MealPlanEntry(
                    dayIndex: dayIndex,
                    mealType: .lunch,
                    mealId: "synthetic-lunch",
                    mealName: "Chicken Caesar Salad"
                ),
                MealPlanEntry(
                    dayIndex: dayIndex,
                    mealType: .dinner,
                    mealId: originalDinnerID,
                    mealName: "Chickpea Curry"
                ),
            ]
        }
        return MealPlanSession(
            id: sessionID,
            plan: plan,
            mealsSnapshot: meals,
            history: [],
            isFinalized: false,
            createdAt: now,
            updatedAt: now
        )
    }

    private static func makeMeal(
        id: String,
        name: String,
        type: MealType,
        effort: Int,
        prepAhead: Bool = false
    ) -> Meal {
        let now = Date()
        return Meal(
            id: id,
            name: name,
            mealType: type,
            effort: effort,
            hasRedMeat: false,
            prepAhead: prepAhead,
            createdAt: now,
            updatedAt: now
        )
    }

    private static func copy(
        _ session: MealPlanSession,
        plan: [MealPlanEntry]? = nil,
        history: [ConversationMessage]? = nil,
        isFinalized: Bool,
        updatedAt: Date? = nil
    ) -> MealPlanSession {
        MealPlanSession(
            id: session.id,
            plan: plan ?? session.plan,
            mealsSnapshot: session.mealsSnapshot,
            history: history ?? session.history,
            isFinalized: isFinalized,
            createdAt: session.createdAt,
            updatedAt: updatedAt ?? session.updatedAt
        )
    }

    private static func copy(_ set: WorkoutSet, status: SetStatus) -> WorkoutSet {
        WorkoutSet(
            id: set.id,
            workoutId: set.workoutId,
            exerciseId: set.exerciseId,
            setNumber: set.setNumber,
            targetReps: set.targetReps,
            targetWeight: set.targetWeight,
            actualReps: status == .completed ? set.actualReps : nil,
            actualWeight: status == .completed ? set.actualWeight : nil,
            status: status
        )
    }

    private static func hrvHistory() -> [HRVHistoryEntry] {
        [
            HRVHistoryEntry(id: "synthetic-hrv-1", date: dateString(offset: -1), avgMs: 42),
            HRVHistoryEntry(id: "synthetic-hrv-2", date: dateString(offset: -4), avgMs: 45),
        ]
    }

    private static func sleepHistory() -> [SleepHistoryEntry] {
        [SleepHistoryEntry(
            id: "synthetic-sleep-1",
            date: dateString(offset: -2),
            totalSleepMinutes: 406,
            coreMinutes: 230,
            deepMinutes: 76,
            remMinutes: 100,
            awakeMinutes: 32,
            sleepEfficiency: 92.7
        )]
    }

    private static func ingredients() -> [Ingredient] {
        let now = Date()
        return [
            Ingredient(
                id: "synthetic-ingredient-eggs", name: "Eggs", storeSection: "Dairy & Eggs",
                createdAt: now, updatedAt: now
            ),
            Ingredient(
                id: "synthetic-ingredient-chicken", name: "Chicken", storeSection: "Meat & Seafood",
                createdAt: now, updatedAt: now
            ),
            Ingredient(
                id: "synthetic-ingredient-chickpeas", name: "Chickpeas", storeSection: "Canned Goods",
                createdAt: now, updatedAt: now
            ),
            Ingredient(
                id: "synthetic-ingredient-lentils", name: "Lentils", storeSection: "Pasta & Grains",
                createdAt: now, updatedAt: now
            ),
        ]
    }

    private static func recipes() -> [Recipe] {
        let now = Date()
        let mealIngredients = [
            (mealID: "synthetic-breakfast", ingredientID: "synthetic-ingredient-eggs"),
            (mealID: "synthetic-lunch", ingredientID: "synthetic-ingredient-chicken"),
            (mealID: originalDinnerID, ingredientID: "synthetic-ingredient-chickpeas"),
            (mealID: swappedDinnerID, ingredientID: "synthetic-ingredient-lentils"),
        ]
        return mealIngredients.map { meal in
            Recipe(
                id: "synthetic-recipe-\(meal.mealID)",
                mealId: meal.mealID,
                ingredients: [RecipeIngredient(ingredientId: meal.ingredientID, quantity: 1, unit: "serving")],
                createdAt: now,
                updatedAt: now
            )
        }
    }

    private static func calendarData() -> CalendarData {
        let calendar = Calendar.current
        let now = Date()
        let start = calendar.dateInterval(of: .month, for: now)?.start ?? now
        let end = calendar.dateInterval(of: .month, for: now)?.end ?? now
        return CalendarData(startDate: dateString(for: start), endDate: dateString(for: end), days: [:])
    }

    private static func exerciseHistory(path: String) -> ExerciseHistory {
        let components = path.split(separator: "/")
        let exerciseId = components.count > 2 ? String(components[1]) : "synthetic-bench"
        return ExerciseHistory(
            exerciseId: exerciseId,
            exerciseName: "Bench Press",
            entries: [],
            personalRecord: nil
        )
    }

    private static func previousExerciseSession(path: String) -> PreviousExerciseSession {
        let components = path.split(separator: "/")
        let exerciseId = components.count > 1 ? String(components[1]) : "synthetic-bench"
        let now = Date()
        let previousDate = Calendar.current.date(byAdding: .day, value: -1, to: now) ?? now
        return PreviousExerciseSession(
            exerciseId: exerciseId,
            workoutId: "synthetic-previous-workout",
            completedAt: previousDate,
            scheduledDate: previousDate,
            sets: [
                PreviousExerciseSet(setNumber: 1, status: .completed, actualWeight: 130.5, actualReps: 10),
                PreviousExerciseSet(setNumber: 2, status: .skipped, actualWeight: nil, actualReps: nil),
                PreviousExerciseSet(setNumber: 3, status: .completed, actualWeight: 132.5, actualReps: 8),
            ]
        )
    }

    private static func dateString(offset: Int) -> String {
        let date = Calendar.current.date(byAdding: .day, value: offset, to: Date()) ?? Date()
        return dateString(for: date)
    }

    private static func dateString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar.current
        formatter.timeZone = Calendar.current.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

private struct AnyEncodable: Encodable {
    private let value: any Encodable

    init(_ value: any Encodable) {
        self.value = value
    }

    func encode(to encoder: Encoder) throws {
        try value.encode(to: encoder)
    }
}
