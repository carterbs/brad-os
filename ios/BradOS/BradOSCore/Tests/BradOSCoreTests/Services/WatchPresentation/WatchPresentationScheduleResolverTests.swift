import Foundation
import Testing
@testable import BradOSCore

@Suite("Watch schedule resolution")
struct WatchPresentationScheduleResolverTests {
    private let calendar = WatchTestSupport.calendar("America/New_York")

    @Test("A01: today's lift is the next outstanding activity")
    func todayLiftWins() throws {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [
                WatchTestSupport.item(.lift, id: "lift-mon", date: "2027-01-11", title: "Upper body"),
                WatchTestSupport.item(.ride, id: "ride-tue", date: "2027-01-12", title: "Endurance ride")
            ]
        )

        let resolution = WatchScheduleResolver.resolve(
            snapshot: schedule,
            now: now,
            calendar: calendar,
            locale: WatchTestSupport.enUS
        )
        let activity = try #require(singleNextActivity(resolution))

        #expect(activity.item.source == .lift)
        #expect(activity.item.activityID == "lift-mon")
        #expect(activity.item.localDate == "2027-01-11")
        #expect(activity.dateLabel.relativeText == "Today")
        #expect(activity.freshness == .verified)

        let presentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: schedule, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        #expect(presentation.headerText == "Next · Today")
        #expect(presentation.titleText == "Upper body")
        #expect(presentation.route == .next(
            source: .lift,
            activityID: "lift-mon",
            localDate: "2027-01-11",
            snapshotRevision: schedule.revision
        ))
    }

    @Test("A02: completed lift does not reappear while tomorrow's planned ride is next")
    func completedLiftExcluded() throws {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [
                WatchTestSupport.item(.lift, id: "lift-mon", date: "2027-01-11", title: "Upper body"),
                WatchTestSupport.item(
                    .ride,
                    id: "ride-tue",
                    date: "2027-01-12",
                    title: "Endurance ride",
                    durationMinutes: 45
                )
            ]
        )
        let resolution = WatchScheduleResolver.resolve(
            snapshot: schedule,
            now: now,
            calendar: calendar,
            locale: WatchTestSupport.enUS,
            endedWorkoutId: "lift-mon"
        )
        let activity = try #require(singleNextActivity(resolution))

        #expect(activity.item.source == .ride)
        #expect(activity.item.activityID == "ride-tue")
        #expect(activity.dateLabel.relativeText == "Tomorrow")

        let presentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(
                schedule: schedule,
                active: WatchTestSupport.active(
                    workoutId: "lift-mon",
                    status: .ended,
                    startedAt: now.addingTimeInterval(-1_800),
                    verifiedAt: now,
                    endedAt: now,
                    outcome: .completed
                ),
                generatedAt: now
            ),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        #expect(presentation.headerText == "Next · Tomorrow")
        #expect(presentation.titleText == "Endurance ride")
        #expect(presentation.detailText == "45 min")
    }

    @Test("A03: a date later next week shows its weekday and date")
    func laterDateLabel() throws {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [
                WatchTestSupport.item(.lift, id: "lift-fri", date: "2027-01-15", title: "Lower body")
            ]
        )
        let resolution = WatchScheduleResolver.resolve(
            snapshot: schedule,
            now: now,
            calendar: calendar,
            locale: WatchTestSupport.enUS
        )
        let activity = try #require(singleNextActivity(resolution))
        #expect(activity.dateLabel.relativeText == "Fri, Jan 15")

        let presentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: schedule, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        #expect(presentation.headerText == "Next · Fri, Jan 15")
        #expect(presentation.titleText == "Lower body")
    }

    @Test("A04: same-date lift and ride records are deduped and kept as a tied day")
    func tiedDayDeduplication() throws {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let duplicatedLift = WatchTestSupport.item(.lift, id: "lift-a", date: "2027-01-11", title: "Upper body")
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [
                duplicatedLift,
                duplicatedLift,
                WatchTestSupport.item(.lift, id: "lift-b", date: "2027-01-11", title: "Core"),
                WatchTestSupport.item(.ride, id: "ride-a", date: "2027-01-11", title: "Endurance ride"),
                WatchTestSupport.item(.ride, id: "ride-a", date: "2027-01-11", title: "Endurance ride")
            ]
        )
        let resolution = WatchScheduleResolver.resolve(
            snapshot: schedule,
            now: now,
            calendar: calendar,
            locale: WatchTestSupport.enUS
        )
        guard case .tiedDay(let localDate, _, let activities) = resolution else {
            Issue.record("Expected a tied day")
            return
        }
        #expect(localDate == "2027-01-11")
        #expect(activities.count == 3)
        #expect(Set(activities.map(\.item.id)) == ["lift:lift-a", "lift:lift-b", "ride:ride-a"])

        let presentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: schedule, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        #expect(presentation.headerText == "Next · Today")
        #expect(presentation.titleText == "3 activities")
        #expect(presentation.detailText == "2 lifts + ride")
        #expect(presentation.route == .day(localDate: "2027-01-11", snapshotRevision: schedule.revision))
    }

    @Test("A04: two lifts and two rides use plural type summaries")
    func pluralTypes() {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let lifts = [
            WatchTestSupport.item(.lift, id: "lift-a", date: "2027-01-11"),
            WatchTestSupport.item(.lift, id: "lift-b", date: "2027-01-11")
        ]
        let rides = [
            WatchTestSupport.item(.ride, id: "ride-a", date: "2027-01-12"),
            WatchTestSupport.item(.ride, id: "ride-b", date: "2027-01-12")
        ]
        let liftSchedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: lifts + [WatchTestSupport.item(.ride, id: "dead", date: "2027-01-20")]
        )
        let liftPresentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: liftSchedule, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        #expect(liftPresentation.detailText == "2 lifts")

        let rideSchedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: rides
        )
        let ridePresentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: rideSchedule, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        #expect(ridePresentation.detailText == "2 rides")
    }

    @Test("A05: verified empty 14-day horizon shows Nothing scheduled")
    func verifiedEmptyHorizon() throws {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let schedule = WatchTestSupport.schedule(generatedAt: now, calendar: calendar, items: [])
        let resolution = WatchScheduleResolver.resolve(
            snapshot: schedule,
            now: now,
            calendar: calendar,
            locale: WatchTestSupport.enUS
        )
        guard case .empty(let horizonDays) = resolution else {
            Issue.record("Expected a verified empty horizon")
            return
        }
        #expect(horizonDays == 14)

        let presentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: schedule, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        #expect(presentation.headerText == "Nothing scheduled")
        #expect(presentation.titleText == "Next 14 days")
        #expect(presentation.route == .scheduleStatus(snapshotRevision: schedule.revision))
    }

    @Test("A05: a shorter coverage window never claims the full horizon is empty")
    func shortenedCoverageIsPartial() {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            start: "2027-01-11",
            end: "2027-01-20",
            items: []
        )
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: schedule, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        #expect(presentation.headerText != "Nothing scheduled")
        #expect(presentation.titleText == "Open to refresh")
        if case .partial(let partial) = presentation.state {
            #expect(partial.knownActivities.isEmpty)
            #expect(partial.attention.contains { $0.issue == .coverageIncomplete })
        } else {
            Issue.record("Expected partial schedule")
        }
    }

    @Test("A06: interrupted rides never block a source-specific partial warning")
    func staleRidesArePartial() throws {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let lastRideSync = WatchTestSupport.date("2027-01-05", calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [
                WatchTestSupport.item(.lift, id: "lift-fri", date: "2027-01-15", title: "Upper body")
            ],
            rideStatus: .unauthorized,
            rideSyncedAt: lastRideSync
        )
        let resolution = WatchScheduleResolver.resolve(
            snapshot: schedule,
            now: now,
            calendar: calendar,
            locale: WatchTestSupport.enUS
        )
        guard case .partial(let partial) = resolution else {
            Issue.record("Expected partial schedule")
            return
        }
        #expect(!partial.isFirstSync)
        #expect(partial.knownActivities.count == 1)
        #expect(partial.knownActivities.first?.freshness == .cached)
        #expect(partial.knownActivities.first?.isDefinitiveNext == false)
        #expect(partial.knownSummaryText == "Known lift · Fri")
        let rideAssessment = try #require(partial.assessments.first { $0.source == .rides })
        #expect(rideAssessment.issue == .unauthorized)
        #expect(rideAssessment.message == "Intervals.icu API key expired — update on iPhone")

        let presentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: schedule, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        #expect(presentation.headerText == "Last synced Tue")
        #expect(presentation.titleText == "Open to refresh")
        #expect(presentation.detailText == "Known lift · Fri")
        #expect(!presentation.headerText.contains("Next"))
        #expect(presentation.accessibilityText.contains("Intervals.icu API key expired"))
    }

    @Test("A06: not configured rides use an explicit setup message")
    func notConfiguredRides() throws {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [],
            rideStatus: .notConfigured
        )
        let resolution = WatchScheduleResolver.resolve(
            snapshot: schedule,
            now: now,
            calendar: calendar,
            locale: WatchTestSupport.enUS
        )
        guard case .partial(let partial) = resolution else {
            Issue.record("Expected partial schedule")
            return
        }
        let rides = try #require(partial.assessments.first { $0.source == .rides })
        #expect(rides.issue == .notConfigured)
        #expect(rides.message == "Intervals.icu is not configured — set it up on iPhone")
    }

    @Test("A07: missing context opens to sync without old activity")
    func missingContextOpensToSync() {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: nil,
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        #expect(presentation.headerText == "Open to sync")
        #expect(presentation.titleText == "Schedule unavailable")
        #expect(presentation.route == .scheduleStatus(snapshotRevision: nil))
        #expect(!presentation.accessibilityText.contains("lift"))
    }

    @Test("A07: a mismatched scope discards cached schedule and active state")
    func mismatchedScopeDiscardsCache() {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift-old", date: "2027-01-11", title: "Old workout")]
        )
        let snapshot = WatchTestSupport.snapshot(
            schedule: schedule,
            active: WatchTestSupport.active(startedAt: now.addingTimeInterval(-600), verifiedAt: now),
            generatedAt: now
        )
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: snapshot,
            context: WatchTestSupport.context(now: now, calendar: calendar, expectedScope: "scope-new")
        )
        #expect(presentation.headerText == "Open to sync")
        #expect(presentation.titleText == "Schedule unavailable")
        #expect(!presentation.accessibilityText.contains("Old workout"))
    }

    @Test("A08: local midnight expires the previous day and advances to the next date")
    func midnightTransition() throws {
        let beforeMidnight = WatchTestSupport.date("2027-01-11", hour: 23, minute: 59, calendar: calendar)
        let afterMidnight = WatchTestSupport.date("2027-01-12", hour: 0, minute: 1, calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: beforeMidnight,
            calendar: calendar,
            items: [
                WatchTestSupport.item(.lift, id: "monday-lift", date: "2027-01-11", title: "Monday lift"),
                WatchTestSupport.item(.lift, id: "friday-lift", date: "2027-01-15", title: "Friday lift")
            ]
        )
        let first = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: schedule, generatedAt: beforeMidnight),
            context: WatchTestSupport.context(now: beforeMidnight, calendar: calendar)
        )
        #expect(first.titleText == "Monday lift")

        let second = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: schedule, generatedAt: beforeMidnight),
            context: WatchTestSupport.context(now: afterMidnight, calendar: calendar)
        )
        #expect(second.headerText == "Next · Fri, Jan 15")
        #expect(second.titleText == "Friday lift")
    }

    @Test("A08: DST day arithmetic stays on local calendar dates")
    func dstDateArithmetic() throws {
        var dstCalendar = WatchTestSupport.calendar("America/Los_Angeles")
        dstCalendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let dstDay = WatchTestSupport.date("2027-03-14", hour: 1, minute: 30, calendar: dstCalendar)
        let nextMidnight = try #require(WatchLocalDate.nextMidnight(after: dstDay, calendar: dstCalendar))
        let nextDate = try #require(WatchLocalDate.string(from: nextMidnight, calendar: dstCalendar))
        #expect(nextDate == "2027-03-15")
        #expect(WatchLocalDate.addingDays(1, to: "2027-03-14", calendar: dstCalendar) == "2027-03-15")
        #expect(WatchLocalDate.addingDays(13, to: "2027-03-08", calendar: dstCalendar) == "2027-03-21")
    }

    @Test("A08: timezone changes degrade schedule instead of showing a wrong Next")
    func timeZoneChangeDegrades() {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift-mon", date: "2027-01-11", title: "Upper body")]
        )
        let tokyo = WatchTestSupport.calendar("Asia/Tokyo")
        let presentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: schedule, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: tokyo)
        )
        #expect(presentation.titleText == "Open to refresh")
        #expect(presentation.headerText != "Next · Today")
        if case .partial(let partial) = presentation.state {
            #expect(partial.timeZoneChanged)
            #expect(partial.attention.contains { $0.issue == .timeZoneChanged })
        } else {
            Issue.record("Expected timezone partial state")
        }
    }

    @Test("A08: missing and long titles keep safe fallbacks and full VoiceOver text")
    func titleFallbacks() {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let longTitle = "Extra long synthetic upper body strength session with accessories and conditioning"
        let missingLift = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift-missing", date: "2027-01-11", title: "   ")]
        )
        let missingPresentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: missingLift, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        #expect(missingPresentation.titleText == "Lift")

        let longSchedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift-long", date: "2027-01-11", title: longTitle)]
        )
        let longPresentation = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: longSchedule, generatedAt: now),
            context: WatchTestSupport.context(now: now, calendar: calendar)
        )
        #expect(longPresentation.titleText == longTitle)
        #expect(longPresentation.accessibilityText.contains(longTitle))
    }

    @Test("A09: confirmed rides, finished lifts, and unresolved planned rides use domain status")
    func domainStatusFiltering() {
        let today = "2027-01-11"
        let liftItems = WatchScheduleItemFactory.liftItems(
            from: [
                WatchLiftCandidate(id: "pending", localDate: today, title: "Pending", status: .pending),
                WatchLiftCandidate(id: "active", localDate: "2027-01-10", title: "Active", status: .inProgress),
                WatchLiftCandidate(id: "done", localDate: today, title: "Done", status: .completed),
                WatchLiftCandidate(id: "skipped", localDate: today, title: "Skipped", status: .skipped),
                WatchLiftCandidate(id: "cancelled", localDate: today, title: "Cancelled", status: .cancelled),
                WatchLiftCandidate(id: "stale", localDate: "2027-01-10", title: "Old", status: .pending)
            ],
            todayLocalDate: today
        )
        #expect(Set(liftItems.map(\.activityID)) == ["pending", "active"])

        let rideItems = WatchScheduleItemFactory.rideItems(
            from: [
                WatchRideCandidate(id: "planned", localDate: today, title: "Planned", status: .planned),
                WatchRideCandidate(id: "confirmed", localDate: today, title: "Confirmed", status: .confirmed),
                WatchRideCandidate(id: "cancelled", localDate: today, title: "Cancelled", status: .cancelled),
                WatchRideCandidate(id: "past", localDate: "2027-01-10", title: "Past", status: .planned)
            ],
            todayLocalDate: today
        )
        #expect(rideItems.map(\.activityID) == ["planned"])
    }

    @Test("A10: TTL expiry never produces a definitive Next")
    func ttlExpiry() {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let syncedAt = now
        let schedule = WatchTestSupport.schedule(
            generatedAt: now,
            calendar: calendar,
            items: [WatchTestSupport.item(.lift, id: "lift-fri", date: "2027-01-15", title: "Upper body")]
        )
        let sixHoursLater = syncedAt.addingTimeInterval(WatchPresentationPolicy.scheduleFreshnessTTL)
        let stillFresh = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: schedule, generatedAt: now),
            context: WatchTestSupport.context(now: sixHoursLater, calendar: calendar)
        )
        #expect(stillFresh.titleText == "Upper body")

        let expired = WatchPresentationReadModel.resolve(
            snapshot: WatchTestSupport.snapshot(schedule: schedule, generatedAt: now),
            context: WatchTestSupport.context(
                now: sixHoursLater.addingTimeInterval(1),
                calendar: calendar
            )
        )
        #expect(expired.titleText == "Open to refresh")
        if case .partial(let partial) = expired.state {
            #expect(partial.attention.contains { $0.issue == .expired })
        } else {
            Issue.record("Expected expired partial state")
        }
    }

    @Test("A10: dates beyond source coverage remain partial and cached")
    func uncoveredDateRemainsPartial() {
        let now = WatchTestSupport.date("2027-01-11", calendar: calendar)
        let partiallyCoveredSchedule = WatchScheduleSnapshot(
            revision: 77,
            scopeToken: WatchTestSupport.scope,
            generatedAt: now,
            windowStartDate: "2027-01-11",
            windowEndDate: "2027-01-24",
            timeZoneIdentifier: calendar.timeZone.identifier,
            sources: [
                WatchTestSupport.source(
                    .lifts,
                    syncedAt: now,
                    start: "2027-01-11",
                    end: "2027-01-14"
                ),
                WatchTestSupport.source(
                    .rides,
                    syncedAt: now,
                    start: "2027-01-11",
                    end: "2027-01-14"
                )
            ],
            items: [WatchTestSupport.item(.lift, id: "lift-fri", date: "2027-01-15", title: "Upper body")]
        )
        let uncovered = WatchScheduleResolver.resolve(
            snapshot: partiallyCoveredSchedule,
            now: now,
            calendar: calendar,
            locale: WatchTestSupport.enUS
        )
        guard case .partial(let partial) = uncovered else {
            Issue.record("Expected an uncovered candidate to be partial")
            return
        }
        #expect(partial.knownActivities.count == 1)
        #expect(partial.knownActivities.first?.freshness == .cached)
        #expect(partial.knownActivities.first?.isDefinitiveNext == false)
        #expect(partial.attention.contains { $0.issue == .coverageIncomplete })
        #expect(partial.knownSummaryText == "Known lift · Fri")
    }

    private func singleNextActivity(_ resolution: WatchScheduleResolution) -> WatchScheduledActivityPresentation? {
        if case .singleNext(let activity) = resolution { return activity }
        return nil
    }
}
