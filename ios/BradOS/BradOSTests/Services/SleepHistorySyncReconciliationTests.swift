import Foundation
import Testing
@testable import Brad_OS
import BradOSCore

@Suite @MainActor
struct SleepHistorySyncReconciliationTests {

    // MARK: - Rolling Refresh

    @Test
    func rollingRefreshFetchesExtraDayAndExcludesClippedLeadingAndFutureNights() async throws {
        let store = try makeDefaults()
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let service = makeService(defaults: store.defaults)
        let now = try utcDate(2026, 12, 29, 10)
        let timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar(identifier: .gregorian)

        let recorder = SleepSyncRecorder()
        let existing = [
            historyEntry(date: "2026-12-22", totalMinutes: 420),
            historyEntry(date: "2026-12-28", totalMinutes: 400),
            historyEntry(date: "2026-12-29", totalMinutes: 300)
        ]
        let healthKitNights: [(date: String, metrics: SleepMetrics)] = [
            ("2026-12-30", sleepMetrics(totalMinutes: 60)),
            ("2026-12-29", sleepMetrics(totalMinutes: 410)),
            ("2026-12-28", sleepMetrics(totalMinutes: 250)),
            ("2026-12-23", sleepMetrics(totalMinutes: 390)),
            ("2026-12-22", sleepMetrics(totalMinutes: 180))
        ]

        let outcome = await service.runSleepHistorySync(
            days: 7,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { fetchDays in
                recorder.requestedHealthKitDays.append(fetchDays)
                return healthKitNights
            },
            fetchExisting: { fetchDays in
                recorder.requestedExistingDays.append(fetchDays)
                return existing
            },
            upload: { entries in
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(recorder.requestedHealthKitDays == [8])
        #expect(recorder.requestedExistingDays == [8])
        #expect(recorder.uploadedEntries.map(\.date) == ["2026-12-29", "2026-12-23"])
        #expect(recorder.uploadedEntries.first?.totalSleepMinutes == 410)
        #expect(recorder.uploadedEntries.last?.totalSleepMinutes == 390)
        #expect(!recorder.uploadedEntries.contains { $0.date == "2026-12-22" })
        #expect(!recorder.uploadedEntries.contains { $0.date == "2026-12-30" })
        #expect(outcome == .synced(count: 2))
        #expect(!store.defaults.bool(forKey: service.sleepBackfillCompleteKey))
    }

    @Test
    func rollingRefreshKeepsOldestCompleteNightWhenBoundaryNightIsAbsent() async throws {
        let store = try makeDefaults()
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let service = makeService(defaults: store.defaults)
        let now = try utcDate(2026, 12, 29, 23)
        let timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar(identifier: .gregorian)

        let recorder = SleepSyncRecorder()
        let healthKitNights: [(date: String, metrics: SleepMetrics)] = [
            ("2026-12-24", sleepMetrics(totalMinutes: 400)),
            ("2026-12-23", sleepMetrics(totalMinutes: 420))
        ]

        let outcome = await service.runSleepHistorySync(
            days: 7,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { _ in healthKitNights },
            fetchExisting: { _ in [] },
            upload: { entries in
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(recorder.uploadedEntries.map(\.date) == ["2026-12-24", "2026-12-23"])
        #expect(outcome == .synced(count: 2))
    }

    @Test
    func backgroundRefreshUpdatesRecentNightOnlyWhenLonger() async throws {
        let store = try makeDefaults()
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let service = makeService(defaults: store.defaults)
        let now = try utcDate(2026, 12, 29, 10)
        let timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar(identifier: .gregorian)

        let recorder = SleepSyncRecorder()
        let existing = [
            historyEntry(date: "2026-12-29", totalMinutes: 300),
            historyEntry(date: "2026-12-28", totalMinutes: 480),
            historyEntry(date: "2026-12-27", totalMinutes: 420)
        ]
        let healthKitNights: [(date: String, metrics: SleepMetrics)] = [
            ("2026-12-29", sleepMetrics(totalMinutes: 430)),
            ("2026-12-28", sleepMetrics(totalMinutes: 360)),
            ("2026-12-27", sleepMetrics(totalMinutes: 420))
        ]

        let outcome = await service.runSleepHistorySync(
            days: 7,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { _ in healthKitNights },
            fetchExisting: { _ in existing },
            upload: { entries in
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(recorder.uploadedEntries.map(\.date) == ["2026-12-29"])
        #expect(recorder.uploadedEntries.first?.totalSleepMinutes == 430)
        #expect(outcome == .synced(count: 1))
    }

    @Test
    func eligibleDatesExcludesBoundaryAndFutureAtLateHour() throws {
        let now = try utcDate(2026, 12, 29, 23)
        let context = try makeContext(now: now)
        let nights: [(date: String, metrics: SleepMetrics)] = [
            ("2026-12-22", sleepMetrics(totalMinutes: 180)),
            ("2026-12-23", sleepMetrics(totalMinutes: 420)),
            ("2026-12-29", sleepMetrics(totalMinutes: 420)),
            ("2026-12-30", sleepMetrics(totalMinutes: 60))
        ]

        let dates = SleepHistoryReconciler.eligibleDates(
            healthKitNights: nights,
            windowDays: 7,
            context: context
        )

        #expect(dates == ["2026-12-23", "2026-12-29"])
    }

    // MARK: - Foreground Catch-Up

    @Test
    func yearRepairRetriesEmptyReadsThenReturnsToWeeklySync() async throws {
        let store = try makeDefaults()
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let service = makeService(defaults: store.defaults)
        store.defaults.set(true, forKey: service.sleepBackfillCompleteKey)
        let now = try utcDate(2026, 12, 29, 10)
        let zone = try #require(TimeZone(secondsFromGMT: 0))
        let recorder = SleepSyncRecorder()
        for attempt in 0..<3 {
            _ = await service.runSleepHistorySync(
                days: nil, now: now, calendar: Calendar(identifier: .gregorian), timeZone: zone,
                fetchHealthKit: { days in
                    recorder.requestedHealthKitDays.append(days)
                    return attempt == 0 ? [] : [("2026-12-29", sleepMetrics(totalMinutes: 415))]
                },
                fetchExisting: { _ in [historyEntry(date: "2026-12-29", totalMinutes: 415)] },
                upload: { _ in Issue.record("An unchanged night should not upload"); return 0 }
            )
        }
        #expect(recorder.requestedHealthKitDays == [366, 366, 8])
    }

    @Test
    func foregroundCatchUpRepairsOldShortDeviceDerivedRecord() async throws {
        let store = try makeDefaults()
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let service = makeService(defaults: store.defaults)
        store.defaults.set(true, forKey: service.sleepBackfillCompleteKey)
        let now = try utcDate(2026, 12, 29, 10)
        let timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar(identifier: .gregorian)

        let recorder = SleepSyncRecorder()
        let existing = [historyEntry(date: "2026-03-15", totalMinutes: 180)]
        let healthKitNights: [(date: String, metrics: SleepMetrics)] = [
            ("2026-03-15", sleepMetrics(totalMinutes: 420))
        ]

        let outcome = await service.runSleepHistorySync(
            days: nil,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { fetchDays in
                recorder.requestedHealthKitDays.append(fetchDays)
                return healthKitNights
            },
            fetchExisting: { fetchDays in
                recorder.requestedExistingDays.append(fetchDays)
                return existing
            },
            upload: { entries in
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(recorder.requestedHealthKitDays == [366])
        #expect(recorder.requestedExistingDays == [366])
        #expect(recorder.uploadedEntries.map(\.date) == ["2026-03-15"])
        #expect(recorder.uploadedEntries.first?.totalSleepMinutes == 420)
        #expect(outcome == .synced(count: 1))
    }

    @Test
    func foregroundCatchUpRepairsLegacyRecordWithoutSource() async throws {
        let store = try makeDefaults()
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let service = makeService(defaults: store.defaults)
        store.defaults.set(true, forKey: service.sleepBackfillCompleteKey)
        let now = try utcDate(2026, 12, 29, 10)
        let timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar(identifier: .gregorian)

        let recorder = SleepSyncRecorder()
        let existing = [historyEntry(date: "2026-05-01", totalMinutes: 240, source: nil)]
        let healthKitNights: [(date: String, metrics: SleepMetrics)] = [
            ("2026-05-01", sleepMetrics(totalMinutes: 400))
        ]

        let outcome = await service.runSleepHistorySync(
            days: nil,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { _ in healthKitNights },
            fetchExisting: { _ in existing },
            upload: { entries in
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(recorder.uploadedEntries.map(\.date) == ["2026-05-01"])
        #expect(recorder.uploadedEntries.first?.totalSleepMinutes == 400)
        #expect(outcome == .synced(count: 1))
    }

    @Test
    func legitimateShortExistingRecordIsPreservedWhenHealthKitReadIsShorter() async throws {
        let store = try makeDefaults()
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let service = makeService(defaults: store.defaults)
        store.defaults.set(true, forKey: service.sleepBackfillCompleteKey)
        let now = try utcDate(2026, 12, 29, 10)
        let timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar(identifier: .gregorian)

        let recorder = SleepSyncRecorder()
        let existing = [historyEntry(date: "2026-06-10", totalMinutes: 210)]
        let healthKitNights: [(date: String, metrics: SleepMetrics)] = [
            ("2026-06-10", sleepMetrics(totalMinutes: 150))
        ]

        let outcome = await service.runSleepHistorySync(
            days: nil,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { _ in healthKitNights },
            fetchExisting: { _ in existing },
            upload: { entries in
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(recorder.uploadedEntries.isEmpty)
        #expect(outcome == .upToDate)
    }

    @Test
    func legitimateShortHealthKitNightIsUploadedWhenMissing() async throws {
        let store = try makeDefaults()
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let service = makeService(defaults: store.defaults)
        store.defaults.set(true, forKey: service.sleepBackfillCompleteKey)
        let now = try utcDate(2026, 12, 29, 10)
        let timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar(identifier: .gregorian)

        let recorder = SleepSyncRecorder()
        let healthKitNights: [(date: String, metrics: SleepMetrics)] = [
            ("2026-06-10", sleepMetrics(totalMinutes: 210))
        ]

        let outcome = await service.runSleepHistorySync(
            days: nil,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { _ in healthKitNights },
            fetchExisting: { _ in [] },
            upload: { entries in
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(recorder.uploadedEntries.map(\.date) == ["2026-06-10"])
        #expect(recorder.uploadedEntries.first?.totalSleepMinutes == 210)
        #expect(outcome == .synced(count: 1))
    }

    @Test
    func unrelatedSourceAndInconsistentObservationAreNotUploaded() async throws {
        let store = try makeDefaults()
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let service = makeService(defaults: store.defaults)
        store.defaults.set(true, forKey: service.sleepBackfillCompleteKey)
        let now = try utcDate(2026, 12, 29, 10)
        let timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar(identifier: .gregorian)

        let recorder = SleepSyncRecorder()
        let existing = [
            historyEntry(date: "2026-04-01", totalMinutes: 300, source: "manual"),
            historyEntry(date: "2026-04-02", totalMinutes: 300, source: "healthkit")
        ]
        let healthKitNights: [(date: String, metrics: SleepMetrics)] = [
            ("2026-04-01", sleepMetrics(totalMinutes: 480)),
            ("2026-04-02", inconsistentMetrics(totalMinutes: 480, stageMinutes: 400)),
            ("2026-04-03", inconsistentMetrics(totalMinutes: 480, stageMinutes: 400))
        ]

        let outcome = await service.runSleepHistorySync(
            days: nil,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { _ in healthKitNights },
            fetchExisting: { _ in existing },
            upload: { entries in
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(recorder.uploadedEntries.isEmpty)
        #expect(outcome == .upToDate)
    }

    @Test
    func reconciliationSkipsZeroNegativeAndNonFiniteObservations() async throws {
        let store = try makeDefaults()
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let service = makeService(defaults: store.defaults)
        store.defaults.set(true, forKey: service.sleepBackfillCompleteKey)
        let now = try utcDate(2026, 12, 29, 10)
        let timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar(identifier: .gregorian)

        let recorder = SleepSyncRecorder()
        let healthKitNights: [(date: String, metrics: SleepMetrics)] = [
            ("2026-04-10", SleepMetrics(inBed: 3600, totalSleep: 0, core: 0, deep: 0, rem: 0, awake: 3600)),
            ("2026-04-11", SleepMetrics(inBed: 3600, totalSleep: -60, core: -60, deep: 0, rem: 0, awake: 0)),
            ("2026-04-12", SleepMetrics(inBed: .nan, totalSleep: 25_200, core: 25_200, deep: 0, rem: 0, awake: 0))
        ]

        let outcome = await service.runSleepHistorySync(
            days: nil,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { _ in healthKitNights },
            fetchExisting: { _ in [] },
            upload: { entries in
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(recorder.uploadedEntries.isEmpty)
        #expect(outcome == .upToDate)
    }

    // MARK: - Retry Semantics

    @Test
    func foregroundCatchUpRetriesAfterHistoryLookupFailure() async throws {
        let store = try makeDefaults()
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let service = makeService(defaults: store.defaults)
        store.defaults.set(true, forKey: service.sleepBackfillCompleteKey)
        let now = try utcDate(2026, 12, 29, 10)
        let timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar(identifier: .gregorian)

        let recorder = SleepSyncRecorder()
        recorder.existingFetchFailuresRemaining = 1
        let existing = [historyEntry(date: "2026-03-15", totalMinutes: 180)]
        let healthKitNights: [(date: String, metrics: SleepMetrics)] = [
            ("2026-03-15", sleepMetrics(totalMinutes: 420))
        ]

        let firstOutcome = await service.runSleepHistorySync(
            days: nil,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { _ in healthKitNights },
            fetchExisting: { _ in
                recorder.existingFetchCount += 1
                if recorder.existingFetchFailuresRemaining > 0 {
                    recorder.existingFetchFailuresRemaining -= 1
                    throw URLError(.timedOut)
                }
                return existing
            },
            upload: { entries in
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(firstOutcome == .failed(.history))
        #expect(recorder.uploadedEntries.isEmpty)

        let retryOutcome = await service.runSleepHistorySync(
            days: nil,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { _ in healthKitNights },
            fetchExisting: { _ in
                recorder.existingFetchCount += 1
                return existing
            },
            upload: { entries in
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(retryOutcome == .synced(count: 1))
        #expect(recorder.existingFetchCount == 2)
        #expect(recorder.uploadedEntries.map(\.date) == ["2026-03-15"])
    }

    @Test
    func foregroundCatchUpRetriesAfterUploadFailure() async throws {
        let store = try makeDefaults()
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let service = makeService(defaults: store.defaults)
        store.defaults.set(true, forKey: service.sleepBackfillCompleteKey)
        let now = try utcDate(2026, 12, 29, 10)
        let timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar(identifier: .gregorian)

        let recorder = SleepSyncRecorder()
        recorder.uploadFailuresRemaining = 1
        let existing = [historyEntry(date: "2026-03-15", totalMinutes: 180)]
        let healthKitNights: [(date: String, metrics: SleepMetrics)] = [
            ("2026-03-15", sleepMetrics(totalMinutes: 420))
        ]

        let firstOutcome = await service.runSleepHistorySync(
            days: nil,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { _ in healthKitNights },
            fetchExisting: { _ in existing },
            upload: { entries in
                recorder.uploadAttempts.append(entries)
                if recorder.uploadFailuresRemaining > 0 {
                    recorder.uploadFailuresRemaining -= 1
                    throw URLError(.badServerResponse)
                }
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(firstOutcome == .failed(.upload))
        #expect(recorder.uploadedEntries.isEmpty)
        #expect(recorder.uploadAttempts.count == 1)

        let retryOutcome = await service.runSleepHistorySync(
            days: nil,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { _ in healthKitNights },
            fetchExisting: { _ in existing },
            upload: { entries in
                recorder.uploadAttempts.append(entries)
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(retryOutcome == .synced(count: 1))
        #expect(recorder.uploadAttempts.count == 2)
        #expect(recorder.uploadedEntries.map(\.date) == ["2026-03-15"])
    }

    // MARK: - Initial Backfill

    @Test
    func initialBackfillPreservesTenYearRangeAndExistingDates() async throws {
        let store = try makeDefaults()
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let service = makeService(defaults: store.defaults)
        let now = try utcDate(2026, 12, 29, 10)
        let timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar(identifier: .gregorian)

        let recorder = SleepSyncRecorder()
        let existing = [historyEntry(date: "2026-12-28", totalMinutes: 120)]
        let healthKitNights: [(date: String, metrics: SleepMetrics)] = [
            ("2026-12-29", sleepMetrics(totalMinutes: 420)),
            ("2026-12-28", sleepMetrics(totalMinutes: 420))
        ]

        let outcome = await service.runSleepHistorySync(
            days: nil,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { fetchDays in
                recorder.requestedHealthKitDays.append(fetchDays)
                return healthKitNights
            },
            fetchExisting: { fetchDays in
                recorder.requestedExistingDays.append(fetchDays)
                return existing
            },
            upload: { entries in
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(recorder.requestedHealthKitDays == [3650])
        #expect(recorder.requestedExistingDays == [3650])
        #expect(recorder.uploadedEntries.map(\.date) == ["2026-12-29"])
        #expect(store.defaults.bool(forKey: service.sleepBackfillCompleteKey))
        #expect(outcome == .synced(count: 1))
    }

    @Test
    func initialBackfillEmptyHealthKitMarksCompleteAndReturnsNoVisibleSamples() async throws {
        let store = try makeDefaults()
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let service = makeService(defaults: store.defaults)
        let now = try utcDate(2026, 12, 29, 10)
        let timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar(identifier: .gregorian)

        let recorder = SleepSyncRecorder()
        let outcome = await service.runSleepHistorySync(
            days: nil,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { _ in [] },
            fetchExisting: { fetchDays in
                recorder.requestedExistingDays.append(fetchDays)
                return []
            },
            upload: { entries in
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(outcome == .noVisibleSamples)
        #expect(recorder.requestedExistingDays.isEmpty)
        #expect(recorder.uploadedEntries.isEmpty)
        #expect(store.defaults.bool(forKey: service.sleepBackfillCompleteKey))
    }

    @Test
    func initialBackfillZeroSleepNightsMarksCompleteAndReturnsUpToDate() async throws {
        let store = try makeDefaults()
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let service = makeService(defaults: store.defaults)
        let now = try utcDate(2026, 12, 29, 10)
        let timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar(identifier: .gregorian)

        let recorder = SleepSyncRecorder()
        let healthKitNights: [(date: String, metrics: SleepMetrics)] = [
            ("2026-12-29", SleepMetrics(inBed: 3600, totalSleep: 0, core: 0, deep: 0, rem: 0, awake: 3600))
        ]

        let outcome = await service.runSleepHistorySync(
            days: nil,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { _ in healthKitNights },
            fetchExisting: { _ in [] },
            upload: { entries in
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(outcome == .upToDate)
        #expect(recorder.uploadedEntries.isEmpty)
        #expect(store.defaults.bool(forKey: service.sleepBackfillCompleteKey))
    }

    @Test
    func initialBackfillUnavailableDoesNotMarkComplete() async throws {
        let store = try makeDefaults()
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let service = makeService(defaults: store.defaults)
        let now = try utcDate(2026, 12, 29, 10)
        let timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar(identifier: .gregorian)

        let outcome = await service.runSleepHistorySync(
            days: nil,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { _ in throw HealthKitError.notAvailable },
            fetchExisting: { _ in [] },
            upload: { _ in 0 }
        )

        #expect(outcome == .unavailable)
        #expect(!store.defaults.bool(forKey: service.sleepBackfillCompleteKey))
    }

    @Test
    func initialBackfillQueryFailureRetriesAndDoesNotMarkComplete() async throws {
        let store = try makeDefaults()
        defer { store.defaults.removePersistentDomain(forName: store.name) }
        let service = makeService(defaults: store.defaults)
        let now = try utcDate(2026, 12, 29, 10)
        let timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar(identifier: .gregorian)

        let recorder = SleepSyncRecorder()
        recorder.healthKitFailuresRemaining = 1
        let healthKitNights: [(date: String, metrics: SleepMetrics)] = [
            ("2026-12-29", sleepMetrics(totalMinutes: 420))
        ]

        let firstOutcome = await service.runSleepHistorySync(
            days: nil,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { _ in
                if recorder.healthKitFailuresRemaining > 0 {
                    recorder.healthKitFailuresRemaining -= 1
                    throw URLError(.timedOut)
                }
                return healthKitNights
            },
            fetchExisting: { _ in [] },
            upload: { entries in
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(firstOutcome == .failed(.query))
        #expect(!store.defaults.bool(forKey: service.sleepBackfillCompleteKey))

        let retryOutcome = await service.runSleepHistorySync(
            days: nil,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            fetchHealthKit: { _ in healthKitNights },
            fetchExisting: { _ in [] },
            upload: { entries in
                recorder.uploadedBatches.append(entries)
                return entries.count
            }
        )

        #expect(retryOutcome == .synced(count: 1))
        #expect(store.defaults.bool(forKey: service.sleepBackfillCompleteKey))
    }

    // MARK: - Model Decode

    @Test
    func sleepHistoryEntryDecodesOptionalSource() throws {
        let withSourceJSON = """
        {"id":"sleep-1","date":"2026-12-29","totalSleepMinutes":420,"coreMinutes":210,"deepMinutes":80,"remMinutes":130,"awakeMinutes":20,"sleepEfficiency":95,"source":"healthkit"}
        """.data(using: .utf8)
        let withSource = try JSONDecoder().decode(
            SleepHistoryEntry.self,
            from: try #require(withSourceJSON)
        )
        #expect(withSource.source == "healthkit")

        let legacyJSON = """
        {"id":"sleep-2","date":"2026-12-28","totalSleepMinutes":400,"coreMinutes":200,"deepMinutes":80,"remMinutes":120,"awakeMinutes":20,"sleepEfficiency":94}
        """.data(using: .utf8)
        let legacy = try JSONDecoder().decode(
            SleepHistoryEntry.self,
            from: try #require(legacyJSON)
        )
        #expect(legacy.source == nil)

        let roundTrip = try JSONDecoder().decode(
            SleepHistoryEntry.self,
            from: try JSONEncoder().encode(withSource)
        )
        #expect(roundTrip.source == "healthkit")
    }
}

// MARK: - Test Support

@MainActor
private final class SleepTestHealthKitManager: HealthKitManager {
    override var isHealthDataAvailable: Bool { true }

    override func refreshAuthorizationSetupStatus() async -> HealthDataSetupStatus {
        .requestCompleted
    }
}

@MainActor
private final class SleepSyncRecorder {
    var requestedHealthKitDays: [Int] = []
    var requestedExistingDays: [Int] = []
    var uploadedBatches: [[SleepSyncEntry]] = []
    var uploadAttempts: [[SleepSyncEntry]] = []
    var existingFetchCount = 0
    var existingFetchFailuresRemaining = 0
    var uploadFailuresRemaining = 0
    var healthKitFailuresRemaining = 0

    var uploadedEntries: [SleepSyncEntry] {
        uploadedBatches.flatMap { $0 }
    }
}

@MainActor
private func makeService(defaults: UserDefaults) -> HealthKitSyncService {
    HealthKitSyncService(
        healthKitManager: SleepTestHealthKitManager(),
        userDefaults: defaults,
        syntheticQAEnabled: false
    )
}

private func makeDefaults() throws -> (name: String, defaults: UserDefaults) {
    let name = "SleepHistorySyncReconciliationTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defaults.removePersistentDomain(forName: name)
    return (name, defaults)
}

private func utcDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 10) throws -> Date {
    let timeZone = try #require(TimeZone(secondsFromGMT: 0))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let components = DateComponents(year: year, month: month, day: day, hour: hour)
    return try #require(calendar.date(from: components))
}

private func makeContext(now: Date) throws -> SleepHistoryReconciliationContext {
    let timeZone = try #require(TimeZone(secondsFromGMT: 0))
    return SleepHistoryReconciliationContext(
        now: now,
        calendar: Calendar(identifier: .gregorian),
        timeZone: timeZone
    )
}

private func sleepMetrics(
    totalMinutes: Double,
    awakeMinutes: Double = 20,
    inBedExtraMinutes: Double = 30
) -> SleepMetrics {
    let core = (totalMinutes * 0.5).rounded()
    let deep = (totalMinutes * 0.2).rounded()
    let rem = totalMinutes - core - deep
    return SleepMetrics(
        inBed: (totalMinutes + inBedExtraMinutes) * 60,
        totalSleep: totalMinutes * 60,
        core: core * 60,
        deep: deep * 60,
        rem: rem * 60,
        awake: awakeMinutes * 60
    )
}

private func inconsistentMetrics(totalMinutes: Double, stageMinutes: Double) -> SleepMetrics {
    let core = (stageMinutes * 0.5).rounded()
    let deep = (stageMinutes * 0.2).rounded()
    let rem = stageMinutes - core - deep
    return SleepMetrics(
        inBed: (totalMinutes + 30) * 60,
        totalSleep: totalMinutes * 60,
        core: core * 60,
        deep: deep * 60,
        rem: rem * 60,
        awake: 20 * 60
    )
}

private func historyEntry(
    date: String,
    totalMinutes: Int,
    source: String? = "healthkit"
) -> SleepHistoryEntry {
    let core = totalMinutes / 2
    let deep = totalMinutes / 5
    let rem = max(totalMinutes - core - deep, 0)
    let inBed = totalMinutes + 20
    let efficiency = inBed > 0 ? Double(totalMinutes) / Double(inBed) * 100 : 0
    return SleepHistoryEntry(
        id: date,
        date: date,
        totalSleepMinutes: totalMinutes,
        coreMinutes: core,
        deepMinutes: deep,
        remMinutes: rem,
        awakeMinutes: 20,
        sleepEfficiency: efficiency,
        source: source
    )
}
