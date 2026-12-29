import Foundation

enum WatchPlanPresentationMapper {
    static func makeRootState(
        presentation: WatchPresentation,
        snapshot: WatchPresentationSnapshot?,
        now: Date,
        calendar: Calendar,
        locale: Locale
    ) -> WatchPlanRootState {
        let activities = allActivities(from: presentation)
        let previews = makePreviews(from: activities)
        return WatchPlanRootState(
            overview: makeOverview(from: presentation),
            dayChoosers: makeDayChoosers(from: activities),
            liftPreviews: previews.lift,
            ridePreviews: previews.ride,
            status: makeStatus(
                presentation: presentation,
                snapshot: snapshot,
                now: now,
                calendar: calendar,
                locale: locale
            )
        )
    }

    private static func makeOverview(from presentation: WatchPresentation) -> WatchPlanOverviewViewContent {
        if case .partial(let schedule) = presentation.state,
           schedule.isFirstSync, schedule.knownSummaryText == nil {
            return WatchPlanOverviewViewContent(
                symbolName: "iphone",
                statusLine: "First sync",
                title: "Open BradOS on iPhone",
                detailLine: "Your schedule will appear here.",
                connectionDetail: nil,
                primaryActionTitle: "Sync status",
                primaryDestination: .scheduleStatus,
                isPartial: true
            )
        }
        return WatchPlanOverviewViewContent(
            symbolName: WatchPresentationSymbols.symbolName(for: presentation.state),
            statusLine: presentation.headerText,
            title: presentation.titleText,
            detailLine: presentation.detailText,
            connectionDetail: overviewConnectionDetail(for: presentation.state),
            primaryActionTitle: primaryActionTitle(for: presentation.state),
            primaryDestination: primaryDestination(for: presentation.state),
            isPartial: isPartial(presentation.state)
        )
    }

    private static func primaryDestination(for state: WatchPresentationState) -> WatchAppDestination? {
        switch state {
        case .nextSingle(let activity):
            return activityDestination(activity)
        case .nextTied(let localDate, _, _):
            return .day(localDate: localDate)
        case .empty, .partial, .uncertainActive, .active, .resting, .completeWorkout:
            return .scheduleStatus
        case .redacted:
            return nil
        }
    }

    private static func primaryActionTitle(for state: WatchPresentationState) -> String? {
        switch state {
        case .nextSingle(let activity):
            return activity.item.source == .lift ? "View lift" : "View ride"
        case .nextTied:
            return "Choose activity"
        case .empty, .partial:
            return "View schedule"
        case .uncertainActive, .active, .resting, .completeWorkout:
            return "View status"
        case .redacted:
            return nil
        }
    }

    private static func overviewConnectionDetail(for state: WatchPresentationState) -> String? {
        switch state {
        case .partial(let partial):
            return partial.primaryAttentionText
        case .uncertainActive(let uncertain):
            return uncertain.hasLocalAuthority
                ? "Local workout active"
                : "Open BradOS on your iPhone to verify."
        case .redacted, .resting, .active, .completeWorkout, .nextSingle, .nextTied, .empty:
            return nil
        }
    }

    private static func isPartial(_ state: WatchPresentationState) -> Bool {
        if case .partial = state { return true }
        return false
    }

    private static func allActivities(from presentation: WatchPresentation) -> [WatchScheduledActivityPresentation] {
        switch presentation.state {
        case .nextSingle(let activity):
            return [activity]
        case .nextTied(_, _, let activities):
            return activities
        case .partial(let partial):
            return partial.knownActivities
        case .redacted, .resting, .active, .completeWorkout, .uncertainActive, .empty:
            return []
        }
    }

    private static func makeDayChoosers(
        from activities: [WatchScheduledActivityPresentation]
    ) -> [String: WatchDayChooserViewContent] {
        let grouped = Dictionary(grouping: activities, by: { $0.item.localDate })
        return grouped.mapValues { dayActivities in
            let items = deduplicatedItems(from: dayActivities)
            let dateLabel = dayActivities.first?.dateLabel.relativeText ?? ""
            return WatchDayChooserViewContent(dateLabel: dateLabel, items: items)
        }
    }

    private static func deduplicatedItems(
        from activities: [WatchScheduledActivityPresentation]
    ) -> [WatchPlanItemViewContent] {
        var seen = Set<String>()
        return activities.compactMap { activity in
            let item = makeItem(from: activity)
            return seen.insert(item.id).inserted ? item : nil
        }
    }

    private static func makePreviews(
        from activities: [WatchScheduledActivityPresentation]
    ) -> (lift: [WatchAppDestination: WatchPreviewViewContent], ride: [WatchAppDestination: WatchPreviewViewContent]) {
        var lifts: [WatchAppDestination: WatchPreviewViewContent] = [:]
        var rides: [WatchAppDestination: WatchPreviewViewContent] = [:]
        for activity in activities {
            let destination = activityDestination(activity)
            let preview = makePreview(from: activity)
            switch activity.item.source {
            case .lift:
                lifts[destination] = preview
            case .ride:
                rides[destination] = preview
            }
        }
        return (lifts, rides)
    }

    private static func makeItem(from activity: WatchScheduledActivityPresentation) -> WatchPlanItemViewContent {
        let item = activity.item
        let durationText = activity.durationText
        return WatchPlanItemViewContent(
            id: item.id,
            source: item.source.rawValue,
            activityID: item.activityID,
            localDate: item.localDate,
            dateLabel: activity.dateLabel.relativeText,
            kind: item.source == .lift ? .lift : .ride,
            title: item.displayTitle,
            detailLine: durationText ?? statusText(for: item),
            durationLabel: durationText,
            previewLines: previewDetailLines(for: activity),
            connectionDetail: activity.freshness == .cached ? "Cached schedule" : nil,
            destination: activityDestination(activity)
        )
    }

    private static func makePreview(from activity: WatchScheduledActivityPresentation) -> WatchPreviewViewContent {
        WatchPreviewViewContent(
            symbolName: WatchPresentationSymbols.symbolName(for: .nextSingle(activity)),
            dateLabel: activity.dateLabel.fullText,
            title: activity.item.displayTitle,
            detailLines: previewDetailLines(for: activity),
            guidance: previewGuidance(for: activity),
            isReadOnly: true
        )
    }

    private static func previewDetailLines(for activity: WatchScheduledActivityPresentation) -> [String] {
        var lines: [String] = []
        if let durationText = activity.durationText {
            lines.append(durationText)
        }
        if activity.item.source == .lift {
            lines.append(activity.item.status == .inProgress ? "Lift in progress" : "Scheduled lift")
        } else {
            lines.append("Planned ride")
        }
        if activity.freshness == .cached {
            lines.append("Cached schedule")
        }
        return lines
    }

    private static func previewGuidance(for activity: WatchScheduledActivityPresentation) -> String {
        switch activity.item.source {
        case .lift:
            if activity.item.status == .inProgress {
                return "This lift is in progress. Open BradOS on your iPhone if it is not active here."
            }
            return "Start this workout on your iPhone."
        case .ride:
            return "No ride changes can be made on Watch."
        }
    }

    private static func statusText(for item: WatchScheduleItem) -> String {
        switch item.status {
        case .pending:
            return "Scheduled"
        case .inProgress:
            return "In progress"
        case .planned:
            return "Planned ride"
        }
    }

    private static func activityDestination(_ activity: WatchScheduledActivityPresentation) -> WatchAppDestination {
        let item = activity.item
        switch item.source {
        case .lift:
            return .lift(source: item.source.rawValue, activityID: item.activityID, localDate: item.localDate)
        case .ride:
            return .ride(source: item.source.rawValue, activityID: item.activityID, localDate: item.localDate)
        }
    }

    private static func makeStatus(
        presentation: WatchPresentation,
        snapshot: WatchPresentationSnapshot?,
        now: Date,
        calendar: Calendar,
        locale: Locale
    ) -> WatchScheduleStatusViewContent {
        let cachedAction = cachedAction(for: presentation.state)
        return WatchScheduleStatusViewContent(
            symbolName: WatchPresentationSymbols.symbolName(for: presentation.state),
            statusLine: presentation.headerText,
            title: presentation.titleText,
            detailLines: statusDetailLines(for: presentation),
            lastSyncedLabel: lastSyncedLabel(
                presentation: presentation,
                snapshot: snapshot,
                now: now,
                calendar: calendar,
                locale: locale
            ),
            coverageLabel: coverageLabel(
                presentation: presentation,
                snapshot: snapshot,
                now: now,
                calendar: calendar,
                locale: locale
            ),
            sourceLines: sourceLines(presentation: presentation, snapshot: snapshot),
            primaryActionTitle: cachedAction.title,
            primaryDestination: cachedAction.destination
        )
    }

    private static func cachedAction(
        for state: WatchPresentationState
    ) -> (title: String?, destination: WatchAppDestination?) {
        guard case .partial(let partial) = state else { return (nil, nil) }
        if partial.knownActivities.count == 1, let activity = partial.knownActivities.first {
            let noun = activity.item.source == .lift ? "lift" : "ride"
            return ("View cached \(noun)", activityDestination(activity))
        }
        if partial.knownActivities.count > 1, let dateLabel = partial.knownDateLabel {
            return ("Choose cached activities", .day(localDate: dateLabel.localDate))
        }
        return (nil, nil)
    }

    private static func statusDetailLines(for presentation: WatchPresentation) -> [String] {
        switch presentation.state {
        case .partial(let partial):
            var lines: [String] = []
            for assessment in partial.attention {
                if let message = assessment.message, !lines.contains(message) {
                    lines.append(message)
                }
            }
            if let known = partial.knownSummaryText {
                lines.append(known)
            }
            if lines.isEmpty, let detail = presentation.detailText {
                lines.append(detail)
            }
            return lines
        case .uncertainActive(let uncertain):
            var lines: [String] = []
            if uncertain.hasLocalAuthority {
                lines.append("Local workout active")
            }
            lines.append("Open BradOS on your iPhone to verify.")
            return lines
        case .empty:
            return ["Both lifting and Intervals.icu schedules are current."]
        case .redacted, .resting, .active, .completeWorkout, .nextSingle, .nextTied:
            return presentation.detailText.map { [$0] } ?? []
        }
    }

    private static func lastSyncedLabel(
        presentation: WatchPresentation,
        snapshot: WatchPresentationSnapshot?,
        now: Date,
        calendar: Calendar,
        locale: Locale
    ) -> String? {
        let syncDate: Date?
        if case .partial(let partial) = presentation.state {
            syncDate = partial.lastSuccessfulSyncAt
        } else {
            syncDate = snapshot?.schedule?.sources.compactMap(\.lastSuccessfulSyncAt).min()
        }
        return formatSyncDate(syncDate, now: now, calendar: calendar, locale: locale)
    }

    private static func formatSyncDate(
        _ date: Date?,
        now: Date,
        calendar: Calendar,
        locale: Locale
    ) -> String? {
        guard let date else { return nil }
        if calendar.isDate(date, inSameDayAs: now) {
            return "Today"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        return WatchDateLabelResolver.weekdayText(for: date, calendar: calendar, locale: locale)
    }

    private static func coverageLabel(
        presentation: WatchPresentation,
        snapshot: WatchPresentationSnapshot?,
        now: Date,
        calendar: Calendar,
        locale: Locale
    ) -> String? {
        let startDate: String?
        let endDate: String?
        if case .partial(let partial) = presentation.state {
            startDate = partial.windowStartDate
            endDate = partial.windowEndDate
        } else {
            startDate = snapshot?.schedule?.windowStartDate
            endDate = snapshot?.schedule?.windowEndDate
        }
        let start = startDate.flatMap {
            WatchDateLabelResolver.resolve(localDate: $0, now: now, calendar: calendar, locale: locale)
        }
        let end = endDate.flatMap {
            WatchDateLabelResolver.resolve(localDate: $0, now: now, calendar: calendar, locale: locale)
        }
        switch (start, end) {
        case (.some(let start), .some(let end)):
            return "\(start.compactText) – \(end.compactText)"
        case (.some(let start), .none):
            return start.compactText
        case (.none, .some(let end)):
            return end.compactText
        case (.none, .none):
            return nil
        }
    }

    private static func sourceLines(
        presentation: WatchPresentation,
        snapshot: WatchPresentationSnapshot?
    ) -> [String] {
        if case .partial(let partial) = presentation.state {
            return partial.assessments.map { assessment in
                let status = assessment.shortMessage ?? (assessment.isFresh ? "Current" : "Unknown")
                let name = sourceName(assessment.source)
                if status.localizedCaseInsensitiveContains(name) {
                    return status
                }
                return "\(name) · \(status)"
            }
        }
        guard let schedule = snapshot?.schedule else { return [] }
        return schedule.sources.map { source in
            "\(sourceName(source.source)) · \(sourceStatusText(source.status, source: source.source))"
        }
    }

    private static func sourceName(_ source: WatchScheduleSource) -> String {
        switch source {
        case .lifts:
            return "Lifting"
        case .rides:
            return "Intervals.icu"
        }
    }

    private static func sourceStatusText(
        _ status: WatchScheduleSourceStatus,
        source: WatchScheduleSource
    ) -> String {
        switch status {
        case .fresh:
            return "Current"
        case .stale:
            return "Stale"
        case .unavailable:
            return "Unavailable"
        case .notConfigured:
            return "Not configured"
        case .unauthorized:
            return source == .rides ? "Key expired" : "Sign-in expired"
        case .forbidden:
            return "Access error"
        case .offline:
            return "Offline"
        case .loading:
            return "Syncing…"
        case .unknown:
            return "Unknown"
        }
    }
}
