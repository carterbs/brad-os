import Testing
import Foundation
@testable import BradOSCore

@Suite("RecoveryData")
struct RecoveryDataTests {

    // MARK: - RecoveryState

    @Test("RecoveryState displayName returns correct strings")
    func recoveryStateDisplayName() {
        #expect(RecoveryState.ready.displayName == "Ready")
        #expect(RecoveryState.moderate.displayName == "Moderate")
        #expect(RecoveryState.recover.displayName == "Recover")
    }

    @Test("RecoveryState raw values are correct for Codable")
    func recoveryStateRawValues() {
        #expect(RecoveryState.ready.rawValue == "ready")
        #expect(RecoveryState.moderate.rawValue == "moderate")
        #expect(RecoveryState.recover.rawValue == "recover")
    }

    @Test("RecoveryState CaseIterable has 3 cases")
    func recoveryStateCaseIterable() {
        #expect(RecoveryState.allCases.count == 3)
    }

    // MARK: - Approved Score Model

    @Test("calculate applies the approved baseline, RHR, and sleep formula")
    func calculateApprovedFormula() {
        let baseline = makeBaseline(hrvMedian: 40, hrvSpread: 10, rhrMedian: 60)
        let sleep = makeSleep(hours: 7.5)
        let result = RecoveryData.calculate(
            date: Date(),
            hrvMs: 50,
            hrvBaseline: baseline,
            rhrBpm: 55,
            sleepMetrics: sleep
        )

        // 75 + (z=1 -> +10) + (RHR -5 -> +12.5 clamped to +6) + sleep +1 = 92
        #expect(result.score == 92)
        #expect(result.state == .ready)
        #expect(abs(result.hrvVsBaseline - 25) < 0.0001)
        #expect(abs(result.rhrVsBaseline - -5) < 0.0001)
        #expect(abs(result.sleepHours - 7.5) < 0.0001)
    }

    @Test("HRV adjustment is asymmetric and clamped")
    func calculateHRVClamps() {
        let baseline = makeBaseline(hrvMedian: 40, hrvSpread: 2, rhrMedian: 60)
        let high = RecoveryData.calculate(
            date: Date(),
            hrvMs: 60,
            hrvBaseline: baseline,
            rhrBpm: 60,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(high.score == 91) // 75 + 16

        let low = RecoveryData.calculate(
            date: Date(),
            hrvMs: 20,
            hrvBaseline: baseline,
            rhrBpm: 60,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(low.score == 30) // 75 - 45
        #expect(low.state == .recover)
    }

    @Test("RHR adjustment is clamped to positive and negative limits")
    func calculateRHRClamps() {
        let baseline = makeBaseline(hrvMedian: 40, hrvSpread: 10, rhrMedian: 60)
        let low = RecoveryData.calculate(
            date: Date(),
            hrvMs: 40,
            hrvBaseline: baseline,
            rhrBpm: 50,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(low.score == 81) // 75 + 6

        let high = RecoveryData.calculate(
            date: Date(),
            hrvMs: 40,
            hrvBaseline: baseline,
            rhrBpm: 80,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(high.score == 45) // 75 - 30
        #expect(high.state == .recover)
    }

    @Test("sleep adjustment follows the piecewise formula and missing sleep is neutral")
    func calculateSleepAdjustment() {
        let baseline = makeBaseline(hrvMedian: 40, hrvSpread: 10, rhrMedian: 60)
        let cases: [(Double?, Int)] = [
            (nil, 75),
            (0, 75),
            (7, 75),
            (6.5, 71),
            (6, 67),
            (5, 59),
            (8.5, 77),
            (0.5, 23)
        ]

        for (hours, expected) in cases {
            let metrics = hours.map { makeSleep(hours: $0) }
            let result = RecoveryData.calculate(
                date: Date(),
                hrvMs: 40,
                hrvBaseline: baseline,
                rhrBpm: 60,
                sleepMetrics: metrics
            )
            #expect(result.score == expected)
        }
    }

    @Test("score rounds to nearest even integer")
    func calculateNearestEvenRounding() {
        let baseline = makeBaseline(hrvMedian: 40, hrvSpread: 100, rhrMedian: 60)
        let roundedDown = RecoveryData.calculate(
            date: Date(),
            hrvMs: 50,
            hrvBaseline: baseline,
            rhrBpm: 59.8,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(roundedDown.score == 76) // 76.5 -> 76

        let roundedUp = RecoveryData.calculate(
            date: Date(),
            hrvMs: 60,
            hrvBaseline: baseline,
            rhrBpm: 59.8,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(roundedUp.score == 78) // 77.5 -> 78
    }

    @Test("score is clamped to zero through one hundred")
    func calculateScoreClamped() {
        let baseline = makeBaseline(hrvMedian: 40, hrvSpread: 1, rhrMedian: 60)
        let high = RecoveryData.calculate(
            date: Date(),
            hrvMs: 200,
            hrvBaseline: baseline,
            rhrBpm: 40,
            sleepMetrics: makeSleep(hours: 9)
        )
        #expect(high.score == 99)

        let low = RecoveryData.calculate(
            date: Date(),
            hrvMs: 1,
            hrvBaseline: baseline,
            rhrBpm: 120,
            sleepMetrics: makeSleep(hours: 0.5)
        )
        #expect(low.score == 0)
        #expect(low.state == .recover)
    }

    @Test("zero, tiny, and sparse HRV distributions stay neutral")
    func calculateInsufficientHRVSpread() {
        let zeroSpread = makeBaseline(hrvMedian: 40, hrvSpread: 0, rhrMedian: 60)
        let tinySpread = makeBaseline(hrvMedian: 40, hrvSpread: 0.01, rhrMedian: 60)
        let belowFloor = makeBaseline(hrvMedian: 40, hrvSpread: 0.5, rhrMedian: 60)
        let sparse = RecoveryBaseline(
            hrvMedian: 40,
            hrvStdDev: 10,
            rhrMedian: 60,
            hrvDayCount: 2,
            rhrDayCount: 60,
            calculationVersion: RecoveryBaseline.currentCalculationVersion
        )

        for baseline in [zeroSpread, tinySpread, belowFloor, sparse] {
            let result = RecoveryData.calculate(
                date: Date(),
                hrvMs: 60,
                hrvBaseline: baseline,
                rhrBpm: 60,
                sleepMetrics: makeSleep(hours: 7)
            )
            #expect(result.score == 75)
        }
    }

    @Test("partial baselines use only the available heart signal")
    func calculatePartialBaseline() {
        let hrvOnly = RecoveryBaseline(
            hrvMedian: 40,
            hrvStdDev: 10,
            rhrMedian: 0,
            hrvDayCount: 60,
            rhrDayCount: 0,
            calculationVersion: RecoveryBaseline.currentCalculationVersion
        )
        let hrvResult = RecoveryData.calculate(
            date: Date(),
            hrvMs: 50,
            hrvBaseline: hrvOnly,
            rhrBpm: 70,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(hrvResult.score == 85) // 75 + 10
        #expect(hrvResult.rhrVsBaseline == 0)

        let rhrOnly = RecoveryBaseline(
            hrvMedian: 0,
            hrvStdDev: 0,
            rhrMedian: 60,
            hrvDayCount: 0,
            rhrDayCount: 60,
            calculationVersion: RecoveryBaseline.currentCalculationVersion
        )
        let rhrResult = RecoveryData.calculate(
            date: Date(),
            hrvMs: 80,
            hrvBaseline: rhrOnly,
            rhrBpm: 62,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(rhrResult.score == 70) // 75 - 5
        #expect(rhrResult.state == .ready)
        #expect(rhrResult.hrvVsBaseline == 0)
    }

    @Test("missing heart signals are neutral and never reuse baseline as current")
    func calculateMissingHeartSignals() {
        let baseline = makeBaseline(hrvMedian: 40, hrvSpread: 10, rhrMedian: 60)

        let missingHRV = RecoveryData.calculate(
            date: Date(),
            hrvMs: nil,
            hrvBaseline: baseline,
            rhrBpm: 62,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(missingHRV.hrvMs == 0)
        #expect(missingHRV.hrvVsBaseline == 0)
        #expect(missingHRV.score == 70)

        let missingRHR = RecoveryData.calculate(
            date: Date(),
            hrvMs: 40,
            hrvBaseline: baseline,
            rhrBpm: nil,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(missingRHR.rhrBpm == 0)
        #expect(missingRHR.rhrVsBaseline == 0)
        #expect(missingRHR.score == 75)

        let missingBaseline = RecoveryData.calculate(
            date: Date(),
            hrvMs: 60,
            hrvBaseline: nil,
            rhrBpm: 70,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(missingBaseline.score == 75)
        #expect(missingBaseline.hrvVsBaseline == 0)
        #expect(missingBaseline.rhrVsBaseline == 0)
    }

    @Test("states keep the 70 and 50 thresholds")
    func calculateStateThresholds() {
        let baseline = makeBaseline(hrvMedian: 40, hrvSpread: 10, rhrMedian: 60)
        let ready = RecoveryData.calculate(
            date: Date(),
            hrvMs: 40,
            hrvBaseline: baseline,
            rhrBpm: 62,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(ready.score == 70)
        #expect(ready.state == .ready)

        let moderate = RecoveryData.calculate(
            date: Date(),
            hrvMs: 40,
            hrvBaseline: baseline,
            rhrBpm: 64,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(moderate.score == 65)
        #expect(moderate.state == .moderate)

        let boundary = RecoveryData.calculate(
            date: Date(),
            hrvMs: 40,
            hrvBaseline: baseline,
            rhrBpm: 70,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(boundary.score == 50)
        #expect(boundary.state == .moderate)

        let belowModerate = RecoveryData.calculate(
            date: Date(),
            hrvMs: 40,
            hrvBaseline: baseline,
            rhrBpm: 70.4,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(belowModerate.score == 49)
        #expect(belowModerate.state == .recover)
    }

    // MARK: - Component Values

    @Test("calculate hrvVsBaseline is percentage difference from median")
    func calculateHrvVsBaseline() {
        let baseline = makeBaseline(hrvMedian: 40, hrvSpread: 10, rhrMedian: 60)
        let result = RecoveryData.calculate(
            date: Date(),
            hrvMs: 48,
            hrvBaseline: baseline,
            rhrBpm: 60,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(abs(result.hrvVsBaseline - 20.0) < 0.001)
    }

    @Test("calculate rhrVsBaseline is BPM difference from median")
    func calculateRhrVsBaseline() {
        let baseline = makeBaseline(hrvMedian: 40, hrvSpread: 10, rhrMedian: 60)
        let result = RecoveryData.calculate(
            date: Date(),
            hrvMs: 40,
            hrvBaseline: baseline,
            rhrBpm: 65,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(abs(result.rhrVsBaseline - 5.0) < 0.001)
    }

    @Test("calculate converts sleep totalSleep seconds to hours")
    func calculateSleepSecondsToHours() {
        let baseline = makeBaseline(hrvMedian: 40, hrvSpread: 10, rhrMedian: 60)
        let result = RecoveryData.calculate(
            date: Date(),
            hrvMs: 40,
            hrvBaseline: baseline,
            rhrBpm: 60,
            sleepMetrics: makeSleep(hours: 7.5)
        )
        #expect(abs(result.sleepHours - 7.5) < 0.001)
    }

    @Test("calculate handles zero median baseline gracefully")
    func calculateZeroMedian() {
        let baseline = RecoveryBaseline(
            hrvMedian: 0,
            hrvStdDev: 10,
            rhrMedian: 0,
            hrvDayCount: 60,
            rhrDayCount: 60,
            calculationVersion: RecoveryBaseline.currentCalculationVersion
        )
        let result = RecoveryData.calculate(
            date: Date(),
            hrvMs: 40,
            hrvBaseline: baseline,
            rhrBpm: 60,
            sleepMetrics: makeSleep(hours: 7)
        )
        #expect(result.hrvVsBaseline == 0)
        #expect(result.rhrVsBaseline == 0)
        #expect(result.score == 75)
    }

    // MARK: - SleepMetrics

    @Test("SleepMetrics efficiency is totalSleep/inBed percentage")
    func sleepMetricsEfficiency() {
        let metrics = SleepMetrics(inBed: 28800, totalSleep: 25200, core: 0, deep: 0, rem: 0, awake: 0)
        #expect(abs(metrics.efficiency - 87.5) < 0.001)
    }

    @Test("SleepMetrics efficiency is 0 when inBed is 0")
    func sleepMetricsEfficiencyZeroInBed() {
        let metrics = SleepMetrics(inBed: 0, totalSleep: 25200, core: 0, deep: 0, rem: 0, awake: 0)
        #expect(metrics.efficiency == 0.0)
    }

    @Test("SleepMetrics deepPercent is deep/totalSleep percentage")
    func sleepMetricsDeepPercent() {
        let metrics = SleepMetrics(inBed: 28800, totalSleep: 25200, core: 0, deep: 5040, rem: 0, awake: 0)
        #expect(abs(metrics.deepPercent - 20.0) < 0.001)
    }

    @Test("SleepMetrics deepPercent is 0 when totalSleep is 0")
    func sleepMetricsDeepPercentZeroSleep() {
        let metrics = SleepMetrics(inBed: 0, totalSleep: 0, core: 0, deep: 3600, rem: 0, awake: 0)
        #expect(metrics.deepPercent == 0.0)
    }

    @Test("SleepMetrics default initializer has all zeros")
    func sleepMetricsDefaultInit() {
        let metrics = SleepMetrics()
        #expect(metrics.inBed == 0)
        #expect(metrics.totalSleep == 0)
        #expect(metrics.core == 0)
        #expect(metrics.deep == 0)
        #expect(metrics.rem == 0)
        #expect(metrics.awake == 0)
    }

    // MARK: - Codable Round-Trip

    @Test("RecoveryData encodes and decodes correctly")
    func recoveryDataCodableRoundTrip() throws {
        let baseline = makeBaseline(hrvMedian: 40, hrvSpread: 10, rhrMedian: 60)
        let original = RecoveryData.calculate(
            date: Date(),
            hrvMs: 45,
            hrvBaseline: baseline,
            rhrBpm: 58,
            sleepMetrics: makeSleep(hours: 7)
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(RecoveryData.self, from: data)

        #expect(decoded.score == original.score)
        #expect(decoded.state == original.state)
        #expect(abs(decoded.hrvMs - original.hrvMs) < 0.001)
    }
}

private func makeBaseline(hrvMedian: Double, hrvSpread: Double, rhrMedian: Double) -> RecoveryBaseline {
    RecoveryBaseline(
        hrvMedian: hrvMedian,
        hrvStdDev: hrvSpread,
        rhrMedian: rhrMedian,
        hrvDayCount: 60,
        rhrDayCount: 60,
        calculationVersion: RecoveryBaseline.currentCalculationVersion
    )
}

private func makeSleep(hours: Double) -> SleepMetrics {
    let totalSleep = hours * 3600
    return SleepMetrics(
        inBed: totalSleep,
        totalSleep: totalSleep,
        core: 0,
        deep: totalSleep * 0.2,
        rem: 0,
        awake: 0
    )
}
