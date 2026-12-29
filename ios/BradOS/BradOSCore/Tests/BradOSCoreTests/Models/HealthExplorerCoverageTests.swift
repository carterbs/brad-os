import Foundation
import Testing
@testable import BradOSCore

@Suite("Health coverage and freshness")
struct HealthExplorerCoverageTests {
    @Test("freshness marks stale data and reports backfill progress")
    func freshnessAndBackfill() {
        let window = healthWindow(.oneMonth, endingOn: "2026-12-29")
        var groups = healthFullGroups(
            window,
            groups: [.dailyMovement, .workouts],
            availability: .partial,
            progress: "Backfill 50%"
        )
        groups[HealthHistoryGroup.workouts.rawValue] = SyncGroupState(
            group: .workouts,
            availability: .full,
            coverageStart: window.current.startDay,
            coverageEnd: window.current.endDay,
            lastSuccessfulCommitAt: "2026-12-29T12:00:00.000Z",
            reducerVersion: "health-history-v1",
            progress: nil
        )
        let status = healthStatus(
            lastSuccessfulCommitAt: "2026-12-27T00:00:00.000Z",
            groups: groups
        )
        let now = healthInstant("2026-12-29T12:00:00.000Z")

        let freshness = HealthExplorerFreshnessReducer.make(
            status: status,
            accessState: .enabled,
            now: now,
            timeZone: healthNewYork
        )

        #expect(freshness.state == .stale)
        #expect(freshness.isBackfilling)
        #expect(freshness.backfillProgress == "Backfill 50%")
        #expect(freshness.coverageNotes.contains("Daily movement: partial"))
    }

    @Test("history coverage distinguishes full, partial, and unsupported groups")
    func historyCoverageStates() {
        let window = healthWindow(.oneMonth, endingOn: "2026-12-29")
        let fullStatus = healthStatus(groups: healthFullGroups(window, groups: [.dailyMovement]))
        let full = HealthExplorerCoverageReducer.historySource(
            source: .dailyMovement,
            window: window,
            status: fullStatus,
            accessState: .enabled,
            sampleCount: 10
        )
        #expect(full.state == .full)

        let partialStatus = healthStatus(groups: [
            HealthHistoryGroup.dailyMovement.rawValue: SyncGroupState(
                group: .dailyMovement,
                availability: .partial,
                coverageStart: "2026-12-01",
                coverageEnd: "2026-12-15",
                lastSuccessfulCommitAt: nil,
                reducerVersion: "health-history-v1",
                progress: nil
            ),
        ])
        let partial = HealthExplorerCoverageReducer.historySource(
            source: .dailyMovement,
            window: window,
            status: partialStatus,
            accessState: .enabled,
            sampleCount: 5
        )
        #expect(partial.state == .partial)
        #expect(partial.coveredStartDay == "2026-12-01")
        #expect(partial.coveredEndDay == "2026-12-15")
        #expect(partial.note?.contains("partial") == true)

        let unsupportedStatus = healthStatus(groups: [
            HealthHistoryGroup.dailyMovement.rawValue: SyncGroupState(
                group: .dailyMovement,
                availability: .unsupported,
                coverageStart: nil,
                coverageEnd: nil,
                lastSuccessfulCommitAt: nil,
                reducerVersion: nil,
                progress: nil
            ),
        ])
        let unsupported = HealthExplorerCoverageReducer.historySource(
            source: .dailyMovement,
            window: window,
            status: unsupportedStatus,
            accessState: .enabled,
            sampleCount: 0
        )
        #expect(unsupported.state == .none)
        #expect(unsupported.availability == .unsupported)
        #expect(unsupported.note?.contains("not supported") == true)
    }

    @Test("not enrolled state is explicit while legacy sources remain available")
    func notEnrolledCoverage() {
        let window = healthWindow(.oneMonth, endingOn: "2026-12-29")
        let status = healthStatus(
            enrolled: false,
            enabled: false,
            groups: healthFullGroups(window, groups: [.dailyMovement])
        )
        let coverage = HealthExplorerCoverageReducer.historySource(
            source: .dailyMovement,
            window: window,
            status: status,
            accessState: .notEnrolled,
            sampleCount: 10
        )

        #expect(coverage.state == .none)
        #expect(coverage.availability == HealthHistoryAvailability.none)
        #expect(coverage.note?.contains("not enrolled") == true)
    }

    @Test("legacy weight coverage discloses the 365-day bound for a leap year")
    func boundedWeightCoverage() {
        let window = healthWindow(.oneYear, endingOn: "2028-02-29")
        let coverage = HealthExplorerCoverageReducer.legacySource(
            source: .weight,
            window: window,
            dates: ["2027-03-03", "2028-02-29"],
            sampleCount: 2,
            boundedStartDay: "2027-03-02"
        )

        #expect(coverage.state == .partial)
        #expect(coverage.note?.contains("2027-03-02") == true)
        #expect(coverage.requestedStartDay == "2027-03-01")
        #expect(coverage.requestedEndDay == "2028-02-29")
    }
}
