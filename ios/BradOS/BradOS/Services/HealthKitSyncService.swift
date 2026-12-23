import Foundation
import BradOSCore

// MARK: - HealthKitSyncService

/// Service for syncing HealthKit data to Firebase.
///
/// Architecture: HealthKit → Firebase → App
/// - This service is the ONLY place that reads from HealthKit
/// - All views/viewmodels read from Firebase via APIClient
@MainActor
class HealthKitSyncService: ObservableObject {

    // MARK: - Published Properties

    @Published var lastSyncDate: Date?
    @Published var isSyncing = false
    @Published private(set) var latestReport = HealthSyncReport()

    // MARK: - Private Properties

    let healthKitManager: HealthKitManager
    private let minimumSyncInterval: TimeInterval = 3600 // 1 hour

    /// UserDefaults key for persisting last sync date
    private let lastSyncKey = "healthkit_last_sync_date"

    /// UserDefaults keys for tracking whether initial backfills are done
    let hrvBackfillCompleteKey = "healthkit_hrv_backfill_complete"
    let rhrBackfillCompleteKey = "healthkit_rhr_backfill_complete"
    let sleepBackfillCompleteKey = "healthkit_sleep_backfill_complete"

    // MARK: - Initialization

    init(healthKitManager: HealthKitManager) {
        self.healthKitManager = healthKitManager
        guard !SyntheticQAConfiguration.isEnabled else { return }
        // Load persisted last sync date
        if let storedDate = UserDefaults.standard.object(forKey: lastSyncKey) as? Date {
            lastSyncDate = storedDate
        }
    }

    // MARK: - Public Properties

    /// Whether a sync is needed (no recent sync or data is stale)
    var needsSync: Bool {
        guard let lastSync = lastSyncDate else { return true }
        return Date().timeIntervalSince(lastSync) > minimumSyncInterval
    }

    // MARK: - Public Methods

    /// Sync only if enough time has passed since last sync
    func syncIfNeeded() async {
        guard !SyntheticQAConfiguration.isEnabled else { return }
        guard needsSync else {
            DebugLogger.warn("Skipping sync — last sync was \(Int(Date().timeIntervalSince(lastSyncDate ?? .distantPast)))s ago", attributes: ["source": "HealthKitSyncService"])
            return
        }
        await sync()
    }

    /// Performs a recent-only sync suitable for a short HealthKit background wake.
    func syncForBackground() async {
        guard !SyntheticQAConfiguration.isEnabled else { return }
        // HealthKit already coalesces observer delivery to the requested hourly cadence.
        // Do not acknowledge a newly delivered sample solely because foreground sync ran recently.
        await performSync(mode: .background)
    }

    /// Force a sync regardless of timing
    func sync() async {
        guard !SyntheticQAConfiguration.isEnabled else { return }
        await performSync(mode: .foreground)
    }

    // MARK: - Sync Modes

    private enum SyncMode {
        case foreground
        case background
    }

    private func performSync(mode: SyncMode) async {
        guard !isSyncing else {
            DebugLogger.warn("Already syncing, skipping", attributes: ["source": "HealthKitSyncService"])
            HealthKitBackgroundLogger.info("Observer joined an in-progress health sync")
            return
        }

        isSyncing = true
        defer { isSyncing = false }

        if let setupIssue = await setupIssue(for: mode) {
            latestReport = setupReport(for: setupIssue)
            return
        }

        if mode == .background {
            HealthKitBackgroundLogger.info("Background health sync started")
        }

        let recoveryOutcome = await syncRecovery(for: mode)
        let historyReport = await syncHistory(for: mode)
        latestReport = HealthSyncReport(
            recovery: recoveryOutcome,
            weight: historyReport.weight,
            hrv: historyReport.hrv,
            rhr: historyReport.rhr,
            sleep: historyReport.sleep
        )

        if latestReport.canAdvanceLastSync {
            lastSyncDate = Date()
            UserDefaults.standard.set(lastSyncDate, forKey: lastSyncKey)
        }
        DebugLogger.info(
            "Sync completed: \(latestReport.summary)",
            attributes: ["source": "HealthKitSyncService"]
        )
        if mode == .background {
            if latestReport.hasProblems {
                HealthKitBackgroundLogger.error("Background health sync completed with issues")
            } else {
                HealthKitBackgroundLogger.info("Background health sync completed")
            }
        }
    }

    private func syncRecovery(for mode: SyncMode) async -> HealthSyncOutcome {
        let recoveryResult: (recovery: RecoveryData, baseline: RecoveryBaseline?)
        do {
            recoveryResult = try await recoveryData(for: mode)
        } catch HealthKitError.noData {
            return .noVisibleSamples
        } catch HealthKitError.notAvailable {
            return .unavailable
        } catch {
            DebugLogger.error(
                "Recovery query failed: \(error)",
                attributes: ["source": "HealthKitSyncService"]
            )
            return .failed(.query)
        }

        do {
            try await sendSyncRequest(
                recovery: recoveryResult.recovery,
                baseline: recoveryResult.baseline
            )
            return .synced(count: 1)
        } catch {
            DebugLogger.error(
                "Recovery upload failed: \(error)",
                attributes: ["source": "HealthKitSyncService"]
            )
            return .failed(.upload)
        }
    }

    private func recoveryData(for mode: SyncMode) async throws -> (
        recovery: RecoveryData,
        baseline: RecoveryBaseline?
    ) {
        switch mode {
        case .foreground:
            let recovery = try await healthKitManager.calculateRecoveryScore()
            let baseline = await healthKitManager.getCachedBaseline()
            return (recovery, baseline)
        case .background:
            return try await healthKitManager.calculateRecoveryScoreForBackground()
        }
    }

    private func syncHistory(for mode: SyncMode) async -> HealthSyncReport {
        switch mode {
        case .foreground:
            async let weightSync = syncWeightHistory()
            async let hrvSync = syncHRVHistory()
            async let rhrSync = syncRHRHistory()
            async let sleepSync = syncSleepHistory()
            let results = await (weightSync, hrvSync, rhrSync, sleepSync)
            return HealthSyncReport(
                weight: results.0,
                hrv: results.1,
                rhr: results.2,
                sleep: results.3
            )
        case .background:
            let recentDays = 7
            async let weightSync = syncWeightHistory(
                days: recentDays,
                uploadsExistingDates: true
            )
            async let hrvSync = syncHRVHistory(days: recentDays)
            async let rhrSync = syncRHRHistory(days: recentDays)
            async let sleepSync = syncSleepHistory(days: recentDays)
            let results = await (weightSync, hrvSync, rhrSync, sleepSync)
            return HealthSyncReport(
                weight: results.0,
                hrv: results.1,
                rhr: results.2,
                sleep: results.3
            )
        }
    }

    // MARK: - Force Sync Individual Types

    /// Force sync only weight data from HealthKit to Firebase
    func forceSyncWeight() async {
        guard !SyntheticQAConfiguration.isEnabled else { return }
        await performSingleMetricSync(.weight) { await syncWeightHistory() }
    }

    /// Force sync only HRV data from HealthKit to Firebase
    func forceSyncHRV() async {
        guard !SyntheticQAConfiguration.isEnabled else { return }
        await performSingleMetricSync(.hrv) { await syncHRVHistory() }
    }

    /// Force sync only RHR data from HealthKit to Firebase
    func forceSyncRHR() async {
        guard !SyntheticQAConfiguration.isEnabled else { return }
        await performSingleMetricSync(.rhr) { await syncRHRHistory() }
    }

    /// Force sync only sleep data from HealthKit to Firebase
    func forceSyncSleep() async {
        guard !SyntheticQAConfiguration.isEnabled else { return }
        await performSingleMetricSync(.sleep) { await syncSleepHistory() }
    }

    /// Force sync recovery snapshot to Firebase
    func forceSyncRecovery() async {
        guard !SyntheticQAConfiguration.isEnabled else { return }
        await performSingleMetricSync(.recovery) {
            await syncRecovery(for: .foreground)
        }
    }

    private func setupIssue(for mode: SyncMode) async -> HealthSyncOutcome? {
        guard healthKitManager.isHealthDataAvailable else { return .unavailable }
        guard mode == .foreground else { return nil }
        return await healthKitManager.refreshAuthorizationSetupStatus() == .setupNeeded
            ? .setupNeeded
            : nil
    }

    private func setupReport(
        for outcome: HealthSyncOutcome,
        metrics: [HealthSyncMetric] = HealthSyncMetric.allCases
    ) -> HealthSyncReport {
        HealthSyncReport(
            recovery: metrics.contains(.recovery) ? outcome : nil,
            weight: metrics.contains(.weight) ? outcome : nil,
            hrv: metrics.contains(.hrv) ? outcome : nil,
            rhr: metrics.contains(.rhr) ? outcome : nil,
            sleep: metrics.contains(.sleep) ? outcome : nil
        )
    }

    private func performSingleMetricSync(
        _ metric: HealthSyncMetric,
        operation: () async -> HealthSyncOutcome
    ) async {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        if let setupIssue = await setupIssue(for: .foreground) {
            latestReport = setupReport(for: setupIssue, metrics: [metric])
            return
        }

        let outcome = await operation()
        switch metric {
        case .recovery:
            latestReport = HealthSyncReport(recovery: outcome)
        case .weight:
            latestReport = HealthSyncReport(weight: outcome)
        case .hrv:
            latestReport = HealthSyncReport(hrv: outcome)
        case .rhr:
            latestReport = HealthSyncReport(rhr: outcome)
        case .sleep:
            latestReport = HealthSyncReport(sleep: outcome)
        }
    }

    /// Reset backfill flags so next sync does a full 10-year backfill for all types
    func resetBackfill() {
        guard !SyntheticQAConfiguration.isEnabled else { return }
        UserDefaults.standard.removeObject(forKey: hrvBackfillCompleteKey)
        UserDefaults.standard.removeObject(forKey: rhrBackfillCompleteKey)
        UserDefaults.standard.removeObject(forKey: sleepBackfillCompleteKey)
        DebugLogger.info("Backfill flags reset — next sync will do full backfill", attributes: ["source": "HealthKitSyncService"])
    }

    // MARK: - Private Methods

    /// Sync weight history from HealthKit to Firebase in bulk.
    /// Foreground sync defaults to 90 new days; background sync upserts its recent window.
    @discardableResult
    private func syncWeightHistory(
        days: Int = 90,
        uploadsExistingDates: Bool = false
    ) async -> HealthSyncOutcome {
        do {
            let hkWeights = try await healthKitManager.fetchWeightHistory(days: days)
            guard !hkWeights.isEmpty else {
                DebugLogger.info("No HealthKit weight data to sync", attributes: ["source": "HealthKitSyncService"])
                return .successfulRead(sampleCount: 0, newEntryCount: 0)
            }

            let existingDates: Set<String>
            do {
                if uploadsExistingDates {
                    existingDates = []
                } else {
                    let existingEntries = try await APIClient.shared.getWeightHistory(days: days)
                    existingDates = Set(existingEntries.map(\.date))
                }
            } catch {
                DebugLogger.error("Weight history lookup failed: \(error)", attributes: ["source": "HealthKitSyncService"])
                return .failed(.history)
            }

            // Find HealthKit entries not yet in Firebase
            let dateFormatter = DateFormatter()
            dateFormatter.dateFormat = "yyyy-MM-dd"
            dateFormatter.locale = Locale(identifier: "en_US_POSIX")

            let newEntries = hkWeights.compactMap { reading -> WeightSyncEntry? in
                let dateStr = dateFormatter.string(from: reading.date)
                guard !existingDates.contains(dateStr) else { return nil }
                return WeightSyncEntry(
                    weightLbs: reading.valueLbs,
                    date: dateStr,
                    source: "healthkit"
                )
            }

            guard !newEntries.isEmpty else {
                DebugLogger.info("Weight data already up to date", attributes: ["source": "HealthKitSyncService"])
                return .successfulRead(sampleCount: hkWeights.count, newEntryCount: 0)
            }

            let added = try await APIClient.shared.syncWeightBulk(weights: newEntries)
            DebugLogger.info("Synced \(added) new weight entries to Firebase", attributes: ["source": "HealthKitSyncService"])
            return .successfulRead(
                sampleCount: hkWeights.count,
                newEntryCount: newEntries.count,
                uploadedCount: added
            )
        } catch {
            DebugLogger.error("Weight sync failed (non-fatal): \(error)", attributes: ["source": "HealthKitSyncService"])
            HealthKitBackgroundLogger.error(
                "Weight delta sync failed: \(error.localizedDescription)"
            )
            if let healthKitError = error as? HealthKitError {
                if case .notAvailable = healthKitError {
                    return .unavailable
                }
                return .failed(.query)
            }
            return .failed(.upload)
        }
    }
}
