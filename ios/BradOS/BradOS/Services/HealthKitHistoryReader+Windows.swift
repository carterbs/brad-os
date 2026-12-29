import Foundation
import HealthKit
import BradOSCore

extension HealthKitHistoryReader {

    // MARK: Daily movement

    func fetchDailyMovement(_ query: WindowQuery) async throws -> HealthHistoryGroupData {
        guard supports(.stepCount) || engine.authorizationReadTypes().contains(.workoutType()) else {
            return HealthHistoryGroupData(availability: .unsupported)
        }
        let steps = try await fetchSteps(
            start: query.start,
            endExclusive: query.endExclusive,
            timeZone: query.timeZone
        )
        let workouts = await fetchOverlappingWorkouts(
            start: query.start,
            endExclusive: query.endExclusive
        )
        let walking = workouts.filter { $0.activityType == .walking }
        let stepsByDay = mergedStepsByDay(steps, timeZone: query.timeZone)
        let allocations = walkingAllocations(
            walking,
            startDay: query.startDay,
            endDay: query.endDay,
            timeZone: query.timeZone
        )
        let parts = DailyMovementParts(
            stepsByDay: stepsByDay,
            walkingByDay: allocations.minutes,
            associations: allocations.associations
        )
        return buildDailyMovementData(parts, query: query)
    }

    private func fetchSteps(
        start: Date,
        endExclusive: Date,
        timeZone: TimeZone
    ) async throws -> [HealthStepDayValue] {
        guard supports(.stepCount) else { return [] }
        return try await engine.fetchStepStatistics(
            start: start,
            end: endExclusive,
            timeZone: timeZone
        )
    }

    private func fetchOverlappingWorkouts(
        start: Date,
        endExclusive: Date
    ) async -> [HealthWorkoutValue] {
        guard engine.authorizationReadTypes().contains(.workoutType()) else { return [] }
        return (try? await engine.fetchWorkouts(
            start: start.addingTimeInterval(-86_400),
            end: endExclusive.addingTimeInterval(86_400)
        )) ?? []
    }

    private func mergedStepsByDay(
        _ steps: [HealthStepDayValue],
        timeZone: TimeZone
    ) -> [String: Double] {
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        return Dictionary(grouping: steps) { step in
            HealthHistoryDates.dayString(
                from: calendar.startOfDay(for: step.dayStart),
                timeZone: timeZone
            )
        }.mapValues { $0.reduce(0) { $0 + $1.steps } }
    }

    struct WalkingAllocations {
        var minutes: [String: Double]
        var associations: [String: [HealthHistoryBucketRef]]
    }

    private func walkingAllocations(
        _ workouts: [HealthWorkoutValue],
        startDay: String,
        endDay: String,
        timeZone: TimeZone
    ) -> WalkingAllocations {
        var minutesByDay: [String: Double] = [:]
        var associations: [String: [HealthHistoryBucketRef]] = [:]
        for workout in workouts {
            let allocation = HealthHistoryMovementReducer.walkingMinutesByDay(
                workout: MovementWorkoutInput(
                    start: workout.start,
                    end: workout.end,
                    activeDurationSeconds: workout.duration,
                    pausedIntervals: workout.pauses
                ),
                timeZone: timeZone
            )
            var refs: [HealthHistoryBucketRef] = []
            for (day, minutes) in allocation {
                minutesByDay[day, default: 0] += minutes
                if day >= startDay && day <= endDay {
                    refs.append(HealthHistoryBucketRef(group: .dailyMovement, key: day))
                }
            }
            if !refs.isEmpty {
                associations[workout.uuid] = refs
            }
        }
        return WalkingAllocations(minutes: minutesByDay, associations: associations)
    }

    struct DailyMovementParts {
        let stepsByDay: [String: Double]
        let walkingByDay: [String: Double]
        let associations: [String: [HealthHistoryBucketRef]]
    }

    private func buildDailyMovementData(
        _ parts: DailyMovementParts,
        query: WindowQuery
    ) -> HealthHistoryGroupData {
        let dayKeys = Set(parts.stepsByDay.keys).union(parts.walkingByDay.keys)
            .filter { $0 >= query.startDay && $0 <= query.endDay }
        let dayInputs = dayKeys.sorted().map { day -> MovementDayInput in
            let hasSteps = parts.stepsByDay[day] != nil
            let walking = parts.walkingByDay[day]
            let stepsValue = parts.stepsByDay[day].map { Int($0.rounded()) }
            let coverage: HealthCoverageState
            if hasSteps && walking != nil {
                coverage = .full
            } else if hasSteps || walking != nil {
                coverage = .partial
            } else {
                coverage = .none
            }
            return MovementDayInput(
                date: day,
                mergedSteps: stepsValue,
                walkingMinutes: walking,
                coverage: coverage,
                hasStepSamples: hasSteps || walking != nil
            )
        }
        let records = HealthHistoryMovementReducer.buildRecords(
            days: dayInputs,
            timeZone: query.timeZone,
            computedAt: query.now
        )
        let dates = dayKeys.sorted()
        return HealthHistoryGroupData(
            dailyMovement: records,
            sampleBuckets: parts.associations,
            availability: records.isEmpty ? .none : .full,
            coverageStart: dates.first,
            coverageEnd: dates.last,
            earliestReadableDay: dates.first
        )
    }

    // MARK: Workouts

    func fetchWorkoutsWindow(
        start: Date,
        endExclusive: Date,
        timeZone: TimeZone,
        now: Date
    ) async throws -> HealthHistoryGroupData {
        guard engine.authorizationReadTypes().contains(.workoutType()) else {
            return HealthHistoryGroupData(availability: .unsupported)
        }
        let values = try await engine.fetchWorkouts(start: start, end: endExclusive)
        let records = values.map { makeWorkoutRecord($0, now: now) }
        let associations = workoutAssociations(values, timeZone: timeZone)
        let days = records.map { record -> String in
            let date = HealthHistoryDates.parseInstant(record.startAt) ?? start
            return HealthHistoryDates.dayString(from: date, timeZone: timeZone)
        }.sorted()
        return HealthHistoryGroupData(
            workouts: records,
            sampleBuckets: associations,
            availability: records.isEmpty ? .none : .full,
            coverageStart: days.first,
            coverageEnd: days.last,
            earliestReadableDay: days.first
        )
    }

    private func workoutAssociations(
        _ workouts: [HealthWorkoutValue],
        timeZone: TimeZone
    ) -> [String: [HealthHistoryBucketRef]] {
        var associations: [String: [HealthHistoryBucketRef]] = [:]
        for workout in workouts where workout.activityType == .walking {
            let allocation = HealthHistoryMovementReducer.walkingMinutesByDay(
                workout: MovementWorkoutInput(
                    start: workout.start,
                    end: workout.end,
                    activeDurationSeconds: workout.duration,
                    pausedIntervals: workout.pauses
                ),
                timeZone: timeZone
            )
            associations[workout.uuid] = allocation.keys.sorted().map {
                HealthHistoryBucketRef(group: .dailyMovement, key: $0)
            }
        }
        return associations
    }

    func makeWorkoutRecord(
        _ workout: HealthWorkoutValue,
        now: Date
    ) -> ImportedWorkoutRecord {
        ImportedWorkoutRecord(
            sampleId: workout.uuid,
            activityType: workout.activityType,
            startAt: HealthHistoryDates.instantString(from: workout.start),
            endAt: HealthHistoryDates.instantString(from: workout.end),
            durationSeconds: max(0, workout.duration),
            distanceMeters: workout.distanceMeters,
            environment: workout.environment,
            sourceBundle: workout.sourceBundle,
            sourceName: workout.sourceName,
            externalId: workout.externalId,
            canonicalMatch: nil,
            reducerVersion: HealthHistoryReducerVersion.current,
            computedAt: HealthHistoryDates.instantString(from: now)
        )
    }

    // MARK: Measurements

    struct MeasurementInputs {
        var weights: [WeightSampleInput] = []
        var bodyFat: [BodyFatSampleInput] = []
        var leanMass: [LeanMassSampleInput] = []
        var vo2: [HealthQuantitySampleValue] = []
        var recovery: [HealthQuantitySampleValue] = []
        var workouts: [HealthWorkoutValue] = []
        var partial = false
    }

    func fetchMeasurementsWindow(_ query: WindowQuery) async throws -> HealthHistoryGroupData {
        let identifiers: [HKQuantityTypeIdentifier] = [
            .bodyFatPercentage, .leanBodyMass, .vo2Max, .heartRateRecoveryOneMinute,
        ]
        guard identifiers.contains(where: { supports($0) }) else {
            return HealthHistoryGroupData(availability: .unsupported)
        }
        let (records, partial) = try await measurementRecords(
            start: query.start,
            end: query.endExclusive,
            timeZone: query.timeZone,
            now: query.now
        )
        let dates = recordDays(records, timeZone: query.timeZone)
        let availability = measurementAvailability(records: records, partial: partial)
        var associations: [String: [HealthHistoryBucketRef]] = [:]
        for record in records {
            if let date = HealthHistoryDates.parseInstant(record.startAt) {
                let day = HealthHistoryDates.dayString(from: date, timeZone: query.timeZone)
                associations[record.sampleId] = [
                    HealthHistoryBucketRef(group: .measurements, key: day)
                ]
            }
        }
        return HealthHistoryGroupData(
            measurements: records,
            sampleBuckets: associations,
            availability: availability,
            coverageStart: dates.first ?? query.startDay,
            coverageEnd: dates.last ?? query.endDay,
            earliestReadableDay: dates.first
        )
    }

    private func recordDays(
        _ records: [DiscreteMeasurementRecord],
        timeZone: TimeZone
    ) -> [String] {
        records.compactMap { record -> String? in
            guard let date = HealthHistoryDates.parseInstant(record.startAt) else { return nil }
            return HealthHistoryDates.dayString(from: date, timeZone: timeZone)
        }.sorted()
    }

    private func measurementAvailability(
        records: [DiscreteMeasurementRecord],
        partial: Bool
    ) -> HealthHistoryAvailability {
        if records.isEmpty {
            return partial ? .partial : .none
        }
        let hasBody = records.contains {
            $0.recordType == .bodyFatPercentage || $0.recordType == .leanBodyMassKg
        }
        let hasVo2 = records.contains { $0.recordType == .vo2Max }
        let hasRecovery = records.contains { $0.recordType == .heartRateRecoveryOneMinute }
        return hasBody && hasVo2 && hasRecovery && !partial ? .full : .partial
    }

    func measurementRecords(
        start: Date,
        end: Date,
        timeZone: TimeZone,
        now: Date
    ) async throws -> ([DiscreteMeasurementRecord], Bool) {
        let inputs = await loadMeasurementInputs(start: start, end: end)
        let composition = HealthHistoryBodyCompositionReducer.reduce(
            weights: inputs.weights,
            bodyFat: inputs.bodyFat,
            leanMass: inputs.leanMass,
            computedAt: now
        )
        let cardio = buildCardioRecords(inputs: inputs, now: now)
        let records = (composition.allRecords + cardio).sorted {
            if $0.startAt != $1.startAt { return $0.startAt < $1.startAt }
            return $0.id < $1.id
        }
        return (records, inputs.partial)
    }

    private func loadMeasurementInputs(
        start: Date,
        end: Date
    ) async -> MeasurementInputs {
        var inputs = MeasurementInputs()
        let weights = await quantitySamples(.bodyMass, start: start, end: end)
        let bodyFat = await quantitySamples(.bodyFatPercentage, start: start, end: end)
        let lean = await quantitySamples(.leanBodyMass, start: start, end: end)
        let vo2 = await quantitySamples(.vo2Max, start: start, end: end)
        let recovery = await quantitySamples(.heartRateRecoveryOneMinute, start: start, end: end)
        inputs.partial = weights.failed || bodyFat.failed || lean.failed
            || vo2.failed || recovery.failed
        inputs.weights = weights.samples.map(Self.weightInput)
        inputs.bodyFat = bodyFat.samples.map(Self.bodyFatInput)
        inputs.leanMass = lean.samples.map(Self.leanMassInput)
        inputs.vo2 = vo2.samples
        inputs.recovery = recovery.samples
        if engine.authorizationReadTypes().contains(.workoutType()) {
            inputs.workouts = (try? await engine.fetchWorkouts(start: start, end: end)) ?? []
        }
        return inputs
    }

    private func quantitySamples(
        _ identifier: HKQuantityTypeIdentifier,
        start: Date,
        end: Date
    ) async -> (samples: [HealthQuantitySampleValue], failed: Bool) {
        guard supports(identifier) else { return ([], false) }
        do {
            let samples = try await engine.fetchQuantitySamples(
                identifier: identifier,
                start: start,
                end: end
            )
            return (samples, false)
        } catch {
            return ([], true)
        }
    }

    private static func weightInput(_ sample: HealthQuantitySampleValue) -> WeightSampleInput {
        WeightSampleInput(
            sampleId: sample.uuid,
            date: sample.start,
            weightKg: sample.value,
            sourceName: sample.sourceName,
            sourceBundle: sample.sourceBundle
        )
    }

    private static func bodyFatInput(_ sample: HealthQuantitySampleValue) -> BodyFatSampleInput {
        BodyFatSampleInput(
            sampleId: sample.uuid,
            date: sample.start,
            fatPercentagePoints: sample.value,
            sourceName: sample.sourceName,
            sourceBundle: sample.sourceBundle
        )
    }

    private static func leanMassInput(_ sample: HealthQuantitySampleValue) -> LeanMassSampleInput {
        LeanMassSampleInput(
            sampleId: sample.uuid,
            date: sample.start,
            leanMassKg: sample.value,
            sourceName: sample.sourceName,
            sourceBundle: sample.sourceBundle
        )
    }

    private func buildCardioRecords(
        inputs: MeasurementInputs,
        now: Date
    ) -> [DiscreteMeasurementRecord] {
        let associations = inputs.workouts.map {
            WorkoutAssociationInput(sampleId: $0.uuid, start: $0.start, end: $0.end)
        }
        let vo2Inputs = inputs.vo2.map { sample in
            CardioSampleInput(
                sampleId: sample.uuid,
                recordType: .vo2Max,
                date: sample.start,
                value: sample.value,
                sourceName: sample.sourceName,
                sourceBundle: sample.sourceBundle,
                vo2MaxMethod: sample.vo2MaxMethod,
                workoutSampleId: sample.externalWorkoutId
            )
        }
        let recoveryInputs = inputs.recovery.map { sample in
            CardioSampleInput(
                sampleId: sample.uuid,
                recordType: .heartRateRecoveryOneMinute,
                date: sample.start,
                value: sample.value,
                sourceName: sample.sourceName,
                sourceBundle: sample.sourceBundle,
                workoutSampleId: sample.externalWorkoutId
            )
        }
        return HealthHistoryCardioReducer.reduce(
            samples: vo2Inputs + recoveryInputs,
            workouts: associations,
            computedAt: now
        )
    }

    // MARK: Overnight vitals

    struct OvernightFetched {
        var sleep: [HealthSleepValue] = []
        var respiratory: [HealthQuantitySampleValue] = []
        var wrist: [HealthQuantitySampleValue] = []
        var partial = false
        var wristReadFailed = false
    }

    func fetchOvernightWindow(
        startDay: String,
        endDay: String,
        timeZone: TimeZone,
        now: Date
    ) async throws -> HealthHistoryGroupData {
        guard engine.authorizationReadTypes().contains(HKCategoryType(.sleepAnalysis))
            || supports(.respiratoryRate)
            || supports(.appleSleepingWristTemperature) else {
            return HealthHistoryGroupData(availability: .unsupported)
        }
        guard let start = HealthHistoryDates.parseDay(startDay, timeZone: timeZone),
              let end = HealthHistoryDates.parseDay(endDay, timeZone: timeZone) else {
            return HealthHistoryGroupData(availability: .none)
        }
        let startOfStart = HealthHistoryDates.startOfDay(for: start, timeZone: timeZone)
        let endOfEnd = HealthHistoryDates.startOfDay(for: end, timeZone: timeZone)
        let fetched = await overnightInputs(
            lower: startOfStart.addingTimeInterval(-6 * 3600),
            upper: endOfEnd.addingTimeInterval(12 * 3600),
            wristStart: startOfStart,
            wristEnd: HealthHistoryDates.addingDays(1, to: endOfEnd, timeZone: timeZone)
        )
        let records = overnightRecords(
            from: startOfStart,
            through: endOfEnd,
            fetched: fetched,
            timeZone: timeZone,
            now: now
        )
        let associations = overnightAssociations(fetched, timeZone: timeZone)
        let dates = records.map(\.wakeDate)
        let allHaveBoth = !records.isEmpty && records.allSatisfy {
            $0.respiratoryRateMedianBreathsPerMin != nil && $0.wristTemperatureCelsius != nil
        }
        let availability: HealthHistoryAvailability
        if records.isEmpty {
            availability = fetched.partial ? .partial : .none
        } else {
            availability = allHaveBoth && !fetched.partial ? .full : .partial
        }
        return HealthHistoryGroupData(
            overnightVitals: records,
            sampleBuckets: associations,
            availability: availability,
            coverageStart: dates.first,
            coverageEnd: dates.last,
            earliestReadableDay: dates.first,
            wristTemperatureReadFailed: fetched.wristReadFailed
        )
    }

    private func overnightAssociations(
        _ fetched: OvernightFetched,
        timeZone: TimeZone
    ) -> [String: [HealthHistoryBucketRef]] {
        var associations: [String: [HealthHistoryBucketRef]] = [:]
        func add(_ uuid: String, _ wake: String) {
            associations[uuid] = [HealthHistoryBucketRef(group: .overnightVitals, key: wake)]
        }
        for segment in fetched.sleep {
            add(segment.uuid, wakeDayString(for: segment.start, timeZone: timeZone))
        }
        for sample in fetched.respiratory + fetched.wrist {
            add(sample.uuid, overnightQuantityWakeDay(for: sample, timeZone: timeZone))
        }
        return associations
    }

    private func overnightRecords(
        from start: Date,
        through end: Date,
        fetched: OvernightFetched,
        timeZone: TimeZone,
        now: Date
    ) -> [OvernightVitalsRecord] {
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        var records: [OvernightVitalsRecord] = []
        var day = start
        while day <= end {
            if let record = overnightRecord(for: day, fetched: fetched, timeZone: timeZone, now: now) {
                records.append(record)
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return records
    }

    private func overnightRecord(
        for wakeDay: Date,
        fetched: OvernightFetched,
        timeZone: TimeZone,
        now: Date
    ) -> OvernightVitalsRecord? {
        let reduction = HealthHistoryOvernightReducer.reduce(
            wakeDate: wakeDay,
            timeZone: timeZone,
            sleepSegments: fetched.sleep.map {
                SleepSegmentInput(
                    start: $0.start,
                    end: $0.end,
                    kind: $0.kind,
                    sourceName: $0.sourceName,
                    sourceBundle: $0.sourceBundle
                )
            },
            respiratorySamples: fetched.respiratory.map {
                RespiratorySampleInput(
                    date: $0.start,
                    breathsPerMinute: $0.value,
                    sourceName: $0.sourceName,
                    sourceBundle: $0.sourceBundle
                )
            },
            wristTemperatures: fetched.wrist.map {
                WristTemperatureSampleInput(
                    date: $0.end,
                    celsius: $0.value,
                    sourceName: $0.sourceName,
                    sourceBundle: $0.sourceBundle,
                    deviceRevision: $0.deviceRevision
                )
            },
            computedAt: now
        )
        let record = reduction.record
        let hasSleep = !reduction.sleepIntervals.isEmpty
        guard hasSleep || record.respiratoryRateMedianBreathsPerMin != nil
            || record.wristTemperatureCelsius != nil else {
            return nil
        }
        return record
    }

    private func overnightInputs(
        lower: Date,
        upper: Date,
        wristStart: Date,
        wristEnd: Date
    ) async -> OvernightFetched {
        var fetched = OvernightFetched()
        if engine.authorizationReadTypes().contains(HKCategoryType(.sleepAnalysis)) {
            do {
                fetched.sleep = try await engine.fetchSleepSamples(start: lower, end: upper)
            } catch {
                fetched.partial = true
            }
        } else {
            fetched.partial = true
        }
        let respiratory = await quantitySamples(.respiratoryRate, start: lower, end: upper)
        fetched.respiratory = respiratory.samples
        if respiratory.failed { fetched.partial = true }
        let wrist = await quantitySamples(.appleSleepingWristTemperature, start: wristStart, end: wristEnd)
        fetched.wrist = wrist.samples
        fetched.wristReadFailed = wrist.failed
        if wrist.failed || !supports(.appleSleepingWristTemperature) {
            fetched.partial = true
        }
        return fetched
    }

    func overnightQuantityWakeDay(for sample: HealthQuantitySampleValue, timeZone: TimeZone) -> String {
        if sample.identifier == HKQuantityTypeIdentifier.appleSleepingWristTemperature.rawValue {
            return HealthHistoryDates.dayString(from: sample.end, timeZone: timeZone)
        }
        return wakeDayString(for: sample.start, timeZone: timeZone)
    }

    func wakeDayString(for date: Date, timeZone: TimeZone) -> String {
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        let hour = calendar.component(.hour, from: date)
        if hour >= 18 {
            return HealthHistoryDates.dayString(
                from: HealthHistoryDates.addingDays(1, to: date, timeZone: timeZone),
                timeZone: timeZone
            )
        }
        return HealthHistoryDates.dayString(from: date, timeZone: timeZone)
    }
}
