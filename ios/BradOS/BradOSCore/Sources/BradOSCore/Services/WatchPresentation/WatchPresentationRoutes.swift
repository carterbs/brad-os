import Foundation

/// Strict, untrusted-input route for a complication tap.
public enum WatchPresentationRoute: Equatable, Hashable, Sendable {
    case next(source: WatchActivitySource, activityID: String, localDate: String, snapshotRevision: UInt64)
    case day(localDate: String, snapshotRevision: UInt64)
    case resume(workoutID: String, exerciseID: String?, setID: String?, revision: UInt64)
    case scheduleStatus(snapshotRevision: UInt64?)

    public var url: URL? {
        var components = URLComponents()
        components.scheme = "brados"
        components.host = "watch"
        switch self {
        case .next(let source, let activityID, let localDate, let snapshotRevision):
            components.path = "/next"
            components.queryItems = [
                URLQueryItem(name: "source", value: source.rawValue),
                URLQueryItem(name: "id", value: activityID),
                URLQueryItem(name: "date", value: localDate),
                URLQueryItem(name: "revision", value: String(snapshotRevision))
            ]
        case .day(let localDate, let snapshotRevision):
            components.path = "/day"
            components.queryItems = [
                URLQueryItem(name: "date", value: localDate),
                URLQueryItem(name: "revision", value: String(snapshotRevision))
            ]
        case .resume(let workoutID, let exerciseID, let setID, let revision):
            components.path = "/resume"
            var items = [
                URLQueryItem(name: "workout", value: workoutID),
                URLQueryItem(name: "revision", value: String(revision))
            ]
            if let exerciseID { items.append(URLQueryItem(name: "exercise", value: exerciseID)) }
            if let setID { items.append(URLQueryItem(name: "set", value: setID)) }
            components.queryItems = items
        case .scheduleStatus(let snapshotRevision):
            components.path = "/status"
            components.queryItems = snapshotRevision.map {
                [URLQueryItem(name: "revision", value: String($0))]
            }
        }
        guard Self.isValid(self) else { return nil }
        return components.url
    }

    public init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "brados",
              components.host?.lowercased() == "watch",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.fragment == nil else { return nil }
        let path = components.percentEncodedPath
        guard path.hasPrefix("/") else { return nil }
        let pathParts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard pathParts.count == 1,
              let action = pathParts.first.map(String.init),
              !action.isEmpty else { return nil }
        guard let query = Self.queryDictionary(from: components.queryItems) else { return nil }
        switch action {
        case "next":
            guard let route = Self.parseNext(query) else { return nil }
            self = route
        case "day":
            guard let route = Self.parseDay(query) else { return nil }
            self = route
        case "resume":
            guard let route = Self.parseResume(query) else { return nil }
            self = route
        case "status":
            guard let route = Self.parseStatus(query) else { return nil }
            self = route
        default:
            return nil
        }
    }

    private static func parseNext(_ query: [String: String]) -> WatchPresentationRoute? {
        guard Set(query.keys) == ["source", "id", "date", "revision"],
              let sourceValue = query["source"],
              let source = WatchActivitySource(rawValue: sourceValue),
              let activityID = query["id"],
              WatchScheduleItemValidator.isValidIdentifier(activityID),
              let localDate = query["date"],
              WatchLocalDate.isValid(localDate),
              let revision = parseRevision(query["revision"]) else { return nil }
        return .next(
            source: source,
            activityID: activityID,
            localDate: localDate,
            snapshotRevision: revision
        )
    }

    private static func parseDay(_ query: [String: String]) -> WatchPresentationRoute? {
        guard Set(query.keys) == ["date", "revision"],
              let localDate = query["date"],
              WatchLocalDate.isValid(localDate),
              let revision = parseRevision(query["revision"]) else { return nil }
        return .day(localDate: localDate, snapshotRevision: revision)
    }

    private static func parseResume(_ query: [String: String]) -> WatchPresentationRoute? {
        guard let workoutID = query["workout"],
              WatchScheduleItemValidator.isValidIdentifier(workoutID),
              let revision = parseRevision(query["revision"]) else { return nil }
        let optionalKeys = Set(["exercise", "set"])
        let allowedKeys = Set(["workout", "revision"]).union(optionalKeys)
        guard Set(query.keys).isSubset(of: allowedKeys) else { return nil }
        let exerciseID = query["exercise"]
        if let exerciseID, !WatchScheduleItemValidator.isValidIdentifier(exerciseID) { return nil }
        let setID = query["set"]
        if let setID, !WatchScheduleItemValidator.isValidIdentifier(setID) { return nil }
        return .resume(
            workoutID: workoutID,
            exerciseID: exerciseID,
            setID: setID,
            revision: revision
        )
    }

    private static func parseStatus(_ query: [String: String]) -> WatchPresentationRoute? {
        guard Set(query.keys).isSubset(of: ["revision"]) else { return nil }
        if let rawRevision = query["revision"] {
            guard let revision = parseRevision(rawRevision) else { return nil }
            return .scheduleStatus(snapshotRevision: revision)
        }
        return .scheduleStatus(snapshotRevision: nil)
    }

    private static func queryDictionary(from items: [URLQueryItem]?) -> [String: String]? {
        let items = items ?? []
        var result: [String: String] = [:]
        for item in items {
            guard result[item.name] == nil,
                  let value = item.value,
                  !value.isEmpty else { return nil }
            result[item.name] = value
        }
        return result
    }

    private static func parseRevision(_ value: String?) -> UInt64? {
        guard let value, !value.isEmpty, value.count <= 20,
              value.unicodeScalars.allSatisfy({ (48...57).contains($0.value) }) else { return nil }
        return UInt64(value)
    }

    private static func isValid(_ route: WatchPresentationRoute) -> Bool {
        switch route {
        case .next(let source, let activityID, let localDate, _):
            return WatchActivitySource.allCases.contains(source)
                && WatchScheduleItemValidator.isValidIdentifier(activityID)
                && WatchLocalDate.isValid(localDate)
        case .day(let localDate, _):
            return WatchLocalDate.isValid(localDate)
        case .resume(let workoutID, let exerciseID, let setID, _):
            let validExercise = exerciseID.map(WatchScheduleItemValidator.isValidIdentifier) ?? true
            let validSet = setID.map(WatchScheduleItemValidator.isValidIdentifier) ?? true
            return WatchScheduleItemValidator.isValidIdentifier(workoutID)
                && validExercise
                && validSet
        case .scheduleStatus:
            return true
        }
    }
}

public enum WatchPresentationDestination: Equatable, Sendable {
    case next(WatchScheduledActivityPresentation)
    case day(localDate: String, dateLabel: WatchDateLabel, activities: [WatchScheduledActivityPresentation])
    case resume(WatchActivePresentation)
    case completion(WatchActivePresentation)
    case uncertain(WatchUncertainActivePresentation)
    case scheduleStatus
    case redacted
}

/// Re-resolves a route against the current presentation before navigation.
public enum WatchPresentationRouteResolver {
    public static func resolve(
        _ route: WatchPresentationRoute,
        against presentation: WatchPresentation
    ) -> WatchPresentationDestination {
        if let activeDestination = activeDestination(for: presentation) {
            return activeDestination
        }
        switch route {
        case .next(let source, let activityID, let localDate, _):
            return nextDestination(
                source: source,
                activityID: activityID,
                localDate: localDate,
                presentation: presentation
            )
        case .day(let localDate, _):
            return dayDestination(localDate: localDate, presentation: presentation)
        case .resume:
            return endedResumeDestination(presentation: presentation)
        case .scheduleStatus:
            return .scheduleStatus
        }
    }

    private static func activeDestination(for presentation: WatchPresentation) -> WatchPresentationDestination? {
        switch presentation.state {
        case .redacted:
            return .redacted
        case .resting(let active), .active(let active):
            return .resume(active)
        case .completeWorkout(let active):
            return .completion(active)
        case .uncertainActive(let uncertain):
            return .uncertain(uncertain)
        case .nextSingle, .nextTied, .empty, .partial:
            return nil
        }
    }

    private static func nextDestination(
        source: WatchActivitySource,
        activityID: String,
        localDate: String,
        presentation: WatchPresentation
    ) -> WatchPresentationDestination {
        switch presentation.state {
        case .nextSingle(let activity):
            return .next(activity)
        case .nextTied(let currentDate, let dateLabel, let activities):
            return .day(localDate: currentDate, dateLabel: dateLabel, activities: activities)
        case .partial(let partial):
            if let match = partial.knownActivities.first(where: {
                $0.item.source == source && $0.item.activityID == activityID && $0.item.localDate == localDate
            }) {
                return .next(match)
            }
            return .scheduleStatus
        case .empty, .redacted, .resting, .active, .completeWorkout, .uncertainActive:
            return .scheduleStatus
        }
    }

    private static func dayDestination(
        localDate: String,
        presentation: WatchPresentation
    ) -> WatchPresentationDestination {
        switch presentation.state {
        case .nextTied(let currentDate, let dateLabel, let activities):
            return .day(localDate: currentDate, dateLabel: dateLabel, activities: activities)
        case .nextSingle(let activity):
            return .next(activity)
        case .partial(let partial):
            guard let dateLabel = partial.knownDateLabel else { return .scheduleStatus }
            let activities = partial.knownActivities.filter { $0.item.localDate == localDate }
            guard !activities.isEmpty else { return .scheduleStatus }
            return .day(localDate: localDate, dateLabel: dateLabel, activities: activities)
        case .empty, .redacted, .resting, .active, .completeWorkout, .uncertainActive:
            return .scheduleStatus
        }
    }

    private static func endedResumeDestination(presentation: WatchPresentation) -> WatchPresentationDestination {
        switch presentation.state {
        case .nextSingle(let activity):
            return .next(activity)
        case .nextTied(let date, let label, let activities):
            return .day(localDate: date, dateLabel: label, activities: activities)
        case .partial, .empty, .redacted, .resting, .active, .completeWorkout, .uncertainActive:
            return .scheduleStatus
        }
    }
}

public struct WatchColdRouteResult: Equatable, Sendable {
    public let presentation: WatchPresentation
    public let destination: WatchPresentationDestination?
    public let route: WatchPresentationRoute?

    public var isValidRoute: Bool { route != nil }

    public init(
        presentation: WatchPresentation,
        destination: WatchPresentationDestination?,
        route: WatchPresentationRoute?
    ) {
        self.presentation = presentation
        self.destination = destination
        self.route = route
    }
}

/// Resolves a cold-launch URL only after the persisted presentation has been restored.
public enum WatchPresentationColdLaunch {
    public static func resolve(
        url: URL,
        snapshot: WatchPresentationSnapshot?,
        context: WatchPresentationReadContext
    ) -> WatchColdRouteResult {
        let presentation = WatchPresentationReadModel.resolve(snapshot: snapshot, context: context)
        guard let route = WatchPresentationRoute(url: url) else {
            return WatchColdRouteResult(presentation: presentation, destination: nil, route: nil)
        }
        let destination = WatchPresentationRouteResolver.resolve(route, against: presentation)
        return WatchColdRouteResult(presentation: presentation, destination: destination, route: route)
    }

    public static func resolve(
        url: URL,
        store: any WatchPresentationStoring,
        context: WatchPresentationReadContext
    ) -> WatchColdRouteResult {
        let snapshot = store.read().snapshot
        return resolve(url: url, snapshot: snapshot, context: context)
    }
}
