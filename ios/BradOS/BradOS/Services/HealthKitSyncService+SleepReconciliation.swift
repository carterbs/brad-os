import Foundation
import BradOSCore

/// Clock and calendar context used to bound sleep history reconciliation.
struct SleepHistoryReconciliationContext {
    let now: Date
    let calendar: Calendar
    let timeZone: TimeZone

    init(
        now: Date = Date(),
        calendar: Calendar = .current,
        timeZone: TimeZone = .current
    ) {
        self.now = now
        var adjustedCalendar = calendar
        adjustedCalendar.timeZone = timeZone
        self.calendar = adjustedCalendar
        self.timeZone = timeZone
    }
}

/// Pure reconciliation rules for repairing incomplete sleep history without
/// regressing fuller or unrelated records.
enum SleepHistoryReconciler {
    /// Bounded catch-up range for chart history on normal foreground syncs.
    static let catchUpDays = 365

    static func entriesToUpload(
        healthKitNights: [(date: String, metrics: SleepMetrics)],
        existingEntries: [SleepHistoryEntry],
        windowDays: Int,
        context: SleepHistoryReconciliationContext = SleepHistoryReconciliationContext()
    ) -> [SleepSyncEntry] {
        let eligibleDateSet = eligibleDates(
            healthKitNights: healthKitNights,
            windowDays: windowDays,
            context: context
        )
        guard !eligibleDateSet.isEmpty else { return [] }

        let existingByDate = existingEntriesByDate(existingEntries)
        let observations = mergedObservations(healthKitNights)

        var entries: [SleepSyncEntry] = []
        for date in eligibleDateSet.sorted(by: >) {
            guard let metrics = observations[date],
                  let entry = makeEntry(date: date, metrics: metrics),
                  shouldUpload(entry, existing: existingByDate[date])
            else { continue }
            entries.append(entry)
        }
        return entries
    }

    /// Dates fully inside a `windowDays + 1` fetch.
    ///
    /// Fetching one extra day pushes the potentially clipped boundary night
    /// outside the requested window. The boundary day and any future date are
    /// excluded so partial reads cannot overwrite complete nights.
    static func eligibleDates(
        healthKitNights: [(date: String, metrics: SleepMetrics)],
        windowDays: Int,
        context: SleepHistoryReconciliationContext = SleepHistoryReconciliationContext()
    ) -> Set<String> {
        guard windowDays > 0 else { return [] }
        let fetchedDays = windowDays + 1
        let startDate = context.calendar.date(byAdding: .day, value: -fetchedDays, to: context.now) ?? context.now
        let startDay = context.calendar.startOfDay(for: startDate)
        let leadingCutoffDate = context.calendar.date(byAdding: .day, value: 1, to: startDay) ?? startDay
        let formatter = dayFormatter(timeZone: context.timeZone)
        let leadingCutoff = formatter.string(from: leadingCutoffDate)
        let today = formatter.string(from: context.now)

        let sortedEligibleDates = Set(healthKitNights.map { $0.date })
            .filter { $0 > leadingCutoff && $0 <= today }
            .sorted(by: >)
        return Set(sortedEligibleDates.prefix(windowDays))
    }

    static func makeEntry(date: String, metrics: SleepMetrics) -> SleepSyncEntry? {
        guard isConsistent(metrics) else { return nil }
        let entry = makeLegacyEntry(date: date, metrics: metrics)
        guard entry.totalSleepMinutes > 0, entry.totalSleepMinutes <= 24 * 60 else { return nil }
        let components = [
            entry.inBedMinutes,
            entry.coreMinutes,
            entry.deepMinutes,
            entry.remMinutes,
            entry.awakeMinutes
        ]
        guard components.allSatisfy({ $0 >= 0 && $0 <= 24 * 60 }) else { return nil }
        return entry
    }

    static func makeLegacyEntry(date: String, metrics: SleepMetrics) -> SleepSyncEntry {
        SleepSyncEntry(
            date: date,
            totalSleepMinutes: Int(metrics.totalSleep / 60),
            inBedMinutes: Int(metrics.inBed / 60),
            coreMinutes: Int(metrics.core / 60),
            deepMinutes: Int(metrics.deep / 60),
            remMinutes: Int(metrics.rem / 60),
            awakeMinutes: Int(metrics.awake / 60),
            sleepEfficiency: min(metrics.efficiency, 100),
            source: "healthkit"
        )
    }

    static func shouldUpload(
        _ candidate: SleepSyncEntry,
        existing: SleepHistoryEntry?
    ) -> Bool {
        guard let existing else { return true }
        guard isDeviceDerived(existing) else { return false }
        return candidate.totalSleepMinutes > existing.totalSleepMinutes
    }

    static func isConsistent(_ metrics: SleepMetrics) -> Bool {
        let durations = [
            metrics.inBed,
            metrics.totalSleep,
            metrics.core,
            metrics.deep,
            metrics.rem,
            metrics.awake
        ]
        guard durations.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return false }
        guard metrics.totalSleep > 0 else { return false }
        let stageTotal = metrics.core + metrics.deep + metrics.rem
        return abs(metrics.totalSleep - stageTotal) <= 1
    }

    static func isDeviceDerived(_ entry: SleepHistoryEntry) -> Bool {
        // Legacy sleep records omitted `source`; the sleep history endpoint is
        // HealthKit-derived, so only an explicit unrelated source is protected.
        guard let source = entry.source else { return true }
        return source == "healthkit"
    }

    private static func mergedObservations(
        _ healthKitNights: [(date: String, metrics: SleepMetrics)]
    ) -> [String: SleepMetrics] {
        var observations: [String: SleepMetrics] = [:]
        for night in healthKitNights {
            var metrics = observations[night.date] ?? SleepMetrics()
            metrics.inBed += night.metrics.inBed
            metrics.totalSleep += night.metrics.totalSleep
            metrics.core += night.metrics.core
            metrics.deep += night.metrics.deep
            metrics.rem += night.metrics.rem
            metrics.awake += night.metrics.awake
            observations[night.date] = metrics
        }
        return observations
    }

    private static func existingEntriesByDate(
        _ entries: [SleepHistoryEntry]
    ) -> [String: SleepHistoryEntry] {
        var result: [String: SleepHistoryEntry] = [:]
        for entry in entries {
            if let current = result[entry.date] {
                result[entry.date] = preferredExisting(current, entry)
            } else {
                result[entry.date] = entry
            }
        }
        return result
    }

    private static func preferredExisting(
        _ current: SleepHistoryEntry,
        _ candidate: SleepHistoryEntry
    ) -> SleepHistoryEntry {
        if !isDeviceDerived(current) { return current }
        if !isDeviceDerived(candidate) { return candidate }
        return current.totalSleepMinutes >= candidate.totalSleepMinutes ? current : candidate
    }

    private static func dayFormatter(timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        return formatter
    }
}

/// Orchestrates one bounded sleep history reconciliation pass.
@MainActor
enum SleepHistorySyncEngine {
    static func run(
        windowDays: Int,
        context: SleepHistoryReconciliationContext = SleepHistoryReconciliationContext(),
        fetchHealthKit: @MainActor (Int) async throws -> [(date: String, metrics: SleepMetrics)],
        fetchExisting: @MainActor (Int) async throws -> [SleepHistoryEntry],
        upload: @MainActor ([SleepSyncEntry]) async throws -> Int,
        logFailure: @MainActor (String, Error) -> Void
    ) async -> HealthSyncOutcome {
        let fetchDays = windowDays + 1
        let healthKitNights: [(date: String, metrics: SleepMetrics)]
        do {
            healthKitNights = try await fetchHealthKit(fetchDays)
        } catch HealthKitError.notAvailable {
            return .unavailable
        } catch {
            logFailure("query", error)
            return .failed(.query)
        }

        guard !healthKitNights.isEmpty else {
            return .successfulRead(sampleCount: 0, newEntryCount: 0)
        }

        let existingEntries: [SleepHistoryEntry]
        do {
            existingEntries = try await fetchExisting(fetchDays)
        } catch {
            logFailure("history lookup", error)
            return .failed(.history)
        }

        let entries = SleepHistoryReconciler.entriesToUpload(
            healthKitNights: healthKitNights,
            existingEntries: existingEntries,
            windowDays: windowDays,
            context: context
        )
        guard !entries.isEmpty else {
            return .successfulRead(sampleCount: healthKitNights.count, newEntryCount: 0)
        }

        let uploadedCount: Int
        do {
            uploadedCount = try await uploadInBatches(entries, upload: upload)
        } catch {
            logFailure("upload", error)
            return .failed(.upload)
        }

        DebugLogger.info(
            "Synced \(uploadedCount) Sleep entries",
            attributes: ["source": "HealthKitSyncService"]
        )
        return .successfulRead(
            sampleCount: healthKitNights.count,
            newEntryCount: entries.count,
            uploadedCount: uploadedCount
        )
    }

    private static func uploadInBatches(
        _ entries: [SleepSyncEntry],
        upload: @MainActor ([SleepSyncEntry]) async throws -> Int
    ) async throws -> Int {
        var totalAdded = 0
        for batchStart in stride(from: 0, to: entries.count, by: 500) {
            let batchEnd = min(batchStart + 500, entries.count)
            let batch = Array(entries[batchStart..<batchEnd])
            totalAdded += try await upload(batch)
        }
        return totalAdded
    }
}
