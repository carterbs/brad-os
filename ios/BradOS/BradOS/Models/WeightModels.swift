import Foundation
import BradOSCore

/// A weight entry from the backend (synced from HealthKit)
struct WeightHistoryEntry: Codable, Identifiable {
    let id: String
    let date: String       // YYYY-MM-DD
    let weightLbs: Double

    /// Parse the date string into a Date
    var parsedDate: Date? {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        return formatter.date(from: date)
    }
}

/// A weight entry for bulk sync to the backend
struct WeightSyncEntry: Encodable {
    let weightLbs: Double
    let date: String       // YYYY-MM-DD
    let source: String     // "healthkit" or "manual"
}

/// Recovery data for sync to the backend
struct RecoverySyncData: Encodable {
    let date: String
    let hrvMs: Double
    let hrvVsBaseline: Double
    let rhrBpm: Double
    let rhrVsBaseline: Double
    let sleepHours: Double
    let sleepEfficiency: Double
    let deepSleepPercent: Double
    let score: Int
    let state: String
    let source: String

    var rhrSource: String?

    static func make(
        date: String,
        recovery: RecoveryData,
        baseline: RecoveryBaseline?
    ) -> RecoverySyncData? {
        let rhr = recovery.rhrBpm >= 30 ? recovery.rhrBpm : (baseline?.rhrMedian ?? 0)
        guard rhr.isFinite, rhr >= 30 else { return nil }

        return RecoverySyncData(
            date: date,
            hrvMs: clampedSyncValue(recovery.hrvMs, min: 0, max: 300),
            hrvVsBaseline: clampedSyncValue(recovery.hrvVsBaseline, min: -200, max: 200),
            rhrBpm: clampedSyncValue(rhr, min: 30, max: 200),
            rhrVsBaseline: clampedSyncValue(recovery.rhrVsBaseline, min: -50, max: 50),
            sleepHours: clampedSyncValue(recovery.sleepHours, min: 0, max: 24),
            sleepEfficiency: clampedSyncValue(recovery.sleepEfficiency, min: 0, max: 100),
            deepSleepPercent: clampedSyncValue(recovery.deepSleepPercent, min: 0, max: 100),
            score: Swift.min(100, Swift.max(0, recovery.score)),
            state: recovery.state.rawValue,
            source: "healthkit",
            rhrSource: recovery.rhrBpm >= 30 ? nil : "baseline"
        )
    }
}

/// Recovery baseline for sync to the backend
struct RecoveryBaselineSyncData: Encodable {
    let hrvMedian: Double
    let hrvStdDev: Double
    let rhrMedian: Double
    let sampleCount: Int

    static func make(_ baseline: RecoveryBaseline?) -> RecoveryBaselineSyncData? {
        guard let baseline, baseline.isSyncable else { return nil }
        return RecoveryBaselineSyncData(
            hrvMedian: clampedSyncValue(baseline.hrvMedian, min: 0, max: 300),
            hrvStdDev: clampedSyncValue(baseline.hrvStdDev, min: 0, max: 100),
            rhrMedian: clampedSyncValue(baseline.rhrMedian, min: 30, max: 200),
            sampleCount: Swift.min(1000, Swift.max(0, baseline.sampleCount))
        )
    }
}

private func clampedSyncValue(_ value: Double, min lower: Double, max upper: Double) -> Double {
    guard value.isFinite else { return 0 }
    return Swift.min(upper, Swift.max(lower, value))
}

/// Response from the recovery sync endpoint
struct RecoverySyncResponse: Decodable {
    let synced: Bool
}

/// Recovery snapshot from the backend (stored in Firebase)
struct RecoverySnapshotResponse: Decodable {
    let date: String           // YYYY-MM-DD
    let hrvMs: Double
    let hrvVsBaseline: Double
    let rhrBpm: Double
    let rhrVsBaseline: Double
    let sleepHours: Double
    let sleepEfficiency: Double
    let deepSleepPercent: Double
    let score: Int
    let state: String          // "ready", "moderate", "recover"

    var rhrSource: String?

    /// Convert to the app's RecoveryData model
    func toRecoveryData() -> RecoveryData? {
        guard let recoveryState = RecoveryState(rawValue: state) else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        guard let parsedDate = formatter.date(from: date) else { return nil }

        return RecoveryData(
            date: parsedDate,
            hrvMs: hrvMs,
            hrvVsBaseline: hrvVsBaseline,
            rhrBpm: rhrSource == "baseline" ? 0 : rhrBpm,
            rhrVsBaseline: rhrVsBaseline,
            sleepHours: sleepHours,
            sleepEfficiency: sleepEfficiency,
            deepSleepPercent: deepSleepPercent,
            score: score,
            state: recoveryState
        )
    }
}
