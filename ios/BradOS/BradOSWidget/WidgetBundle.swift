import WidgetKit
import SwiftUI

@main
struct BradOSWidgetBundle: WidgetBundle {
    var body: some Widget {
        MealPlanWidget()
        LiftingLiveActivityWidget()
    }
}
