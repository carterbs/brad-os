import Foundation

enum WatchRouteResolutionMapper {
    static func resolve(
        url: URL,
        snapshot: WatchPresentationSnapshot?,
        now: Date,
        calendar: Calendar,
        locale: Locale
    ) -> WatchRouteResolution? {
        let context = WatchPresentationReadContext(
            now: now,
            calendar: calendar,
            locale: locale,
            localAuthority: snapshot?.localAuthority
        )
        let result = WatchPresentationColdLaunch.resolve(url: url, snapshot: snapshot, context: context)
        guard result.route != nil, let destination = result.destination else { return nil }
        let notice = snapshot == nil
            ? missingSnapshotNotice(route: result.route)
            : routeNotice(route: result.route, destination: destination)
        return WatchRouteResolution(
            destination: map(destination),
            notice: notice
        )
    }

    private static func map(_ destination: WatchPresentationDestination) -> WatchAppDestination {
        switch destination {
        case .next(let activity):
            let item = activity.item
            switch item.source {
            case .lift:
                return .lift(source: item.source.rawValue, activityID: item.activityID, localDate: item.localDate)
            case .ride:
                return .ride(source: item.source.rawValue, activityID: item.activityID, localDate: item.localDate)
            }
        case .day(let localDate, _, _):
            return .day(localDate: localDate)
        case .resume, .completion:
            return .activeWorkout
        case .uncertain:
            return .scheduleStatus
        case .scheduleStatus:
            return .scheduleStatus
        case .redacted:
            return .overview
        }
    }

    private static func routeNotice(
        route: WatchPresentationRoute?,
        destination: WatchPresentationDestination
    ) -> String? {
        if case .uncertain = destination {
            return "Workout status unknown. Open BradOS on your iPhone to verify."
        }
        if case .redacted = destination {
            return "Open BradOS."
        }
        guard let route else { return nil }
        switch route {
        case .resume(let workoutID, _, _, _):
            if case .resume(let active) = destination, active.workoutId != workoutID {
                return "A different workout is active now."
            }
            if case .completion(let active) = destination, active.workoutId != workoutID {
                return "A different workout is active now."
            }
            return resumeNotice(workoutID: workoutID, for: destination)
        case .next(let source, let activityID, let localDate, _):
            if case .next(let activity) = destination,
               activity.item.source != source
                || activity.item.activityID != activityID
                || activity.item.localDate != localDate {
                return "That activity changed. Showing the current next activity."
            }
            return nextNotice(for: destination)
        case .day(let localDate, _):
            if case .day(let destinationDate, _, _) = destination,
               destinationDate != localDate {
                return "That day changed. Showing the current schedule."
            }
            return dayNotice(for: destination)
        case .scheduleStatus:
            return scheduleStatusNotice(for: destination)
        }
    }

    private static func missingSnapshotNotice(route: WatchPresentationRoute?) -> String? {
        guard let route else { return nil }
        switch route {
        case .resume:
            return "Workout status unavailable. Open BradOS on your iPhone to verify."
        case .next, .day:
            return "Schedule not synced. Open BradOS on your iPhone to sync."
        case .scheduleStatus:
            return nil
        }
    }

    private static func resumeNotice(
        workoutID: String,
        for destination: WatchPresentationDestination
    ) -> String? {
        if case .next(let activity) = destination,
           activity.item.activityID == workoutID,
           activity.item.status == .pending {
            return "That workout is not active yet. Showing the scheduled activity."
        }
        switch destination {
        case .next, .day, .scheduleStatus:
            return "That workout has ended. Showing the current state."
        case .resume, .completion, .uncertain, .redacted:
            return nil
        }
    }

    private static func nextNotice(for destination: WatchPresentationDestination) -> String? {
        switch destination {
        case .scheduleStatus:
            return "That activity is no longer current. Showing schedule status."
        case .resume, .completion:
            return "A workout is active now."
        case .next, .day, .uncertain, .redacted:
            return nil
        }
    }

    private static func dayNotice(for destination: WatchPresentationDestination) -> String? {
        switch destination {
        case .next:
            return "That day now has one activity."
        case .scheduleStatus:
            return "That day is no longer current. Showing schedule status."
        case .resume, .completion:
            return "A workout is active now."
        case .day, .uncertain, .redacted:
            return nil
        }
    }

    private static func scheduleStatusNotice(for destination: WatchPresentationDestination) -> String? {
        switch destination {
        case .resume, .completion:
            return "A workout is active now."
        case .scheduleStatus, .next, .day, .uncertain, .redacted:
            return nil
        }
    }
}
