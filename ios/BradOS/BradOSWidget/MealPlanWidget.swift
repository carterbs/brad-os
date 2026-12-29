import WidgetKit
import SwiftUI
import BradOSCore

struct MealPlanWidget: Widget {
    let kind: String = "MealPlanWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: MealPlanTimelineProvider()) { entry in
            MealPlanWidgetEntryView(entry: entry)
                .environment(\.colorScheme, .light)
                .containerBackground(for: .widget) {
                    ExtensionThemeColors.bgSurface
                }
        }
        .configurationDisplayName("Meal Plan")
        .description("Today's meal plan or vacation pause.")
        .supportedFamilies([.systemMedium])
    }
}
