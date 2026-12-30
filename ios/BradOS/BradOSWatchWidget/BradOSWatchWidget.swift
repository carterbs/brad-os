import SwiftUI
import WidgetKit

struct BradOSWatchWidget: Widget {
    let kind = WatchPresentationPolicy.widgetKind

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: BradOSWatchTimelineProvider()) { entry in
            BradOSWatchWidgetEntryView(entry: entry)
                .containerBackground(for: .widget) {
                    Color.clear
                }
        }
        .configurationDisplayName("Steps & Training")
        .description("Daily steps and pace in the rectangle, upcoming training in the circle, and active workouts in both.")
        .supportedFamilies([.accessoryRectangular, .accessoryCircular])
    }
}
