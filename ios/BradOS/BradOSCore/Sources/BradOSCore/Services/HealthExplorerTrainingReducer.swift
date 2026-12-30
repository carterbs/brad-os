import Foundation

enum HealthExplorerTrainingReducer {
    static func reduce(_ snapshot: HealthExplorerSnapshot) -> HealthTrainingData {
        let activities = HealthHistoryReconciliation.reconcile(
            legacy: snapshot.legacyActivities,
            imported: snapshot.workouts,
            timeZone: snapshot.window.timeZone
        )
        return reduce(snapshot, activities: activities)
    }

    static func reduceCancellable(_ snapshot: HealthExplorerSnapshot) throws -> HealthTrainingData {
        let activities = try HealthHistoryReconciliation.reconcileCancellable(
            legacy: snapshot.legacyActivities,
            imported: snapshot.workouts,
            timeZone: snapshot.window.timeZone
        )
        try Task.checkCancellation()
        let data = reduce(snapshot, activities: activities)
        try Task.checkCancellation()
        return data
    }

    private static func reduce(
        _ snapshot: HealthExplorerSnapshot,
        activities: [ReconciledActivity]
    ) -> HealthTrainingData {
        let window = snapshot.window
        let combinedEntries = combineEntries(snapshot.trainingCalendar?.entries ?? [])
        let currentEntries = combinedEntries.filter { window.current.contains(day: $0.date) }
        let rawSummary = snapshot.trainingSummary ?? snapshot.trainingCalendar?.summary
        let summaryState = snapshot.trainingSummaryState ?? snapshot.sourceState(.training)
        let calendarState = snapshot.trainingCalendarState ?? snapshot.sourceState(.training)
        let summary = rawSummary.map { summaryData($0, entries: combinedEntries, window: window) }
        let days = trainingDays(entries: currentEntries, window: window)
        let trainingActivities = HealthExplorerActivityReducer.trainingActivities(
            entries: currentEntries,
            window: window
        )
        let reconciled = HealthExplorerActivityReducer.reconciledActivities(activities, window: window)
        let merged = HealthExplorerActivityReducer.merge(
            training: trainingActivities,
            reconciled: reconciled,
            timeZone: window.timeZone
        )
        let breakdown = HealthExplorerActivityReducer.breakdown(activities: merged.confirmed)
        let totalDuration = HealthExplorerActivityReducer.totalDuration(merged.confirmed)
        let uncertainDuration = HealthExplorerActivityReducer.totalDuration(merged.uncertain)
        let coverage = coverage(
            snapshot: snapshot,
            entries: currentEntries,
            summary: summary,
            summaryState: summaryState,
            calendarState: calendarState
        )
        let notes = trainingNotes(
            snapshot: snapshot,
            summary: summary,
            calendarState: calendarState,
            uncertainCount: merged.uncertain.count,
            coverage: coverage
        )
        let overallState = combinedState(
            summaryState: summaryState,
            calendarState: calendarState,
            summary: summary
        )
        return HealthTrainingData(
            window: window,
            summary: summary,
            entries: currentEntries,
            days: days,
            confirmedActivities: merged.confirmed,
            uncertainActivities: merged.uncertain,
            totalRecordedSeconds: totalDuration,
            uncertainRecordedSeconds: uncertainDuration,
            breakdown: breakdown,
            latestActivity: merged.confirmed.first ?? merged.uncertain.first,
            coverage: coverage,
            state: overallState,
            summaryState: summary == nil ? summaryState : .available,
            calendarState: calendarState,
            notes: notes
        )
    }

    static func combineCalendarChunks(
        _ chunks: [HealthTrainingCalendar]
    ) -> [HealthTrainingEntry] {
        combineEntries(chunks.flatMap(\.entries))
    }

    static func combineEntries(
        _ entries: [HealthTrainingEntry]
    ) -> [HealthTrainingEntry] {
        var byKey: [String: HealthTrainingEntry] = [:]
        for entry in entries {
            let key = canonicalKey(entry)
            if let existing = byKey[key], entryRank(entry) <= entryRank(existing) {
                continue
            }
            byKey[key] = entry
        }
        return byKey.values.sorted(by: sortEntries)
    }

    private static func canonicalKey(_ entry: HealthTrainingEntry) -> String {
        if let planId = entry.planId, !planId.isEmpty {
            return "plan|\(planId)|\(entry.kind.rawValue)|\(entry.status.rawValue)"
        }
        return "id|\(entry.id)"
    }

    private static func entryRank(_ entry: HealthTrainingEntry) -> Int {
        let completion = entry.status == .completed ? 1_000 : 0
        return completion + entry.credit * 100
    }

    private static func sortEntries(
        _ lhs: HealthTrainingEntry,
        _ rhs: HealthTrainingEntry
    ) -> Bool {
        if lhs.date != rhs.date { return lhs.date < rhs.date }
        let lhsTime = lhs.time ?? .distantPast
        let rhsTime = rhs.time ?? .distantPast
        if lhsTime != rhsTime { return lhsTime < rhsTime }
        return lhs.id < rhs.id
    }

    private static func summaryData(
        _ raw: HealthTrainingSummary,
        entries: [HealthTrainingEntry],
        window: HealthRangeWindow
    ) -> HealthTrainingSummaryData {
        let period = periodCounts(entries: entries, window: window)
        let periodPercent = period.eligible == 0
            ? nil
            : Int((Double(period.completed) / Double(period.eligible) * 100).rounded())
        let timeZone = TimeZone(identifier: raw.timeZone) ?? window.timeZone
        return HealthTrainingSummaryData(
            currentStreak: raw.current,
            bestStreak: raw.best,
            periodCompleted: period.completed,
            periodEligible: period.eligible,
            periodAdherencePercent: periodPercent,
            last28DayCompleted: raw.completed,
            last28DayResolved: raw.resolved,
            last28DayPercent: raw.percent,
            pendingCount: raw.pending,
            todayCredit: raw.todayCredit,
            isDelayed: raw.delayed,
            todayDate: HealthHistoryDates.parseDay(raw.today, timeZone: timeZone),
            coverageStartDate: raw.coverageStart.flatMap {
                HealthHistoryDates.parseDay($0, timeZone: timeZone)
            },
            verifiedThroughDate: raw.verifiedThrough.flatMap {
                HealthHistoryDates.parseDay($0, timeZone: timeZone)
            },
            timeZoneIdentifier: raw.timeZone,
            todayString: raw.today
        )
    }

    private static func periodCounts(
        entries: [HealthTrainingEntry],
        window: HealthRangeWindow
    ) -> (completed: Int, eligible: Int) {
        var completed = 0
        var eligible = 0
        for entry in entries {
            guard entry.adherence != .excluded else { continue }
            let day = entry.scheduledDate ?? entry.date
            guard window.current.contains(day: day) else { continue }
            eligible += 1
            if entry.adherence == .completed { completed += 1 }
        }
        return (completed, eligible)
    }

    private static func trainingDays(
        entries: [HealthTrainingEntry],
        window: HealthRangeWindow
    ) -> [HealthTrainingDay] {
        let grouped = Dictionary(grouping: entries, by: \.date)
        let calendar = HealthHistoryDates.calendar(timeZone: window.timeZone)
        return HealthRangeCalendar.dayStrings(in: window.current, timeZone: window.timeZone)
            .compactMap { dayString -> HealthTrainingDay? in
                guard let date = HealthHistoryDates.parseDay(
                    dayString,
                    timeZone: window.timeZone
                ) else {
                    return nil
                }
                return HealthTrainingDay(
                    date: calendar.startOfDay(for: date),
                    dateString: dayString,
                    entries: grouped[dayString] ?? []
                )
            }
    }

    private static func coverage(
        snapshot: HealthExplorerSnapshot,
        entries: [HealthTrainingEntry],
        summary: HealthTrainingSummaryData?,
        summaryState: HealthSourceState,
        calendarState: HealthSourceState
    ) -> HealthDataCoverage {
        let window = snapshot.window
        let trainingSource = trainingSourceCoverage(
            window: window,
            entries: entries,
            summary: summary,
            summaryState: summaryState,
            calendarState: calendarState
        )
        let workoutCount = snapshot.workouts.filter {
            guard let date = HealthHistoryDates.parseInstant($0.startAt) else { return false }
            return window.current.contains(date)
        }.count
        let workoutsSource = HealthExplorerCoverageReducer.historySource(
            source: .workouts,
            window: window,
            status: snapshot.status,
            accessState: snapshot.accessState,
            sampleCount: workoutCount,
            sourceState: snapshot.sourceState(.workouts)
        )
        return HealthExplorerCoverageReducer.combined(
            window: window,
            sources: [trainingSource, workoutsSource],
            notes: snapshot.notes
        )
    }

    private static func trainingSourceCoverage(
        window: HealthRangeWindow,
        entries: [HealthTrainingEntry],
        summary: HealthTrainingSummaryData?,
        summaryState: HealthSourceState,
        calendarState: HealthSourceState
    ) -> HealthSourceCoverage {
        let state: HealthCoverageState
        if summary == nil && entries.isEmpty {
            state = .none
        } else if summary != nil && calendarIsUsable(calendarState) {
            state = .full
        } else {
            state = .partial
        }
        let dates = entries.map(\.date).sorted()
        let note: String?
        if !calendarIsUsable(calendarState) && summary != nil {
            note = "Training calendar is unavailable; the authoritative streak from the summary is retained."
        } else if summaryState.isUnavailable && summary == nil {
            note = "Training consistency summary is unavailable."
        } else {
            note = nil
        }
        return HealthSourceCoverage(
            source: .training,
            state: state,
            requestedStartDay: window.current.startDay,
            requestedEndDay: window.current.endDay,
            coveredStartDay: dates.first,
            coveredEndDay: dates.last,
            sampleCount: entries.count,
            note: note
        )
    }

    private static func calendarIsUsable(_ state: HealthSourceState) -> Bool {
        switch state {
        case .available, .empty: return true
        default: return false
        }
    }

    private static func combinedState(
        summaryState: HealthSourceState,
        calendarState: HealthSourceState,
        summary: HealthTrainingSummaryData?
    ) -> HealthSourceState {
        let summaryFailed = isFailure(summaryState)
        let calendarFailed = isFailure(calendarState)
        if summary == nil && summaryFailed && calendarFailed {
            if case .failed(let message) = summaryState { return .failed(message) }
            return .unavailable
        }
        if summaryFailed || calendarFailed { return .partial }
        if summary == nil { return .empty }
        return .available
    }

    private static func isFailure(_ state: HealthSourceState) -> Bool {
        switch state {
        case .failed, .unavailable, .notEnrolled: return true
        default: return false
        }
    }

    private static func trainingNotes(
        snapshot: HealthExplorerSnapshot,
        summary: HealthTrainingSummaryData?,
        calendarState: HealthSourceState,
        uncertainCount: Int,
        coverage: HealthDataCoverage
    ) -> [String] {
        var notes = coverage.notes
        if uncertainCount > 0 {
            notes.append("\(uncertainCount) ambiguous imported \(uncertainCount == 1 ? "activity was" : "activities were") excluded from confirmed totals.")
        }
        if let summary, summary.pendingCount > 0 {
            notes.append("\(summary.pendingCount) scheduled \(summary.pendingCount == 1 ? "session is" : "sessions are") pending and do not earn completion credit.")
        }
        if let summary, summary.isDelayed {
            notes.append("Training sync is delayed; recent activity may be incomplete.")
        }
        if !calendarIsUsable(calendarState) {
            notes.append("Training calendar could not be loaded; summary streak remains authoritative.")
        }
        return Array(Set(notes)).sorted()
    }
}
