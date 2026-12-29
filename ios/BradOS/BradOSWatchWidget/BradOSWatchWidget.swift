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
        .configurationDisplayName("Next & Resume")
        .description("Your next activity or active lifting session.")
        .supportedFamilies([.accessoryRectangular, .accessoryCircular])
    }
}
