import Foundation

/// Localized, calendar-aware date labels used on the face and in Watch details.
public struct WatchDateLabel: Equatable, Hashable, Sendable {
    public let localDate: String
    public let relativeText: String
    public let compactText: String
    public let fullText: String
    public let isToday: Bool
    public let isTomorrow: Bool
}

public enum WatchDateLabelResolver {
    public static func resolve(
        localDate: String,
        now: Date,
        calendar: Calendar,
        locale: Locale = .current
    ) -> WatchDateLabel? {
        guard let date = WatchLocalDate.date(from: localDate, calendar: calendar),
              let today = WatchLocalDate.string(from: now, calendar: calendar) else { return nil }
        let tomorrow = WatchLocalDate.addingDays(1, to: today, calendar: calendar)
        let isToday = localDate == today
        let isTomorrow = localDate == tomorrow
        let relative = isToday ? "Today" : (isTomorrow ? "Tomorrow" : format(date, template: "EEE, MMM d", calendar: calendar, locale: locale))
        let full = isToday ? "Today" : (isTomorrow ? "Tomorrow" : format(date, template: "EEEE, MMMM d", calendar: calendar, locale: locale))
        let compact = compactText(
            today: today,
            relative: relative,
            date: date,
            calendar: calendar,
            locale: locale
        )
        return WatchDateLabel(
            localDate: localDate,
            relativeText: relative,
            compactText: compact,
            fullText: full,
            isToday: isToday,
            isTomorrow: isTomorrow
        )
    }

    public static func weekdayText(
        for date: Date,
        calendar: Calendar,
        locale: Locale = .current
    ) -> String {
        format(date, template: "EEE", calendar: calendar, locale: locale)
    }

    private static func compactText(
        today: String,
        relative: String,
        date: Date,
        calendar: Calendar,
        locale: Locale
    ) -> String {
        if relative == "Today" || relative == "Tomorrow" { return relative }
        guard let todayDate = WatchLocalDate.date(from: today, calendar: calendar),
              let days = calendar.dateComponents([.day], from: todayDate, to: date).day,
              (0...6).contains(days) else { return relative }
        return format(date, template: "EEE", calendar: calendar, locale: locale)
    }

    private static func format(
        _ date: Date,
        template: String,
        calendar: Calendar,
        locale: Locale
    ) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter.string(from: date)
    }
}

public enum WatchActivityFreshness: String, Codable, Hashable, Sendable {
    case verified
    case cached
}

public struct WatchScheduledActivityPresentation: Equatable, Hashable, Sendable {
    public let item: WatchScheduleItem
    public let dateLabel: WatchDateLabel
    public let freshness: WatchActivityFreshness
    public let isDefinitiveNext: Bool

    public init(
        item: WatchScheduleItem,
        dateLabel: WatchDateLabel,
        freshness: WatchActivityFreshness,
        isDefinitiveNext: Bool
    ) {
        self.item = item
        self.dateLabel = dateLabel
        self.freshness = freshness
        self.isDefinitiveNext = isDefinitiveNext
    }

    public var durationText: String? {
        guard let durationMinutes = item.durationMinutes, durationMinutes > 0 else { return nil }
        return "\(durationMinutes) min"
    }
}

public enum WatchScheduleSourceIssue: Equatable, Hashable, Sendable {
    case unauthorized
    case forbidden
    case notConfigured
    case offline
    case stale
    case loading
    case unavailable
    case unknown
    case expired
    case coverageIncomplete
    case timeZoneChanged

    public func message(for source: WatchScheduleSource) -> String {
        switch self {
        case .unauthorized:
            return source == .rides
                ? "Intervals.icu API key expired — update on iPhone"
                : "Brad OS sign-in expired — open iPhone"
        case .forbidden:
            return source == .rides
                ? "Intervals.icu access needs attention on iPhone"
                : "Workout schedule access needs attention on iPhone"
        case .notConfigured:
            return source == .rides
                ? "Intervals.icu is not configured — set it up on iPhone"
                : "Workout schedule is not configured — set it up on iPhone"
        case .offline:
            return "Offline — showing cached schedule"
        case .stale:
            return "Schedule is stale — open Brad OS to refresh"
        case .loading:
            return "Updating schedule…"
        case .unavailable:
            return source == .rides
                ? "Intervals.icu is unavailable — open Brad OS to retry"
                : "Workout schedule is unavailable — open Brad OS to retry"
        case .unknown:
            return "Schedule status unknown — open Brad OS to refresh"
        case .expired:
            return "Schedule expired — open Brad OS to refresh"
        case .coverageIncomplete:
            return "Schedule coverage is incomplete — open Brad OS to refresh"
        case .timeZoneChanged:
            return "Time zone changed — open Brad OS to refresh"
        }
    }

    public func shortMessage(for source: WatchScheduleSource) -> String {
        switch self {
        case .unauthorized: return source == .rides ? "Intervals.icu key expired" : "Sign-in expired"
        case .forbidden: return source == .rides ? "Intervals.icu access error" : "Schedule access error"
        case .notConfigured: return source == .rides ? "Intervals.icu not configured" : "Schedule not configured"
        case .offline: return "Offline"
        case .stale: return "Schedule stale"
        case .loading: return "Syncing…"
        case .unavailable: return "Unavailable"
        case .unknown: return "Needs verification"
        case .expired: return "Schedule expired"
        case .coverageIncomplete: return "Incomplete schedule"
        case .timeZoneChanged: return "Time zone changed"
        }
    }
}

public struct WatchScheduleSourceAssessment: Equatable, Sendable {
    public let source: WatchScheduleSource
    public let rawStatus: WatchScheduleSourceStatus
    public let isFresh: Bool
    public let issue: WatchScheduleSourceIssue?
    public let lastSuccessfulSyncAt: Date?
    public let coveredStartDate: String?
    public let coveredEndDate: String?

    public init(
        source: WatchScheduleSource,
        rawStatus: WatchScheduleSourceStatus,
        isFresh: Bool,
        issue: WatchScheduleSourceIssue?,
        lastSuccessfulSyncAt: Date?,
        coveredStartDate: String?,
        coveredEndDate: String?
    ) {
        self.source = source
        self.rawStatus = rawStatus
        self.isFresh = isFresh
        self.issue = issue
        self.lastSuccessfulSyncAt = lastSuccessfulSyncAt
        self.coveredStartDate = coveredStartDate
        self.coveredEndDate = coveredEndDate
    }

    public var message: String? {
        issue?.message(for: source)
    }

    public var shortMessage: String? {
        issue?.shortMessage(for: source)
    }
}

public struct WatchSchedulePartial: Equatable, Sendable {
    public let isFirstSync: Bool
    public let lastSuccessfulSyncAt: Date?
    public let assessments: [WatchScheduleSourceAssessment]
    public let knownActivities: [WatchScheduledActivityPresentation]
    public let knownDateLabel: WatchDateLabel?
    public let timeZoneChanged: Bool
    public let snapshotRevision: UInt64?
    public let windowStartDate: String?
    public let windowEndDate: String?

    public var attention: [WatchScheduleSourceAssessment] {
        assessments.filter { $0.issue != nil }
    }

    public var primaryAttentionText: String? {
        guard let first = attention.first, let message = first.message else { return nil }
        return message
    }

    public var primaryAttentionShortText: String? {
        guard let first = attention.first, let message = first.shortMessage else { return nil }
        return message
    }

    public var knownSummaryText: String? {
        guard let first = knownActivities.first, let dateLabel = knownDateLabel else { return nil }
        if knownActivities.count == 1 {
            return "Known \(sourceNoun(first.item.source)) · \(dateLabel.compactText)"
        }
        return "Known \(knownActivities.count) activities · \(dateLabel.compactText)"
    }

    private func sourceNoun(_ source: WatchActivitySource) -> String {
        source == .lift ? "lift" : "ride"
    }
}

public enum WatchScheduleResolution: Equatable, Sendable {
    case singleNext(WatchScheduledActivityPresentation)
    case tiedDay(localDate: String, dateLabel: WatchDateLabel, activities: [WatchScheduledActivityPresentation])
    case empty(horizonDays: Int)
    case partial(WatchSchedulePartial)
}

public enum WatchScheduleResolver {
    private struct ResolutionTime {
        let now: Date
        let calendar: Calendar
        let locale: Locale
        let timeZoneMatches: Bool
    }

    public static func resolve(
        snapshot: WatchScheduleSnapshot?,
        now: Date,
        calendar: Calendar,
        locale: Locale = .current,
        endedWorkoutId: String? = nil
    ) -> WatchScheduleResolution {
        guard let snapshot,
              let today = WatchLocalDate.string(from: now, calendar: calendar),
              let horizonEnd = WatchLocalDate.addingDays(
                  WatchPresentationPolicy.scheduleWindowDayCount - 1,
                  to: today,
                  calendar: calendar
              ) else {
            return .partial(missingSnapshotPartial())
        }

        let timeZoneMatches = snapshot.timeZoneIdentifier == calendar.timeZone.identifier
        let resolutionTime = ResolutionTime(
            now: now,
            calendar: calendar,
            locale: locale,
            timeZoneMatches: timeZoneMatches
        )
        let eligible = eligibleItems(
            in: snapshot,
            today: today,
            endedWorkoutId: endedWorkoutId
        )
        if let earliestDate = eligible.first?.localDate {
            return resolveNonEmpty(
                snapshot: snapshot,
                eligible: eligible,
                earliestDate: earliestDate,
                time: resolutionTime
            )
        }
        return resolveEmpty(
            snapshot: snapshot,
            today: today,
            horizonEnd: horizonEnd,
            time: resolutionTime
        )
    }

    private static func resolveNonEmpty(
        snapshot: WatchScheduleSnapshot,
        eligible: [WatchScheduleItem],
        earliestDate: String,
        time: ResolutionTime
    ) -> WatchScheduleResolution {
        let earliestItems = eligible.filter { $0.localDate == earliestDate }
        guard let dateLabel = WatchDateLabelResolver.resolve(
            localDate: earliestDate,
            now: time.now,
            calendar: time.calendar,
            locale: time.locale
        ) else { return .partial(missingSnapshotPartial()) }

        let assessments = sourceAssessments(
            snapshot: snapshot,
            now: time.now,
            timeZoneMatches: time.timeZoneMatches,
            requiredStart: earliestDate,
            requiredEnd: earliestDate
        )
        let windowCoversDate = covers(localDate: earliestDate, in: snapshot)
        let verified = time.timeZoneMatches && windowCoversDate && assessments.allSatisfy { $0.isFresh }
        if verified {
            let activities = earliestItems.map {
                WatchScheduledActivityPresentation(
                    item: $0,
                    dateLabel: dateLabel,
                    freshness: .verified,
                    isDefinitiveNext: true
                )
            }
            if activities.count == 1, let activity = activities.first {
                return .singleNext(activity)
            }
            return .tiedDay(localDate: earliestDate, dateLabel: dateLabel, activities: activities)
        }

        let known = earliestItems.map {
            WatchScheduledActivityPresentation(
                item: $0,
                dateLabel: dateLabel,
                freshness: .cached,
                isDefinitiveNext: false
            )
        }
        return .partial(partial(
            snapshot: snapshot,
            assessments: assessments,
            knownActivities: known,
            knownDateLabel: dateLabel,
            timeZoneChanged: !time.timeZoneMatches
        ))
    }

    private static func resolveEmpty(
        snapshot: WatchScheduleSnapshot,
        today: String,
        horizonEnd: String,
        time: ResolutionTime
    ) -> WatchScheduleResolution {
        let assessments = sourceAssessments(
            snapshot: snapshot,
            now: time.now,
            timeZoneMatches: time.timeZoneMatches,
            requiredStart: today,
            requiredEnd: horizonEnd
        )
        let fullWindow = covers(windowStart: today, windowEnd: horizonEnd, in: snapshot)
        let verifiedEmpty = time.timeZoneMatches && fullWindow && assessments.allSatisfy { $0.isFresh }
        if verifiedEmpty {
            return .empty(horizonDays: WatchPresentationPolicy.scheduleWindowDayCount)
        }
        return .partial(partial(
            snapshot: snapshot,
            assessments: assessments,
            knownActivities: [],
            knownDateLabel: nil,
            timeZoneChanged: !time.timeZoneMatches
        ))
    }

    private static func partial(
        snapshot: WatchScheduleSnapshot,
        assessments: [WatchScheduleSourceAssessment],
        knownActivities: [WatchScheduledActivityPresentation],
        knownDateLabel: WatchDateLabel?,
        timeZoneChanged: Bool
    ) -> WatchSchedulePartial {
        let successfulDates = snapshot.sources.compactMap(\.lastSuccessfulSyncAt)
        return WatchSchedulePartial(
            isFirstSync: successfulDates.isEmpty,
            lastSuccessfulSyncAt: successfulDates.min(),
            assessments: assessments,
            knownActivities: knownActivities,
            knownDateLabel: knownDateLabel,
            timeZoneChanged: timeZoneChanged,
            snapshotRevision: snapshot.revision,
            windowStartDate: snapshot.windowStartDate,
            windowEndDate: snapshot.windowEndDate
        )
    }

    private static func missingSnapshotPartial() -> WatchSchedulePartial {
        WatchSchedulePartial(
            isFirstSync: true,
            lastSuccessfulSyncAt: nil,
            assessments: WatchScheduleSource.allCases.map {
                WatchScheduleSourceAssessment(
                    source: $0,
                    rawStatus: .unknown,
                    isFresh: false,
                    issue: .unknown,
                    lastSuccessfulSyncAt: nil,
                    coveredStartDate: nil,
                    coveredEndDate: nil
                )
            },
            knownActivities: [],
            knownDateLabel: nil,
            timeZoneChanged: false,
            snapshotRevision: nil,
            windowStartDate: nil,
            windowEndDate: nil
        )
    }

    public static func eligibleItems(
        in snapshot: WatchScheduleSnapshot,
        today: String,
        endedWorkoutId: String?
    ) -> [WatchScheduleItem] {
        let filtered = snapshot.items.filter { item in
            guard WatchScheduleItemValidator.isValidIdentifier(item.activityID),
                  WatchLocalDate.isValid(item.localDate) else { return false }
            if item.source == .lift && item.activityID == endedWorkoutId { return false }
            if item.localDate > snapshot.windowEndDate { return false }
            if item.localDate < today {
                return item.source == .lift && item.status == .inProgress
            }
            switch item.source {
            case .lift: return item.status == .pending || item.status == .inProgress
            case .ride: return item.status == .planned
            }
        }
        return WatchScheduleItemFactory.deduplicatedAndSorted(filtered)
    }

    private static func sourceAssessments(
        snapshot: WatchScheduleSnapshot,
        now: Date,
        timeZoneMatches: Bool,
        requiredStart: String,
        requiredEnd: String
    ) -> [WatchScheduleSourceAssessment] {
        WatchScheduleSource.allCases.map { source in
            let sourceSnapshot = snapshot.source(source)
                ?? WatchScheduleSourceSnapshot(source: source, status: .unknown)
            let issue = issue(
                for: sourceSnapshot,
                now: now,
                timeZoneMatches: timeZoneMatches,
                requiredStart: requiredStart,
                requiredEnd: requiredEnd
            )
            return WatchScheduleSourceAssessment(
                source: source,
                rawStatus: sourceSnapshot.status,
                isFresh: issue == nil,
                issue: issue,
                lastSuccessfulSyncAt: sourceSnapshot.lastSuccessfulSyncAt,
                coveredStartDate: sourceSnapshot.coveredStartDate,
                coveredEndDate: sourceSnapshot.coveredEndDate
            )
        }
    }

    private static func issue(
        for source: WatchScheduleSourceSnapshot,
        now: Date,
        timeZoneMatches: Bool,
        requiredStart: String,
        requiredEnd: String
    ) -> WatchScheduleSourceIssue? {
        if !timeZoneMatches { return .timeZoneChanged }
        switch source.status {
        case .fresh:
            break
        case .stale: return .stale
        case .unavailable: return .unavailable
        case .notConfigured: return .notConfigured
        case .unauthorized: return .unauthorized
        case .forbidden: return .forbidden
        case .offline: return .offline
        case .loading: return .loading
        case .unknown: return .unknown
        }
        guard let lastSuccessfulSyncAt = source.lastSuccessfulSyncAt,
              now >= lastSuccessfulSyncAt else { return .unknown }
        if now.timeIntervalSince(lastSuccessfulSyncAt) > WatchPresentationPolicy.scheduleFreshnessTTL {
            return .expired
        }
        guard source.covers(windowStart: requiredStart, windowEnd: requiredEnd) else {
            return .coverageIncomplete
        }
        return nil
    }

    private static func covers(localDate: String, in snapshot: WatchScheduleSnapshot) -> Bool {
        guard WatchLocalDate.isValid(snapshot.windowStartDate),
              WatchLocalDate.isValid(snapshot.windowEndDate) else { return false }
        return snapshot.windowStartDate <= localDate && localDate <= snapshot.windowEndDate
    }

    private static func covers(windowStart: String, windowEnd: String, in snapshot: WatchScheduleSnapshot) -> Bool {
        guard WatchLocalDate.isValid(snapshot.windowStartDate),
              WatchLocalDate.isValid(snapshot.windowEndDate) else { return false }
        return snapshot.windowStartDate <= windowStart && windowEnd <= snapshot.windowEndDate
    }
}

/// Applies schedule revisions in scope order and keeps newer cached data on duplicates.
public enum WatchScheduleReducer {
    public static func apply(
        _ incoming: WatchScheduleSnapshot,
        to current: WatchScheduleSnapshot?
    ) -> WatchScheduleSnapshot {
        guard let current else { return incoming }
        guard incoming.scopeToken == current.scopeToken else { return incoming }
        guard incoming.revision > current.revision else { return current }
        return incoming
    }
}
