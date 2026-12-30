import Foundation
import Testing
import WatchConnectivity
@testable import Brad_OS
import BradOSCore

@MainActor
@Suite("Phone equipment cue projection")
struct EquipmentSetupWatchProjectionTests {
    @Test("active workout context carries the current one-line cue and updates on change")
    func contextCarriesAndUpdatesCue() throws {
        let session = EquipmentWatchTestSession()
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let controller = WatchWorkoutController(defaults: defaults, session: session)
        session.activationState = .activated
        session.isReachable = false
        let workout = makeWorkout(exerciseId: "bench")

        controller.updateEquipmentCues(
            ["bench": "Arcadia · low mark"],
            forWorkoutId: workout.id
        )
        controller.sendWorkoutContext(from: workout)
        session.isReachable = true
        controller.watchConnectionDidChange()

        #expect(try latestContext(in: session)?.exercises.first?.equipmentCue == "Arcadia · low mark")

        controller.updateEquipmentCues(
            ["bench": "Nighthawk · flat"],
            forWorkoutId: workout.id
        )

        #expect(try latestContext(in: session)?.exercises.first?.equipmentCue == "Nighthawk · flat")
    }

    @Test("exercises without a setup omit the cue field")
    func noSetupOmitsCue() throws {
        let session = EquipmentWatchTestSession()
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let controller = WatchWorkoutController(defaults: defaults, session: session)
        session.activationState = .activated
        session.isReachable = true
        let workout = makeWorkout(exerciseId: "row")

        controller.sendWorkoutContext(from: workout)

        let context = try #require(try latestContext(in: session))
        #expect(context.exercises.first?.equipmentCue == nil)
    }

    @Test("old Watch payloads decode without the cue and legacy Watch ignores the new key")
    func backwardsCompatibleCoding() throws {
        let oldJSON = """
        {
            "exerciseId": "bench",
            "name": "Cable Row",
            "totalSets": 1,
            "completedSets": 0,
            "sets": [{"setId": "set-1", "targetReps": 8, "targetWeight": 100, "status": "pending"}]
        }
        """.data(using: .utf8)!
        let oldExercise = try JSONDecoder().decode(WatchExerciseInfo.self, from: oldJSON)
        #expect(oldExercise.equipmentCue == nil)

        let newExercise = WatchExerciseInfo(
            exerciseId: "bench",
            name: "Cable Row",
            totalSets: 1,
            completedSets: 0,
            sets: [],
            equipmentCue: "Arcadia · low mark"
        )
        let encoded = try JSONEncoder().encode(newExercise)
        let legacy = try JSONDecoder().decode(LegacyWatchExerciseInfo.self, from: encoded)
        #expect(legacy.exerciseId == "bench")
        #expect(legacy.name == "Cable Row")
    }

    private func makeWorkout(exerciseId: String) -> Workout {
        let set = WorkoutSet(
            id: "set-1",
            workoutId: "workout-1",
            exerciseId: exerciseId,
            setNumber: 1,
            targetReps: 8,
            targetWeight: 100,
            actualReps: nil,
            actualWeight: nil,
            status: .pending
        )
        return Workout(
            id: "workout-1",
            mesocycleId: "meso-1",
            planDayId: "day-1",
            weekNumber: 1,
            scheduledDate: Date(timeIntervalSince1970: 1_800_000_000),
            status: .inProgress,
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            exercises: [
                WorkoutExercise(
                    exerciseId: exerciseId,
                    exerciseName: "Cable Row",
                    sets: [set],
                    totalSets: 1,
                    completedSets: 0,
                    restSeconds: 90
                )
            ],
            planDayName: "Upper"
        )
    }

    private func latestContext(in session: EquipmentWatchTestSession) throws -> WatchWorkoutContext? {
        guard let data = session.messages.compactMap({ $0[WCMessageKey.workoutContext] as? Data }).last else {
            return nil
        }
        return try JSONDecoder().decode(WatchWorkoutContext.self, from: data)
    }
}

@MainActor
private final class EquipmentWatchTestSession: WatchWorkoutSession {
    var activationState = WCSessionActivationState.notActivated
    var isReachable = false
    let isPaired = true
    let isWatchAppInstalled = true
    var messages: [[String: Any]] = []

    func sendMessage(
        _ message: [String: Any],
        replyHandler: (([String: Any]) -> Void)?,
        errorHandler: ((Error) -> Void)?
    ) {
        messages.append(message)
        replyHandler?(["success": true])
    }

    func updateApplicationContext(_ applicationContext: [String: Any]) throws {}
    func queueWorkoutCommand(_ message: [String: Any]) {}
}

private struct LegacyWatchExerciseInfo: Decodable {
    let exerciseId: String
    let name: String
    let totalSets: Int
    let completedSets: Int
}
