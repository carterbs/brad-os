import Foundation
import BradOSCore

enum HealthOverviewPresentation {
    static func coverageLabel(_ coverage: HealthDataCoverage) -> String {
        switch coverage.overallState {
        case .full: return "Full coverage"
        case .partial: return "Partial coverage"
        case .none: return "No coverage"
        }
    }

    static func freshnessTitle(_ freshness: HealthFreshness?) -> String {
        guard let freshness else { return "Freshness unavailable" }
        let base: String
        switch freshness.state {
        case .fresh: base = "Fresh"
        case .stale: base = "Stale"
        case .neverSynced: base = "Not synced yet"
        case .notEnrolled: base = "Not enabled"
        case .unavailable: base = "Unavailable"
        }
        return freshness.isBackfilling ? "\(base) · Backfilling" : base
    }

    static func freshnessDetail(
        _ freshness: HealthFreshness?,
        timeZone: TimeZone
    ) -> String {
        guard let freshness else { return "Sync status unavailable" }
        var parts: [String] = []
        if let progress = freshness.backfillProgress, !progress.isEmpty {
            parts.append("Backfill \(progress)")
        } else if freshness.isBackfilling {
            parts.append("Backfilling")
        }
        if let date = freshness.lastSyncedAt
            ?? freshness.lastSyncedAtString.flatMap(HealthHistoryDates.parseInstant) {
            let zone = TimeZone(identifier: freshness.reportingTimeZoneIdentifier) ?? timeZone
            let label = HealthHistoryDates.dateFormatter("MMM d, h:mm a", timeZone: zone)
                .string(from: date)
            parts.append("Last synced \(label)")
        }
        if !freshness.sourceSummary.isEmpty {
            parts.append(freshness.sourceSummary)
        }
        return parts.isEmpty ? "No sync details" : parts.joined(separator: " · ")
    }

    static func sourceAccessibilityLabel(
        freshness: HealthFreshness?,
        coverage: HealthDataCoverage,
        timeZone: TimeZone
    ) -> String {
        [
            "Source and sync",
            freshnessTitle(freshness),
            freshnessDetail(freshness, timeZone: timeZone),
            coverageLabel(coverage),
            "Opens Health Sync",
        ].joined(separator: ". ")
    }

    static func trainingSummaryAccessibilityLabel(
        _ summary: HealthTrainingSummaryData?,
        window: HealthRangeWindow
    ) -> String {
        guard let summary else {
            return "Training. Summary unavailable for \(window.displayLabel()). Opens Training."
        }
        var parts = [
            "Training",
            "Current streak \(summary.currentStreak) \(summary.currentStreak == 1 ? "session" : "sessions")",
            "Period adherence \(HealthTrainingPresentation.adherenceSummary(summary))",
        ]
        if let percent = HealthTrainingPresentation.adherencePercent(summary) {
            parts.append(percent)
        }
        if summary.pendingCount > 0 {
            parts.append("\(summary.pendingCount) pending, not counted toward completion")
        }
        if summary.isDelayed {
            parts.append("sync delayed")
        }
        parts.append("Selected dates \(window.displayLabel())")
        parts.append("Opens Training")
        return parts.joined(separator: ". ")
    }
}
