import Foundation

enum WatchPresentationSymbols {
    static func symbolName(for state: WatchPresentationState) -> String {
        switch state {
        case .redacted:
            return "dumbbell.fill"
        case .resting:
            return "timer"
        case .active:
            return "dumbbell.fill"
        case .completeWorkout:
            return "checkmark.circle.fill"
        case .uncertainActive:
            return "questionmark.circle.fill"
        case .nextSingle(let activity):
            return activity.item.source == .lift ? "dumbbell.fill" : "bicycle"
        case .nextTied:
            return "calendar"
        case .empty:
            return "calendar"
        case .partial:
            return "exclamationmark.circle.fill"
        }
    }

    static func circularLabel(for state: WatchPresentationState) -> String? {
        switch state {
        case .redacted:
            return nil
        case .resting:
            return "Rest"
        case .active:
            return "Resume"
        case .completeWorkout:
            return "Finish"
        case .uncertainActive:
            return "Verify"
        case .nextSingle(let activity):
            return shortDateLabel(activity.dateLabel)
        case .nextTied(_, let dateLabel, _):
            return shortDateLabel(dateLabel)
        case .empty:
            return "Open"
        case .partial(let partial):
            return partial.isFirstSync ? "Sync" : "Check"
        }
    }

    private static func shortDateLabel(_ dateLabel: WatchDateLabel) -> String {
        if dateLabel.isToday { return "Today" }
        if dateLabel.isTomorrow { return "Tomorrow" }
        return dateLabel.compactText.split(separator: ",").first.map(String.init) ?? dateLabel.compactText
    }
}
