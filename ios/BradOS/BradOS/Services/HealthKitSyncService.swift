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

    var onMorningPrompt: ((MorningPrompt) -> Void)?
    let healthKitManager: HealthKitManager
    let userDefaults: UserDefaults
    private let minimumSyncInterval: TimeInterval = 3600 // 1 hour
    private let syntheticQAEnabled: Bool
    private let recoveryDataLoader: (@MainActor (Bool) async throws -> (RecoveryData, RecoveryBaseline?))?
    private let historySyncRunner: (@MainActor (Bool) async -> HealthSyncReport)?
    private let recoveryUploader: (@MainActor (RecoveryData, RecoveryBaseline?) async throws -> Void)?

    private enum SyncFlightKind {
        case full
        case metric
    }

    private struct SyncFlight {
        let id: UUID
        let kind: SyncFlightKind
        let task: Task<Void, Never>
    }

    private var activeSyncFlight: SyncFlight?

    /// UserDefaults key for persisting last sync date
    private let lastSyncKey = "healthkit_last_sync_date"

    /// UserDefaults keys for tracking whether initial backfills are done
    let hrvBackfillCompleteKey = "healthkit_hrv_backfill_complete"
    let rhrBackfillCompleteKey = "healthkit_rhr_backfill_complete"
    let sleepBackfillCompleteKey = "healthkit_sleep_backfill_complete"

    // MARK: - Initialization

    init(
        healthKitManager: HealthKitManager,
        userDefaults: UserDefaults = .standard,
        syntheticQAEnabled: Bool = SyntheticQAConfiguration.isEnabled,
        recoveryDataLoader: (@MainActor (Bool) async throws -> (RecoveryData, RecoveryBaseline?))? = nil,
        historySyncRunner: (@MainActor (Bool) async -> HealthSyncReport)? = nil,
        recoveryUploader: (@MainActor (RecoveryData, RecoveryBaseline?) async throws -> Void)? = nil
    ) {
        self.healthKitManager = healthKitManager
        self.userDefaults = userDefaults
        self.syntheticQAEnabled = syntheticQAEnabled
        self.recoveryDataLoader = recoveryDataLoader
        self.historySyncRunner = historySyncRunner
        self.recoveryUploader = recoveryUploader
        guard !syntheticQAEnabled else { return }
        // Load persisted last sync date
        if let storedDate = userDefaults.object(forKey: lastSyncKey) as? Date {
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
        guard !syntheticQAEnabled else { return }
        guard needsSync else {
            DebugLogger.warn("Skipping sync — last sync was \(Int(Date().timeIntervalSince(lastSyncDate ?? .distantPast)))s ago", attributes: ["source": "HealthKitSyncService"])
            return
        }
        await sync()
    }

    /// Performs a recent-only sync suitable for a short HealthKit background wake.
    func syncForBackground() async {
        guard !syntheticQAEnabled else { return }
        // HealthKit already coalesces observer delivery to the requested hourly cadence.
        // Do not acknowledge a newly delivered sample solely because foreground sync ran recently.
        await performSync(mode: .background)
    }

    /// Force a sync regardless of timing
    func sync() async {
        guard !syntheticQAEnabled else { return }
        await performSync(mode: .foreground)
    }

    // MARK: - Sync Modes

    private enum SyncMode {
        case foreground
        case background
    }

    private func performSync(mode: SyncMode) async {
        if let activeSyncFlight {
            DebugLogger.info("Waiting for in-progress sync", attributes: ["source": "HealthKitSyncService"])
            if mode == .background {
                HealthKitBackgroundLogger.info("Observer joined an in-progress health sync")
            }
            await activeSyncFlight.task.value
            if activeSyncFlight.kind == .metric {
                await performSync(mode: mode)
            }
            return
        }

        await runInSyncFlight(kind: .full) { await self.runSync(mode: mode) }
    }

    private func runInSyncFlight(
        kind: SyncFlightKind,
        operation: @escaping @MainActor () async -> Void
    ) async {
        let id = UUID()
        let task = Task { @MainActor [self] in
            isSyncing = true
            defer {
                isSyncing = false
                if activeSyncFlight?.id == id {
                    activeSyncFlight = nil
                }
            }
            await operation()
        }
        activeSyncFlight = SyncFlight(id: id, kind: kind, task: task)
        await task.value
    }

    private func runSync(mode: SyncMode) async {
        let span = Telemetry.startSpan(TelemetrySpanDescriptor(
            name: .iosHealthSync,
            kind: .internal,
            attributes: TelemetryAttributes(operation: .sync, target: .api, source: .healthkit)
        ))

        if let setupIssue = await setupIssue(for: mode) {
            latestReport = setupReport(for: setupIssue)
            finishHealthSyncTelemetry(report: latestReport, span: span)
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
            userDefaults.set(lastSyncDate, forKey: lastSyncKey)
        }
        finishHealthSyncTelemetry(report: latestReport, span: span)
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
        healthKitManager.lastNightSleep = nil
        do {
            var score: Int?
            defer { publishMorningPrompt(score: score) }
            recoveryResult = try await recoveryData(for: mode)
            score = recoveryResult.recovery.score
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
            if let recoveryUploader {
                try await recoveryUploader(recoveryResult.recovery, recoveryResult.baseline)
            } else {
                try await sendSyncRequest(
                    recovery: recoveryResult.recovery,
                    baseline: recoveryResult.baseline
                )
            }
            return .synced(count: 1)
        } catch HealthKitError.noData {
            return .noVisibleSamples
        } catch {
            DebugLogger.error(
                "Recovery upload failed: \(error)",
                attributes: ["source": "HealthKitSyncService"]
            )
            return .failed(.upload)
        }
    }

    private func publishMorningPrompt(score: Int?) {
        guard let sleep = healthKitManager.lastNightSleep,
              let prompt = MorningPrompt.make(
                lastSleep: sleep.end, hours: sleep.hours, score: score,
                now: healthKitManager.now(), calendar: healthKitManager.calendar
              ) else { return }
        onMorningPrompt?(prompt)
    }

    private func recoveryData(for mode: SyncMode) async throws -> (
        recovery: RecoveryData,
        baseline: RecoveryBaseline?
    ) {
        if let recoveryDataLoader {
            return try await recoveryDataLoader(mode == .background)
        }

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
        if let historySyncRunner {
            return await historySyncRunner(mode == .background)
        }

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
        guard !syntheticQAEnabled else { return }
        await performSingleMetricSync(.weight) { await self.syncWeightHistory() }
    }

    /// Force sync only HRV data from HealthKit to Firebase
    func forceSyncHRV() async {
        guard !syntheticQAEnabled else { return }
        await performSingleMetricSync(.hrv) { await self.syncHRVHistory() }
    }

    /// Force sync only RHR data from HealthKit to Firebase
    func forceSyncRHR() async {
        guard !syntheticQAEnabled else { return }
        await performSingleMetricSync(.rhr) { await self.syncRHRHistory() }
    }

    /// Force sync only sleep data from HealthKit to Firebase
    func forceSyncSleep() async {
        guard !syntheticQAEnabled else { return }
        await performSingleMetricSync(.sleep) { await self.syncSleepHistory() }
    }

    /// Force sync recovery snapshot to Firebase
    func forceSyncRecovery() async {
        guard !syntheticQAEnabled else { return }
        await performSingleMetricSync(.recovery) {
            await self.syncRecovery(for: .foreground)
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
        operation: @escaping () async -> HealthSyncOutcome
    ) async {
        guard activeSyncFlight == nil else { return }
        await runInSyncFlight(kind: .metric) {
            await self.runSingleMetricSync(metric, operation: operation)
        }
    }

    private func runSingleMetricSync(
        _ metric: HealthSyncMetric,
        operation: () async -> HealthSyncOutcome
    ) async {
        let span = Telemetry.startSpan(TelemetrySpanDescriptor(
            name: .iosHealthSync,
            kind: .internal,
            attributes: TelemetryAttributes(operation: .sync, target: .api, source: .healthkit)
        ))

        if let setupIssue = await setupIssue(for: .foreground) {
            latestReport = setupReport(for: setupIssue, metrics: [metric])
            finishHealthSyncTelemetry(report: latestReport, span: span)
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
        finishHealthSyncTelemetry(report: latestReport, span: span)
    }

    private func finishHealthSyncTelemetry(report: HealthSyncReport, span: TelemetrySpanHandle) {
        let outcomes = HealthSyncMetric.allCases.compactMap { report.outcome(for: $0) }
        let failed = outcomes.contains { outcome in
            if case .failed = outcome { return true }
            return false
        }
        let outcome: TelemetryOutcome
        let errorType: TelemetryErrorCategory?
        if failed {
            outcome = .error
            errorType = outcomes.compactMap { item -> TelemetryErrorCategory? in
                switch item {
                case .failed(.query): return .healthkit
                case .failed(.upload), .failed(.history): return .network
                default: return nil
                }
            }.first ?? .healthkit
        } else if outcomes.contains(.unavailable) {
            outcome = .unavailable
            errorType = .healthkit
        } else if outcomes.contains(.setupNeeded) {
            outcome = .unavailable
            errorType = .configuration
        } else {
            outcome = .success
            errorType = nil
        }
        let attributes = TelemetryAttributes(
            operation: .sync,
            outcome: outcome,
            errorType: errorType,
            target: .api,
            source: .healthkit
        )
        Telemetry.recordEvent(.iosHealthSyncCompleted, attributes: attributes, traceContext: span.traceContext)
        Telemetry.count(.bradIosHealthSync, attributes: attributes)
        span.setAttributes(TelemetryAttributes(outcome: outcome, errorType: errorType))
        span.setOutcome(outcome, errorCategory: errorType)
        span.end()
    }

    /// Reset backfill flags so next sync does a full 10-year backfill for all types
    func resetBackfill() {
        guard !syntheticQAEnabled else { return }
        userDefaults.removeObject(forKey: hrvBackfillCompleteKey)
        userDefaults.removeObject(forKey: rhrBackfillCompleteKey)
        userDefaults.removeObject(forKey: sleepBackfillCompleteKey)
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
