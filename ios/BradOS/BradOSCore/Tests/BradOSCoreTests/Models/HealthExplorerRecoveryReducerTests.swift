import Foundation
import Testing
@testable import BradOSCore

@Suite("Health recovery reducers")
struct HealthExplorerRecoveryReducerTests {
    @Test("HRV uses the stored baseline and prior-period fallback only when supported")
    func hrvBaselineAndFallback() {
        let window = healthWindow(.oneWeek, endingOn: "2026-12-29")
        let status = healthStatus(lastSuccessfulCommitAt: "2026-12-29T12:00:00.000Z")
        let baseline = HealthRecoveryBaseline(hrvMedian: 42, hrvStdDev: 10, rhrMedian: 58)
        let snapshot = healthSnapshot(
            window: window,
            status: status,
            hrv: [
                HRVHistoryEntry(id: "prev", date: "2026-12-20", avgMs: 40),
                HRVHistoryEntry(id: "a", date: "2026-12-28", avgMs: 45),
                HRVHistoryEntry(id: "b", date: "2026-12-29", avgMs: 48),
            ],
            recoveryBaseline: baseline,
            sourceStates: [.hrv: .available, .restingHeartRate: .available]
        )

        let hrv = HealthExplorerRecoveryReducer.reduce(snapshot).hrv
        #expect(hrv.summary.latest?.value == 48)
        #expect(hrv.summary.latest?.date == healthDay("2026-12-29"))
        #expect(hrv.baseline?.value == 42)
        #expect(hrv.baseline?.difference == 6)
        #expect(hrv.comparison?.kind == .baseline)
        #expect(hrv.comparison?.referenceValue == 42)
        #expect(hrv.comparison?.absoluteDifference == 6)

        let withoutBaseline = HealthExplorerRecoveryReducer.reduce(
            healthSnapshot(
                window: window,
                status: status,
                hrv: [
                    HRVHistoryEntry(id: "prev", date: "2026-12-20", avgMs: 40),
                    HRVHistoryEntry(id: "b", date: "2026-12-29", avgMs: 48),
                ],
                sourceStates: [.hrv: .available]
            )
        ).hrv
        #expect(withoutBaseline.baseline == nil)
        #expect(withoutBaseline.comparison?.kind == .priorPeriod)
        #expect(withoutBaseline.comparison?.absoluteDifference == 8)

        let noPrior = HealthExplorerRecoveryReducer.reduce(
            healthSnapshot(
                window: window,
                status: status,
                hrv: [HRVHistoryEntry(id: "b", date: "2026-12-29", avgMs: 48)],
                sourceStates: [.hrv: .available]
            )
        ).hrv
        #expect(noPrior.comparison == nil)
    }

    @Test("sleep average excludes incomplete nights and remains separate from last night")
    func sleepAverageAndLastNight() {
        let window = healthWindow(.oneWeek, endingOn: "2026-12-29")
        let snapshot = healthSnapshot(
            window: window,
            status: healthStatus(lastSuccessfulCommitAt: "2026-12-29T12:00:00.000Z"),
            sleep: [
                SleepHistoryEntry(id: "s1", date: "2026-12-23", totalSleepMinutes: 420, coreMinutes: 230, deepMinutes: 90, remMinutes: 100, awakeMinutes: 15, sleepEfficiency: 95),
                SleepHistoryEntry(id: "s2", date: "2026-12-24", totalSleepMinutes: 420, coreMinutes: 220, deepMinutes: 90, remMinutes: 110, awakeMinutes: 20, sleepEfficiency: 94),
                SleepHistoryEntry(id: "s3", date: "2026-12-25", totalSleepMinutes: 0, coreMinutes: 0, deepMinutes: 0, remMinutes: 0, awakeMinutes: 0, sleepEfficiency: 0),
                SleepHistoryEntry(id: "s4", date: "2026-12-29", totalSleepMinutes: 480, coreMinutes: 250, deepMinutes: 100, remMinutes: 130, awakeMinutes: 10, sleepEfficiency: 96),
            ],
            sourceStates: [.sleep: .available]
        )

        let recovery = HealthExplorerRecoveryReducer.reduce(snapshot)
        #expect(abs((recovery.averageSleepHours ?? 0) - 440.0 / 60.0) < 0.001)
        #expect(recovery.averageSleepNightCount == 3)
        #expect(recovery.lastNight?.totalSleepMinutes == 480)
        #expect(recovery.sleepNights.count == 4)
        #expect(recovery.sleepNights.first?.dateString == "2026-12-29")
        #expect(recovery.sleepNights.first { $0.dateString == "2026-12-25" }?.isComplete == false)
        #expect(recovery.notes.contains { $0.contains("incomplete") })
        #expect(recovery.sleep.summary.latest?.value == 8)
    }

    @Test("wrist temperature requires seven prior compatible nights before showing a deviation")
    func wristTemperatureBaselineEligibility() {
        let window = healthWindow(.oneWeek, endingOn: "2026-12-29")
        let priorTemps = [35.5, 35.6, 35.7, 35.8, 35.9, 36.0, 36.1]
        let priorDates = [
            "2026-12-22", "2026-12-23", "2026-12-24", "2026-12-25",
            "2026-12-26", "2026-12-27", "2026-12-28",
        ]
        var records = zip(priorDates, priorTemps).map { pair in
            healthOvernight(wakeDate: pair.0, respiratory: 14.5, wristCelsius: pair.1)
        }
        records.append(healthOvernight(wakeDate: "2026-12-29", respiratory: 14.2, wristCelsius: 36.0))
        let snapshot = healthSnapshot(
            window: window,
            overnightVitals: records,
            sourceStates: [.overnightVitals: .available]
        )

        let wrist = HealthExplorerRecoveryReducer.reduce(snapshot).wristTemperature
        #expect(wrist.summary.latest?.value == 36.0)
        #expect(wrist.summary.latest?.date == healthDay("2026-12-29"))
        #expect(abs((wrist.baseline?.value ?? 0) - 35.8) < 0.0001)
        #expect(abs((wrist.baseline?.difference ?? 0) - 0.2) < 0.0001)
        #expect(abs((wrist.supplementary.first?.value ?? 0) - 0.2) < 0.0001)
        #expect(wrist.comparison?.kind == .baseline)

        let insufficientSnapshot = healthSnapshot(
            window: window,
            overnightVitals: Array(records.dropFirst()),
            sourceStates: [.overnightVitals: .available]
        )
        let insufficient = HealthExplorerRecoveryReducer.reduce(insufficientSnapshot).wristTemperature
        #expect(insufficient.summary.latest?.value == 36.0)
        #expect(insufficient.baseline == nil)
        #expect(insufficient.supplementary.isEmpty)
        #expect(insufficient.summary.note?.contains("absolute reading") == true)

        let wrongRevision = records.map {
            healthOvernight(
                wakeDate: $0.wakeDate,
                respiratory: $0.respiratoryRateMedianBreathsPerMin,
                wristCelsius: $0.wristTemperatureCelsius,
                deviceRevision: $0.wakeDate == "2026-12-29"
                    ? "watch-synthetic-rev"
                    : "watch-synthetic-2"
            )
        }
        let incompatible = HealthExplorerRecoveryReducer.reduce(
            healthSnapshot(
                window: window,
                overnightVitals: wrongRevision,
                sourceStates: [.overnightVitals: .available]
            )
        ).wristTemperature
        #expect(incompatible.baseline == nil)
        #expect(incompatible.summary.latest?.value == 36.0)
    }

    @Test("respiratory rate uses the wake date and nightly imported median")
    func respiratoryWakeDate() {
        let window = healthWindow(.oneWeek, endingOn: "2026-12-29")
        let snapshot = healthSnapshot(
            window: window,
            overnightVitals: [
                healthOvernight(wakeDate: "2026-12-28", respiratory: 14.4, wristCelsius: nil),
                healthOvernight(wakeDate: "2026-12-29", respiratory: 14.8, wristCelsius: nil),
            ],
            sourceStates: [.overnightVitals: .available]
        )

        let respiratory = HealthExplorerRecoveryReducer.reduce(snapshot).respiratoryRate
        #expect(respiratory.summary.latest?.value == 14.8)
        #expect(respiratory.summary.latest?.date == healthDay("2026-12-29"))
        #expect(respiratory.summary.unit == "breaths/min")
        #expect(respiratory.samples.map(\.value) == [14.8, 14.4])
    }
}
