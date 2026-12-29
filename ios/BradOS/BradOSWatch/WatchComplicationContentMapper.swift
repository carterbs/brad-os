import Foundation

enum WatchComplicationContentMapper {
    static func make(from presentation: WatchPresentation, at now: Date) -> WatchComplicationContent {
        let statusLine: String
        let restDeadline: Date?
        if case .resting(let active) = presentation.state,
           let deadline = active.restDeadline,
           deadline > now {
            statusLine = "Rest"
            restDeadline = deadline
        } else {
            statusLine = presentation.headerText
            restDeadline = nil
        }
        let accessibilityLabel: String
        if case .resting(let active) = presentation.state {
            accessibilityLabel = restingAccessibility(for: active)
        } else {
            accessibilityLabel = presentation.accessibilityText
        }
        return WatchComplicationContent(
            symbolName: WatchPresentationSymbols.symbolName(for: presentation.state),
            statusLine: statusLine,
            title: presentation.titleText,
            detailLine: presentation.detailText,
            circularLabel: WatchPresentationSymbols.circularLabel(for: presentation.state),
            accessibilityLabel: accessibilityLabel,
            destinationURL: presentation.isPrivacyRedacted ? nil : presentation.route?.url,
            restDeadline: presentation.isPrivacyRedacted ? nil : restDeadline
        )
    }

    private static func restingAccessibility(for active: WatchActivePresentation) -> String {
        var parts = ["Resting", active.exerciseName ?? active.workoutName ?? "Workout"]
        if active.progress == .pendingSet, let setNumber = active.nextSetNumber {
            parts.append("Set \(setNumber) next")
        }
        parts.append("Tap to open the active workout.")
        return parts.joined(separator: ". ")
    }
}
