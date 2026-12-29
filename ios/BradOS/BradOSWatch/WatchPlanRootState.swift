import Foundation

struct WatchPlanRootState: Equatable, Sendable {
    let overview: WatchPlanOverviewViewContent
    let dayChoosers: [String: WatchDayChooserViewContent]
    let liftPreviews: [WatchAppDestination: WatchPreviewViewContent]
    let ridePreviews: [WatchAppDestination: WatchPreviewViewContent]
    let status: WatchScheduleStatusViewContent
}
