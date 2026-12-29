import Foundation
import Testing
@testable import Brad_OS
import BradOSCore

@Suite("Health training presentation")
struct HealthTrainingPresentationTests {
    private let timeZone = TimeZone(identifier: "America/New_York") ?? .gmt

    @Test("preview uses the trailing seven reporting days across DST")
    func previewDaysFollowReportingZone() throws {
        let data = try makeData(endingOn: "2026-11-02", range: .oneWeek)
        let days = HealthTrainingPresentation.previewDays(from: data)

        #expect(days.map(\.dayKey) == [
            "2026-10-27", "2026-10-28", "2026-10-29", "2026-10-30",
            "2026-10-31", "2026-11-01", "2026-11-02"
        ])
        #expect(days.last?.isToday == true)
        #expect(days.dropLast().allSatisfy { !$0.isToday })
        #expect(HealthTrainingPresentation.previewRangeLabel(days, timeZone: timeZone) == "Oct 27 – Nov 2")
        #expect(days.allSatisfy { $0.isRestDay })
        #expect(days.last?.accessibilityLabel.contains("Rest day, no plan") == true)
    }

    @Test("lift, ride, recovery, and rest states stay distinct")
    func trainingStatesStayDistinct() throws {
        let entries = [
            makeEntry(id: "lift-done", date: "2026-12-28", kind: .lift, status: .completed,
                      scheduledDate: "2026-12-28", credit: 1),
            makeEntry(id: "ride-missed", date: "2026-12-28", kind: .ride, status: .missed,
                      scheduledDate: "2026-12-28", credit: 0),
            makeEntry(id: "lift-pending", date: "2026-12-29", kind: .lift, status: .pending,
                      scheduledDate: "2026-12-29", credit: 0),
            makeEntry(id: "stretch-done", date: "2026-12-29", kind: .stretch, status: .completed,
                      minutes: 12),
            makeEntry(id: "meditation-done", date: "2026-12-29", kind: .meditation, status: .completed,
                      minutes: 10),
            makeEntry(id: "ride-fulfilled", date: "2026-12-26", kind: .ride, status: .fulfilled,
                      scheduledDate: "2026-12-26", credit: 0)
        ]
        let walk = HealthRecentActivity(
            id: "walk-1",
            title: "Walk",
            kind: .walking,
            date: try date("2026-12-28", hour: 12),
            durationSeconds: 1800,
            sourceLabel: "Apple Health"
        )
        let data = try makeData(
            endingOn: "2026-12-29",
            range: .oneWeek,
            entries: entries,
            confirmedActivities: [walk]
        )
        let days = HealthTrainingPresentation.previewDays(from: data)
        let restDay = try #require(days.first { $0.dayKey == "2026-12-27" })
        let scheduledDay = try #require(days.first { $0.dayKey == "2026-12-28" })
        let pendingDay = try #require(days.first { $0.dayKey == "2026-12-29" })
        let fulfilledDay = try #require(days.first { $0.dayKey == "2026-12-26" })

        #expect(restDay.isRestDay)
        #expect(!restDay.hasScheduledPlan)

        #expect(scheduledDay.liftStatus == .completed)
        #expect(scheduledDay.rideStatus == .missed)
        #expect(scheduledDay.otherActivityKinds == [.walking])
        #expect(scheduledDay.accessibilityLabel.contains("Lift completed"))
        #expect(scheduledDay.accessibilityLabel.contains("Ride missed"))
        #expect(scheduledDay.accessibilityLabel.contains("Walking recorded"))

        #expect(pendingDay.liftStatus == .pending)
        #expect(pendingDay.rideStatus == nil)
        #expect(pendingDay.stretchCompleted)
        #expect(pendingDay.meditationCompleted)
        #expect(!pendingDay.isRestDay)
        #expect(pendingDay.accessibilityLabel.contains("Lift pending"))
        #expect(!pendingDay.accessibilityLabel.contains("Lift completed"))
        #expect(pendingDay.accessibilityLabel.contains("Stretching completed"))
        #expect(pendingDay.accessibilityLabel.contains("Meditation completed"))

        #expect(fulfilledDay.rideStatus == .fulfilled)
        #expect(fulfilledDay.accessibilityLabel.contains("Ride completed next day"))
    }

    @Test("recovery-only days are not rest days and not scheduled lift or ride")
    func recoveryOnlyDayIsNotScheduledTraining() throws {
        let entries = [
            makeEntry(id: "stretch-only", date: "2026-12-29", kind: .stretch, status: .completed, minutes: 12),
            makeEntry(id: "meditation-only", date: "2026-12-29", kind: .meditation, status: .completed, minutes: 10)
        ]
        let data = try makeData(endingOn: "2026-12-29", range: .oneWeek, entries: entries)
        let day = try #require(HealthTrainingPresentation.previewDays(from: data).last)

        #expect(day.liftStatus == nil)
        #expect(day.rideStatus == nil)
        #expect(!day.hasScheduledPlan)
        #expect(!day.isRestDay)
        #expect(day.accessibilityLabel.contains("No planned lift or ride"))
        #expect(day.accessibilityLabel.contains("Stretching completed"))
        #expect(day.accessibilityLabel.contains("Meditation completed"))
    }

    @Test("a walk does not become a scheduled lift or ride")
    func walkIsNotScheduledTraining() throws {
        let walk = HealthRecentActivity(
            id: "walk-only",
            title: "Walk",
            kind: .walking,
            date: try date("2026-12-29", hour: 12),
            durationSeconds: 1200,
            sourceLabel: "Apple Health"
        )
        let data = try makeData(
            endingOn: "2026-12-29",
            range: .oneWeek,
            confirmedActivities: [walk]
        )
        let day = try #require(HealthTrainingPresentation.previewDays(from: data).last)

        #expect(day.liftStatus == nil)
        #expect(day.rideStatus == nil)
        #expect(!day.hasScheduledPlan)
        #expect(!day.isRestDay)
        #expect(day.otherActivityKinds == [.walking])
        #expect(day.accessibilityLabel.contains("No planned lift or ride"))
        #expect(day.accessibilityLabel.contains("Walking recorded"))
    }

    @Test("adherence summary reports period completion without inventing zero")
    func adherenceSummary() {
        let summary = makeSummary(completed: 5, eligible: 6, pending: 1, percent: 83)

        #expect(HealthTrainingPresentation.adherenceSummary(summary) == "5 of 6 scheduled sessions")
        #expect(HealthTrainingPresentation.adherencePercent(summary) == "83%")

        let unresolved = makeSummary(completed: 0, eligible: 0, pending: 0, percent: nil)
        #expect(HealthTrainingPresentation.adherenceSummary(unresolved) == "No resolved scheduled sessions")
        #expect(HealthTrainingPresentation.adherenceSummary(
            unresolved,
            calendarState: .failed("Training calendar unavailable")
        ) == "Period adherence unavailable")
        #expect(HealthTrainingPresentation.adherencePercent(unresolved) == nil)
        #expect(HealthTrainingPresentation.adherenceSummary(nil) == "Training summary unavailable")
    }

    @Test("uncertain duplicates are identified and excluded from confirmed totals")
    func uncertainDuplicatesAreIdentified() throws {
        let uncertain = [
            HealthRecentActivity(
                id: "dup-a", title: "Ride", kind: .cycling, date: try date("2026-12-28", hour: 9),
                durationSeconds: 900, sourceLabel: "Strava", isAmbiguous: true
            ),
            HealthRecentActivity(
                id: "dup-b", title: "Ride", kind: .cycling, date: try date("2026-12-28", hour: 9),
                durationSeconds: 900, sourceLabel: "Apple Health", isAmbiguous: true
            )
        ]
        let data = try makeData(
            endingOn: "2026-12-29",
            range: .oneWeek,
            uncertainActivities: uncertain,
            totalRecordedSeconds: 6720,
            uncertainRecordedSeconds: 1800,
            breakdown: [
                HealthActivityBreakdownItem(kind: .lifting, durationSeconds: 3600, activityCount: 1),
                HealthActivityBreakdownItem(kind: .cycling, durationSeconds: 1800, activityCount: 1),
                HealthActivityBreakdownItem(kind: .stretching, durationSeconds: 720, activityCount: 1),
                HealthActivityBreakdownItem(kind: .meditation, durationSeconds: 600, activityCount: 1)
            ],
            notes: ["2 ambiguous imported activities were excluded from confirmed totals."]
        )

        #expect(HealthTrainingPresentation.uncertainNote(for: data)
            == "2 possible duplicate records excluded (30m).")
        let notes = HealthTrainingPresentation.displayNotes(for: data)
        #expect(notes == ["2 possible duplicate records excluded (30m)."])
        #expect(HealthTrainingPresentation.durationLabel(seconds: data.totalRecordedSeconds) == "1h 52m")
        #expect(HealthTrainingPresentation.durationLabel(seconds: 0) == "0m")
        #expect(HealthTrainingPresentation.durationLabel(seconds: 30) == "<1m")
        #expect(HealthTrainingPresentation.durationLabel(seconds: 60) == "1m")
        #expect(HealthTrainingPresentation.breakdownAccessibilityLabel(data.breakdown[0])
            == "Lifting, 1h, 1 activity")
    }

    @Test("coverage wording distinguishes full, partial, and missing")
    func coverageWording() throws {
        let window = try makeWindow(endingOn: "2026-12-29", range: .oneWeek)

        #expect(HealthOverviewPresentation.coverageLabel(
            HealthDataCoverage(window: window, sources: [], overallState: .full)
        ) == "Full coverage")
        #expect(HealthOverviewPresentation.coverageLabel(
            HealthDataCoverage(window: window, sources: [], overallState: .partial)
        ) == "Partial coverage")
        #expect(HealthOverviewPresentation.coverageLabel(
            HealthDataCoverage(window: window, sources: [], overallState: .none)
        ) == "No coverage")
    }

    @Test("recent activity accessibility includes type, date, duration, source, and status")
    func recentActivityAccessibility() throws {
        let activity = HealthRecentActivity(
            id: "ride-1",
            title: "Tempo ride",
            kind: .cycling,
            date: try date("2026-12-28", hour: 9),
            durationSeconds: 2520,
            sourceLabel: "Strava",
            isMatched: true
        )

        let label = HealthTrainingPresentation.recentActivityAccessibilityLabel(activity, timeZone: timeZone)

        #expect(label.contains("Tempo ride"))
        #expect(label.contains("Cycling"))
        #expect(label.contains("December 28, 2026"))
        #expect(label.contains("42m"))
        #expect(label.contains("source Strava"))
        #expect(label.contains("matched"))
    }

    private func makeData(
        endingOn: String,
        range: HealthTimeRange,
        entries: [HealthTrainingEntry] = [],
        confirmedActivities: [HealthRecentActivity] = [],
        uncertainActivities: [HealthRecentActivity] = [],
        totalRecordedSeconds: Double = 0,
        uncertainRecordedSeconds: Double = 0,
        breakdown: [HealthActivityBreakdownItem] = [],
        notes: [String] = []
    ) throws -> HealthTrainingData {
        let window = try makeWindow(endingOn: endingOn, range: range)
        let dayEntries = Dictionary(grouping: entries, by: \.date)
        let days = HealthRangeCalendar.dayStrings(in: window.current, timeZone: timeZone).map { dayKey in
            HealthTrainingDay(
                date: HealthHistoryDates.parseDay(dayKey, timeZone: timeZone) ?? window.current.start,
                dateString: dayKey,
                entries: dayEntries[dayKey] ?? []
            )
        }
        let coverage = HealthDataCoverage(window: window, sources: [], overallState: .full)
        return HealthTrainingData(
            window: window,
            summary: makeSummary(completed: 5, eligible: 6, pending: 1, percent: 83, today: window.current.endDay),
            entries: entries,
            days: days,
            confirmedActivities: confirmedActivities,
            uncertainActivities: uncertainActivities,
            totalRecordedSeconds: totalRecordedSeconds,
            uncertainRecordedSeconds: uncertainRecordedSeconds,
            breakdown: breakdown,
            latestActivity: confirmedActivities.first,
            coverage: coverage,
            state: .available,
            summaryState: .available,
            calendarState: .available,
            notes: notes
        )
    }

    private func makeWindow(endingOn day: String, range: HealthTimeRange) throws -> HealthRangeWindow {
        let reportingDate = try #require(HealthHistoryDates.parseDay(day, timeZone: timeZone))
        return HealthRangeCalendar.window(for: range, endingOn: reportingDate, timeZone: timeZone)
    }

    private func date(_ day: String, hour: Int) throws -> Date {
        let start = try #require(HealthHistoryDates.parseDay(day, timeZone: timeZone))
        return start.addingTimeInterval(Double(hour) * 3600)
    }

    private func makeSummary(
        completed: Int,
        eligible: Int,
        pending: Int,
        percent: Int?,
        today: String = "2026-12-29"
    ) -> HealthTrainingSummaryData {
        HealthTrainingSummaryData(
            currentStreak: 8,
            bestStreak: 14,
            periodCompleted: completed,
            periodEligible: eligible,
            periodAdherencePercent: percent,
            last28DayCompleted: 15,
            last28DayResolved: 16,
            last28DayPercent: 94,
            pendingCount: pending,
            todayCredit: 2,
            isDelayed: false,
            todayDate: HealthHistoryDates.parseDay(today, timeZone: timeZone),
            coverageStartDate: nil,
            verifiedThroughDate: nil,
            timeZoneIdentifier: timeZone.identifier,
            todayString: today
        )
    }

    private func makeEntry(
        id: String,
        date: String,
        kind: HealthTrainingKind,
        status: HealthTrainingEntryStatus,
        scheduledDate: String? = nil,
        credit: Int = 0,
        minutes: Int? = nil
    ) -> HealthTrainingEntry {
        HealthTrainingEntry(
            id: id,
            date: date,
            time: nil,
            minutes: minutes,
            name: kind.title,
            kind: kind,
            status: status,
            reason: "",
            credit: credit,
            scheduledDate: scheduledDate,
            planId: scheduledDate.map { "plan-\(kind.rawValue)-\($0)" },
            adherence: status == .completed ? .completed : status == .missed ? .missed : .excluded
        )
    }
}
