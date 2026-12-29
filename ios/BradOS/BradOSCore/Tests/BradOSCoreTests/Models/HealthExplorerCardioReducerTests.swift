import Foundation
import Testing
@testable import BradOSCore

@Suite("Health cardio reducers")
struct HealthExplorerCardioReducerTests {
    @Test("movement aggregates average covered days and preserve gaps and known zeros")
    func movementAggregation() {
        let window = healthWindow(.oneWeek, endingOn: "2026-12-29")
        let status = healthStatus(groups: healthFullGroups(window, groups: [.dailyMovement]))
        let records = [
            daily("2026-12-23", steps: 1000, walk: 10, coverage: .full),
            daily("2026-12-24", steps: 0, walk: 0, coverage: .full),
            daily("2026-12-25", steps: nil, walk: nil, coverage: .none),
            daily("2026-12-26", steps: 3000, walk: 25, coverage: .partial),
            daily("2026-12-28", steps: 5000, walk: 40, coverage: .full),
            daily("2026-12-29", steps: 2000, walk: 20, coverage: .full),
        ]
        let snapshot = healthSnapshot(
            window: window,
            status: status,
            dailyMovement: records,
            sourceStates: [.dailyMovement: .available]
        )

        let cardio = HealthExplorerCardioReducer.reduce(snapshot)
        #expect(cardio.steps.summary.aggregateValue == 2200)
        #expect(cardio.steps.summary.latest?.value == 2000)
        #expect(cardio.steps.summary.aggregateLabel == "Average per covered day")
        #expect(cardio.steps.summary.state == .partial)
        #expect(cardio.steps.summary.coverage.coveredDayCount == 5)
        #expect(cardio.steps.summary.coverage.requestedDayCount == 7)
        #expect(cardio.steps.summary.comparison == nil)
        #expect(cardio.walkingMinutes.summary.aggregateValue == 19)
        #expect(cardio.coverage.source(.dailyMovement)?.state == .partial)
        #expect(cardio.coverage.source(.dailyMovement)?.note?.contains("5 of 7") == true)

        let zeroRecords = (0..<7).map { offset in
            daily("2026-12-\(String(format: "%02d", 23 + offset))", steps: 0, walk: 0, coverage: .full)
        }
        let zeroSnapshot = healthSnapshot(
            window: window,
            status: status,
            dailyMovement: zeroRecords,
            sourceStates: [.dailyMovement: .available]
        )
        let zero = HealthExplorerCardioReducer.reduce(zeroSnapshot)
        #expect(zero.steps.summary.state == .knownZero)
        #expect(zero.steps.summary.aggregateValue == 0)
        #expect(zero.walkingMinutes.summary.state == .knownZero)
    }

    @Test("daily movement comparison requires comparable coverage in the preceding period")
    func movementComparisonCoverage() {
        let window = healthWindow(.oneWeek, endingOn: "2026-12-29")
        let status = healthStatus(groups: healthFullGroups(window, groups: [.dailyMovement]))
        let previous = (0..<7).map { offset in
            daily("2026-12-\(String(format: "%02d", 16 + offset))", steps: 1000, walk: 10, coverage: .full)
        }
        let current = (0..<7).map { offset in
            daily("2026-12-\(String(format: "%02d", 23 + offset))", steps: 2000, walk: 20, coverage: .full)
        }
        let comparable = healthSnapshot(
            window: window,
            status: status,
            dailyMovement: previous + current,
            sourceStates: [.dailyMovement: .available]
        )
        let steps = HealthExplorerCardioReducer.reduce(comparable).steps
        #expect(steps.summary.comparison?.kind == .priorPeriod)
        #expect(steps.summary.comparison?.absoluteDifference == 1000)
        #expect(steps.summary.comparison?.percentDifference == 100)

        let sparsePrevious = healthSnapshot(
            window: window,
            status: status,
            dailyMovement: [previous[0], previous[1]] + current,
            sourceStates: [.dailyMovement: .available]
        )
        #expect(HealthExplorerCardioReducer.reduce(sparsePrevious).steps.summary.comparison == nil)
    }

    @Test("movement chart buckets disclose weekly average semantics and break missing weeks")
    func movementBucketing() {
        let samples = [
            sample(.steps, date: "2026-01-05", value: 100),
            sample(.steps, date: "2026-01-06", value: 200),
            sample(.steps, date: "2026-01-19", value: 300),
        ]
        let bounds = HealthRangeCalendar.bounds(
            start: healthDay("2026-01-05"),
            endExclusive: healthDay("2026-01-26"),
            timeZone: healthNewYork
        )

        let points = HealthExplorerChartReducer.movementPoints(
            metricID: .steps,
            samples: samples,
            bounds: bounds,
            timeZone: healthNewYork,
            granularity: .week
        )

        #expect(points.count == 2)
        #expect(points[0].value == 150)
        #expect(points[0].sampleCount == 2)
        #expect(points[0].unit == "steps/day")
        #expect(points[0].isPartial)
        #expect(points[1].connectsToPrevious == false)
        #expect(points[1].accessibilityLabel.contains("averaged over 1 covered day"))
    }

    @Test("heart-rate recovery preserves related workout and Apple VO2 stays separate from cycling VO2")
    func heartRateAndVO2Separation() {
        let window = healthWindow(.oneWeek, endingOn: "2026-12-29")
        let status = healthStatus(
            groups: healthFullGroups(window, groups: [.measurements, .workouts])
        )
        let snapshot = healthSnapshot(
            window: window,
            status: status,
            workouts: [
                healthWorkout(
                    sampleId: "run-1",
                    type: .running,
                    startAt: "2026-12-28T17:00:00.000Z",
                    durationSeconds: 1800
                ),
            ],
            measurements: [
                healthMeasurement(
                    type: .heartRateRecoveryOneMinute,
                    sampleId: "hrr-1",
                    startAt: "2026-12-28T17:35:00.000Z",
                    sourceName: "Apple Watch",
                    value: 24,
                    workoutSampleId: "run-1"
                ),
                healthMeasurement(
                    type: .vo2Max,
                    sampleId: "vo2-1",
                    startAt: "2026-12-28T17:40:00.000Z",
                    sourceName: "Apple Watch",
                    value: 43.2,
                    vo2MaxMethod: "Watch Exercise"
                ),
            ],
            cyclingVO2Max: [
                HealthCyclingVO2MaxRecord(
                    id: "cycling-1",
                    date: "2026-12-28T12:00:00.000Z",
                    value: 51.2,
                    method: "ftp_derived",
                    sourcePower: 250,
                    sourceWeight: 75
                ),
            ],
            sourceStates: [
                .measurements: .available,
                .workouts: .available,
                .cyclingVO2Max: .available,
            ]
        )

        let cardio = HealthExplorerCardioReducer.reduce(snapshot)
        let recovery = cardio.heartRateRecovery.summary.latest
        #expect(recovery?.value == 24)
        #expect(recovery?.relatedWorkoutSampleID == "run-1")
        #expect(recovery?.relatedWorkoutTitle?.contains("Run") == true)
        #expect(cardio.cardioFitness.summary.latest?.value == 43.2)
        #expect(cardio.cardioFitness.summary.latest?.method == "Watch Exercise")
        #expect(cardio.cyclingVO2Max.summary.latest?.value == 51.2)
        #expect(cardio.cyclingVO2Max.summary.latest?.isDerived == true)
        #expect(cardio.cardioFitness.summary.metricID != cardio.cyclingVO2Max.summary.metricID)
        #expect(cardio.cyclingVO2Max.summary.note?.contains("separate") == true)
    }

    private func daily(
        _ date: String,
        steps: Int?,
        walk: Double?,
        coverage: HealthCoverageState
    ) -> DailyMovementRecord {
        DailyMovementRecord(
            date: date,
            reportingTimeZone: healthNewYork.identifier,
            steps: steps,
            walkingMinutes: walk,
            coverage: coverage,
            reducerVersion: "health-history-v1",
            computedAt: "2026-12-29T12:00:00.000Z"
        )
    }

    private func sample(
        _ metricID: HealthMetricID,
        date: String,
        value: Double
    ) -> HealthMetricSample {
        HealthMetricSample(
            id: "\(metricID.rawValue)-\(date)",
            metricID: metricID,
            date: healthDay(date),
            value: value
        )
    }
}
