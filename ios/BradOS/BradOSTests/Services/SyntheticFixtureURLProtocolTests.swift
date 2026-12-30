import Foundation
import os
import Testing
import BradOSCore
@testable import Brad_OS

@Suite("Synthetic API fixtures", .serialized)
struct SyntheticFixtureURLProtocolTests {
    private func makeClient() -> APIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SyntheticFixtureURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let apiConfiguration = APIConfiguration.resolveDefault(
            environment: ["BRAD_OS_API_URL": "https://brad-os.web.app/api/prod"],
            isPhysicalDevice: true,
            syntheticQAEnabled: true
        )
        return APIClient(configuration: apiConfiguration, session: session)
    }

    @Test("Today and workout detail decode the same partial lift")
    func workoutEndpointsShareFixtureState() async throws {
        SyntheticFixtureStore.shared.reset()
        let client = makeClient()

        let today = try #require(try await client.getTodaysWorkout())
        let detail = try await client.getWorkout(id: today.id)
        let todaySets = try #require(today.exercises?.first?.sets)
        let detailSets = try #require(detail.exercises?.first?.sets)
        let exercises = try #require(today.exercises)

        #expect(today.id == SyntheticFixtureStore.workoutID)
        #expect(detail.id == today.id)
        #expect(today.status == .inProgress)
        #expect(todaySets.map(\.status) == [.completed, .completed, .pending, .pending, .pending])
        #expect(exercises.map(\.exerciseName) == ["Bench Press", "Overhead Press"])
        #expect(exercises[1].sets.map(\.status) == [.pending, .pending])
        #expect(detailSets.map(\.id) == todaySets.map(\.id))
        #expect(detailSets.map(\.status) == todaySets.map(\.status))
    }

    @Test("previous-session API returns actuals, dates and skipped positions")
    func previousSessionAPIUsesSyntheticExerciseFixture() async throws {
        SyntheticFixtureStore.shared.reset()
        let client = makeClient()
        let session = try #require(
            try await client.getPreviousExerciseSession(
                id: "synthetic-bench",
                excludingWorkoutId: SyntheticFixtureStore.workoutID
            )
        )

        #expect(session.exerciseId == "synthetic-bench")
        #expect(session.workoutId == "synthetic-previous-workout")
        #expect(session.completedAt == nil)
        #expect(session.startedAt != nil)
        #expect(session.sessionDate == session.startedAt)
        #expect(session.sets.map(\.setNumber) == [1, 2, 3])
        #expect(session.set(forNumber: 1)?.comparisonText == "130.5 × 10")
        #expect(session.set(forNumber: 2)?.comparisonText == "Skipped")
        #expect(session.set(forNumber: 3)?.comparisonText == "132.5 × 8")
    }

    @Test("one workout comparison request returns all distinct exercises and excludes the current workout")
    func previousSessionsBatchFixture() async throws {
        SyntheticFixtureStore.shared.reset()
        let client = makeClient()
        let ids = ["synthetic-bench", "synthetic-row", "synthetic-bench"]
        let results = try await client.getPreviousExerciseSessions(ids: ids, excludingWorkoutId: "current")
        #expect(results.map(\.exerciseId) == ["synthetic-bench", "synthetic-row"])
        #expect(results.compactMap(\.session).map(\.exerciseId) == ["synthetic-bench", "synthetic-row"])
        #expect(results.first?.session?.latestRecordedSet?.actualWeight == 132.5)
        let empty = try await client.getPreviousExerciseSessions(ids: ids, excludingWorkoutId: "synthetic-previous-workout")
        #expect(empty.count == 2)
        #expect(empty.allSatisfy { $0.session == nil })
    }

    @Test("previous-session refresh failure stays a failed API read")
    func previousSessionFixtureCanFailForRecoveryChecks() async throws {
        SyntheticFixtureStore.shared.reset()
        SyntheticFixtureStore.shared.failNextPreviousExerciseSessionRequest()
        let client = makeClient()

        do {
            _ = try await client.getPreviousExerciseSession(
                id: "synthetic-bench",
                excludingWorkoutId: SyntheticFixtureStore.workoutID
            )
            Issue.record("The synthetic previous-session failure unexpectedly succeeded")
        } catch let error as APIError {
            #expect(error.isNetworkError)
        }
    }

    @Test("logging a set refreshes Today and workout detail from shared state")
    func loggingSetUpdatesSharedWorkoutReads() async throws {
        SyntheticFixtureStore.shared.reset()
        let client = makeClient()
        _ = try #require(try await client.getTodaysWorkout())

        let logged = try await client.logSet(id: "synthetic-set-3", actualReps: 9, actualWeight: 142.5)
        #expect(logged.actualReps == 9)
        #expect(logged.actualWeight == 142.5)

        let today = try #require(try await client.getTodaysWorkout())
        let detail = try await client.getWorkout(id: today.id)
        let todaySets = try #require(today.exercises?.first?.sets)
        let detailSets = try #require(detail.exercises?.first?.sets)

        #expect(today.id == SyntheticFixtureStore.workoutID)
        #expect(detail.id == today.id)
        #expect(todaySets.map(\.status) == [.completed, .completed, .completed, .pending, .pending])
        #expect(todaySets.map(\.actualReps) == [10, 8, 9, nil, nil])
        #expect(todaySets.first(where: { $0.id == logged.id }) == logged)
        #expect(detailSets.first(where: { $0.id == logged.id }) == logged)
        #expect(detailSets.map(\.status) == todaySets.map(\.status))
    }

    @Test("out-of-order set logs and completion remain stateful through shared reads")
    func outOfOrderSetLoggingAndCompletion() async throws {
        SyntheticFixtureStore.shared.reset()
        let client = makeClient()

        let unloggedSecond = try await client.unlogSet(id: "synthetic-set-2")
        #expect(unloggedSecond.status == .pending)
        let afterUnlogSecond = try await client.getWorkout(id: SyntheticFixtureStore.workoutID)
        let unlogSecondBench = try benchSets(in: afterUnlogSecond)
        #expect(unlogSecondBench.map(\.status) == [.completed, .pending, .pending, .pending, .pending])
        #expect(unlogSecondBench.first(where: { $0.status == .pending })?.id == "synthetic-set-2")

        let loggedSecond = try await client.logSet(
            id: "synthetic-set-2",
            actualReps: 9,
            actualWeight: 137.5
        )
        #expect(loggedSecond.status == .completed)
        #expect(loggedSecond.actualReps == 9)
        #expect(loggedSecond.actualWeight == 137.5)
        let afterLogSecond = try await client.getWorkout(id: SyntheticFixtureStore.workoutID)
        let loggedSecondBench = try benchSets(in: afterLogSecond)
        #expect(loggedSecondBench.map(\.status) == [.completed, .completed, .pending, .pending, .pending])
        #expect(loggedSecondBench.first(where: { $0.status == .pending })?.id == "synthetic-set-3")

        let unloggedFirst = try await client.unlogSet(id: "synthetic-set-1")
        #expect(unloggedFirst.status == .pending)
        let afterUnlogFirst = try await client.getWorkout(id: SyntheticFixtureStore.workoutID)
        let unlogFirstBench = try benchSets(in: afterUnlogFirst)
        #expect(unlogFirstBench.map(\.status) == [.pending, .completed, .pending, .pending, .pending])
        #expect(unlogFirstBench.first(where: { $0.status == .pending })?.id == "synthetic-set-1")

        let loggedFirst = try await client.logSet(
            id: "synthetic-set-1",
            actualReps: 11,
            actualWeight: 140
        )
        #expect(loggedFirst.status == .completed)
        let afterLogFirst = try await client.getWorkout(id: SyntheticFixtureStore.workoutID)
        let confirmedBench = try #require(
            afterLogFirst.exercises?.first(where: { $0.exerciseId == "synthetic-bench" })
        )
        #expect(afterLogFirst.id == SyntheticFixtureStore.workoutID)
        #expect(confirmedBench.sets.map(\.status) == [.completed, .completed, .pending, .pending, .pending])
        #expect(confirmedBench.sets.map(\.actualReps) == [11, 9, nil, nil, nil])
        #expect(confirmedBench.sets.first(where: { $0.status == .pending })?.id == "synthetic-set-3")
        #expect(confirmedBench.restSeconds == 12)
        #expect(!afterLogFirst.hasFinishedSets)

        for (setID, reps, weight) in [
            ("synthetic-set-3", 10, 135.0),
            ("synthetic-set-4", 10, 135.0),
            ("synthetic-set-5", 10, 135.0),
            ("synthetic-overhead-set-1", 8, 95.0),
            ("synthetic-overhead-set-2", 8, 95.0),
        ] {
            let logged = try await client.logSet(id: setID, actualReps: reps, actualWeight: weight)
            #expect(logged.status == .completed)
        }

        let readyToComplete = try await client.getWorkout(id: SyntheticFixtureStore.workoutID)
        #expect(readyToComplete.status == .inProgress)
        #expect(readyToComplete.hasFinishedSets)

        let completed = try await client.completeWorkout(id: SyntheticFixtureStore.workoutID)
        #expect(completed.status == .completed)
        #expect(completed.completedAt != nil)
        let today = try #require(try await client.getTodaysWorkout())
        #expect(today.id == SyntheticFixtureStore.workoutID)
        #expect(today.status == .completed)
        #expect(today.hasFinishedSets)
    }

    @Test("the fixture reads both inline and streamed workout updates", arguments: [false, true])
    func workoutRequestBodies(streamed: Bool) async throws {
        SyntheticFixtureStore.shared.reset()
        let url = try #require(URL(string: "https://synthetic.invalid/api/dev/workout-sets/synthetic-set-3/log"))
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        let body = Data(#"{"actual_reps":7,"actual_weight":117.5}"#.utf8)
        if streamed {
            request.httpBodyStream = InputStream(data: body)
        } else {
            request.httpBody = body
        }
        _ = try SyntheticFixtureStore.shared.response(for: request)
        let workout = try await makeClient().getWorkout(id: SyntheticFixtureStore.workoutID)
        let set = try #require(workout.exercises?.first?.sets.first(where: { $0.id == "synthetic-set-3" }))
        #expect(set.actualReps == 7)
        #expect(set.actualWeight == 117.5)
    }

    @Test("a meal swap is shared by session and latest-plan reads")
    func mealSwapUpdatesBothReads() async throws {
        SyntheticFixtureStore.shared.reset()
        let client = makeClient()
        let todayIndex = MealPlanDateContext(instant: Date()).dayIndex
        let before = try #require(try await client.getLatestMealPlanSession())

        let response = try await client.critiqueMealPlan(
            sessionId: before.id,
            critique: "Swap today's dinner (Chickpea Curry) for something different."
        )
        let session = try await client.getMealPlanSession(id: before.id)
        let latest = try #require(try await client.getLatestMealPlanSession())
        let selectedSlot = session.plan.first {
            $0.dayIndex == todayIndex && $0.mealTrack == .family && $0.mealType == .dinner
        }

        #expect(response.operations.count == 1)
        #expect(selectedSlot?.mealId == SyntheticFixtureStore.swappedDinnerID)
        #expect(selectedSlot?.mealName == "Lentil Tomato Pasta")
        #expect(latest.plan == session.plan)
        #expect(latest.history.count == 2)
    }

    @Test("queued Monday dinner critique updates the selected slot")
    func queuedDinnerCritiqueUpdatesSelectedSlot() async throws {
        SyntheticFixtureStore.shared.reset()
        let client = makeClient()
        let session = try #require(try await client.getLatestMealPlanSession())

        let response = try await client.critiqueMealPlan(
            sessionId: session.id,
            critique: "Swap Monday dinner (Chickpea Curry) for something different."
        )
        let mondayDinner = response.plan.first {
            $0.dayIndex == 0 && $0.mealTrack == .family && $0.mealType == .dinner
        }

        #expect(response.operations.count == 1)
        #expect(mondayDinner?.mealId == SyntheticFixtureStore.swappedDinnerID)
        #expect(mondayDinner?.mealName == "Lentil Tomato Pasta")
    }

    @Test("meal recipes resolve every original and swapped fixture slot")
    func mealRecipesResolveFixtureIngredients() async throws {
        SyntheticFixtureStore.shared.reset()
        let client = makeClient()
        let ingredients = try await client.getIngredients()
        let recipes = try await client.getRecipes()
        let ingredientIDs = Set(ingredients.map(\.id))

        #expect(Set(recipes.map(\.mealId)) == Set([
            "synthetic-breakfast",
            "synthetic-lunch",
            SyntheticFixtureStore.originalDinnerID,
            SyntheticFixtureStore.swappedDinnerID,
        ]))
        #expect(recipes.allSatisfy { !$0.ingredients.isEmpty })
        #expect(recipes.flatMap(\.ingredients).allSatisfy { ingredientIDs.contains($0.ingredientId) })
    }

    @Test("health fixtures preserve date gaps and an empty metric")
    func sparseHealthHistoryDecodes() async throws {
        SyntheticFixtureStore.shared.reset()
        let client = makeClient()

        let hrv = try await client.getHRVHistory(days: 30)
        let rhr = try await client.getRHRHistory(days: 30)
        let sleep = try await client.getSleepHistory(days: 30)
        let formatter = DateFormatter()
        formatter.calendar = Calendar.current
        formatter.timeZone = Calendar.current.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let hrvDates = hrv.compactMap { formatter.date(from: $0.date) }.sorted()
        let missingDays = hrvDates.count == 2
            ? Calendar.current.dateComponents([.day], from: hrvDates[0], to: hrvDates[1]).day
            : nil

        #expect(hrv.count == 2)
        #expect(missingDays == 3)
        #expect(rhr.isEmpty)
        #expect(sleep.count == 1)
        #expect(sleep[0].totalSleepMinutes == 406)
    }

    @Test("history fixtures use App Check-only fixture transport and decode without owner credentials")
    func healthHistoryFixturesUseNoOwnerCredential() async throws {
        SyntheticFixtureStore.shared.reset()
        let client = makeClient()

        let status = try await client.getHealthHistoryStatus()
        #expect(status.configured)
        #expect(status.enrolled)
        #expect(status.enabled)
        let movement = try await client.getHealthHistoryDailyMovement(
            start: nil,
            end: nil,
            cursor: nil,
            limit: 50
        )
        #expect(!movement.items.isEmpty)
        let legacy = try await client.getHealthHistoryLegacyActivities(
            start: "2020-01-01",
            end: "2099-12-31"
        )
        #expect(legacy.legacyOwnerConfigured)
        #expect(!legacy.activities.isEmpty)
    }

    @Test("Strava sync fixtures return and retain synthetic import status")
    func cyclingSyncUpdatesSyntheticStatus() async throws {
        SyntheticFixtureStore.shared.reset()
        let client = makeClient()

        let initial = try await client.getCyclingSyncStatus()
        #expect(initial.lastAttemptAt == nil)
        #expect(initial.lastOutcome == nil)
        #expect(initial.lastError == nil)
        #expect(initial.lastSuccessfulImportAt == nil)
        #expect(initial.historyState == "unknown")

        let response = try await client.syncCyclingActivities()
        let refreshed = try await client.getCyclingSyncStatus()

        #expect(response.imported == 2)
        #expect(response.skipped == 1)
        #expect(response.message == "Imported 2 activities, skipped 1 (synthetic fixture).")
        #expect(refreshed.lastAttemptAt != nil)
        #expect(refreshed.lastOutcome == "success")
        #expect(refreshed.lastError == nil)
        #expect(refreshed.lastSuccessfulImportAt == refreshed.lastAttemptAt)
        #expect(refreshed.historyState == "available")
    }

    @Test("the test host honors the embedded simulator mode")
    func embeddedSimulatorMode() throws {
        let mode = try #require(Bundle.main.object(forInfoDictionaryKey: "SyntheticQAMode") as? String)
        #expect(mode == "YES" || mode == "NO")
        #if DEBUG && targetEnvironment(simulator)
        #expect(SyntheticQAConfiguration.isEnabled == (mode == "YES"))
        #else
        #expect(!SyntheticQAConfiguration.isEnabled)
        #endif
    }

    @Test("synthetic configuration ignores hosted URL overrides")
    func syntheticConfigurationCannotBeRedirected() {
        let configuration = APIConfiguration.resolveDefault(
            environment: ["BRAD_OS_API_URL": "https://brad-os.web.app/api/prod"],
            isPhysicalDevice: true,
            syntheticQAEnabled: true
        )

        #expect(configuration.baseURL.host == "synthetic.invalid")
        #expect(configuration.baseURL.path == "/api/dev")
    }

    @Test("unsupported routes fail locally and fixture state resets")
    func fixtureFailsClosedAndResets() async throws {
        SyntheticFixtureStore.shared.reset()
        let client = makeClient()

        do {
            let _: [String] = try await client.get("/unsupported")
            Issue.record("Unsupported synthetic request unexpectedly succeeded")
        } catch let error as APIError {
            #expect(error.isNetworkError)
        }

        _ = try await client.critiqueMealPlan(
            sessionId: SyntheticFixtureStore.sessionID,
            critique: "Swap today's dinner for something different."
        )
        SyntheticFixtureStore.shared.reset()
        let restored = try #require(try await client.getLatestMealPlanSession())
        let todayIndex = MealPlanDateContext(instant: Date()).dayIndex
        let originalDinner = restored.plan.first {
            $0.dayIndex == todayIndex && $0.mealType == .dinner
        }

        #expect(originalDinner?.mealId == SyntheticFixtureStore.originalDinnerID)
        #expect(restored.history.isEmpty)
    }

    private func benchSets(in workout: Workout) throws -> [WorkoutSet] {
        let exercise = try #require(workout.exercises?.first(where: {
            $0.exerciseId == "synthetic-bench"
        }))
        return exercise.sets
    }
}

@Suite("Workout comparison transport", .serialized)
struct WorkoutComparisonTransportTests {
    private func makeClient(
        handler: @escaping (URLRequest) throws -> (Int, Data)
    ) throws -> APIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.setHandler(forPathPrefix: "/comparisons/exercises/") { request in
            let (status, data) = try handler(request)
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            return (response, data)
        }
        let url = try #require(URL(string: "http://test.local/comparisons"))
        return APIClient(configuration: .init(baseURL: url), session: URLSession(configuration: configuration))
    }

    @Test("one POST per 100 distinct exercise IDs, with explicit null for an exercise without history")
    func batchesDeduplicatedIDs() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [[String]]())
        let client = try makeClient { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/comparisons/exercises/previous-sessions")
            let body = try #require(SyntheticFixtureStore.requestBody(for: request))
            let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(object["exclude_workout_id"] as? String == "current")
            let ids = try #require(object["exercise_ids"] as? [String])
            requests.withLock { $0.append(ids) }
            let rows: [[String: Any]] = ids.map { ["exercise_id": $0, "session": NSNull()] }
            return (200, try JSONSerialization.data(withJSONObject: ["success": true, "data": rows]))
        }
        let ids = (0...100).map { "exercise-\($0)" }
        let empty = try await client.getPreviousExerciseSessions(ids: [], excludingWorkoutId: "current")
        #expect(empty.isEmpty)
        let rows = try await client.getPreviousExerciseSessions(ids: ids + ids, excludingWorkoutId: "current")
        #expect(requests.withLock { $0.map(\.count) } == [100, 1])
        #expect(rows.map(\.exerciseId) == ids)
        #expect(rows.allSatisfy { $0.session == nil })
    }

    @Test("an old server receives only previous-session reads and one failed exercise leaves other results intact")
    func legacyServer() async throws {
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let client = try makeClient { request in
            let url = try #require(request.url)
            requests.withLock { $0.append(url.path) }
            if request.httpMethod == "POST" { return (404, Data()) }
            #expect(request.httpMethod == "GET")
            #expect(url.path.hasSuffix("/previous-session"))
            #expect(url.query == "exclude_workout_id=current")
            if url.path.contains("/broken/") { return (503, Data()) }
            return (200, Data(#"{"success":true,"data":null}"#.utf8))
        }
        let ids = ["a", "b", "broken", "c", "d", "e"]
        let rows = try await client.getPreviousExerciseSessions(ids: ids + ids, excludingWorkoutId: "current")
        #expect(rows.map(\.exerciseId) == ["a", "b", "c", "d", "e"])
        #expect(requests.withLock { $0.count } == 7)
    }

    @Test("a failed batch does not fan out on a server error")
    func serverError() async throws {
        let client = try makeClient { request in
            #expect(request.httpMethod == "POST")
            return (503, Data())
        }
        await #expect(throws: APIError.self) {
            _ = try await client.getPreviousExerciseSessions(ids: ["a", "b"], excludingWorkoutId: "current")
        }
    }
}
