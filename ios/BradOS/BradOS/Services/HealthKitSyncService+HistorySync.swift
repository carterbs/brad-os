import Foundation
import BradOSCore

private enum HealthHistorySyncFailure: Error {
    case unavailable
    case query
    case history
    case upload

    var outcome: HealthSyncOutcome {
        switch self {
        case .unavailable: .unavailable
        case .query: .failed(.query)
        case .history: .failed(.history)
        case .upload: .failed(.upload)
        }
    }
}

private struct HistoryBackfillState {
    let key: String
    let done: Bool
    let shouldMark: Bool
    let syncDays: Int
}

// MARK: - History Sync Methods

extension HealthKitSyncService {

    /// Sync HRV history from HealthKit to Firebase in bulk.
    @discardableResult
    func syncHRVHistory(days: Int? = nil) async -> HealthSyncOutcome {
        let backfill = backfillState(for: hrvBackfillCompleteKey, days: days)

        let hkReadings: [HRVReading]
        switch await readHistory(label: "HRV", query: {
            try await healthKitManager.fetchHRVHistory(days: backfill.syncDays)
        }) {
        case .success(let readings): hkReadings = readings
        case .failure(let failure): return failure.outcome
        }
        guard !hkReadings.isEmpty else {
            markBackfillComplete(backfill)
            return .successfulRead(sampleCount: 0, newEntryCount: 0)
        }

        let dailyReadings = aggregateByDate(hkReadings) { $0.valueMs }
        let existingDates: Set<String>
        switch await loadExistingDates(
            label: "HRV",
            days: days,
            syncDays: backfill.syncDays,
            fetch: existingHRVDates
        ) {
        case .success(let dates): existingDates = dates
        case .failure(let failure): return failure.outcome
        }

        let newEntries = dailyReadings.compactMap { dateStr, values -> HRVSyncEntry? in
            guard !existingDates.contains(dateStr) else { return nil }
            let avg = values.reduce(0, +) / Double(values.count)
            return HRVSyncEntry(
                date: dateStr,
                avgMs: avg,
                minMs: values.min() ?? avg,
                maxMs: values.max() ?? avg,
                sampleCount: values.count,
                source: "healthkit"
            )
        }

        return await finishHistorySync(
            label: "HRV",
            sampleCount: hkReadings.count,
            entries: newEntries,
            backfill: backfill
        ) { batch in
            try await APIClient.shared.syncHRVBulk(entries: batch)
        }
    }

    /// Sync RHR history from HealthKit to Firebase in bulk.
    @discardableResult
    func syncRHRHistory(days: Int? = nil) async -> HealthSyncOutcome {
        let backfill = backfillState(for: rhrBackfillCompleteKey, days: days)

        let hkReadings: [RHRReading]
        switch await readHistory(label: "RHR", query: {
            try await healthKitManager.fetchRHRHistory(days: backfill.syncDays)
        }) {
        case .success(let readings): hkReadings = readings
        case .failure(let failure): return failure.outcome
        }
        guard !hkReadings.isEmpty else {
            markBackfillComplete(backfill)
            return .successfulRead(sampleCount: 0, newEntryCount: 0)
        }

        let dailyReadings = aggregateByDate(hkReadings) { $0.valueBpm }
        let existingDates: Set<String>
        switch await loadExistingDates(
            label: "RHR",
            days: days,
            syncDays: backfill.syncDays,
            fetch: existingRHRDates
        ) {
        case .success(let dates): existingDates = dates
        case .failure(let failure): return failure.outcome
        }

        let newEntries = dailyReadings.compactMap { dateStr, values -> RHRSyncEntry? in
            guard !existingDates.contains(dateStr) else { return nil }
            let avg = values.reduce(0, +) / Double(values.count)
            return RHRSyncEntry(
                date: dateStr,
                avgBpm: avg,
                sampleCount: values.count,
                source: "healthkit"
            )
        }

        return await finishHistorySync(
            label: "RHR",
            sampleCount: hkReadings.count,
            entries: newEntries,
            backfill: backfill
        ) { batch in
            try await APIClient.shared.syncRHRBulk(entries: batch)
        }
    }

    /// Sync sleep history from HealthKit to Firebase in bulk.
    ///
    /// The initial backfill keeps the existing 10-year missing-date behavior.
    /// The first successful foreground refresh reconciles 365 days so clipped
    /// background fragments can be repaired, while background syncs reconcile
    /// only their rolling window.
    @discardableResult
    func syncSleepHistory(days: Int? = nil) async -> HealthSyncOutcome {
        return await runSleepHistorySync(
            days: days,
            fetchHealthKit: { fetchDays in
                try await healthKitManager.fetchSleepHistory(days: fetchDays)
            },
            fetchExisting: { fetchDays in
                try await APIClient.shared.getSleepHistory(days: fetchDays)
            },
            upload: { entries in
                try await APIClient.shared.syncSleepBulk(entries: entries)
            }
        )
    }

    /// Internal seam for sleep history sync used by focused tests.
    func runSleepHistorySync(
        days: Int?,
        now: Date = Date(),
        calendar: Calendar = .current,
        timeZone: TimeZone = .current,
        fetchHealthKit: @MainActor (Int) async throws -> [(date: String, metrics: SleepMetrics)],
        fetchExisting: @MainActor (Int) async throws -> [SleepHistoryEntry],
        upload: @MainActor ([SleepSyncEntry]) async throws -> Int
    ) async -> HealthSyncOutcome {
        let backfill = backfillState(for: sleepBackfillCompleteKey, days: days)
        if days == nil && !backfill.done {
            return await runInitialSleepBackfill(
                backfill: backfill,
                fetchHealthKit: fetchHealthKit,
                fetchExisting: fetchExisting,
                upload: upload
            )
        }

        let repairKey = "healthkit_sleep_complete_nights_v1"
        let needsRepair = days == nil && !userDefaults.bool(forKey: repairKey)
        let windowDays = needsRepair ? SleepHistoryReconciler.catchUpDays : backfill.syncDays
        let outcome = await SleepHistorySyncEngine.run(
            windowDays: windowDays,
            context: SleepHistoryReconciliationContext(
                now: now,
                calendar: calendar,
                timeZone: timeZone
            ),
            fetchHealthKit: fetchHealthKit,
            fetchExisting: fetchExisting,
            upload: upload,
            logFailure: { label, error in
                logHistorySyncFailure("Sleep \(label)", error: error)
            }
        )
        // Never retire the repair on a background wake, a failed read or
        // an empty result (for example while Health access is unavailable).
        if needsRepair && !outcome.isProblem && outcome != .noVisibleSamples {
            userDefaults.set(true, forKey: repairKey)
        }
        return outcome
    }

    private func runInitialSleepBackfill(
        backfill: HistoryBackfillState,
        fetchHealthKit: @MainActor (Int) async throws -> [(date: String, metrics: SleepMetrics)],
        fetchExisting: @MainActor (Int) async throws -> [SleepHistoryEntry],
        upload: @MainActor ([SleepSyncEntry]) async throws -> Int
    ) async -> HealthSyncOutcome {
        let hkNights: [(date: String, metrics: SleepMetrics)]
        do {
            hkNights = try await fetchHealthKit(backfill.syncDays)
        } catch HealthKitError.notAvailable {
            return .unavailable
        } catch {
            logHistorySyncFailure("Sleep query", error: error)
            return .failed(.query)
        }
        guard !hkNights.isEmpty else {
            markBackfillComplete(backfill)
            return .successfulRead(sampleCount: 0, newEntryCount: 0)
        }

        let existingEntries: [SleepHistoryEntry]
        do {
            existingEntries = try await fetchExisting(backfill.syncDays)
        } catch {
            logHistorySyncFailure("Sleep history lookup", error: error)
            return .failed(.history)
        }
        let existingDates = Set(existingEntries.map(\.date))

        let newEntries = hkNights.compactMap { dateStr, metrics -> SleepSyncEntry? in
            guard !existingDates.contains(dateStr), metrics.totalSleep > 0 else { return nil }
            return SleepHistoryReconciler.makeLegacyEntry(date: dateStr, metrics: metrics)
        }

        return await finishHistorySync(
            label: "Sleep",
            sampleCount: hkNights.count,
            entries: newEntries,
            backfill: backfill
        ) { batch in
            try await upload(batch)
        }
    }

    func sendSyncRequest(
        recovery: RecoveryData,
        baseline: RecoveryBaseline?
    ) async throws {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")

        let syncData = RecoverySyncData(
            date: formatter.string(from: recovery.date),
            hrvMs: recovery.hrvMs,
            hrvVsBaseline: recovery.hrvVsBaseline,
            rhrBpm: recovery.rhrBpm,
            rhrVsBaseline: recovery.rhrVsBaseline,
            sleepHours: recovery.sleepHours,
            sleepEfficiency: recovery.sleepEfficiency,
            deepSleepPercent: recovery.deepSleepPercent,
            score: recovery.score,
            state: recovery.state.rawValue,
            source: "healthkit"
        )

        let baselineData = baseline.map {
            RecoveryBaselineSyncData(
                hrvMedian: $0.hrvMedian,
                hrvStdDev: $0.hrvStdDev,
                rhrMedian: $0.rhrMedian,
                sampleCount: 60
            )
        }

        let response = try await APIClient.shared.syncRecovery(
            recovery: syncData, baseline: baselineData
        )
        guard response.synced else {
            throw URLError(.badServerResponse)
        }
    }

    // MARK: - Helpers

    private func backfillState(for key: String, days: Int?) -> HistoryBackfillState {
        let done = userDefaults.bool(forKey: key)
        return HistoryBackfillState(
            key: key,
            done: done,
            shouldMark: days == nil,
            syncDays: days ?? (done ? 7 : 3650)
        )
    }

    private func readHistory<Value>(
        label: String,
        query: () async throws -> Value
    ) async -> Result<Value, HealthHistorySyncFailure> {
        do {
            return .success(try await query())
        } catch HealthKitError.notAvailable {
            return .failure(.unavailable)
        } catch {
            logHistorySyncFailure("\(label) query", error: error)
            return .failure(.query)
        }
    }

    private func loadExistingDates(
        label: String,
        days: Int?,
        syncDays: Int,
        fetch: (Int) async throws -> Set<String>
    ) async -> Result<Set<String>, HealthHistorySyncFailure> {
        guard days == nil else { return .success([]) }
        do {
            return .success(try await fetch(syncDays))
        } catch {
            logHistorySyncFailure("\(label) history lookup", error: error)
            return .failure(.history)
        }
    }

    private func finishHistorySync<Entry>(
        label: String,
        sampleCount: Int,
        entries: [Entry],
        backfill: HistoryBackfillState,
        upload: @MainActor ([Entry]) async throws -> Int
    ) async -> HealthSyncOutcome {
        guard !entries.isEmpty else {
            markBackfillComplete(backfill)
            return .successfulRead(sampleCount: sampleCount, newEntryCount: 0)
        }

        let totalAdded: Int
        do {
            totalAdded = try await syncInBatches(entries, upload: upload)
        } catch {
            logHistorySyncFailure("\(label) upload", error: error)
            return .failed(.upload)
        }

        DebugLogger.info(
            "Synced \(totalAdded) \(label) entries",
            attributes: ["source": "HealthKitSyncService"]
        )
        markBackfillComplete(backfill)
        return .successfulRead(
            sampleCount: sampleCount,
            newEntryCount: entries.count,
            uploadedCount: totalAdded
        )
    }

    private func aggregateByDate<T>(
        _ readings: [T],
        valueExtractor: (T) -> Double
    ) -> [String: [Double]] where T: DateBearing {
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd"
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")

        var daily: [String: [Double]] = [:]
        for reading in readings {
            let dateStr = dateFormatter.string(from: reading.date)
            daily[dateStr, default: []].append(valueExtractor(reading))
        }
        return daily
    }

    private func existingHRVDates(days: Int) async throws -> Set<String> {
        let entries = try await APIClient.shared.getHRVHistory(days: days)
        return Set(entries.map(\.date))
    }

    private func existingRHRDates(days: Int) async throws -> Set<String> {
        let entries = try await APIClient.shared.getRHRHistory(days: days)
        return Set(entries.map(\.date))
    }

    private func syncInBatches<T>(
        _ entries: [T],
        upload: @MainActor ([T]) async throws -> Int
    ) async throws -> Int {
        var totalAdded = 0
        for batchStart in stride(from: 0, to: entries.count, by: 500) {
            let batchEnd = min(batchStart + 500, entries.count)
            let batch = Array(entries[batchStart..<batchEnd])
            totalAdded += try await upload(batch)
        }
        return totalAdded
    }

    private func markBackfillComplete(forKey key: String, done: Bool, shouldMark: Bool) {
        if shouldMark && !done {
            userDefaults.set(true, forKey: key)
        }
    }

    private func markBackfillComplete(_ state: HistoryBackfillState) {
        markBackfillComplete(
            forKey: state.key,
            done: state.done,
            shouldMark: state.shouldMark
        )
    }

    private func logHistorySyncFailure(_ label: String, error: Error) {
        DebugLogger.error("\(label) failed (non-fatal): \(error)", attributes: ["source": "HealthKitSyncService"])
        HealthKitBackgroundLogger.error("\(label) failed: \(error.localizedDescription)")
    }
}

/// Protocol for types with a date property
protocol DateBearing {
    var date: Date { get }
}

extension HRVReading: DateBearing {}
extension RHRReading: DateBearing {}
