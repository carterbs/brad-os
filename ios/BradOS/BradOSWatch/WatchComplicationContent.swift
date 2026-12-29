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
            )
        )
    }
}

struct WatchComplicationTimeline: Equatable {
    let entries: [WatchComplicationEntry]
    let refreshDate: Date?
}

protocol WatchComplicationTimelineSource {
    func timeline(at now: Date, calendar: Calendar, locale: Locale) -> WatchComplicationTimeline
}
