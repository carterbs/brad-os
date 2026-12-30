import Foundation
import WidgetKit

struct WatchComplicationContent: Equatable, Sendable {
    let symbolName: String
    let statusLine: String
    let title: String
    let detailLine: String?
    let circularLabel: String?
    let accessibilityLabel: String
    let destinationURL: URL?
    let restDeadline: Date?
}

struct WatchComplicationEntry: TimelineEntry, Equatable {
    let date: Date
    let content: WatchComplicationContent
    let stepsContent: WatchStepsComplicationContent?

    func accessibilityLabel(for family: WidgetFamily, isPrivacyRedacted: Bool) -> String {
        if isPrivacyRedacted { return "Open BradOS" }
        if family == .accessoryRectangular, let stepsContent {
            guard stepsContent.steps != nil else { return "Steps unavailable. Open to check access." }
            if let usual = stepsContent.usualStepsAtTime {
                return stepsContent.accessibilityLabel + " Usually \(usual.formatted()) steps by now."
            }
            return stepsContent.accessibilityLabel
        }
        return content.accessibilityLabel
    }

    static let paceURL = URL(string: "brados://watch/steps")

    func destinationURL(for family: WidgetFamily, isPrivacyRedacted: Bool) -> URL? {
        guard !isPrivacyRedacted else { return nil }
        if family == .accessoryRectangular, stepsContent != nil { return Self.paceURL }
        return content.destinationURL
    }

    static func placeholder(at date: Date) -> WatchComplicationEntry {
        WatchComplicationEntry(
            date: date,
            content: WatchComplicationContent(
                symbolName: "dumbbell.fill",
                statusLine: "Next · Today",
                title: "Upper body",
                detailLine: "Set 2 of 3",
                circularLabel: "Today",
                accessibilityLabel: "Next activity today, Upper body",
                destinationURL: nil,
                restDeadline: nil
            ),
            stepsContent: WatchStepsComplicationContentFactory.preview(at: date)
        )
    }

    static func unavailable(at date: Date) -> WatchComplicationEntry {
        WatchComplicationEntry(
            date: date,
            content: WatchComplicationContent(
                symbolName: "figure.walk",
                statusLine: "Open BradOS",
                title: "Steps unavailable",
                detailLine: nil,
                circularLabel: nil,
                accessibilityLabel: "Open Brad OS",
                destinationURL: nil,
                restDeadline: nil
            ),
            stepsContent: WatchStepsComplicationContentFactory.unavailable(at: date)
        )
    }
}

struct WatchComplicationTimeline: Equatable {
    let entries: [WatchComplicationEntry]
    let refreshDate: Date?
}

protocol WatchComplicationTimelineSource: Sendable {
    func timeline(at now: Date, calendar: Calendar, locale: Locale, includeSteps: Bool) async -> WatchComplicationTimeline
}
