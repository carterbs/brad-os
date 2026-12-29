import Foundation
import Testing
@testable import BradOSCore

private let newYork = TimeZone(identifier: "America/New_York")!

private func instant(_ value: String) -> Date {
    guard let date = HealthHistoryDates.parseInstant(value) else {
        fatalError("Invalid test instant \(value)")
    }
    return date
}

@Suite("HealthHistoryReducers")
struct HealthHistoryReducersTests {

    // MARK: - Movement & DST

    @Test("cross-midnight walking duration is split once across both days")
    func crossMidnightWalkingDuration() {
        let workout = MovementWorkoutInput(
            start: instant("2026-03-08T04:30:00.000Z"),
            end: instant("2026-03-08T05:30:00.000Z"),
            activeDurationSeconds: 3600
        )
        let allocation = HealthHistoryMovementReducer.walkingMinutesByDay(
            workout: workout,
            timeZone: newYork
        )
        #expect(abs((allocation["2026-03-07"] ?? 0) - 30) < 0.001)
        #expect(abs((allocation["2026-03-08"] ?? 0) - 30) < 0.001)
        #expect(abs(allocation.values.reduce(0, +) - 60) < 0.001)
    }

    @Test("DST spring-forward uses 23-hour local day arithmetic")
    func dstSpringForwardDayArithmetic() {
        // 2026-03-08 00:00 EST -> 2026-03-09 01:00 EDT is 24 wall hours
        // spanning a 23-hour local day and one hour of the next day.
        let workout = MovementWorkoutInput(
            start: instant("2026-03-08T05:00:00.000Z"),
            end: instant("2026-03-09T05:00:00.000Z"),
            activeDurationSeconds: 24 * 3600
        )
        let allocation = HealthHistoryMovementReducer.walkingMinutesByDay(
            workout: workout,
            timeZone: newYork
        )
        #expect(abs((allocation["2026-03-08"] ?? 0) - 23 * 60) < 0.01)
        #expect(abs((allocation["2026-03-09"] ?? 0) - 60) < 0.001)
    }

    @Test("pause intervals remove time and reported active duration scales the rest")
    func pauseAllocation() {
        let workout = MovementWorkoutInput(
            start: instant("2026-03-08T14:00:00.000Z"),
            end: instant("2026-03-08T15:00:00.000Z"),
            activeDurationSeconds: 1800,
            pausedIntervals: [
                MovementInterval(
                    start: instant("2026-03-08T14:15:00.000Z"),
                    end: instant("2026-03-08T14:30:00.000Z")
                )
            ]
        )
        let allocation = HealthHistoryMovementReducer.walkingMinutesByDay(
            workout: workout,
            timeZone: newYork
        )
        #expect(abs((allocation["2026-03-08"] ?? 0) - 30) < 0.001)
    }

    @Test("multiple cross-midnight workouts accumulate without double counting")
    func multipleWorkoutsAccumulate() {
        let first = MovementWorkoutInput(
            start: instant("2026-03-08T04:30:00.000Z"),
            end: instant("2026-03-08T05:30:00.000Z"),
            activeDurationSeconds: 3600
        )
        let second = MovementWorkoutInput(
            start: instant("2026-03-08T04:45:00.000Z"),
            end: instant("2026-03-08T05:15:00.000Z"),
            activeDurationSeconds: 1800
        )
        let totals = HealthHistoryMovementReducer.dailyWalkingMinutes(
            workouts: [first, second],
            timeZone: newYork
        )
        #expect(abs((totals["2026-03-07"] ?? 0) - 45) < 0.001)
        #expect(abs((totals["2026-03-08"] ?? 0) - 45) < 0.001)
        let records = HealthHistoryMovementReducer.buildRecords(
            days: [
                MovementDayInput(
                    date: "2026-03-08",
                    mergedSteps: 8123,
                    walkingMinutes: totals["2026-03-08"],
                    coverage: .full
                )
            ],
            timeZone: newYork,
            computedAt: instant("2026-03-09T04:00:00.000Z")
        )
        #expect(records.count == 1)
        #expect(records[0].steps == 8123)
        #expect(records[0].reportingTimeZone == "America/New_York")
    }

    // MARK: - Body composition

    @Test("body fat paired with weight derives lean mass and marks it derived")
    func derivedLeanMass() {
        let weightDate = instant("2026-03-08T12:00:00.000Z")
        let result = HealthHistoryBodyCompositionReducer.reduce(
            weights: [
                WeightSampleInput(
                    sampleId: "weight-1",
                    date: weightDate,
                    weightKg: 80,
                    sourceName: "Smart Scale"
                )
            ],
            bodyFat: [
                BodyFatSampleInput(
                    sampleId: "fat-1",
                    date: weightDate.addingTimeInterval(30),
                    fatPercentagePoints: 20,
                    sourceName: "Smart Scale"
                )
            ],
            leanMass: [],
            computedAt: instant("2026-03-09T00:00:00.000Z")
        )
        #expect(result.bodyFatRecords.count == 1)
        #expect(result.leanMassRecords.count == 1)
        let derived = result.leanMassRecords[0]
        #expect(derived.context?.derived == true)
        #expect(derived.context?.pairedWeightSampleId == "weight-1")
        #expect(abs((derived.leanMassKg ?? 0) - 64) < 0.001)
        #expect(UUID(uuidString: derived.sampleId) != nil)
    }

    @Test("direct lean mass is preferred over a derived reading for the weigh-in")
    func directLeanMassPreferred() {
        let date = instant("2026-03-08T12:00:00.000Z")
        let result = HealthHistoryBodyCompositionReducer.reduce(
            weights: [
                WeightSampleInput(
                    sampleId: "weight-1",
                    date: date,
                    weightKg: 80,
                    sourceName: "Smart Scale"
                )
            ],
            bodyFat: [
                BodyFatSampleInput(
                    sampleId: "fat-1",
                    date: date,
                    fatPercentagePoints: 20,
                    sourceName: "Smart Scale"
                )
            ],
            leanMass: [
                LeanMassSampleInput(
                    sampleId: "lean-direct",
                    date: date.addingTimeInterval(5),
                    leanMassKg: 63.4,
                    sourceName: "Smart Scale"
                )
            ],
            computedAt: date
        )
        #expect(result.leanMassRecords.count == 1)
        #expect(result.leanMassRecords[0].sampleId == "lean-direct")
        #expect(result.leanMassRecords[0].context?.derived == false)
        #expect(abs((result.leanMassRecords[0].leanMassKg ?? 0) - 63.4) < 0.001)
    }

    @Test("unmatched, mismatched source, or ambiguous readings remain unpaired")
    func unmatchedBodyComposition() {
        let date = instant("2026-03-08T12:00:00.000Z")
        let unpairable = HealthHistoryBodyCompositionReducer.reduce(
            weights: [
                WeightSampleInput(
                    sampleId: "weight-1",
                    date: date,
                    weightKg: 80,
                    sourceName: "Smart Scale"
                )
            ],
            bodyFat: [
                BodyFatSampleInput(
                    sampleId: "fat-1",
                    date: date.addingTimeInterval(600),
                    fatPercentagePoints: 20,
                    sourceName: "Smart Scale"
                ),
                BodyFatSampleInput(
                    sampleId: "fat-other-source",
                    date: date,
                    fatPercentagePoints: 22,
                    sourceName: "Different Scale"
                )
            ],
            leanMass: [],
            computedAt: date
        )
        #expect(unpairable.bodyFatRecords.count == 2)
        #expect(unpairable.leanMassRecords.isEmpty)

        let ambiguous = HealthHistoryBodyCompositionReducer.reduce(
            weights: [
                WeightSampleInput(sampleId: "w1", date: date, weightKg: 80, sourceName: "Scale"),
                WeightSampleInput(sampleId: "w2", date: date, weightKg: 82, sourceName: "Scale"),
            ],
            bodyFat: [
                BodyFatSampleInput(
                    sampleId: "fat-1",
                    date: date,
                    fatPercentagePoints: 20,
                    sourceName: "Scale"
                )
            ],
            leanMass: [],
            computedAt: date
        )
        #expect(ambiguous.leanMassRecords.isEmpty)
    }

    // MARK: - Cardio

    @Test("cardio readings preserve method and link unique HR recovery workouts")
    func cardioAssociations() {
        let base = instant("2026-03-08T12:00:00.000Z")
        let workouts = [
            WorkoutAssociationInput(
                sampleId: "workout-a",
                start: base,
                end: base.addingTimeInterval(1800)
            ),
            WorkoutAssociationInput(
                sampleId: "workout-b",
                start: base.addingTimeInterval(3600),
                end: base.addingTimeInterval(5400)
            ),
        ]
        let records = HealthHistoryCardioReducer.reduce(
            samples: [
                CardioSampleInput(
                    sampleId: "vo2-1",
                    recordType: .vo2Max,
                    date: base,
                    value: 42.5,
                    sourceName: "Apple Watch",
                    vo2MaxMethod: "Watch Exercise"
                ),
                CardioSampleInput(
                    sampleId: "hrr-1",
                    recordType: .heartRateRecoveryOneMinute,
                    date: base.addingTimeInterval(1800 + 120),
                    value: 24,
                    sourceName: "Apple Watch"
                ),
                CardioSampleInput(
                    sampleId: "hrr-unmatched",
                    recordType: .heartRateRecoveryOneMinute,
                    date: base.addingTimeInterval(10_000),
                    value: 18,
                    sourceName: "Apple Watch"
                ),
                CardioSampleInput(
                    sampleId: "hrr-ambiguous",
                    recordType: .heartRateRecoveryOneMinute,
                    date: base.addingTimeInterval(2520),
                    value: 19,
                    sourceName: "Apple Watch"
                ),
            ],
            workouts: workouts + [
                WorkoutAssociationInput(
                    sampleId: "workout-c",
                    start: base.addingTimeInterval(2400),
                    end: base.addingTimeInterval(2500)
                )
            ],
            computedAt: base
        )
        let vo2 = records.first { $0.sampleId == "vo2-1" }
        #expect(vo2?.context?.vo2MaxMethod == "Watch Exercise")
        #expect(vo2?.vo2MaxMlKgMin == 42.5)
        let linked = records.first { $0.sampleId == "hrr-1" }
        #expect(linked?.context?.workoutSampleId == "workout-a")
        let unmatched = records.first { $0.sampleId == "hrr-unmatched" }
        #expect(unmatched?.context?.workoutSampleId == nil)
        #expect(unmatched?.heartRateRecoveryBpm == 18)
        let ambiguous = records.first { $0.sampleId == "hrr-ambiguous" }
        #expect(ambiguous?.context?.workoutSampleId == nil)
        #expect(ambiguous?.heartRateRecoveryBpm == 19)
    }

    // MARK: - Overnight vitals

    @Test("overlapping sleep stages do not duplicate respiratory observations")
    func overlappingSleepStages() {
        let wake = instant("2026-03-08T05:00:00.000Z")
        let result = HealthHistoryOvernightReducer.reduce(
            wakeDate: wake,
            timeZone: newYork,
            sleepSegments: [
                SleepSegmentInput(
                    start: instant("2026-03-08T03:00:00.000Z"),
                    end: instant("2026-03-08T07:00:00.000Z"),
                    kind: .asleep,
                    sourceName: "Apple Watch"
                ),
                SleepSegmentInput(
                    start: instant("2026-03-08T04:00:00.000Z"),
                    end: instant("2026-03-08T06:00:00.000Z"),
                    kind: .asleep,
                    sourceName: "Apple Watch"
                ),
            ],
            respiratorySamples: [
                RespiratorySampleInput(
                    date: instant("2026-03-08T04:30:00.000Z"),
                    breathsPerMinute: 14,
                    sourceName: "Apple Watch"
                ),
                RespiratorySampleInput(
                    date: instant("2026-03-08T05:00:00.000Z"),
                    breathsPerMinute: 16,
                    sourceName: "Apple Watch"
                ),
                RespiratorySampleInput(
                    date: instant("2026-03-08T05:30:00.000Z"),
                    breathsPerMinute: 15,
                    sourceName: "Apple Watch"
                ),
                RespiratorySampleInput(
                    date: instant("2026-03-08T05:30:00.000Z"),
                    breathsPerMinute: 99,
                    sourceName: "Other Device"
                ),
            ],
            wristTemperatures: [
                WristTemperatureSampleInput(
                    date: instant("2026-03-08T05:00:00.000Z"),
                    celsius: 35.7,
                    sourceName: "Apple Watch",
                    sourceBundle: "com.apple.health",
                    deviceRevision: "watch-rev-a"
                )
            ],
            computedAt: instant("2026-03-08T12:00:00.000Z")
        )
        #expect(result.sleepIntervals.count == 1)
        #expect(result.record.respiratoryRateSampleCount == 3)
        #expect(abs((result.record.respiratoryRateMedianBreathsPerMin ?? 0) - 15) < 0.001)
        #expect(result.record.wristTemperatureCelsius == 35.7)
        #expect(result.record.wakeDate == "2026-03-08")
        #expect(result.baselineSourceKey == "Apple Watch|com.apple.health|watch-rev-a")
    }

    @Test("whole-night wrist temperature uses its wake day even outside the main sleep stage")
    func wristTemperatureUsesWakeDay() {
        let result = HealthHistoryOvernightReducer.reduce(
            wakeDate: instant("2026-03-09T12:00:00.000Z"),
            timeZone: newYork,
            sleepSegments: [
                SleepSegmentInput(
                    start: instant("2026-03-09T02:30:00.000Z"),
                    end: instant("2026-03-09T04:30:00.000Z"),
                    kind: .asleep,
                    sourceName: "Apple Watch"
                )
            ],
            respiratorySamples: [],
            wristTemperatures: [
                .init(date: instant("2026-03-08T13:00:00.000Z"), celsius: 34.9, sourceName: "Apple Watch"),
                .init(
                    date: instant("2026-03-09T11:00:00.000Z"),
                    celsius: 35.5,
                    sourceName: "My device",
                    deviceRevision: "watch9,1"
                ),
                .init(date: instant("2026-03-10T08:00:00.000Z"), celsius: 36.1, sourceName: "Apple Watch")
            ],
            computedAt: instant("2026-03-10T12:00:00.000Z")
        )
        #expect(result.record.wristTemperatureCelsius == 35.5)
        #expect(result.record.wristTemperatureDeviceRevision == "watch9,1")
        #expect(result.record.wakeDate == "2026-03-09")
    }

    @Test("missing overnight observations keep explicit gaps")
    func missingOvernightObservations() {
        let wake = instant("2026-03-08T05:00:00.000Z")
        let result = HealthHistoryOvernightReducer.reduce(
            wakeDate: wake,
            timeZone: newYork,
            sleepSegments: [],
            respiratorySamples: [],
            wristTemperatures: [],
            computedAt: wake
        )
        #expect(result.record.respiratoryRateMedianBreathsPerMin == nil)
        #expect(result.record.respiratoryRateSampleCount == nil)
        #expect(result.record.wristTemperatureCelsius == nil)
        #expect(result.record.sleepStartAt == nil)
    }

    @Test("temperature deviation requires seven prior compatible nights and resets for a new watch revision")
    func temperatureBaseline() {
        let keyA = "Apple Watch|com.apple.health|rev-a"
        let keyB = "Apple Watch|com.apple.health|rev-b"
        func nights(count: Int, key: String, offset: Int, startDay: Int) -> [NightlyTemperatureObservation] {
            (0..<count).map { index in
                NightlyTemperatureObservation(
                    wakeDate: String(format: "2026-01-%02d", startDay + index),
                    sourceKey: key,
                    celsius: 35.5 + Double(offset)
                )
            }
        }
        #expect(
            HealthHistoryOvernightReducer.bradOSDeviation(
                currentCelsius: 36.0,
                currentSourceKey: keyA,
                priorNights: nights(count: 6, key: keyA, offset: 0, startDay: 1)
            ) == nil
        )
        let deviation = HealthHistoryOvernightReducer.bradOSDeviation(
            currentCelsius: 36.0,
            currentSourceKey: keyA,
            priorNights: nights(count: 7, key: keyA, offset: 0, startDay: 1)
        )
        #expect(deviation != nil)
        #expect(abs((deviation ?? 0) - 0.5) < 0.001)

        let reset = HealthHistoryOvernightReducer.bradOSDeviation(
            currentCelsius: 36.0,
            currentSourceKey: keyB,
            priorNights: nights(count: 20, key: keyA, offset: 0, startDay: 1)
        )
        #expect(reset == nil)
    }

    // MARK: - Activity reconciliation

    @Test("exact canonical identity contributes once and favors Strava for rides")
    func exactCanonicalMatch() {
        let ride = LegacyActivityProjection(
            id: "cycling-1",
            kind: "ride",
            provider: "strava",
            name: "Cycling (Threshold)",
            startAt: "2026-03-08T12:00:00.000Z",
            endAt: "2026-03-08T13:00:00.000Z",
            durationMinutes: 60,
            distanceMeters: 30_000,
            stravaId: 123,
            sourceIdentities: ["strava": "123"]
        )
        let workout = ImportedWorkoutRecord(
            sampleId: "health-1",
            activityType: .cycling,
            startAt: "2026-03-08T12:00:00.000Z",
            endAt: "2026-03-08T13:00:00.000Z",
            durationSeconds: 3600,
            distanceMeters: 30_000,
            environment: .outdoor,
            sourceBundle: nil,
            sourceName: "Apple Watch",
            externalId: nil,
            canonicalMatch: CanonicalMatch(
                provider: "strava",
                canonicalId: "cycling-1",
                canonicalType: "ride",
                confidence: "high"
            ),
            reducerVersion: "v1",
            computedAt: "2026-03-08T14:00:00.000Z"
        )
        let reconciled = HealthHistoryReconciliation.reconcile(
            legacy: [ride],
            imported: [workout],
            timeZone: newYork
        )
        #expect(reconciled.count == 1)
        #expect(reconciled[0].sourceLabel == "Strava")
        #expect(reconciled[0].isMatched)
        #expect(reconciled[0].healthSampleId == "health-1")
    }

    @Test("fallback ride matching keeps a separate Watch-only same-day ride visible")
    func separateSameDayRideSurvives() {
        let legacyRide = LegacyActivityProjection(
            id: "cycling-strava",
            kind: "ride",
            provider: "strava",
            name: "Cycling (Threshold)",
            startAt: "2026-03-08T12:00:00.000Z",
            endAt: "2026-03-08T13:00:00.000Z",
            durationMinutes: 60,
            distanceMeters: 30_000,
            stravaId: 123,
            sourceIdentities: ["strava": "123"]
        )
        let matchingWatchRide = ImportedWorkoutRecord(
            sampleId: "health-match",
            activityType: .cycling,
            startAt: "2026-03-08T12:02:00.000Z",
            endAt: "2026-03-08T13:01:00.000Z",
            durationSeconds: 3540,
            distanceMeters: 29_500,
            environment: .outdoor,
            sourceBundle: nil,
            sourceName: "Apple Watch",
            externalId: nil,
            canonicalMatch: nil,
            reducerVersion: "v1",
            computedAt: "2026-03-08T14:00:00.000Z"
        )
        let separateWatchRide = ImportedWorkoutRecord(
            sampleId: "health-watch-only",
            activityType: .cycling,
            startAt: "2026-03-08T18:00:00.000Z",
            endAt: "2026-03-08T18:45:00.000Z",
            durationSeconds: 2700,
            distanceMeters: 20_000,
            environment: .outdoor,
            sourceBundle: nil,
            sourceName: "Apple Watch",
            externalId: nil,
            canonicalMatch: nil,
            reducerVersion: "v1",
            computedAt: "2026-03-08T19:00:00.000Z"
        )
        let reconciled = HealthHistoryReconciliation.reconcile(
            legacy: [legacyRide],
            imported: [matchingWatchRide, separateWatchRide],
            timeZone: newYork
        )
        #expect(reconciled.count == 2)
        #expect(reconciled.contains { $0.isMatched && $0.healthSampleId == "health-match" })
        #expect(reconciled.contains { $0.healthSampleId == "health-watch-only" && !$0.isMatched })
    }

    @Test("ambiguous candidates remain visible instead of merging")
    func ambiguousMatchesRemainVisible() {
        let legacyRide = LegacyActivityProjection(
            id: "cycling-strava",
            kind: "ride",
            provider: "strava",
            name: "Cycling (Fun)",
            startAt: "2026-03-08T12:00:00.000Z",
            endAt: "2026-03-08T13:00:00.000Z",
            durationMinutes: 60,
            distanceMeters: 30_000,
            stravaId: 123,
            sourceIdentities: nil
        )
        func ride(_ id: String, offset: TimeInterval) -> ImportedWorkoutRecord {
            ImportedWorkoutRecord(
                sampleId: id,
                activityType: .cycling,
                startAt: HealthHistoryDates.instantString(
                    from: instant("2026-03-08T12:00:00.000Z").addingTimeInterval(offset)
                ),
                endAt: HealthHistoryDates.instantString(
                    from: instant("2026-03-08T13:00:00.000Z").addingTimeInterval(offset)
                ),
                durationSeconds: 3600,
                distanceMeters: 30_000,
                environment: .outdoor,
                sourceBundle: nil,
                sourceName: "Apple Watch",
                externalId: nil,
                canonicalMatch: nil,
                reducerVersion: "v1",
                computedAt: "2026-03-08T14:00:00.000Z"
            )
        }
        let reconciled = HealthHistoryReconciliation.reconcile(
            legacy: [legacyRide],
            imported: [ride("health-a", offset: 0), ride("health-b", offset: 60)],
            timeZone: newYork
        )
        #expect(reconciled.count == 3)
        #expect(reconciled.allSatisfy { !$0.isMatched })
        #expect(reconciled.filter(\.isAmbiguous).count == 3)
    }

    @Test("lifts match uniquely using same-day and close completion signals, favoring BradOS")
    func liftReconciliation() {
        let lift = LegacyActivityProjection(
            id: "workout-1",
            kind: "lift",
            provider: "brados",
            name: "Push Day",
            startAt: "2026-03-08T18:00:00.000Z",
            endAt: nil,
            durationMinutes: nil,
            distanceMeters: nil,
            stravaId: nil,
            sourceIdentities: nil
        )
        let strength = ImportedWorkoutRecord(
            sampleId: "health-strength",
            activityType: .strength,
            startAt: "2026-03-08T17:20:00.000Z",
            endAt: "2026-03-08T18:05:00.000Z",
            durationSeconds: 2700,
            distanceMeters: nil,
            environment: .indoor,
            sourceBundle: nil,
            sourceName: "Apple Watch",
            externalId: nil,
            canonicalMatch: nil,
            reducerVersion: "v1",
            computedAt: "2026-03-08T18:10:00.000Z"
        )
        let walk = ImportedWorkoutRecord(
            sampleId: "health-walk",
            activityType: .walking,
            startAt: "2026-03-08T19:00:00.000Z",
            endAt: "2026-03-08T19:30:00.000Z",
            durationSeconds: 1800,
            distanceMeters: 2500,
            environment: .outdoor,
            sourceBundle: nil,
            sourceName: "Apple Watch",
            externalId: nil,
            canonicalMatch: nil,
            reducerVersion: "v1",
            computedAt: "2026-03-08T19:40:00.000Z"
        )
        let reconciled = HealthHistoryReconciliation.reconcile(
            legacy: [lift],
            imported: [strength, walk],
            timeZone: newYork
        )
        #expect(reconciled.count == 2)
        let matched = reconciled.first { $0.healthSampleId == "health-strength" }
        #expect(matched?.isMatched == true)
        #expect(matched?.title == "Push Day")
        #expect(matched?.sourceLabel == "BradOS")
        #expect(reconciled.contains { $0.healthSampleId == "health-walk" && !$0.isMatched })
    }
    @Test("exact allowlisted external provider ID matches a Strava ride once")
    func exactExternalIdMatch() {
        let legacyRide = LegacyActivityProjection(
            id: "cycling-strava",
            kind: "ride",
            provider: "strava",
            name: "Cycling (Fun)",
            startAt: "2026-03-08T12:00:00.000Z",
            endAt: "2026-03-08T13:00:00.000Z",
            durationMinutes: 60,
            distanceMeters: 30_000,
            stravaId: 9876,
            sourceIdentities: ["strava": "9876"]
        )
        let importedRide = ImportedWorkoutRecord(
            sampleId: "health-external",
            activityType: .cycling,
            startAt: "2026-03-08T12:30:00.000Z",
            endAt: "2026-03-08T13:30:00.000Z",
            durationSeconds: 3600,
            distanceMeters: 31_000,
            environment: .outdoor,
            sourceBundle: nil,
            sourceName: "Garmin",
            externalId: "9876",
            canonicalMatch: nil,
            reducerVersion: "v1",
            computedAt: "2026-03-08T14:00:00.000Z"
        )
        let reconciled = HealthHistoryReconciliation.reconcile(
            legacy: [legacyRide],
            imported: [importedRide],
            timeZone: newYork
        )
        #expect(reconciled.count == 1)
        #expect(reconciled[0].sourceLabel == "Strava")
        #expect(reconciled[0].healthSampleId == "health-external")
        #expect(reconciled[0].matchConfidence == "high")
    }
    @Test("DST fall-back 25-hour day and pause crossing midnight allocate once")
    func dstFallBackAndPauseAcrossMidnight() {
        // 2026-11-01 00:00 EDT through 2026-11-02 00:00 EST is 25 wall hours.
        let fallBack = MovementWorkoutInput(
            start: instant("2026-11-01T04:00:00.000Z"),
            end: instant("2026-11-02T05:00:00.000Z"),
            activeDurationSeconds: 25 * 3600
        )
        let fallBackAllocation = HealthHistoryMovementReducer.walkingMinutesByDay(
            workout: fallBack,
            timeZone: newYork
        )
        #expect(abs((fallBackAllocation["2026-11-01"] ?? 0) - 25 * 60) < 0.01)
        #expect(fallBackAllocation["2026-11-02"] == nil)

        // Pause spans midnight: 30 min before midnight, 30 min after, paused 00:00-00:15.
        let paused = MovementWorkoutInput(
            start: instant("2026-03-08T04:30:00.000Z"),
            end: instant("2026-03-08T05:30:00.000Z"),
            activeDurationSeconds: 2700,
            pausedIntervals: [
                MovementInterval(
                    start: instant("2026-03-08T05:00:00.000Z"),
                    end: instant("2026-03-08T05:15:00.000Z")
                )
            ]
        )
        let pauseAllocation = HealthHistoryMovementReducer.walkingMinutesByDay(
            workout: paused,
            timeZone: newYork
        )
        #expect(abs((pauseAllocation["2026-03-07"] ?? 0) - 30) < 0.001)
        #expect(abs((pauseAllocation["2026-03-08"] ?? 0) - 15) < 0.001)

        // Reported active duration is capped to active wall time.
        let capped = MovementWorkoutInput(
            start: instant("2026-03-08T04:30:00.000Z"),
            end: instant("2026-03-08T05:30:00.000Z"),
            activeDurationSeconds: 7200
        )
        let cappedTotal = HealthHistoryMovementReducer.walkingMinutesByDay(
            workout: capped,
            timeZone: newYork
        ).values.reduce(0, +)
        #expect(abs(cappedTotal - 60) < 0.001)
    }

    @Test("HR recovery matching rejects far or reversed-invalid intervals and keeps unmatched observations")
    func cardioWorkoutMatchingValidity() {
        let base = instant("2026-03-08T12:00:00.000Z")
        let records = HealthHistoryCardioReducer.reduce(
            samples: [
                CardioSampleInput(
                    sampleId: "hrr-nearest",
                    recordType: .heartRateRecoveryOneMinute,
                    date: base.addingTimeInterval(1810),
                    value: 22,
                    sourceName: "Apple Watch"
                ),
                CardioSampleInput(
                    sampleId: "hrr-far",
                    recordType: .heartRateRecoveryOneMinute,
                    date: base.addingTimeInterval(6000),
                    value: 16,
                    sourceName: "Apple Watch"
                ),
            ],
            workouts: [
                // Reversed timestamps are normalized to a valid interval.
                WorkoutAssociationInput(
                    sampleId: "workout-reversed",
                    start: base.addingTimeInterval(1800),
                    end: base
                )
            ],
            computedAt: base
        )
        #expect(records.first { $0.sampleId == "hrr-nearest" }?.context?.workoutSampleId
            == "workout-reversed")
        #expect(records.first { $0.sampleId == "hrr-far" }?.context?.workoutSampleId == nil)
        #expect(records.first { $0.sampleId == "hrr-far" }?.heartRateRecoveryBpm == 16)
    }
}
