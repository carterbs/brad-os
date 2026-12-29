import Foundation
import WidgetKit

struct BradOSWatchTimelineProvider: TimelineProvider {
    private let source: any WatchComplicationTimelineSource

    init(source: any WatchComplicationTimelineSource = BradOSWatchComplicationSource()) {
        self.source = source
    }

    func placeholder(in context: Context) -> WatchComplicationEntry {
        WatchComplicationEntry.placeholder(at: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (WatchComplicationEntry) -> Void) {
        let now = Date()
        if context.isPreview {
            completion(WatchComplicationEntry.placeholder(at: now))
            return
        }
        let timeline = source.timeline(at: now, calendar: .autoupdatingCurrent, locale: .autoupdatingCurrent)
        completion(timeline.entries.first ?? WatchComplicationEntry.placeholder(at: now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<WatchComplicationEntry>) -> Void) {
        let now = Date()
        if context.isPreview {
            completion(Timeline(entries: [WatchComplicationEntry.placeholder(at: now)], policy: .never))
            return
        }
        let timeline = source.timeline(at: now, calendar: .autoupdatingCurrent, locale: .autoupdatingCurrent)
        let entries = timeline.entries.isEmpty
            ? [WatchComplicationEntry.placeholder(at: now)]
            : timeline.entries
        let policy = reloadPolicy(after: now, refreshDate: timeline.refreshDate)
        completion(Timeline(entries: entries, policy: policy))
    }

    private func reloadPolicy(after now: Date, refreshDate: Date?) -> TimelineReloadPolicy {
        guard let refreshDate, refreshDate > now else { return .never }
        return .after(refreshDate)
    }
}
