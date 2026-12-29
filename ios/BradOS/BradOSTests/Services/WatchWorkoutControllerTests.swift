import Foundation
import Testing
import WatchConnectivity
import BradOSCore
@testable import Brad_OS

@MainActor
struct WatchWorkoutControllerTests {
    @Test func watchCanJoinAfterWorkoutStarts() throws {
        let session = TestWatchWorkoutSession()
        let defaults = try makeDefaults()
        let controller = WatchWorkoutController(defaults: defaults, session: session)
        var workout = makeWorkout()
        let originalStart = Date(timeIntervalSince1970: 1_800_000_000)
        workout.startedAt = originalStart

        controller.sendWorkoutContext(from: workout)
        workout.planDayName = "Updated workout"
        controller.sendWorkoutContext(from: workout)
        #expect(session.messages.isEmpty)

        session.activationState = .activated
        controller.watchConnectionDidChange()
        let stateData = try #require(session.applicationContext[WCMessageKey.applicationState] as? Data)
        let state = try JSONDecoder().decode(WorkoutApplicationContext.self, from: stateData)
        #expect(state.workoutElapsedState?.isActive == true)

        session.isReachable = true
        controller.watchConnectionDidChange()
        let contextData = try #require(session.messages.compactMap { $0[WCMessageKey.workoutContext] as? Data }.last)
        let context = try JSONDecoder().decode(WatchWorkoutContext.self, from: contextData)
        #expect(context.workoutId == workout.id)
        #expect(context.dayName == "Updated workout")
        let startMessage = try #require(session.messages.last { $0["command"] as? String == "start" })
        let elapsedData = try #require(startMessage["workoutElapsedState"] as? Data)
        let elapsedState = try JSONDecoder().decode(WorkoutElapsedState.self, from: elapsedData)
        #expect(startMessage["workoutId"] as? String == workout.id)
        #expect(elapsedState.workoutId == workout.id)
        #expect(elapsedState.startedAt == originalStart)
        #expect(elapsedState.isActive)
    }

    @Test func reconnectDoesNotRestartACompletedWorkout() throws {
        let session = TestWatchWorkoutSession()
        let controller = WatchWorkoutController(defaults: try makeDefaults(), session: session)
        var workout = makeWorkout()

        controller.sendWorkoutContext(from: workout)
        workout.status = .completed
        controller.sendWorkoutElapsedState(from: workout)

        session.activationState = .activated
        session.isReachable = true
        controller.watchConnectionDidChange()

        #expect(session.messages.allSatisfy { $0["command"] == nil && $0[WCMessageKey.workoutContext] == nil })
        let stateData = try #require(session.applicationContext[WCMessageKey.applicationState] as? Data)
        let state = try JSONDecoder().decode(WorkoutApplicationContext.self, from: stateData)
        #expect(state.workoutElapsedState?.status == .ended)
    }

    @Test func watchCompletionRequiresEveryExerciseToBeFinished() async throws {
        let session = TestWatchWorkoutSession()
        let controller = WatchWorkoutController(defaults: try makeDefaults(), session: session)
        let api = MockAPIClient()
        var workout = makeWorkout()
        workout.exercises = [
            exercise(id: "bench", status: .completed),
            exercise(id: "row", status: .pending)
        ]
        controller.sendWorkoutContext(from: workout)
        api.mockWorkout = workout

        let earlyReply = await controller.workoutCompletionReply(for: workout.id, apiClient: api)
        #expect(earlyReply["success"] as? Bool == false)
        #expect(api.mockWorkout?.status == .inProgress)

        workout.exercises?[1] = exercise(id: "row", status: .completed)
        api.mockWorkout = workout
        #expect(controller.beginSetWrite(workoutId: workout.id, itemId: "row-set"))
        let inFlightReply = await controller.workoutCompletionReply(for: workout.id, apiClient: api)
        #expect(inFlightReply["success"] as? Bool == false)
        #expect(api.mockWorkout?.status == .inProgress)
        controller.endSetWrite(workoutId: workout.id, itemId: "row-set")

        let reply = await controller.workoutCompletionReply(for: workout.id, apiClient: api)
        #expect(reply["success"] as? Bool == true)
        #expect(api.mockWorkout?.status == .completed)
        #expect(controller.completedWorkout?.id == workout.id)
        let stateData = try #require(reply[WCMessageKey.applicationState] as? Data)
        let state = try JSONDecoder().decode(WorkoutApplicationContext.self, from: stateData)
        #expect(state.workoutElapsedState?.status == .ended)
    }

    @Test func failedWatchCompletionLeavesTheWorkoutActiveForRetry() async throws {
        let controller = WatchWorkoutController(defaults: try makeDefaults(), session: TestWatchWorkoutSession())
        let api = MockAPIClient()
        var workout = makeWorkout()
        workout.exercises = [exercise(id: "bench", status: .completed)]
        controller.sendWorkoutContext(from: workout)
        api.mockWorkout = workout
        api.shouldFail = true

        let failedReply = await controller.workoutCompletionReply(for: workout.id, apiClient: api)
        #expect(failedReply["success"] as? Bool == false)
        #expect(api.mockWorkout?.status == .inProgress)
        #expect(controller.completedWorkout == nil)

        api.shouldFail = false
        let retry = await controller.workoutCompletionReply(for: workout.id, apiClient: api)
        #expect(retry["success"] as? Bool == true)
        let duplicate = await controller.workoutCompletionReply(for: workout.id, apiClient: api)
        #expect(duplicate["success"] as? Bool == true)
    }

    private func exercise(id: String, status: SetStatus) -> WorkoutExercise {
        let set = WorkoutSet(
            id: "\(id)-set",
            workoutId: "workout",
            exerciseId: id,
            setNumber: 1,
            targetReps: 10,
            targetWeight: 100,
            status: status
        )
        return WorkoutExercise(
            exerciseId: id,
            exerciseName: id,
            sets: [set],
            totalSets: 1,
            completedSets: status == .completed ? 1 : 0,
            restSeconds: 90
        )
    }

    private func makeWorkout() -> Workout {
        Workout(
            id: "workout",
            mesocycleId: "mesocycle",
            planDayId: "plan-day",
            weekNumber: 1,
            scheduledDate: Date(),
            status: .inProgress,
            startedAt: Date(),
            planDayName: "Upper"
        )
    }

    private func makeDefaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: UUID().uuidString))
    }
}

@MainActor
private final class TestWatchWorkoutSession: WatchWorkoutSession {
    var activationState = WCSessionActivationState.notActivated
    var isReachable = false
    let isPaired = true
    let isWatchAppInstalled = true
    var messages: [[String: Any]] = []
    var applicationContext: [String: Any] = [:]

    func sendMessage(
        _ message: [String: Any],
        replyHandler: (([String: Any]) -> Void)?,
        errorHandler: ((Error) -> Void)?
    ) {
        messages.append(message)
        replyHandler?(["success": true])
    }

    func updateApplicationContext(_ applicationContext: [String: Any]) throws {
        self.applicationContext = applicationContext
    }

    func queueWorkoutCommand(_ message: [String: Any]) {}
}
