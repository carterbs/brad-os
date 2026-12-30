import Foundation
import Testing
@testable import BradOSCore

@Suite("Health history reconciliation")
struct HealthHistoryReconciliationTests {
    private func activity(
        _ id: String,
        start: String,
        kind: String = "ride",
        end: String? = nil,
        external: Int? = nil
    ) -> LegacyActivityProjection {
        LegacyActivityProjection(
            id: id, kind: kind, provider: kind == "ride" ? "strava" : "brados",
            name: id, startAt: start, endAt: end, durationMinutes: 60, distanceMeters: nil,
            stravaId: external, sourceIdentities: external.map { ["strava": String($0)] }
        )
    }

    private func workout(
        _ id: String,
        start: String,
        end: String,
        type: WorkoutActivityType = .cycling,
        external: String? = nil
    ) -> ImportedWorkoutRecord {
        ImportedWorkoutRecord(
            sampleId: id, activityType: type, startAt: start, endAt: end,
            durationSeconds: 3_600, distanceMeters: nil, environment: .indoor,
            sourceBundle: nil, sourceName: nil, externalId: external, canonicalMatch: nil,
            reducerVersion: "v1", computedAt: end
        )
    }

    @Test("Matching a season of rides stays within a generous regression budget")
    func seasonOfRides() throws {
        let anchor = try #require(HealthHistoryDates.parseInstant("2026-01-01T00:00:00Z"))
        var legacy: [LegacyActivityProjection] = []
        var imported: [ImportedWorkoutRecord] = []
        for index in 0..<64 {
            let date = anchor.addingTimeInterval(Double(index) * 86_400)
            let start = HealthHistoryDates.instantString(from: date)
            let end = HealthHistoryDates.instantString(from: date.addingTimeInterval(3_600))
            legacy.append(activity("ride-\(index)", start: start, end: end))
            imported.append(workout("sample-\(index)", start: start, end: end))
        }

        let clock = ContinuousClock()
        let began = clock.now
        let result = HealthHistoryReconciliation.reconcile(legacy: legacy, imported: imported, timeZone: .gmt)
        let elapsed = began.duration(to: clock.now)
        #expect(result.count == legacy.count)
        #expect(result.allSatisfy { $0.isMatched && $0.matchConfidence == "medium" })
        #expect(result.first?.healthSampleId == "sample-63")
        #expect(elapsed < .seconds(1))
    }

    @Test("Lift matching uses local days across the DST boundary and respects midnight")
    func localDayMatching() throws {
        let zone = try #require(TimeZone(identifier: "America/New_York"))
        let legacy = [
            activity("after-midnight", start: "2026-03-08T05:02:00Z", kind: "lift"),
            activity("after-transition", start: "2026-03-08T03:03:00.000-04:00", kind: "lift"),
        ]
        let imported = [
            workout("prior-day", start: "2026-03-08T04:52:00Z", end: "2026-03-08T05:02:00Z", type: .strength),
            workout("transition", start: "2026-03-08T01:55:00-05:00", end: "2026-03-08T07:04:00Z", type: .strength),
        ]
        let result = HealthHistoryReconciliation.reconcile(legacy: legacy, imported: imported, timeZone: zone)
        #expect(result.count == 3)
        #expect(result.filter(\.isMatched).map(\.canonicalId) == ["after-transition"])
        #expect(result.allSatisfy { !$0.isAmbiguous })
    }

    @Test("External identity wins when a date is malformed and duplicate ID fields agree")
    func identityAndInvalidDates() throws {
        let start = "2026-03-08T17:00:00Z"
        let result = HealthHistoryReconciliation.reconcile(
            legacy: [activity("bad-date", start: "invalid", external: 12)],
            imported: [
                workout("canonical", start: start, end: "invalid", external: "12"),
                workout("bad-date", start: "invalid", end: "invalid")
            ],
            timeZone: .gmt
        )
        #expect(result.count == 2)
        #expect(result.first?.isMatched == true)
        #expect(result.first?.date == HealthHistoryDates.parseInstant(start))
        #expect(result.last?.date == Date(timeIntervalSince1970: 0))
    }

    @Test("Missing ride end falls back to duration and retains cross-day ambiguity")
    func crossDayAmbiguity() {
        let result = HealthHistoryReconciliation.reconcile(
            legacy: [
                activity("before-midnight", start: "2026-02-11T23:20:00Z"),
                activity("after-midnight", start: "2026-02-12T00:05:00Z"),
            ],
            imported: [workout("overlapping", start: "2026-02-12T00:10:00Z", end: "2026-02-12T01:10:00Z")],
            timeZone: .gmt
        )
        #expect(result.count == 3)
        #expect(result.allSatisfy { $0.isAmbiguous && !$0.isMatched })
    }

    @Test("Rides retain inclusive ten-minute endpoint tolerance and old starts with overlapping intervals")
    func rideWindowBoundaries() {
        let result = HealthHistoryReconciliation.reconcile(
            legacy: [
                activity("ride-1", start: "2026-04-01T11:00:00Z", end: "2026-04-01T11:02:00Z"),
                activity("ride-2", start: "2026-05-01T00:00:00Z"),
            ],
            imported: [
                workout("long", start: "2026-04-30T22:00:00Z", end: "2026-05-01T00:12:00Z"),
                workout("outside", start: "2026-04-01T11:10:00.001Z", end: "2026-04-01T12:10:00Z"),
                workout("boundary", start: "2026-04-01T11:10:00Z", end: "2026-04-01T12:10:00Z"),
            ],
            timeZone: .gmt
        )
        #expect(result.count == 3)
        #expect(result.filter(\.isMatched).map(\.healthSampleId) == ["long", "boundary"])
        #expect(result.allSatisfy { !$0.isAmbiguous })
    }

    @Test("A cancelled load stops reconciliation without publishing partial activities")
    func cancelledLoad() async {
        let record = activity("ride", start: "2026-11-01")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try HealthHistoryReconciliation.reconcileCancellable(
                legacy: [record], imported: [], timeZone: .gmt
            )
        }
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @Test("Date parsing and day strings honor each time zone across concurrent calls")
    func timeZones() async throws {
        let newYork = try #require(TimeZone(identifier: "America/New_York"))
        let date = try #require(HealthHistoryDates.parseInstant("2026-11-01T03:30:00.125Z"))
        #expect(HealthHistoryDates.instantString(from: date) == "2026-11-01T03:30:00.125Z")
        await withTaskGroup(of: Bool.self) { group in
            for index in 0..<40 {
                let zone: TimeZone = index.isMultiple(of: 2) ? .gmt : newYork
                let day = index.isMultiple(of: 2) ? "2026-11-01" : "2026-10-31"
                group.addTask {
                    HealthHistoryDates.dayString(from: date, timeZone: zone) == day
                        && HealthHistoryDates.parseDay(day, timeZone: zone)
                            == HealthHistoryDates.startOfDay(for: date, timeZone: zone)
                        && HealthHistoryDates.parseInstant("2026-11-01T03:30:00.125Z") == date
                }
            }
            for await correct in group { #expect(correct) }
        }
    }
}
