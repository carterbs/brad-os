import Foundation

public enum WatchPresentationCopy {
    public struct Content: Equatable, Sendable {
        public let header: String
        public let title: String
        public let detail: String?
        public let accessibility: String
    }

    public static func active(_ presentation: WatchActivePresentation) -> Content {
        let header = resumeHeader(elapsedMinutes: presentation.elapsedMinutes)
        let title = presentation.exerciseName ?? presentation.workoutName ?? "Workout"
        let detail = setDetail(for: presentation)
        var parts = ["Resume workout"]
        if let minutes = presentation.elapsedMinutes, minutes >= 1 {
            parts.append("\(minutes) minutes")
        }
        parts.append(title)
        if let detail { parts.append(detail) }
        parts.append("Tap to open the active workout.")
        return Content(header: header, title: title, detail: detail, accessibility: parts.joined(separator: ". "))
    }

    public static func resting(_ presentation: WatchActivePresentation, remainingSeconds: Int) -> Content {
        let countdown = countdownText(remainingSeconds)
        let header = "Rest · \(countdown)"
        let title = presentation.exerciseName ?? presentation.workoutName ?? "Workout"
        let detail: String?
        if presentation.progress == .pendingSet, let setNumber = presentation.nextSetNumber {
            detail = "Set \(setNumber) next"
        } else if let workoutName = presentation.workoutName, workoutName != title {
            detail = workoutName
        } else {
            detail = nil
        }
        var accessibility = "Resting, \(remainingSeconds) seconds remaining. \(title)"
        if let detail { accessibility += ", \(detail)" }
        accessibility += ". Tap to open the active workout."
        return Content(header: header, title: title, detail: detail, accessibility: accessibility)
    }

    public static func complete(_ presentation: WatchActivePresentation) -> Content {
        let header = resumeHeader(elapsedMinutes: presentation.elapsedMinutes)
        let title = "Complete workout"
        let detail = presentation.workoutName
        var accessibility = presentation.workoutName.map { "\($0) complete" } ?? "Workout complete"
        accessibility += ". Complete workout. Tap to open the completion screen."
        return Content(header: header, title: title, detail: detail, accessibility: accessibility)
    }

    public static func uncertain(_ presentation: WatchUncertainActivePresentation) -> Content {
        let detail = presentation.hasLocalAuthority ? "Local workout active" : nil
        let accessibility = "Workout status unknown. Open Brad OS to verify."
        return Content(
            header: "Workout status unknown",
            title: "Open to verify",
            detail: detail,
            accessibility: accessibility
        )
    }

    public static func singleNext(_ activity: WatchScheduledActivityPresentation) -> Content {
        let header = "Next · \(activity.dateLabel.relativeText)"
        let title = activity.item.displayTitle
        let detail = activity.durationText
        let noun = activity.item.source == .lift ? "lift" : "ride"
        var accessibility = "Next \(noun), \(activity.dateLabel.fullText): \(title)"
        if let detail { accessibility += ", \(detail)" }
        accessibility += "."
        return Content(header: header, title: title, detail: detail, accessibility: accessibility)
    }

    public static func tied(
        activities: [WatchScheduledActivityPresentation],
        dateLabel: WatchDateLabel
    ) -> Content {
        let header = "Next · \(dateLabel.relativeText)"
        let title = "\(activities.count) activities"
        let detail = typeSummary(activities.map(\.item))
        let titles = activities.map(\.item.displayTitle).joined(separator: ", ")
        let accessibility = "\(activities.count) activities on \(dateLabel.fullText): \(titles)."
        return Content(header: header, title: title, detail: detail, accessibility: accessibility)
    }

    public static func empty(horizonDays: Int) -> Content {
        Content(
            header: "Nothing scheduled",
            title: "Next \(horizonDays) days",
            detail: nil,
            accessibility: "Nothing scheduled for the next \(horizonDays) days."
        )
    }

    public static func partial(
        _ partial: WatchSchedulePartial,
        now: Date,
        calendar: Calendar,
        locale: Locale
    ) -> Content {
        if partial.isFirstSync {
            var accessibilityParts = ["Schedule has not synced."]
            for assessment in partial.attention {
                if let message = assessment.message { accessibilityParts.append(message + ".") }
            }
            accessibilityParts.append("Open Brad OS to sync.")
            return Content(
                header: "Open to sync",
                title: "Schedule unavailable",
                detail: partial.knownSummaryText ?? partial.primaryAttentionShortText,
                accessibility: accessibilityParts.joined(separator: " ")
            )
        }
        let synced = lastSyncedText(partial.lastSuccessfulSyncAt, now: now, calendar: calendar, locale: locale)
        let header = synced.map { "Last synced \($0)" } ?? "Last synced"
        let detail = partial.knownSummaryText ?? partial.primaryAttentionShortText
        var accessibilityParts = ["Schedule is incomplete."]
        if let synced { accessibilityParts.append("Last synced \(synced).") }
        for assessment in partial.attention {
            if let message = assessment.message { accessibilityParts.append(message + ".") }
        }
        if let known = partial.knownSummaryText { accessibilityParts.append(known + ".") }
        accessibilityParts.append("Open Brad OS to refresh.")
        return Content(
            header: header,
            title: "Open to refresh",
            detail: detail,
            accessibility: accessibilityParts.joined(separator: " ")
        )
    }

    private static func resumeHeader(elapsedMinutes: Int?) -> String {
        guard let minutes = elapsedMinutes, minutes >= 1 else { return "Resume" }
        return "Resume · \(minutes) min"
    }

    private static func setDetail(for presentation: WatchActivePresentation) -> String? {
        if presentation.progress == .pendingSet, let setNumber = presentation.nextSetNumber {
            if let totalSets = presentation.totalSets, totalSets > 0 {
                return "Set \(setNumber) of \(totalSets)"
            }
            return "Set \(setNumber)"
        }
        guard presentation.exerciseName != nil,
              let workoutName = presentation.workoutName,
              workoutName != presentation.exerciseName else { return nil }
        return workoutName
    }

    private static func countdownText(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        return String(format: "%d:%02d", clamped / 60, clamped % 60)
    }

    private static func typeSummary(_ items: [WatchScheduleItem]) -> String {
        let liftCount = items.filter { $0.source == .lift }.count
        let rideCount = items.filter { $0.source == .ride }.count
        if liftCount == 1 && rideCount == 1 { return "Lift + ride" }
        if rideCount == 0 {
            return liftCount == 1 ? "Lift" : "\(liftCount) lifts"
        }
        if liftCount == 0 {
            return rideCount == 1 ? "Ride" : "\(rideCount) rides"
        }
        let liftText = liftCount == 1 ? "lift" : "\(liftCount) lifts"
        let rideText = rideCount == 1 ? "ride" : "\(rideCount) rides"
        return "\(liftText.capitalizingFirstLetter()) + \(rideText)"
    }

    private static func lastSyncedText(
        _ date: Date?,
        now: Date,
        calendar: Calendar,
        locale: Locale
    ) -> String? {
        guard let date else { return nil }
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        return WatchDateLabelResolver.weekdayText(for: date, calendar: calendar, locale: locale)
    }
}

private extension String {
    func capitalizingFirstLetter() -> String {
        guard let first = first else { return self }
        return first.uppercased() + dropFirst()
    }
}
