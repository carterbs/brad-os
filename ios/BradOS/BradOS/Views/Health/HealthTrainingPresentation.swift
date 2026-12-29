import Foundation
import BradOSCore

struct HealthTrainingStripDayPresentation: Identifiable, Equatable {
    let id: String
    let date: Date
    let dayKey: String
    let weekdayLabel: String
    let dayNumber: String
    let liftStatus: HealthTrainingEntryStatus?
    let rideStatus: HealthTrainingEntryStatus?
    let stretchCompleted: Bool
    let meditationCompleted: Bool
    let otherActivityKinds: [HealthActivityKind]
    let isToday: Bool
    let accessibilityLabel: String

    var hasScheduledPlan: Bool {
        liftStatus != nil || rideStatus != nil
    }

    var isRestDay: Bool {
        !hasScheduledPlan
            && !stretchCompleted
            && !meditationCompleted
            && otherActivityKinds.isEmpty
    }
}

enum HealthTrainingPresentation {
    static let previewDayCount = 7

    static func previewDays(from data: HealthTrainingData) -> [HealthTrainingStripDayPresentation] {
        let timeZone = data.window.timeZone
        guard let endDate = HealthHistoryDates.parseDay(data.window.current.endDay, timeZone: timeZone) else {
            return []
        }
        let daysByKey = Dictionary(
            data.days.map { ($0.dateString, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let activitiesByDay = Dictionary(grouping: data.confirmedActivities) {
            HealthHistoryDates.dayString(from: $0.date, timeZone: timeZone)
        }
        return (0..<previewDayCount).reversed().compactMap { offset in
            let date = HealthHistoryDates.addingDays(-offset, to: endDate, timeZone: timeZone)
            let dayKey = HealthHistoryDates.dayString(from: date, timeZone: timeZone)
            return makeDay(
                date: date,
                dayKey: dayKey,
                context: StripDayContext(
                    entries: daysByKey[dayKey]?.entries ?? [],
                    activities: activitiesByDay[dayKey] ?? [],
                    isToday: dayKey == data.window.current.endDay,
                    timeZone: timeZone
                )
            )
        }
    }

    static func previewRangeLabel(_ days: [HealthTrainingStripDayPresentation], timeZone: TimeZone) -> String {
        guard let first = days.first, let last = days.last else { return "" }
        let formatter = HealthHistoryDates.dateFormatter("MMM d", timeZone: timeZone)
        return "\(formatter.string(from: first.date)) – \(formatter.string(from: last.date))"
    }

    static func durationLabel(seconds: Double) -> String {
        guard seconds > 0 else { return "0m" }
        guard seconds >= 60 else { return "<1m" }
        let totalMinutes = Int((seconds / 60).rounded())
        guard totalMinutes > 0 else { return "<1m" }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }

    static func statusTitle(_ status: HealthTrainingEntryStatus) -> String {
        switch status {
        case .completed: return "Completed"
        case .missed: return "Missed"
        case .pending: return "Pending"
        case .planned: return "Planned"
        case .fulfilled: return "Completed next day"
        case .paused: return "Paused for vacation"
        }
    }

    static func adherenceSummary(
        _ summary: HealthTrainingSummaryData?,
        calendarState: HealthSourceState? = nil
    ) -> String {
        guard let summary else { return "Training summary unavailable" }
        if let calendarState,
           !isCalendarUsable(calendarState),
           summary.periodEligible == 0 {
            return "Period adherence unavailable"
        }
        guard summary.periodEligible > 0 else { return "No resolved scheduled sessions" }
        return "\(summary.periodCompleted) of \(summary.periodEligible) scheduled sessions"
    }

    static func adherencePercent(_ summary: HealthTrainingSummaryData?) -> String? {
        guard let summary, summary.periodEligible > 0, let percent = summary.periodAdherencePercent else {
            return nil
        }
        return "\(percent)%"
    }

    private static func isCalendarUsable(_ state: HealthSourceState) -> Bool {
        switch state {
        case .available, .empty: return true
        default: return false
        }
    }

    static func uncertainNote(for data: HealthTrainingData) -> String? {
        let count = data.uncertainActivities.count
        let seconds = data.uncertainRecordedSeconds
        guard count > 0 || seconds > 0 else { return nil }
        let subject = count > 0
            ? "\(count) possible duplicate \(count == 1 ? "record" : "records")"
            : "Possible duplicate activity"
        if seconds > 0 {
            return "\(subject) excluded (\(durationLabel(seconds: seconds)))."
        }
        return "\(subject) excluded from confirmed totals."
    }

    static func displayNotes(for data: HealthTrainingData) -> [String] {
        var notes = data.notes.filter { !$0.localizedCaseInsensitiveContains("ambiguous imported") }
        if let uncertain = uncertainNote(for: data) {
            notes.append(uncertain)
        }
        return notes
    }

    static func breakdownAccessibilityLabel(_ item: HealthActivityBreakdownItem) -> String {
        let activities = item.activityCount == 1 ? "activity" : "activities"
        let duration = item.durationSeconds > 0
            ? durationLabel(seconds: item.durationSeconds)
            : "duration unavailable"
        return "\(item.kind.title), \(duration), \(item.activityCount) \(activities)"
    }

    static func recentActivityAccessibilityLabel(
        _ activity: HealthRecentActivity,
        timeZone: TimeZone
    ) -> String {
        let date = HealthHistoryDates.dateFormatter("MMMM d, yyyy", timeZone: timeZone)
            .string(from: activity.date)
        var parts = [activity.title, activity.kind.title, date]
        if let duration = activityDurationLabel(activity) {
            parts.append(duration)
        }
        if !activity.sourceLabel.isEmpty {
            parts.append("source \(activity.sourceLabel)")
        }
        if activity.isMatched {
            parts.append("matched")
        }
        if activity.isAmbiguous {
            parts.append("possible duplicate")
        }
        return parts.joined(separator: ", ")
    }

    static func activityDurationLabel(_ activity: HealthRecentActivity) -> String? {
        guard let seconds = activity.durationSeconds, seconds > 0 else { return nil }
        return durationLabel(seconds: seconds)
    }

    static func percentageAccessibilityLabel(_ percent: Double) -> String {
        "\(Int(percent.rounded())) percent"
    }

    private static func makeDay(
        date: Date,
        dayKey: String,
        context: StripDayContext
    ) -> HealthTrainingStripDayPresentation {
        let entries = context.entries
        let activities = context.activities
        let timeZone = context.timeZone
        let liftStatus = status(for: .lift, entries: entries)
        let rideStatus = status(for: .ride, entries: entries)
        let stretchCompleted = entries.contains { $0.kind == .stretch && $0.status == .completed }
        let meditationCompleted = entries.contains { $0.kind == .meditation && $0.status == .completed }
        let otherKinds = sortedOtherKinds(from: activities)
        let dateLabel = HealthHistoryDates.dateFormatter("EEEE, MMMM d", timeZone: timeZone).string(from: date)
        return HealthTrainingStripDayPresentation(
            id: dayKey,
            date: date,
            dayKey: dayKey,
            weekdayLabel: HealthHistoryDates.dateFormatter("EEE", timeZone: timeZone).string(from: date),
            dayNumber: HealthHistoryDates.dateFormatter("d", timeZone: timeZone).string(from: date),
            liftStatus: liftStatus,
            rideStatus: rideStatus,
            stretchCompleted: stretchCompleted,
            meditationCompleted: meditationCompleted,
            otherActivityKinds: otherKinds,
            isToday: context.isToday,
            accessibilityLabel: accessibilityLabel(
                inputs: StripAccessibilityInputs(
                    dateLabel: dateLabel,
                    liftStatus: liftStatus,
                    rideStatus: rideStatus,
                    stretchCompleted: stretchCompleted,
                    meditationCompleted: meditationCompleted,
                    otherKinds: otherKinds
                )
            )
        )
    }

    private static func status(
        for kind: HealthTrainingKind,
        entries: [HealthTrainingEntry]
    ) -> HealthTrainingEntryStatus? {
        let matching = entries.filter { $0.kind == kind }
        guard !matching.isEmpty else { return nil }
        let scheduled = matching.filter { $0.scheduledDate != nil }.map(\.status)
        for status in [HealthTrainingEntryStatus.completed, .fulfilled, .missed, .pending, .planned, .paused]
        where scheduled.contains(status) {
            return status
        }
        return matching.contains(where: { $0.status == .completed }) ? .completed : nil
    }

    private static func sortedOtherKinds(from activities: [HealthRecentActivity]) -> [HealthActivityKind] {
        let excluded: Set<HealthActivityKind> = [.lifting, .cycling, .stretching, .meditation]
        let unique = Set(activities.map(\.kind).filter { !excluded.contains($0) })
        return HealthActivityKind.allCases.filter { unique.contains($0) }
    }

    private static func accessibilityLabel(inputs: StripAccessibilityInputs) -> String {
        var parts: [String] = []
        if let liftStatus = inputs.liftStatus {
            parts.append("Lift \(statusTitle(liftStatus).lowercased())")
        }
        if let rideStatus = inputs.rideStatus {
            parts.append("Ride \(statusTitle(rideStatus).lowercased())")
        }
        if inputs.stretchCompleted { parts.append("Stretching completed") }
        if inputs.meditationCompleted { parts.append("Meditation completed") }
        parts.append(contentsOf: inputs.otherKinds.map { "\($0.title) recorded" })
        let hasScheduledPlan = inputs.liftStatus != nil || inputs.rideStatus != nil
        if parts.isEmpty {
            return "\(inputs.dateLabel). Rest day, no plan."
        }
        let prefix = hasScheduledPlan
            ? "\(inputs.dateLabel)."
            : "\(inputs.dateLabel). No planned lift or ride."
        return "\(prefix) \(parts.joined(separator: ", "))."
    }
}

private struct StripDayContext {
    let entries: [HealthTrainingEntry]
    let activities: [HealthRecentActivity]
    let isToday: Bool
    let timeZone: TimeZone
}

private struct StripAccessibilityInputs {
    let dateLabel: String
    let liftStatus: HealthTrainingEntryStatus?
    let rideStatus: HealthTrainingEntryStatus?
    let stretchCompleted: Bool
    let meditationCompleted: Bool
    let otherKinds: [HealthActivityKind]
}
