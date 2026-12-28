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
        #expect(session.messages.contains { $0["command"] as? String == "start" })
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
