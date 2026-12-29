import Foundation
@testable import BradOSCore

enum WatchTestSupport {
    static let scope = "scope-test-1"
    static let enUS = Locale(identifier: "en_US_POSIX")

    static func calendar(_ timeZoneIdentifier: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneIdentifier) ?? TimeZone(secondsFromGMT: 0) ?? .current
        return calendar
    }

    static func date(
        _ localDate: String,
        hour: Int = 9,
        minute: Int = 0,
        calendar: Calendar
    ) -> Date {
        let noon = WatchLocalDate.date(from: localDate, calendar: calendar)
            ?? Date(timeIntervalSince1970: 1_800_000_000)
        return noon.addingTimeInterval(TimeInterval((hour - 12) * 3_600 + minute * 60))
    }

    static func source(
        _ source: WatchScheduleSource,
        status: WatchScheduleSourceStatus = .fresh,
        syncedAt: Date,
        start: String,
        end: String
    ) -> WatchScheduleSourceSnapshot {
        WatchScheduleSourceSnapshot(
            source: source,
            status: status,
            lastSuccessfulSyncAt: syncedAt,
            coveredStartDate: start,
            coveredEndDate: end
        )
    }

    static func schedule(
        revision: UInt64 = 42,
        scopeToken: String = WatchTestSupport.scope,
        generatedAt: Date,
        calendar: Calendar,
        start: String = "2027-01-11",
        end: String = "2027-01-24",
        items: [WatchScheduleItem],
        liftStatus: WatchScheduleSourceStatus = .fresh,
        rideStatus: WatchScheduleSourceStatus = .fresh,
        liftSyncedAt: Date? = nil,
        rideSyncedAt: Date? = nil
    ) -> WatchScheduleSnapshot {
        let liftSync = liftSyncedAt ?? generatedAt
        let rideSync = rideSyncedAt ?? generatedAt
        return WatchScheduleSnapshot(
            revision: revision,
            scopeToken: scopeToken,
            generatedAt: generatedAt,
            windowStartDate: start,
            windowEndDate: end,
            timeZoneIdentifier: calendar.timeZone.identifier,
            sources: [
                source(.lifts, status: liftStatus, syncedAt: liftSync, start: start, end: end),
                source(.rides, status: rideStatus, syncedAt: rideSync, start: start, end: end)
            ],
            items: items
        )
    }

    static func item(
        _ source: WatchActivitySource,
        id: String,
        date: String,
        title: String? = nil,
        status: WatchScheduleItemStatus? = nil,
        durationMinutes: Int? = nil
    ) -> WatchScheduleItem {
        let resolvedStatus: WatchScheduleItemStatus
        if let status {
            resolvedStatus = status
        } else {
            resolvedStatus = source == .lift ? .pending : .planned
        }
        return WatchScheduleItem(
            source: source,
            activityID: id,
            localDate: date,
            title: title,
            status: resolvedStatus,
            durationMinutes: durationMinutes
        )
    }

    static func active(
        workoutId: String = "workout-1",
        status: WatchActiveStatus = .active,
        startedAt: Date?,
        verifiedAt: Date,
        endedAt: Date? = nil,
        outcome: WatchTerminalOutcome? = nil,
        dayName: String? = "Upper body",
        progress: WatchActiveProgress = .pendingSet,
        exerciseId: String? = "row",
        exerciseName: String? = "Cable row",
        nextSetId: String? = "row-set-2",
        nextSetNumber: Int? = 2,
        totalSets: Int? = 3,
        completedExerciseId: String? = nil,
        completedSetNumber: Int? = nil,
        restGeneration: UInt64? = nil,
        revision: UInt64 = 100,
        scopeToken: String = WatchTestSupport.scope
    ) -> WatchActiveSnapshot {
        WatchActiveSnapshot(
            scopeToken: scopeToken,
            revision: revision,
            workoutId: workoutId,
            status: status,
            startedAt: startedAt,
            verifiedAt: verifiedAt,
            endedAt: endedAt,
            terminalOutcome: outcome,
            isLocallyAuthoritative: false,
            dayName: dayName,
            exercise: WatchActiveExerciseSnapshot(
                progress: progress,
                exerciseId: exerciseId,
                exerciseName: exerciseName,
                nextSetId: nextSetId,
                nextSetNumber: nextSetNumber,
                totalSets: totalSets
            ),
            completedExerciseId: completedExerciseId,
            completedSetNumber: completedSetNumber,
            restGeneration: restGeneration
        )
    }

    static func rest(
        revision: UInt64,
        workoutId: String = "workout-1",
        startedAt: Date,
        targetSeconds: Int = 60,
        exerciseId: String = "row",
        exerciseName: String? = "Cable row",
        setNumber: Int = 1
    ) -> WatchRestSnapshot {
        WatchRestSnapshot(
            revision: revision,
            timer: WatchRestTimer(
                workoutId: workoutId,
                startedAt: startedAt,
                targetSeconds: targetSeconds,
                exerciseId: exerciseId,
                exerciseName: exerciseName,
                setNumber: setNumber
            )
        )
    }

    static func snapshot(
        schedule: WatchScheduleSnapshot? = nil,
        active: WatchActiveSnapshot? = nil,
        elapsed: WatchElapsedSnapshot? = nil,
        rest: WatchRestSnapshot = .empty,
        localAuthority: WatchLocalWorkoutAuthority? = nil,
        scopeToken: String = WatchTestSupport.scope,
        generatedAt: Date
    ) -> WatchPresentationSnapshot {
        WatchPresentationSnapshot(
            scopeToken: scopeToken,
            generatedAt: generatedAt,
            schedule: schedule,
            active: active,
            elapsed: elapsed,
            rest: rest,
            localAuthority: localAuthority
        )
    }

    static func context(
        now: Date,
        calendar: Calendar,
        redacted: Bool = false,
        expectedScope: String? = WatchTestSupport.scope,
        localAuthority: WatchLocalWorkoutAuthority? = nil
    ) -> WatchPresentationReadContext {
        WatchPresentationReadContext(
            now: now,
            calendar: calendar,
            locale: enUS,
            isPrivacyRedacted: redacted,
            expectedScopeToken: expectedScope,
            localAuthority: localAuthority
        )
    }
}
