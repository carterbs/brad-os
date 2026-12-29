import Foundation
import Testing
@testable import BradOSCore

@Suite("Health body reducers")
struct HealthExplorerBodyReducerTests {
    @Test("direct lean mass wins over derived lean mass for the same weigh-in")
    func directLeanPrecedence() {
        let direct = healthMeasurement(
            type: .leanBodyMassKg,
            sampleId: "direct",
            startAt: "2026-12-28T17:00:00.000Z",
            value: 64.2
        )
        let derived = healthMeasurement(
            type: .leanBodyMassKg,
            sampleId: "derived",
            startAt: "2026-12-28T17:00:30.000Z",
            value: 63.9,
            derived: true,
            pairedWeightSampleId: "weight-1"
        )

        let reduced = HealthExplorerBodyReducer.directLeanPrecedence([derived, direct])

        #expect(reduced.count == 1)
        #expect(reduced.first?.sampleId == "direct")
        #expect(reduced.first?.context?.derived == false)
    }

    @Test("weight change compares equal preceding periods and preserves fractional precision")
    func weightPriorComparison() {
        let window = healthWindow(.oneWeek, endingOn: "2026-12-29")
        let snapshot = healthSnapshot(
            window: window,
            weight: [
                HealthWeightRecord(id: "prev", date: "2026-12-22", weightLbs: 181.2, source: "healthkit"),
                HealthWeightRecord(id: "current", date: "2026-12-29", weightLbs: 180.4, source: "healthkit"),
            ],
            sourceStates: [.weight: .available]
        )

        let weight = HealthExplorerBodyReducer.reduce(snapshot).weight
        #expect(weight.summary.latest?.value == 180.4)
        #expect(weight.summary.latest?.date == healthDay("2026-12-29"))
        #expect(weight.comparison?.kind == .priorPeriod)
        #expect(abs((weight.comparison?.absoluteDifference ?? 0) + 0.8) < 0.0001)
        #expect(weight.summary.precision == 1)
    }

    @Test("one-year leap coverage is bounded to 365 days and prior weight comparison is omitted")
    func leapYearWeightCoverage() {
        let window = healthWindow(.oneYear, endingOn: "2028-02-29")
        let boundary = HealthExplorerBodyReducer.weightBoundary(window: window)
        #expect(boundary.isBounded)
        #expect(boundary.availableStartDay == "2027-03-02")

        let snapshot = healthSnapshot(
            window: window,
            weight: [
                HealthWeightRecord(id: "prev", date: "2026-03-01", weightLbs: 185, source: "healthkit"),
                HealthWeightRecord(id: "current", date: "2027-03-03", weightLbs: 180, source: "healthkit"),
            ],
            sourceStates: [.weight: .available]
        )

        let body = HealthExplorerBodyReducer.reduce(snapshot)
        #expect(body.weight.coverage.state == .partial)
        #expect(body.weight.summary.state == .partial)
        #expect(body.weight.comparison == nil)
        #expect(body.weight.summary.note?.contains("365 days") == true)
        #expect(body.weight.summary.coverage.note?.contains("365 days") == true)
    }

    @Test("body composition breakdown uses compatible measurements from one weigh-in")
    func sameWeighInComposition() {
        let window = healthWindow(.oneWeek, endingOn: "2026-12-29")
        let status = healthStatus(
            groups: healthFullGroups(window, groups: [.measurements])
        )
        let snapshot = healthSnapshot(
            window: window,
            status: status,
            measurements: [
                healthMeasurement(
                    type: .bodyFatPercentage,
                    sampleId: "fat-1",
                    startAt: "2026-12-28T17:00:00.000Z",
                    sourceName: "Smart Scale",
                    value: 20.0
                ),
                healthMeasurement(
                    type: .leanBodyMassKg,
                    sampleId: "lean-1",
                    startAt: "2026-12-28T17:00:30.000Z",
                    sourceName: "Smart Scale",
                    value: 64.2
                ),
            ],
            weight: [
                HealthWeightRecord(id: "w1", date: "2026-12-28", weightLbs: 180, source: "healthkit"),
            ],
            sourceStates: [.measurements: .available, .weight: .available]
        )

        let body = HealthExplorerBodyReducer.reduce(snapshot)
        let composition = body.composition
        #expect(composition?.date == healthInstant("2026-12-28T17:00:00.000Z"))
        #expect(composition?.weightLbs == 180)
        #expect(composition?.bodyFatPercentage == 20)
        #expect(composition?.leanMassKg == 64.2)
        #expect(composition?.isLeanMassDerived == false)
        #expect(composition?.sourceLabel == "Smart Scale")
    }

    @Test("composition is omitted when weight, body fat, and lean mass are not from the same weigh-in")
    func incompatibleCompositionOmitted() {
        let window = healthWindow(.oneWeek, endingOn: "2026-12-29")
        let status = healthStatus(
            groups: healthFullGroups(window, groups: [.measurements])
        )
        let snapshot = healthSnapshot(
            window: window,
            status: status,
            measurements: [
                healthMeasurement(
                    type: .bodyFatPercentage,
                    sampleId: "fat-1",
                    startAt: "2026-12-28T17:00:00.000Z",
                    sourceName: "Smart Scale",
                    value: 20.0
                ),
                healthMeasurement(
                    type: .leanBodyMassKg,
                    sampleId: "lean-2",
                    startAt: "2026-12-27T17:00:00.000Z",
                    sourceName: "Smart Scale",
                    value: 64.2
                ),
            ],
            weight: [
                HealthWeightRecord(id: "w1", date: "2026-12-26", weightLbs: 180, source: "healthkit"),
            ],
            sourceStates: [.measurements: .available, .weight: .available]
        )

        let body = HealthExplorerBodyReducer.reduce(snapshot)
        #expect(body.composition == nil)
        #expect(body.notes.contains { $0.contains("No compatible same-day weigh-in") })
    }

    @Test("derived lean mass is labeled and direct lean mass provenance is distinct")
    func leanMassProvenance() {
        let window = healthWindow(.oneWeek, endingOn: "2026-12-29")
        let status = healthStatus(
            groups: healthFullGroups(window, groups: [.measurements])
        )
        let derivedSnapshot = healthSnapshot(
            window: window,
            status: status,
            measurements: [
                healthMeasurement(
                    type: .leanBodyMassKg,
                    sampleId: "derived",
                    startAt: "2026-12-28T17:00:00.000Z",
                    sourceName: "Smart Scale",
                    value: 63.8,
                    derived: true,
                    pairedWeightSampleId: "weight-1"
                ),
            ],
            sourceStates: [.measurements: .available]
        )

        let derived = HealthExplorerBodyReducer.reduce(derivedSnapshot).leanMass
        #expect(derived.summary.latest?.isDerived == true)
        #expect(derived.provenance.derivation?.contains("Derived") == true)
        #expect(derived.samples.first?.method?.contains("Derived") == true)

        let directSnapshot = healthSnapshot(
            window: window,
            status: status,
            measurements: [
                healthMeasurement(
                    type: .leanBodyMassKg,
                    sampleId: "direct",
                    startAt: "2026-12-28T17:00:00.000Z",
                    sourceName: "Smart Scale",
                    value: 64.2
                ),
            ],
            sourceStates: [.measurements: .available]
        )
        let direct = HealthExplorerBodyReducer.reduce(directSnapshot).leanMass
        #expect(direct.summary.latest?.isDerived == false)
        #expect(direct.samples.first?.method?.contains("Direct") == true)
    }
}
