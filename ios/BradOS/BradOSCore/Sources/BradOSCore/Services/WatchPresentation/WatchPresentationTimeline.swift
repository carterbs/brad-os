import Foundation

public enum WatchPresentationTimeline {
    public static func dates(
        now: Date,
        calendar: Calendar,
        schedule: WatchScheduleSnapshot?,
        activeVerifiedAt: Date?,
        restDeadline: Date?
    ) -> [Date] {
        var dates = Set<Date>()
        if let restDeadline, restDeadline > now {
            dates.insert(restDeadline)
        }
        if let activeVerifiedAt {
            let expiry = activeVerifiedAt.addingTimeInterval(WatchPresentationPolicy.remoteActiveFreshnessTTL)
            if expiry > now, activeVerifiedAt <= now {
                dates.insert(expiry)
            }
        }
        if let nextMidnight = WatchLocalDate.nextMidnight(after: now, calendar: calendar) {
            dates.insert(nextMidnight)
        }
        if let schedule {
            insertScheduleDates(schedule, now: now, calendar: calendar, into: &dates)
        }
        return dates.sorted()
    }

    private static func insertScheduleDates(
        _ schedule: WatchScheduleSnapshot,
        now: Date,
        calendar: Calendar,
        into dates: inout Set<Date>
    ) {
        let expiries = schedule.sources.compactMap { source -> Date? in
            guard let lastSuccessfulSyncAt = source.lastSuccessfulSyncAt else { return nil }
            let expiry = lastSuccessfulSyncAt.addingTimeInterval(WatchPresentationPolicy.scheduleFreshnessTTL)
            return expiry > now ? expiry : nil
        }
        for expiry in expiries { dates.insert(expiry) }
        let horizonLimit = expiries.min()
        var cursor = now
        for _ in 0..<WatchPresentationPolicy.scheduleWindowDayCount {
            guard let midnight = WatchLocalDate.nextMidnight(after: cursor, calendar: calendar) else { break }
            if let horizonLimit, midnight > horizonLimit { break }
            if midnight > now { dates.insert(midnight) }
            cursor = midnight
        }
    }
}
