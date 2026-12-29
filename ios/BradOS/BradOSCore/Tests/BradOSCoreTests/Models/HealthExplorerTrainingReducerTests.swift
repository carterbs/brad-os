import Foundation
import Testing
@testable import BradOSCore

@Suite("Health training reducers")
struct HealthExplorerTrainingReducerTests {
    @Test("matched ride crossing a split is counted once and fulfilled plans do not add duration")
    func matchedRideAcrossSplit() {
        let window = healthWindow(.oneYear, endingOn: "2026-12-29")
        let summary = HealthTrainingSummary(
            today: "2026-12-29",
            timeZone: healthNewYork.identifier,
            current: 7,
            best: 11,
            completed: 12,
            resolved: 15,
            pending: 0,
            percent: 80,
            revision: "r1",
            coverageStart: "2025-12-30",
            verifiedThrough: "2026-12-29",
            delayed: false,
            todayCredit: 0
        )
        let fulfilled = entry(
            id: "plan-ride-p1",
            date: "2026-06-30",
            kind: .ride,
            status: .fulfilled,
            name: "Synthetic Endurance Ride",
            scheduledDate: "2026-06-30",
            credit: 0,
            minutes: nil,
            planId: "ride-p1",
            adherence: .excluded
        )
        let completed = entry(
            id: "ride-abc",
            date: "2026-07-01",
            kind: .ride,
            status: .completed,
            name: "Synthetic Endurance Ride",
            scheduledDate: "2026-06-30",
            credit: 1,
            minutes: 60,
            planId: "ride-p1",
            adherence: .completed
        )
        let chunkOne = HealthTrainingCalendar(summary: summary, entries: [fulfilled])
        let chunkTwo = HealthTrainingCalendar(summary: summary, entries: [completed, completed])
        let combinedEntries = HealthExplorerTrainingReducer.combineCalendarChunks([chunkOne, chunkTwo])

        #expect(combinedEntries.filter { $0.status == .completed }.count == 1)
        #expect(combinedEntries.count == 2)

        let snapshot = healthSnapshot(
            window: window,
            trainingSummary: summary,
            trainingCalendar: HealthTrainingCalendar(summary: summary, entries: combinedEntries),
            trainingSummaryState: .available,
            trainingCalendarState: .available
        )
        let data = HealthExplorerTrainingReducer.reduce(snapshot)
        let cycling = data.confirmedActivities.filter { $0.kind == .cycling }
        #expect(cycling.count == 1)
        #expect(data.totalRecordedSeconds == 3600)
        #expect(data.breakdown.first { $0.kind == .cycling }?.activityCount == 1)
        #expect(data.summary?.currentStreak == 7)
    }

    @Test("period adherence uses resolved scheduled entries and keeps summary streak authoritative")
    func periodAdherenceAndRestDays() {
        let window = healthWindow(.oneWeek, endingOn: "2026-12-29")
        let summary = HealthTrainingSummary(
            today: "2026-12-29",
            timeZone: healthNewYork.identifier,
            current: 8,
            best: 14,
            completed: 12,
            resolved: 15,
            pending: 2,
            percent: 80,
            revision: "r1",
            coverageStart: "2026-01-01",
            verifiedThrough: "2026-12-29",
            delayed: false,
            todayCredit: 1
        )
        let entries = [
            entry(
                id: "lift-done",
                date: "2026-12-28",
                kind: .lift,
                status: .completed,
                name: "Lift A",
                scheduledDate: "2026-12-28",
                credit: 1,
                minutes: 45,
                planId: "lift-a",
                adherence: .completed
            ),
            entry(
                id: "ride-missed",
                date: "2026-12-28",
                kind: .ride,
                status: .missed,
                name: "Ride A",
                scheduledDate: "2026-12-28",
                credit: 0,
                minutes: nil,
                planId: "ride-a",
                adherence: .missed
            ),
            entry(
                id: "lift-pending",
                date: "2026-12-29",
                kind: .lift,
                status: .pending,
                name: "Lift B",
                scheduledDate: "2026-12-29",
                credit: 0,
                minutes: nil,
                planId: "lift-b",
                adherence: .excluded
            ),
            entry(
                id: "paused-ride",
                date: "2026-12-28",
                kind: .ride,
                status: .paused,
                name: "Paused ride",
                scheduledDate: "2026-12-28",
                credit: 0,
                minutes: 45,
                planId: "vacation-ride",
                adherence: .excluded
            ),
            entry(
                id: "stretch-done",
                date: "2026-12-29",
                kind: .stretch,
                status: .completed,
                name: "Stretching",
                scheduledDate: nil,
                credit: 0,
                minutes: 15,
                planId: nil,
                adherence: .excluded
            ),
        ]
        let calendar = HealthTrainingCalendar(summary: summary, entries: entries)
        let snapshot = healthSnapshot(
            window: window,
            trainingSummary: summary,
            trainingCalendar: calendar,
            trainingSummaryState: .available,
            trainingCalendarState: .available
        )

        let data = HealthExplorerTrainingReducer.reduce(snapshot)
        #expect(data.days.flatMap(\.entries).contains { $0.status == .paused })
        #expect(data.summary?.currentStreak == 8)
        #expect(data.summary?.periodCompleted == 1)
        #expect(data.summary?.periodEligible == 2)
        #expect(data.summary?.periodAdherencePercent == 50)
        #expect(data.summary?.pendingCount == 2)
        #expect(data.days.count == 7)
        #expect(data.days.first { $0.dateString == "2026-12-27" }?.isRestOrNoPlan == true)
        #expect(data.days.first { $0.dateString == "2026-12-29" }?.hasPending == true)
        #expect(data.days.first { $0.dateString == "2026-12-29" }?.isRestOrNoPlan == false)
        #expect(data.breakdown.first { $0.kind == .lifting }?.durationSeconds == 2700)
        #expect(data.breakdown.first { $0.kind == .stretching }?.durationSeconds == 900)
        #expect(data.totalRecordedSeconds == 3600)
        #expect(data.notes.contains { $0.contains("pending") })
    }

    @Test("ambiguous imported duplicates are excluded from confirmed totals with a note")
    func ambiguousRecordsExcluded() {
        let window = healthWindow(.oneWeek, endingOn: "2026-12-29")
        let legacyOne = LegacyActivityProjection(
            id: "cycling-a",
            kind: "ride",
            provider: "strava",
            name: "Ambiguous Ride A",
            startAt: "2026-12-28T17:00:00.000Z",
            endAt: "2026-12-28T18:00:00.000Z",
            durationMinutes: 60,
            distanceMeters: nil,
            stravaId: nil,
            sourceIdentities: nil
        )
        let legacyTwo = LegacyActivityProjection(
            id: "cycling-b",
            kind: "ride",
            provider: "strava",
            name: "Ambiguous Ride B",
            startAt: "2026-12-28T17:00:00.000Z",
            endAt: "2026-12-28T18:00:00.000Z",
            durationMinutes: 60,
            distanceMeters: nil,
            stravaId: nil,
            sourceIdentities: nil
        )
        let imported = healthWorkout(
            sampleId: "imp-ride",
            type: .cycling,
            startAt: "2026-12-28T17:00:00.000Z",
            durationSeconds: 3600
        )
        let snapshot = healthSnapshot(
            window: window,
            workouts: [imported],
            legacyActivities: [legacyOne, legacyTwo],
            sourceStates: [.workouts: .available]
        )

        let data = HealthExplorerTrainingReducer.reduce(snapshot)
        #expect(data.confirmedActivities.isEmpty)
        #expect(data.uncertainActivities.count == 3)
        #expect(data.totalRecordedSeconds == 0)
        #expect(data.uncertainRecordedSeconds == 10800)
        #expect(data.notes.contains { $0.contains("ambiguous") })
    }

    @Test("stretching and meditation are recorded activity but not scheduled lift or ride adherence")
    func recoveryActivityDoesNotEarnScheduledCredit() {
        let window = healthWindow(.oneWeek, endingOn: "2026-12-29")
        let summary = HealthTrainingSummary(
            today: "2026-12-29",
            timeZone: healthNewYork.identifier,
            current: 8,
            best: 14,
            completed: 0,
            resolved: 0,
            pending: 0,
            percent: nil,
            revision: "r1",
            coverageStart: "2026-01-01",
            verifiedThrough: "2026-12-29",
            delayed: false,
            todayCredit: 0
        )
        let entries = [
            entry(id: "stretch", date: "2026-12-29", kind: .stretch, status: .completed, name: "Stretch", scheduledDate: nil, credit: 0, minutes: 12, planId: nil, adherence: .excluded),
            entry(id: "meditation", date: "2026-12-29", kind: .meditation, status: .completed, name: "Meditation", scheduledDate: nil, credit: 0, minutes: 10, planId: nil, adherence: .excluded),
        ]
        let snapshot = healthSnapshot(
            window: window,
            trainingSummary: summary,
            trainingCalendar: HealthTrainingCalendar(summary: summary, entries: entries),
            trainingSummaryState: .available,
            trainingCalendarState: .available
        )

        let data = HealthExplorerTrainingReducer.reduce(snapshot)
        #expect(data.summary?.periodEligible == 0)
        #expect(data.summary?.periodCompleted == 0)
        #expect(data.summary?.currentStreak == 8)
        #expect(data.days.last?.isRestOrNoPlan == true)
        #expect(data.breakdown.first { $0.kind == .stretching }?.activityCount == 1)
        #expect(data.breakdown.first { $0.kind == .meditation }?.activityCount == 1)
    }

    @Test("canonical reconciled duration fills a training entry with unknown duration")
    func canonicalDurationEnrichesTrainingEntry() {
        let window = healthWindow(.oneWeek, endingOn: "2026-12-29")
        let summary = HealthTrainingSummary(
            today: "2026-12-29",
            timeZone: healthNewYork.identifier,
            current: 4,
            best: 9,
            completed: 1,
            resolved: 1,
            pending: 0,
            percent: 100,
            revision: "r1",
            coverageStart: "2026-01-01",
            verifiedThrough: "2026-12-29",
            delayed: false,
            todayCredit: 0
        )
        let entry = HealthTrainingEntry(
            id: "lift-w1",
            date: "2026-12-28",
            name: "Lift",
            kind: .lift,
            status: .completed,
            reason: "Scheduled",
            credit: 1,
            scheduledDate: "2026-12-28",
            planId: "lift-1",
            adherence: .completed
        )
        let legacy = LegacyActivityProjection(
            id: "workout-w1",
            kind: "lift",
            provider: "brados",
            name: "Lift",
            startAt: "2026-12-28T17:00:00.000Z",
            endAt: nil,
            durationMinutes: 30,
            distanceMeters: nil,
            stravaId: nil,
            sourceIdentities: nil
        )
        let snapshot = healthSnapshot(
            window: window,
            legacyActivities: [legacy],
            trainingSummary: summary,
            trainingCalendar: HealthTrainingCalendar(summary: summary, entries: [entry]),
            trainingSummaryState: .available,
            trainingCalendarState: .available
        )

        let data = HealthExplorerTrainingReducer.reduce(snapshot)
        #expect(data.confirmedActivities.first?.durationSeconds == 1800)
        #expect(data.totalRecordedSeconds == 1800)
    }

    private func entry(
        id: String,
        date: String,
        kind: HealthTrainingKind,
        status: HealthTrainingEntryStatus,
        name: String,
        scheduledDate: String?,
        credit: Int,
        minutes: Int?,
        planId: String?,
        adherence: HealthTrainingAdherence
    ) -> HealthTrainingEntry {
        HealthTrainingEntry(
            id: id,
            date: date,
            time: nil,
            minutes: minutes,
            name: name,
            kind: kind,
            status: status,
            reason: "",
            credit: credit,
            scheduledDate: scheduledDate,
            planId: planId,
            adherence: adherence
        )
    }
}
