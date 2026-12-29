import Foundation

/// Shared constants and freshness policy for the Watch Next & Resume surface.
public enum WatchPresentationPolicy {
    public static let appGroupIdentifier = "group.com.bradcarter.brad-os.watch.presentation"
    public static let widgetKind = "BradOSNextResume"
    public static let schemaVersion = 1
    public static let scheduleFreshnessTTL: TimeInterval = 6 * 60 * 60
    public static let remoteActiveFreshnessTTL: TimeInterval = 15 * 60
    public static let scheduleWindowDayCount = 14
    public static let snapshotDirectoryName = "watch-next-resume"
    public static let snapshotFileName = "presentation-snapshot.json"
    public static let maximumIdentifierLength = 256
}

/// Millisecond wall-clock revisions that stay ordered across app launches.
public enum WatchPresentationRevision {
    public static func next(at date: Date, after previous: UInt64) -> UInt64 {
        let milliseconds = max(0, date.timeIntervalSince1970 * 1_000)
        let clockRevision = UInt64(milliseconds)
        let incremented = previous == UInt64.max ? previous : previous + 1
        return max(clockRevision, incremented)
    }
}

/// Local calendar-date helpers that avoid UTC-midnight parsing of date-only values.
public enum WatchLocalDate {
    public static func string(from date: Date, calendar: Calendar) -> String? {
        var localCalendar = Calendar(identifier: .gregorian)
        localCalendar.timeZone = calendar.timeZone
        let components = localCalendar.dateComponents([.year, .month, .day], from: date)
        guard let year = components.year,
              let month = components.month,
              let day = components.day,
              (1...9999).contains(year) else { return nil }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    public static func isValid(_ value: String) -> Bool {
        guard let date = date(from: value, calendar: Calendar(identifier: .gregorian)) else { return false }
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return self.string(from: date, calendar: utcCalendar) == value
    }

    public static func date(from localDate: String, calendar: Calendar) -> Date? {
        let parts = localDate.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4,
              parts[1].count == 2,
              parts[2].count == 2,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              (1...9999).contains(year) else { return nil }

        var localCalendar = Calendar(identifier: .gregorian)
        localCalendar.timeZone = calendar.timeZone
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = 12
        guard let date = localCalendar.date(from: components) else { return nil }
        let resolved = localCalendar.dateComponents([.year, .month, .day], from: date)
        guard resolved.year == year, resolved.month == month, resolved.day == day else { return nil }
        return date
    }

    public static func addingDays(_ days: Int, to localDate: String, calendar: Calendar) -> String? {
        guard let date = date(from: localDate, calendar: calendar) else { return nil }
        var localCalendar = Calendar(identifier: .gregorian)
        localCalendar.timeZone = calendar.timeZone
        guard let shifted = localCalendar.date(byAdding: .day, value: days, to: date) else { return nil }
        return string(from: shifted, calendar: localCalendar)
    }

    public static func dateByAddingDays(_ days: Int, to date: Date, calendar: Calendar) -> Date? {
        var localCalendar = Calendar(identifier: .gregorian)
        localCalendar.timeZone = calendar.timeZone
        let startOfDay = localCalendar.startOfDay(for: date)
        return localCalendar.date(byAdding: .day, value: days, to: startOfDay)
    }

    public static func nextMidnight(after date: Date, calendar: Calendar) -> Date? {
        var localCalendar = Calendar(identifier: .gregorian)
        localCalendar.timeZone = calendar.timeZone
        guard let interval = localCalendar.dateInterval(of: .day, for: date),
              interval.end > date else { return nil }
        return interval.end
    }
}

// MARK: - Schedule

public enum WatchActivitySource: String, Codable, CaseIterable, Hashable, Sendable {
    case lift
    case ride

    public var fallbackTitle: String {
        switch self {
        case .lift: return "Lift"
        case .ride: return "Ride"
        }
    }
}

public enum WatchScheduleSource: String, Codable, CaseIterable, Hashable, Sendable {
    case lifts
    case rides

    public var associatedActivitySource: WatchActivitySource {
        switch self {
        case .lifts: return .lift
        case .rides: return .ride
        }
    }
}

public enum WatchScheduleSourceStatus: String, Codable, Hashable, Sendable {
    case fresh
    case stale
    case unavailable
    case notConfigured = "not_configured"
    case unauthorized
    case forbidden
    case offline
    case loading
    case unknown
}

public struct WatchScheduleSourceSnapshot: Codable, Equatable, Hashable, Sendable {
    public let source: WatchScheduleSource
    public let status: WatchScheduleSourceStatus
    public let lastSuccessfulSyncAt: Date?
    public let coveredStartDate: String?
    public let coveredEndDate: String?

    public init(
        source: WatchScheduleSource,
        status: WatchScheduleSourceStatus,
        lastSuccessfulSyncAt: Date? = nil,
        coveredStartDate: String? = nil,
        coveredEndDate: String? = nil
    ) {
        self.source = source
        self.status = status
        self.lastSuccessfulSyncAt = lastSuccessfulSyncAt
        self.coveredStartDate = coveredStartDate
        self.coveredEndDate = coveredEndDate
    }

    public func covers(localDate: String) -> Bool {
        guard WatchLocalDate.isValid(localDate),
              let start = coveredStartDate,
              let end = coveredEndDate,
              WatchLocalDate.isValid(start),
              WatchLocalDate.isValid(end) else { return false }
        return start <= localDate && localDate <= end
    }

    public func covers(windowStart: String, windowEnd: String) -> Bool {
        guard WatchLocalDate.isValid(windowStart),
              WatchLocalDate.isValid(windowEnd),
              let start = coveredStartDate,
              let end = coveredEndDate,
              WatchLocalDate.isValid(start),
              WatchLocalDate.isValid(end) else { return false }
        return start <= windowStart && windowEnd <= end
    }

    public func isFresh(
        at date: Date,
        ttl: TimeInterval = WatchPresentationPolicy.scheduleFreshnessTTL
    ) -> Bool {
        guard status == .fresh,
              let lastSuccessfulSyncAt,
              date >= lastSuccessfulSyncAt else { return false }
        return date.timeIntervalSince(lastSuccessfulSyncAt) <= ttl
    }
}

public enum WatchScheduleItemStatus: String, Codable, Hashable, Sendable {
    case pending
    case inProgress = "in_progress"
    case planned
}

public struct WatchScheduleItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let source: WatchActivitySource
    public let activityID: String
    public let localDate: String
    public let title: String?
    public let status: WatchScheduleItemStatus
    public let durationMinutes: Int?

    public var id: String { "\(source.rawValue):\(activityID)" }

    public var displayTitle: String {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? source.fallbackTitle : trimmed
    }

    public init(
        source: WatchActivitySource,
        activityID: String,
        localDate: String,
        title: String? = nil,
        status: WatchScheduleItemStatus,
        durationMinutes: Int? = nil
    ) {
        self.source = source
        self.activityID = activityID
        self.localDate = localDate
        self.title = title
        self.status = status
        self.durationMinutes = durationMinutes
    }
}

public struct WatchScheduleWindow: Codable, Equatable, Hashable, Sendable {
    public let startDate: String
    public let endDate: String

    public init(startDate: String, endDate: String) {
        self.startDate = startDate
        self.endDate = endDate
    }
}

public struct WatchScheduleSnapshot: Codable, Equatable, Sendable {
    public let revision: UInt64
    public let scopeToken: String
    public let generatedAt: Date
    public let windowStartDate: String
    public let windowEndDate: String
    public let timeZoneIdentifier: String
    public let sources: [WatchScheduleSourceSnapshot]
    public let items: [WatchScheduleItem]

    public init(
        revision: UInt64,
        scopeToken: String,
        generatedAt: Date,
        windowStartDate: String,
        windowEndDate: String,
        timeZoneIdentifier: String,
        sources: [WatchScheduleSourceSnapshot],
        items: [WatchScheduleItem]
    ) {
        self.revision = revision
        self.scopeToken = scopeToken
        self.generatedAt = generatedAt
        self.windowStartDate = windowStartDate
        self.windowEndDate = windowEndDate
        self.timeZoneIdentifier = timeZoneIdentifier
        self.sources = sources
        self.items = items
    }

    public func source(_ source: WatchScheduleSource) -> WatchScheduleSourceSnapshot? {
        sources.first(where: { $0.source == source })
    }

    public func hasSameContent(as other: WatchScheduleSnapshot?) -> Bool {
        guard let other else { return false }
        return scopeToken == other.scopeToken
            && windowStartDate == other.windowStartDate
            && windowEndDate == other.windowEndDate
            && timeZoneIdentifier == other.timeZoneIdentifier
            && sources == other.sources
            && items == other.items
    }

    public func replacingRevision(_ revision: UInt64, generatedAt: Date) -> WatchScheduleSnapshot {
        WatchScheduleSnapshot(
            revision: revision,
            scopeToken: scopeToken,
            generatedAt: generatedAt,
            windowStartDate: windowStartDate,
            windowEndDate: windowEndDate,
            timeZoneIdentifier: timeZoneIdentifier,
            sources: sources,
            items: items
        )
    }

    public func removingLiftActivity(
        id activityID: String,
        revision: UInt64,
        generatedAt: Date
    ) -> WatchScheduleSnapshot {
        let remaining = items.filter { !($0.source == .lift && $0.activityID == activityID) }
        guard remaining.count != items.count else { return self }
        return WatchScheduleSnapshot(
            revision: revision,
            scopeToken: scopeToken,
            generatedAt: generatedAt,
            windowStartDate: windowStartDate,
            windowEndDate: windowEndDate,
            timeZoneIdentifier: timeZoneIdentifier,
            sources: sources,
            items: remaining
        )
    }
}

// MARK: - Schedule candidates and selection

public enum WatchLiftCandidateStatus: String, Codable, Hashable, Sendable {
    case pending
    case inProgress = "in_progress"
    case completed
    case skipped
    case cancelled
}

public struct WatchLiftCandidate: Equatable, Hashable, Sendable {
    public let id: String
    public let localDate: String
    public let title: String?
    public let status: WatchLiftCandidateStatus

    public init(id: String, localDate: String, title: String?, status: WatchLiftCandidateStatus) {
        self.id = id
        self.localDate = localDate
        self.title = title
        self.status = status
    }
}

public enum WatchRideCandidateStatus: String, Codable, Hashable, Sendable {
    case planned
    case confirmed
    case cancelled
}

public struct WatchRideCandidate: Equatable, Hashable, Sendable {
    public let id: String
    public let localDate: String
    public let title: String?
    public let durationMinutes: Int?
    public let status: WatchRideCandidateStatus

    public init(
        id: String,
        localDate: String,
        title: String?,
        durationMinutes: Int? = nil,
        status: WatchRideCandidateStatus
    ) {
        self.id = id
        self.localDate = localDate
        self.title = title
        self.durationMinutes = durationMinutes
        self.status = status
    }
}

public enum WatchScheduleItemFactory {
    public static func liftItems(
        from candidates: [WatchLiftCandidate],
        todayLocalDate: String
    ) -> [WatchScheduleItem] {
        let items = candidates.compactMap { candidate -> WatchScheduleItem? in
            guard let status = eligibleLiftStatus(candidate, todayLocalDate: todayLocalDate) else { return nil }
            return WatchScheduleItem(
                source: .lift,
                activityID: candidate.id,
                localDate: candidate.localDate,
                title: candidate.title,
                status: status
            )
        }
        return deduplicatedAndSorted(items)
    }

    public static func rideItems(
        from candidates: [WatchRideCandidate],
        todayLocalDate: String
    ) -> [WatchScheduleItem] {
        let items = candidates.compactMap { candidate -> WatchScheduleItem? in
            guard candidate.status == .planned,
                  candidate.localDate >= todayLocalDate,
                  WatchScheduleItemValidator.isValidIdentifier(candidate.id),
                  WatchLocalDate.isValid(candidate.localDate) else { return nil }
            return WatchScheduleItem(
                source: .ride,
                activityID: candidate.id,
                localDate: candidate.localDate,
                title: candidate.title,
                status: .planned,
                durationMinutes: candidate.durationMinutes
            )
        }
        return deduplicatedAndSorted(items)
    }

    private static func eligibleLiftStatus(
        _ candidate: WatchLiftCandidate,
        todayLocalDate: String
    ) -> WatchScheduleItemStatus? {
        guard WatchScheduleItemValidator.isValidIdentifier(candidate.id),
              WatchLocalDate.isValid(candidate.localDate) else { return nil }
        switch candidate.status {
        case .pending:
            return candidate.localDate >= todayLocalDate ? .pending : nil
        case .inProgress:
            return .inProgress
        case .completed, .skipped, .cancelled:
            return nil
        }
    }

    public static func deduplicatedAndSorted(_ items: [WatchScheduleItem]) -> [WatchScheduleItem] {
        let sorted = items.sorted(by: itemSortOrder)
        var seen = Set<String>()
        return sorted.filter { seen.insert($0.id).inserted }
    }

    private static func itemSortOrder(_ lhs: WatchScheduleItem, _ rhs: WatchScheduleItem) -> Bool {
        if lhs.localDate != rhs.localDate { return lhs.localDate < rhs.localDate }
        if lhs.source != rhs.source { return lhs.source.rawValue < rhs.source.rawValue }
        if lhs.activityID != rhs.activityID { return lhs.activityID < rhs.activityID }
        if (lhs.title ?? "") != (rhs.title ?? "") { return (lhs.title ?? "") < (rhs.title ?? "") }
        if lhs.status != rhs.status { return lhs.status.rawValue < rhs.status.rawValue }
        return (lhs.durationMinutes ?? -1) < (rhs.durationMinutes ?? -1)
    }
}

public enum WatchScheduleItemValidator {
    public static func isValidIdentifier(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == value,
              value.count <= WatchPresentationPolicy.maximumIdentifierLength else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar)
                || CharacterSet(charactersIn: "-_.~").contains(scalar)
        }
    }
}

public struct WatchScheduleBuildInput: Equatable, Sendable {
    public let scopeToken: String
    public let revision: UInt64
    public let generatedAt: Date
    public let calendar: Calendar
    public let todayLocalDate: String
    public let windowStartDate: String
    public let windowEndDate: String
    public let liftSource: WatchScheduleSourceSnapshot
    public let rideSource: WatchScheduleSourceSnapshot
    public let liftCandidates: [WatchLiftCandidate]
    public let rideCandidates: [WatchRideCandidate]

    public init(
        scopeToken: String,
        revision: UInt64 = 0,
        generatedAt: Date,
        calendar: Calendar,
        todayLocalDate: String,
        windowStartDate: String,
        windowEndDate: String,
        liftSource: WatchScheduleSourceSnapshot,
        rideSource: WatchScheduleSourceSnapshot,
        liftCandidates: [WatchLiftCandidate],
        rideCandidates: [WatchRideCandidate]
    ) {
        self.scopeToken = scopeToken
        self.revision = revision
        self.generatedAt = generatedAt
        self.calendar = calendar
        self.todayLocalDate = todayLocalDate
        self.windowStartDate = windowStartDate
        self.windowEndDate = windowEndDate
        self.liftSource = liftSource
        self.rideSource = rideSource
        self.liftCandidates = liftCandidates
        self.rideCandidates = rideCandidates
    }
}

public enum WatchScheduleSnapshotBuilder {
    public static let emptySource: (WatchScheduleSource) -> WatchScheduleSourceSnapshot = { source in
        WatchScheduleSourceSnapshot(source: source, status: .unknown)
    }

    public static func build(_ input: WatchScheduleBuildInput) -> WatchScheduleSnapshot {
        let lifts = WatchScheduleItemFactory.liftItems(
            from: input.liftCandidates,
            todayLocalDate: input.todayLocalDate
        )
        let rides = WatchScheduleItemFactory.rideItems(
            from: input.rideCandidates,
            todayLocalDate: input.todayLocalDate
        )
        return WatchScheduleSnapshot(
            revision: input.revision,
            scopeToken: input.scopeToken,
            generatedAt: input.generatedAt,
            windowStartDate: input.windowStartDate,
            windowEndDate: input.windowEndDate,
            timeZoneIdentifier: input.calendar.timeZone.identifier,
            sources: [input.liftSource, input.rideSource],
            items: lifts + rides
        )
    }
}
