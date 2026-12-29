import Foundation
import Testing
@testable import Brad_OS

@Suite("Training calendar vacation presentation")
struct TrainingCalendarVacationTests {
    @Test("paused plans use neutral copy and never imply a streak miss")
    func pausedPlanCopyIsNeutral() {
        let entry = trainingEntry(
            id: "paused-lift",
            status: "paused",
            reason: "Vacation mode",
            credit: 0
        )

        #expect(entry.isPaused)
        #expect(entry.accessibilityStatus == "paused for vacation")
        #expect(TrainingDayDetailPresentation.effect(for: [entry]) == "Vacation · no streak effect")
        #expect(TrainingDayDetailPresentation.subtitle(for: entry) == "Paused for vacation")
        #expect(TrainingDaySymbolState(entries: [entry]) == .paused(hasActual: false))
    }

    @Test("a real completion remains visible alongside a neutral paused plan")
    func actualActivityRemainsVisibleWithPausedPlan() {
        let paused = trainingEntry(
            id: "paused-ride",
            kind: .ride,
            status: "paused",
            reason: "Vacation mode",
            credit: 0,
            scheduledDate: "2027-01-18"
        )
        let actual = trainingEntry(
            id: "actual-ride",
            kind: .ride,
            status: "completed",
            reason: "Extra ride",
            credit: 1
        )

        #expect(TrainingDaySymbolState(entries: [paused, actual]) == .paused(hasActual: true))
        #expect(TrainingDayDetailPresentation.effect(for: [paused, actual]) == "+1 to streak")
        #expect(TrainingDayDetailPresentation.subtitle(for: paused) == "Paused for vacation")
        #expect(TrainingDayDetailPresentation.subtitle(for: actual) == "Extra ride")
    }

    @Test("paused status decodes as a neutral training entry")
    func pausedStatusDecodes() throws {
        let payload = """
        {
          "id": "paused-lift",
          "date": "2027-01-18",
          "name": "Push Day",
          "kind": "lift",
          "status": "paused",
          "reason": "Vacation mode",
          "credit": 0,
          "scheduledDate": "2027-01-18"
        }
        """

        let entry = try JSONDecoder().decode(TrainingEntry.self, from: Data(payload.utf8))

        #expect(entry.isPaused)
        #expect(entry.credit == 0)
        #expect(entry.scheduledDate == "2027-01-18")
    }
}

private func trainingEntry(
    id: String,
    kind: TrainingKind = .lift,
    status: String,
    reason: String,
    credit: Int,
    scheduledDate: String? = nil
) -> TrainingEntry {
    TrainingEntry(
        id: id,
        date: scheduledDate ?? "2027-01-18",
        time: nil,
        minutes: nil,
        name: kind == .lift ? "Push Day" : "Endurance Ride",
        kind: kind,
        status: status,
        reason: reason,
        credit: credit,
        scheduledDate: scheduledDate
    )
}
