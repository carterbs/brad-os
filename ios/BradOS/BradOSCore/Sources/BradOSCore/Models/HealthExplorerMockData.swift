import Foundation

public enum HealthExplorerMockData {
    public static let trainingSummary = makeTrainingSummary()
    public static let trainingEntries = makeTrainingEntries()
    public static let weightHistory = makeWeightHistory()
    public static let recoveryBaseline = makeRecoveryBaseline()
    public static let cyclingVO2MaxHistory = makeCyclingVO2MaxHistory()

    public static func makeTrainingSummary(
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> HealthTrainingSummary {
        let today = HealthHistoryDates.dayString(from: now, timeZone: timeZone)
        let coverageStart = HealthHistoryDates.dayString(
            from: HealthHistoryDates.addingDays(-120, to: now, timeZone: timeZone),
            timeZone: timeZone
        )
        return HealthTrainingSummary(
            today: today,
            timeZone: timeZone.identifier,
            current: 4,
            best: 9,
            completed: 12,
            resolved: 15,
            pending: 1,
            percent: 80,
            revision: "synthetic-training-v1",
            coverageStart: coverageStart,
            verifiedThrough: today,
            delayed: false,
            todayCredit: 1
        )
    }

    public static func makeTrainingEntries(
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> [HealthTrainingEntry] {
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        var entries: [HealthTrainingEntry] = []
        for offset in 0..<28 {
            guard let day = calendar.date(byAdding: .day, value: -offset, to: now) else {
                continue
            }
            let dayString = HealthHistoryDates.dayString(from: day, timeZone: timeZone)
            entries.append(makeTrainingEntry(offset: offset, day: day, dayString: dayString))
        }
        return entries.sorted { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date < rhs.date }
            return lhs.id < rhs.id
        }
    }

    private static func makeTrainingEntry(
        offset: Int,
        day: Date,
        dayString: String
    ) -> HealthTrainingEntry {
        if offset % 5 == 0 {
            return HealthTrainingEntry(
                id: "plan-synthetic-\(offset)",
                date: dayString,
                name: "Synthetic Lift",
                kind: .lift,
                status: .missed,
                reason: "Missed",
                credit: 0,
                scheduledDate: dayString,
                planId: "synthetic-lift-\(offset)",
                adherence: .missed
            )
        }
        if offset % 3 == 0 {
            return HealthTrainingEntry(
                id: "stretch-synthetic-\(offset)",
                date: dayString,
                time: day,
                minutes: 15,
                name: "Stretching",
                kind: .stretch,
                status: .completed,
                reason: "Calendar only",
                credit: 0,
                adherence: .excluded
            )
        }
        let isRide = offset % 2 == 0
        return HealthTrainingEntry(
            id: "\(isRide ? "ride" : "lift")-synthetic-\(offset)",
            date: dayString,
            time: day,
            minutes: isRide ? 55 : 45,
            name: isRide ? "Synthetic Endurance Ride" : "Synthetic Full Body Lift",
            kind: isRide ? .ride : .lift,
            status: .completed,
            reason: "Scheduled",
            credit: 1,
            scheduledDate: dayString,
            planId: "synthetic-plan-\(offset)",
            adherence: .completed
        )
    }

    public static func makeWeightHistory(
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> [HealthWeightRecord] {
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        return (0..<60).compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: -offset, to: now) else {
                return nil
            }
            let date = HealthHistoryDates.dayString(from: day, timeZone: timeZone)
            let weight = 181.4 + Double((offset % 9) - 4) * 0.3
            return HealthWeightRecord(
                id: "synthetic-weight-\(date)",
                date: date,
                weightLbs: weight,
                source: "healthkit",
                syncedAt: HealthHistoryDates.instantString(from: now)
            )
        }
    }

    public static func makeRecoveryBaseline(
        now: Date = Date()
    ) -> HealthRecoveryBaseline {
        HealthRecoveryBaseline(
            hrvMedian: 42,
            hrvStdDev: 12,
            rhrMedian: 58,
            calculatedAt: HealthHistoryDates.instantString(from: now),
            sampleCount: 45
        )
    }

    public static func makeCyclingVO2MaxHistory(
        now: Date = Date()
    ) -> [HealthCyclingVO2MaxRecord] {
        (0..<3).map { offset in
            let date = HealthHistoryDates.instantString(
                from: now.addingTimeInterval(-Double(offset) * 7 * 86_400)
            )
            return HealthCyclingVO2MaxRecord(
                id: "synthetic-cycling-vo2-\(offset)",
                date: date,
                value: 51.2 - Double(offset) * 0.4,
                method: "ftp_derived",
                sourcePower: 250,
                sourceWeight: 75
            )
        }
    }
}
