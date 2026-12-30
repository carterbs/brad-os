import Foundation
import BradOSCore

extension SyntheticFixtureStore {
    static func previousExerciseSessions(for request: URLRequest) throws -> [PreviousExerciseSessionResult] {
        guard let data = Self.requestBody(for: request),
              let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ids = body["exercise_ids"] as? [String],
              let excluded = body["exclude_workout_id"] as? String else {
            throw URLError(.cannotDecodeContentData)
        }
        return ids.map { id in
            let previous = Self.previousExerciseSession(exerciseId: id)
            return PreviousExerciseSessionResult(exerciseId: id, session: previous.workoutId == excluded ? nil : previous)
        }
    }

    static func previousExerciseSession(exerciseId: String) -> PreviousExerciseSession {
        let now = Date()
        let previousDate = Calendar.current.date(byAdding: .day, value: -1, to: now) ?? now
        return PreviousExerciseSession(
            exerciseId: exerciseId,
            workoutId: "synthetic-previous-workout",
            completedAt: nil,
            startedAt: previousDate,
            scheduledDate: Calendar.current.startOfDay(for: previousDate),
            sets: [
                PreviousExerciseSet(setNumber: 1, status: .completed, actualWeight: 130.5, actualReps: 10),
                PreviousExerciseSet(setNumber: 2, status: .skipped, actualWeight: nil, actualReps: nil),
                PreviousExerciseSet(setNumber: 3, status: .completed, actualWeight: 132.5, actualReps: 8),
            ]
        )
    }

    static func trainingResponse(_ path: String) -> (any Encodable)? {
        switch path {
        case "/workouts/schedule": return [Workout]()
        case "/cycling/planned-rides":
            return IntervalsPlannedRidesResponse(
                status: .connected, events: [], lastSuccessfulAt: Date(), isStale: false, message: ""
            )
        case "/training/consistency": return trainingFixture().summary
        case "/training/calendar": return trainingFixture()
        default: return nil
        }
    }

    static func trainingFixture() -> TrainingCalendar {
        let summary = TrainingSummary(
            current: 8, best: 14, completed: 15, resolved: 16, percent: 94,
            pending: 0, todayCredit: 2, today: "2026-06-18", timeZone: "America/New_York", delayed: false
        )
        var entries: [TrainingEntry] = []
        let formatter = ISO8601DateFormatter()
        func add(_ day: Int, _ kind: TrainingKind, _ name: String, _ hour: String, _ minutes: Int) {
            let date = String(format: "2026-06-%02d", day)
            let credit = kind == .lift || kind == .ride ? 1 : 0
            let planned = credit == 1 && !(day == 18 && kind == .ride)
            let status = day > 18 ? "planned" : day == 5 && kind == .ride ? "missed" : "completed"
            entries.append(TrainingEntry(
                id: date + kind.rawValue, date: date,
                time: status == "completed" ? formatter.date(from: date + "T" + hour + ":00-04:00") : nil,
                minutes: minutes, name: name, kind: kind, status: status, reason: status.capitalized,
                credit: status == "completed" ? credit : 0, scheduledDate: planned ? date : nil
            ))
        }
        for day in [1, 4, 8, 11, 15, 18, 22, 25, 29] { add(day, .lift, "Full body", "06:15", 52) }
        for day in [2, 5, 9, 12, 16, 19, 23, 26, 30] { add(day, .ride, "Tempo ride", "07:10", 45) }
        add(18, .ride, "Easy spin", "17:30", 30)
        for day in [1, 2, 4, 6, 8, 10, 11, 12, 15, 17, 18] { add(day, .stretch, "Stretching", "18:05", 12) }
        for day in [1, 3, 4, 5, 7, 8, 9, 11, 13, 14, 16, 18] { add(day, .meditation, "Meditation", "21:20", 10) }
        let dates = TrainingDates()
        var weekly: [String: [String: Int]] = [:]
        var monthly: [String: [String: Int]] = [:]
        for item in entries where item.status == "completed" {
            guard let day = dates.parse(item.date) else { continue }
            let week = dates.key(dates.start(day, .week))
            weekly[week, default: [:]][item.kind.rawValue, default: 0] += 1
            monthly["2026-06", default: [:]][item.kind.rawValue, default: 0] += 1
        }
        return TrainingCalendar(summary: summary, entries: entries, weekly: weekly, monthly: monthly)
    }
}
