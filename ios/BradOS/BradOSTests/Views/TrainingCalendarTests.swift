import Foundation
import Testing
@testable import Brad_OS

@Suite("Training calendar")
struct TrainingCalendarTests {
    @Test func localCalendarKeepsMondayColumnsAndLeapDay() throws {
        let dates = TrainingDates()
        let leap = try #require(dates.parse("2024-02-29"))
        #expect(dates.key(dates.start(leap, .week)) == "2024-02-26")
        #expect(dates.key(dates.start(leap, .month)) == "2024-02-01")
        #expect(dates.key(dates.end(leap, .month)) == "2024-02-29")
        #expect(dates.key(dates.start(leap, .half)) == "2023-09-01")
        #expect(dates.key(dates.start(leap, .quarter)) == "2023-12-04")
    }

    @Test func creditsAndPendingComeFromServer() throws {
        let payload = """
        {"current":8,"best":14,"completed":14,"resolved":15,"percent":93,"pending":1,
        "todayCredit":0,"today":"2026-06-20","timeZone":"America/New_York","delayed":false}
        """
        let data = try JSONDecoder().decode(TrainingSummary.self, from: Data(payload.utf8))
        #expect(data.label == "8 sessions in a row")
        #expect(data.note == "1 pending")
        #expect(data.percent == 93)
    }
}
