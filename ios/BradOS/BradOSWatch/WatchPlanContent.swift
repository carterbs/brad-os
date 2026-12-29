import Foundation

enum WatchPlanActivityKind: String, Equatable, Sendable {
    case lift
    case ride
}

struct WatchPlanItemViewContent: Identifiable, Equatable, Sendable {
    let id: String
    let source: String
    let activityID: String
    let localDate: String
    let dateLabel: String
    let kind: WatchPlanActivityKind
    let title: String
    let detailLine: String?
    let durationLabel: String?
    let previewLines: [String]
    let connectionDetail: String?
    let destination: WatchAppDestination
}

struct WatchPlanOverviewViewContent: Equatable, Sendable {
    let symbolName: String
    let statusLine: String
    let title: String
    let detailLine: String?
    let connectionDetail: String?
    let primaryActionTitle: String?
    let primaryDestination: WatchAppDestination?
    let isPartial: Bool
}

struct WatchDayChooserViewContent: Equatable, Sendable {
    let dateLabel: String
    let items: [WatchPlanItemViewContent]
}

struct WatchPreviewViewContent: Equatable, Sendable {
    let symbolName: String
    let dateLabel: String
    let title: String
    let detailLines: [String]
    let guidance: String
    let isReadOnly: Bool
}

struct WatchScheduleStatusViewContent: Equatable, Sendable {
    let symbolName: String
    let statusLine: String
    let title: String
    let detailLines: [String]
    let lastSyncedLabel: String?
    let coverageLabel: String?
    let sourceLines: [String]
    let primaryActionTitle: String?
    let primaryDestination: WatchAppDestination?
}
