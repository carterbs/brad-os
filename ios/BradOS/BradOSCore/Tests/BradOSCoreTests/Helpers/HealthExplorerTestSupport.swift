import Foundation
@testable import BradOSCore

let healthNewYork = TimeZone(identifier: "America/New_York") ?? .gmt

func healthDay(_ value: String, timeZone: TimeZone = healthNewYork) -> Date {
    HealthHistoryDates.parseDay(value, timeZone: timeZone) ?? Date(timeIntervalSince1970: 0)
}

func healthInstant(_ value: String) -> Date {
    HealthHistoryDates.parseInstant(value) ?? Date(timeIntervalSince1970: 0)
}

func healthDayString(_ date: Date, timeZone: TimeZone = healthNewYork) -> String {
    HealthHistoryDates.dayString(from: date, timeZone: timeZone)
}

func healthWindow(
    _ range: HealthTimeRange,
    endingOn day: String,
    timeZone: TimeZone = healthNewYork
) -> HealthRangeWindow {
    HealthRangeCalendar.window(
        for: range,
        endingOn: healthDay(day, timeZone: timeZone),
        timeZone: timeZone
    )
}

func healthStatus(
    configured: Bool = true,
    enrolled: Bool = true,
    enabled: Bool = true,
    deletionPending: Bool = false,
    timeZone: String = "America/New_York",
    lastSuccessfulCommitAt: String? = "2026-12-29T12:00:00.000Z",
    groups: [String: SyncGroupState] = [:]
) -> HealthHistorySyncStatus {
    HealthHistorySyncStatus(
        schemaVersion: 1,
        configured: configured,
        enrolled: enrolled,
        enabled: enabled,
        generation: 1,
        reportingTimeZone: timeZone,
        lastSuccessfulCommitAt: lastSuccessfulCommitAt,
        deletionPending: deletionPending,
        disconnectedAt: nil,
        groups: groups
    )
}

func healthFullGroups(
    _ window: HealthRangeWindow,
    groups: [HealthHistoryGroup],
    availability: HealthHistoryAvailability = .full,
    progress: String? = nil
) -> [String: SyncGroupState] {
    Dictionary(uniqueKeysWithValues: groups.map { group in
        (group.rawValue, SyncGroupState(
            group: group,
            availability: availability,
            coverageStart: window.current.startDay,
            coverageEnd: window.current.endDay,
            lastSuccessfulCommitAt: "2026-12-29T12:00:00.000Z",
            reducerVersion: "health-history-v1",
            progress: progress
        ))
    })
}

func healthSnapshot(
    window: HealthRangeWindow,
    now: Date? = nil,
    status: HealthHistorySyncStatus? = healthStatus(),
    accessState: HealthHistoryAccessState = .enabled,
    dailyMovement: [DailyMovementRecord] = [],
    workouts: [ImportedWorkoutRecord] = [],
    measurements: [DiscreteMeasurementRecord] = [],
    overnightVitals: [OvernightVitalsRecord] = [],
    legacyActivities: [LegacyActivityProjection] = [],
    hrv: [HRVHistoryEntry] = [],
    rhr: [RHRHistoryEntry] = [],
    sleep: [SleepHistoryEntry] = [],
    weight: [HealthWeightRecord] = [],
    recoveryBaseline: HealthRecoveryBaseline? = nil,
    trainingSummary: HealthTrainingSummary? = nil,
    trainingCalendar: HealthTrainingCalendar? = nil,
    trainingSummaryState: HealthSourceState? = nil,
    trainingCalendarState: HealthSourceState? = nil,
    cyclingVO2Max: [HealthCyclingVO2MaxRecord] = [],
    sourceStates: [HealthSourceKind: HealthSourceState] = [:],
    notes: [String] = []
) -> HealthExplorerSnapshot {
    let reportNow = now ?? window.reportingDate.addingTimeInterval(12 * 3600)
    let freshness = HealthExplorerFreshnessReducer.make(
        status: status,
        accessState: accessState,
        now: reportNow,
        timeZone: window.timeZone
    )
    return HealthExplorerSnapshot(
        window: window,
        now: reportNow,
        status: status,
        accessState: accessState,
        dailyMovement: dailyMovement,
        workouts: workouts,
        measurements: measurements,
        overnightVitals: overnightVitals,
        legacyActivities: legacyActivities,
        hrv: hrv,
        rhr: rhr,
        sleep: sleep,
        weight: weight,
        recoveryBaseline: recoveryBaseline,
        trainingSummary: trainingSummary,
        trainingCalendar: trainingCalendar,
        trainingSummaryState: trainingSummaryState,
        trainingCalendarState: trainingCalendarState,
        cyclingVO2Max: cyclingVO2Max,
        sourceStates: sourceStates,
        freshness: freshness,
        notes: notes
    )
}

func healthMeasurement(
    type: DiscreteMeasurementType,
    sampleId: String,
    startAt: String,
    sourceName: String = "Synthetic Scale",
    value: Double,
    derived: Bool = false,
    pairedWeightSampleId: String? = nil,
    vo2MaxMethod: String? = nil,
    workoutSampleId: String? = nil
) -> DiscreteMeasurementRecord {
    let context = MeasurementContext(
        vo2MaxMethod: vo2MaxMethod,
        derived: derived,
        pairedWeightSampleId: pairedWeightSampleId,
        derivedFromWeightSampleId: pairedWeightSampleId,
        workoutSampleId: workoutSampleId
    )
    return DiscreteMeasurementRecord(
        recordType: type,
        sampleId: sampleId,
        startAt: startAt,
        endAt: startAt,
        sourceName: sourceName,
        sourceBundle: "com.synthetic.scale",
        fatPercentagePoints: type == .bodyFatPercentage ? value : nil,
        leanMassKg: type == .leanBodyMassKg ? value : nil,
        vo2MaxMlKgMin: type == .vo2Max ? value : nil,
        heartRateRecoveryBpm: type == .heartRateRecoveryOneMinute ? value : nil,
        context: context,
        computedAt: startAt
    )
}

func healthWorkout(
    sampleId: String,
    type: WorkoutActivityType,
    startAt: String,
    durationSeconds: Double
) -> ImportedWorkoutRecord {
    let start = healthInstant(startAt)
    return ImportedWorkoutRecord(
        sampleId: sampleId,
        activityType: type,
        startAt: startAt,
        endAt: HealthHistoryDates.instantString(from: start.addingTimeInterval(durationSeconds)),
        durationSeconds: durationSeconds,
        distanceMeters: nil,
        environment: .outdoor,
        sourceBundle: "com.apple.health",
        sourceName: "Apple Watch",
        externalId: nil,
        canonicalMatch: nil,
        reducerVersion: "health-history-v1",
        computedAt: startAt
    )
}

func healthOvernight(
    wakeDate: String,
    respiratory: Double? = 14.5,
    wristCelsius: Double? = 35.8,
    sourceName: String = "Synthetic Watch",
    deviceRevision: String = "watch-synthetic-1"
) -> OvernightVitalsRecord {
    OvernightVitalsRecord(
        wakeDate: wakeDate,
        reportingTimeZone: healthNewYork.identifier,
        sleepStartAt: nil,
        sleepEndAt: nil,
        respiratoryRateMedianBreathsPerMin: respiratory,
        respiratoryRateSampleCount: respiratory == nil ? nil : 20,
        wristTemperatureCelsius: wristCelsius,
        sourceName: sourceName,
        sourceBundle: "com.synthetic.watch",
        wristTemperatureDeviceRevision: deviceRevision,
        reducerVersion: "health-history-v1",
        computedAt: "\(wakeDate)T12:00:00.000Z"
    )
}
