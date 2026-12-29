import Foundation

public struct WatchPresentationReadContext: Equatable, Sendable {
    public let now: Date
    public let calendar: Calendar
    public let locale: Locale
    public let isPrivacyRedacted: Bool
    public let expectedScopeToken: String?
    public let localAuthority: WatchLocalWorkoutAuthority?

    public init(
        now: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current,
        isPrivacyRedacted: Bool = false,
        expectedScopeToken: String? = nil,
        localAuthority: WatchLocalWorkoutAuthority? = nil
    ) {
        self.now = now
        self.calendar = calendar
        self.locale = locale
        self.isPrivacyRedacted = isPrivacyRedacted
        self.expectedScopeToken = expectedScopeToken
        self.localAuthority = localAuthority
    }
}

public struct WatchActivePresentation: Equatable, Sendable {
    public let workoutId: String
    public let workoutName: String?
    public let exerciseId: String?
    public let exerciseName: String?
    public let nextSetId: String?
    public let nextSetNumber: Int?
    public let totalSets: Int?
    public let elapsedMinutes: Int?
    public let startedAt: Date?
    public let activeRevision: UInt64
    public let verifiedAt: Date?
    public let isResting: Bool
    public let restDeadline: Date?
    public let restRemainingSeconds: Int?
    public let restRevision: UInt64?
    public let opensCompletion: Bool
    public let isConfirmed: Bool
    public let progress: WatchActiveProgress
}

public struct WatchUncertainActivePresentation: Equatable, Sendable {
    public let workoutId: String?
    public let workoutName: String?
    public let activeRevision: UInt64?
    public let lastVerifiedAt: Date?
    public let hasLocalAuthority: Bool

    public init(
        workoutId: String?,
        workoutName: String? = nil,
        activeRevision: UInt64? = nil,
        lastVerifiedAt: Date? = nil,
        hasLocalAuthority: Bool = false
    ) {
        self.workoutId = workoutId
        self.workoutName = workoutName
        self.activeRevision = activeRevision
        self.lastVerifiedAt = lastVerifiedAt
        self.hasLocalAuthority = hasLocalAuthority
    }
}

public enum WatchPresentationState: Equatable, Sendable {
    case redacted
    case resting(WatchActivePresentation)
    case active(WatchActivePresentation)
    case completeWorkout(WatchActivePresentation)
    case uncertainActive(WatchUncertainActivePresentation)
    case nextSingle(WatchScheduledActivityPresentation)
    case nextTied(localDate: String, dateLabel: WatchDateLabel, activities: [WatchScheduledActivityPresentation])
    case empty(horizonDays: Int)
    case partial(WatchSchedulePartial)
}

public struct WatchPresentation: Equatable, Sendable {
    public let state: WatchPresentationState
    public let headerText: String
    public let titleText: String
    public let detailText: String?
    public let accessibilityText: String
    public let route: WatchPresentationRoute?
    public let timelineDates: [Date]
    public let isPrivacyRedacted: Bool

    public var isActiveState: Bool {
        switch state {
        case .resting, .active, .completeWorkout, .uncertainActive: return true
        case .redacted, .nextSingle, .nextTied, .empty, .partial: return false
        }
    }

    public static func == (lhs: WatchPresentation, rhs: WatchPresentation) -> Bool {
        lhs.state == rhs.state
            && lhs.headerText == rhs.headerText
            && lhs.titleText == rhs.titleText
            && lhs.detailText == rhs.detailText
            && lhs.accessibilityText == rhs.accessibilityText
            && lhs.route == rhs.route
            && lhs.isPrivacyRedacted == rhs.isPrivacyRedacted
    }
}

public enum WatchPresentationReadModel {
    public static func resolve(
        snapshot: WatchPresentationSnapshot?,
        context: WatchPresentationReadContext
    ) -> WatchPresentation {
        if context.isPrivacyRedacted {
            return redactedPresentation()
        }
        guard let scoped = scopedSnapshot(snapshot, expectedScopeToken: context.expectedScopeToken) else {
            return resolveSchedulePresentation(
                schedule: nil,
                endedWorkoutId: nil,
                context: context
            )
        }
        let schedule = scoped.schedule?.scopeToken == scoped.scopeToken ? scoped.schedule : nil
        let active = scoped.active?.scopeToken == scoped.scopeToken ? scoped.active : nil
        let terminalWorkoutId = terminalWorkoutId(active: active, elapsed: scoped.elapsed)
        if let activePresentation = WatchActivePresentationResolver.resolve(
            snapshot: scoped,
            schedule: schedule,
            context: context
        ) {
            return activePresentation
        }
        return resolveSchedulePresentation(
            schedule: schedule,
            endedWorkoutId: terminalWorkoutId,
            context: context
        )
    }

    private static func scopedSnapshot(
        _ snapshot: WatchPresentationSnapshot?,
        expectedScopeToken: String?
    ) -> WatchPresentationSnapshot? {
        guard let snapshot else { return nil }
        let scope = snapshot.scopeToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !scope.isEmpty else { return nil }
        if let expectedScopeToken, snapshot.scopeToken != expectedScopeToken { return nil }
        return snapshot
    }

    private static func terminalWorkoutId(
        active: WatchActiveSnapshot?,
        elapsed: WatchElapsedSnapshot?
    ) -> String? {
        if let active, active.status == .ended { return active.workoutId }
        if let elapsed, elapsed.status == .ended { return elapsed.workoutId }
        return nil
    }

    private static func resolveSchedulePresentation(
        schedule: WatchScheduleSnapshot?,
        endedWorkoutId: String?,
        context: WatchPresentationReadContext
    ) -> WatchPresentation {
        let resolution = WatchScheduleResolver.resolve(
            snapshot: schedule,
            now: context.now,
            calendar: context.calendar,
            locale: context.locale,
            endedWorkoutId: endedWorkoutId
        )
        let timeline = WatchPresentationTimeline.dates(
            now: context.now,
            calendar: context.calendar,
            schedule: schedule,
            activeVerifiedAt: nil,
            restDeadline: nil
        )
        switch resolution {
        case .singleNext(let activity):
            return singleNextPresentation(
                activity,
                scheduleRevision: schedule?.revision ?? 0,
                timeline: timeline
            )
        case .tiedDay(let localDate, let dateLabel, let activities):
            return tiedPresentation(
                localDate: localDate,
                dateLabel: dateLabel,
                activities: activities,
                scheduleRevision: schedule?.revision ?? 0,
                timeline: timeline
            )
        case .empty(let horizonDays):
            return emptyPresentation(
                horizonDays: horizonDays,
                scheduleRevision: schedule?.revision,
                timeline: timeline
            )
        case .partial(let partial):
            return partialPresentation(
                partial,
                context: context,
                timeline: timeline
            )
        }
    }

    private static func singleNextPresentation(
        _ activity: WatchScheduledActivityPresentation,
        scheduleRevision: UInt64,
        timeline: [Date]
    ) -> WatchPresentation {
        let copy = WatchPresentationCopy.singleNext(activity)
        let route = WatchPresentationRoute.next(
            source: activity.item.source,
            activityID: activity.item.activityID,
            localDate: activity.item.localDate,
            snapshotRevision: scheduleRevision
        )
        return presentation(
            state: .nextSingle(activity),
            copy: copy,
            route: route,
            timeline: timeline
        )
    }

    private static func tiedPresentation(
        localDate: String,
        dateLabel: WatchDateLabel,
        activities: [WatchScheduledActivityPresentation],
        scheduleRevision: UInt64,
        timeline: [Date]
    ) -> WatchPresentation {
        let copy = WatchPresentationCopy.tied(activities: activities, dateLabel: dateLabel)
        let route = WatchPresentationRoute.day(
            localDate: localDate,
            snapshotRevision: scheduleRevision
        )
        return presentation(
            state: .nextTied(localDate: localDate, dateLabel: dateLabel, activities: activities),
            copy: copy,
            route: route,
            timeline: timeline
        )
    }

    private static func emptyPresentation(
        horizonDays: Int,
        scheduleRevision: UInt64?,
        timeline: [Date]
    ) -> WatchPresentation {
        let copy = WatchPresentationCopy.empty(horizonDays: horizonDays)
        let route = WatchPresentationRoute.scheduleStatus(snapshotRevision: scheduleRevision)
        return presentation(
            state: .empty(horizonDays: horizonDays),
            copy: copy,
            route: route,
            timeline: timeline
        )
    }

    private static func partialPresentation(
        _ partial: WatchSchedulePartial,
        context: WatchPresentationReadContext,
        timeline: [Date]
    ) -> WatchPresentation {
        let copy = WatchPresentationCopy.partial(
            partial,
            now: context.now,
            calendar: context.calendar,
            locale: context.locale
        )
        let route = WatchPresentationRoute.scheduleStatus(snapshotRevision: partial.snapshotRevision)
        return presentation(
            state: .partial(partial),
            copy: copy,
            route: route,
            timeline: timeline
        )
    }

    private static func presentation(
        state: WatchPresentationState,
        copy: WatchPresentationCopy.Content,
        route: WatchPresentationRoute?,
        timeline: [Date]
    ) -> WatchPresentation {
        WatchPresentation(
            state: state,
            headerText: copy.header,
            titleText: copy.title,
            detailText: copy.detail,
            accessibilityText: copy.accessibility,
            route: route,
            timelineDates: timeline,
            isPrivacyRedacted: false
        )
    }

    private static func redactedPresentation() -> WatchPresentation {
        WatchPresentation(
            state: .redacted,
            headerText: "Brad OS",
            titleText: "Open BradOS",
            detailText: nil,
            accessibilityText: "Open Brad OS",
            route: nil,
            timelineDates: [],
            isPrivacyRedacted: true
        )
    }
}
