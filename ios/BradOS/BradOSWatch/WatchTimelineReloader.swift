import WidgetKit

@MainActor
protocol WatchTimelineReloading {
    func reloadNextResumeTimeline()
}

struct WidgetCenterTimelineReloader: WatchTimelineReloading {
    @MainActor
    func reloadNextResumeTimeline() {
        WidgetCenter.shared.reloadTimelines(ofKind: WatchPresentationPolicy.widgetKind)
    }
}
