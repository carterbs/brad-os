import Foundation
import BradOSCore

struct TrainingSummary: Codable {
    let current: Int
    let best: Int
    let completed: Int
    let resolved: Int
    let percent: Int?
    let pending: Int
    let todayCredit: Int
    let today: String
    let timeZone: String
    let delayed: Bool
    var paused: Int? = nil

    var label: String {
        if current == 0 { return "Training streak" }
        return current == 1 ? "1 session in a row" : "\(current) sessions in a row"
    }

    var note: String {
        if delayed { return "Sync delayed" }
        if pending > 0 { return "\(pending) pending" }
        if current == 0 { return "0 sessions" }
        return todayCredit > 0 ? "+\(todayCredit) today" : ""
    }
}

struct TrainingCalendar: Codable {
    let summary: TrainingSummary
    let entries: [TrainingEntry]
    let weekly: [String: [String: Int]]
    let monthly: [String: [String: Int]]
}

enum TrainingKind: String, Codable, CaseIterable {
    case lift, ride, stretch, meditation
}

struct TrainingEntry: Identifiable, Codable {
    let id: String
    let date: String
    let time: Date?
    let minutes: Int?
    let name: String
    let kind: TrainingKind
    let status: String
    let reason: String
    let credit: Int
    let scheduledDate: String?
    var vacationPause: VacationPause? = nil
}

extension APIClient {
    func trainingSummary() async throws -> TrainingSummary {
        try await get("/training/consistency")
    }

    func trainingCalendar(from: String, to end: String) async throws -> TrainingCalendar {
        try await get("/training/calendar", queryItems: [
            URLQueryItem(name: "from", value: from), URLQueryItem(name: "to", value: end)
        ])
    }
}
