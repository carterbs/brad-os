// swiftlint:disable file_length type_body_length function_body_length cyclomatic_complexity
import Foundation
import HealthKit
import BradOSCore

/// HealthKit-backed local data source for the Apple Health history feature.
/// All aggregate values are derived by pure reducers from bounded reads.
final class HealthKitHistoryReader: HealthHistoryLocalDataSource, @unchecked Sendable {
    private let engine: HealthKitHistoryQuerying
    private let isHealthDataAvailable: Bool

    init(
        healthStore: HKHealthStore,
        engine: HealthKitHistoryQuerying? = nil,
        isHealthDataAvailable: Bool = HKHealthStore.isHealthDataAvailable()
    ) {
        self.engine = engine ?? HealthKitHistoryQueryEngine(healthStore: healthStore)
        self.isHealthDataAvailable = isHealthDataAvailable
    }

    private static let quantityIdentifierOrder: [HKQuantityTypeIdentifier] = [
        .stepCount,
        .bodyMass,
        .bodyFatPercentage,
        .leanBodyMass,
        .vo2Max,
        .heartRateRecoveryOneMinute,
        .respiratoryRate,
        .appleSleepingWristTemperature,
    ]

    private func supports(_ identifier: HKQuantityTypeIdentifier) -> Bool {
        guard isHealthDataAvailable,
              let type = HKQuantityType.quantityType(forIdentifier: identifier) else { return false }
        return engine.authorizationReadTypes().contains(type)
    }

    // MARK: Authorization

    func requestHistoryAuthorization() async throws -> HealthHistoryAuthorizationResult {
        guard isHealthDataAvailable else {
            return HealthHistoryAuthorizationResult(
                supportedGroups: [],
                unsupportedGroups: HealthHistoryGroup.allCases
            )
        }
        let readTypes = engine.authorizationReadTypes()
        try await engine.requestAuthorization(readTypes: readTypes)
        var supported: [HealthHistoryGroup] = []
        var unsupported: [HealthHistoryGroup] = []
        func hasQuantity(_ id: HKQuantityTypeIdentifier) -> Bool {
            guard let type = HKQuantityType.quantityType(forIdentifier: id) else { return false }
            return readTypes.contains(type)
        }
        for group in HealthHistoryGroup.allCases {
            let isSupported: Bool
            switch group {
            case .dailyMovement:
                isSupported = hasQuantity(.stepCount) && readTypes.contains(.workoutType())
            case .workouts:
                isSupported = readTypes.contains(.workoutType())
            case .measurements:
                isSupported = hasQuantity(.bodyFatPercentage) || hasQuantity(.leanBodyMass)
                    || hasQuantity(.vo2Max) || hasQuantity(.heartRateRecoveryOneMinute)
            case .overnightVitals:
                isSupported = readTypes.contains(HKCategoryType(.sleepAnalysis))
                    && (hasQuantity(.respiratoryRate) || hasQuantity(.appleSleepingWristTemperature))
            }
            if isSupported { supported.append(group) } else { unsupported.append(group) }
        }
        return HealthHistoryAuthorizationResult(
            supportedGroups: supported,
            unsupportedGroups: unsupported
        )
    }

    // MARK: Preview

    func preview(windowDays: Int, timeZone: TimeZone, now: Date) async throws -> HealthHistoryPreview {
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        let endDayDate = calendar.startOfDay(for: now)
        let startDayDate = HealthHistoryDates.addingDays(-(windowDays - 1), to: endDayDate, timeZone: timeZone)
        let startDay = HealthHistoryDates.dayString(from: startDayDate, timeZone: timeZone)
        let endDay = HealthHistoryDates.dayString(from: endDayDate, timeZone: timeZone)
        var previews: [HealthHistoryPreview.GroupPreview] = []

        for group in HealthHistoryGroup.allCases {
            if !isHealthDataAvailable {
                previews.append(
                    .init(
                        group: group,
                        availability: .unsupported,
                        sampleCount: 0,
                        bucketCount: 0,
                        dateStart: nil,
                        dateEnd: nil,
                        message: "Health data is unavailable on this device"
                    )
                )
                continue
            }
            do {
                let data = try await fetchWindow(
                    group: group,
                    startDay: startDay,
                    endDay: endDay,
                    timeZone: timeZone,
                    now: now
                )
                let dates = datesForRecords(group, data: data)
                let recordCount: Int
                let sampleCount: Int
                switch group {
                case .dailyMovement:
                    recordCount = data.dailyMovement.count
                    sampleCount = data.dailyMovement.filter { $0.steps != nil }.count
                        + data.sampleBuckets.count
                case .workouts:
                    recordCount = data.workouts.count
                    sampleCount = data.workouts.count
                case .measurements:
                    recordCount = data.measurements.count
                    sampleCount = data.measurements.count
                case .overnightVitals:
                    recordCount = data.overnightVitals.count
                    sampleCount = data.overnightVitals.reduce(0) {
                        $0 + ($1.respiratoryRateSampleCount ?? 0) + ($1.wristTemperatureCelsius == nil ? 0 : 1)
                    }
                }
                let message = previewMessage(group: group, availability: data.availability, data: data)
                previews.append(
                    .init(
                        group: group,
                        availability: data.availability,
                        sampleCount: sampleCount,
                        bucketCount: recordCount,
                        dateStart: dates.first,
                        dateEnd: dates.last,
                        message: message
                    )
                )
            } catch {
                previews.append(
                    .init(
                        group: group,
                        availability: .error,
                        sampleCount: 0,
                        bucketCount: 0,
                        dateStart: nil,
                        dateEnd: nil,
                        message: "Temporary HealthKit query failure. Try again."
                    )
                )
            }
        }

        return HealthHistoryPreview(
            generatedAt: HealthHistoryDates.instantString(from: now),
            reportingTimeZone: timeZone.identifier,
            windowDays: windowDays,
            groups: previews
        )
    }

    private func previewMessage(
        group: HealthHistoryGroup,
        availability: HealthHistoryAvailability,
        data: HealthHistoryGroupData
    ) -> String? {
        switch availability {
        case .none:
            return "No readable samples in this window. Health access may be limited or there may be no data."
        case .partial:
            if group == .measurements {
                return "Some measurement types have no readable samples; available readings still sync."
            }
            if group == .overnightVitals {
                return "Some Watch overnight readings are unavailable; sleep coverage still syncs."
            }
            return "Partial coverage in this window."
        case .unsupported:
            return "Not supported on this device"
        case .error:
            return "Temporary query failure"
        case .full:
            return nil
        }
    }

    private func datesForRecords(
        _ group: HealthHistoryGroup,
        data: HealthHistoryGroupData
    ) -> [String] {
        let values: [String]
        switch group {
        case .dailyMovement: values = data.dailyMovement.map(\.date)
        case .workouts: values = data.workouts.map { String($0.startAt.prefix(10)) }
        case .measurements: values = data.measurements.map { String($0.startAt.prefix(10)) }
        case .overnightVitals: values = data.overnightVitals.map(\.wakeDate)
        }
        return Array(Set(values)).sorted()
    }

    // MARK: Earliest readable

    func earliestReadableDay(for group: HealthHistoryGroup, timeZone: TimeZone) async -> String? {
        guard isHealthDataAvailable else { return nil }
        let notBefore = engine.earliestPermittedSampleDate()
        guard let earliest = await engine.earliestSampleDate(for: group, notBefore: notBefore) else {
            return nil
        }
        return HealthHistoryDates.dayString(from: earliest, timeZone: timeZone)
    }

    // MARK: Window fetch

    func fetchWindow(
        group: HealthHistoryGroup,
        startDay: String,
        endDay: String,
        timeZone: TimeZone,
        now: Date
    ) async throws -> HealthHistoryGroupData {
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        guard let startDate = HealthHistoryDates.parseDay(startDay, timeZone: timeZone),
              let endDate = HealthHistoryDates.parseDay(endDay, timeZone: timeZone) else {
            return HealthHistoryGroupData(availability: .none)
        }
        let start = calendar.startOfDay(for: startDate)
        let endDayStart = calendar.startOfDay(for: endDate)
        let endExclusive = HealthHistoryDates.addingDays(1, to: endDayStart, timeZone: timeZone)

        switch group {
        case .dailyMovement:
            return try await fetchDailyMovement(
                start: start,
                endExclusive: endExclusive,
                startDay: startDay,
                endDay: endDay,
                timeZone: timeZone,
                now: now
            )
        case .workouts:
            return try await fetchWorkoutsWindow(
                start: start,
                endExclusive: endExclusive,
                timeZone: timeZone,
                now: now
            )
        case .measurements:
            return try await fetchMeasurementsWindow(
                start: start,
                endExclusive: endExclusive,
                timeZone: timeZone,
                now: now,
                startDay: startDay,
                endDay: endDay
            )
        case .overnightVitals:
            return try await fetchOvernightWindow(
                startDay: startDay,
                endDay: endDay,
                timeZone: timeZone,
                now: now
            )
        }
    }

    private func fetchDailyMovement(
        start: Date,
        endExclusive: Date,
        startDay: String,
        endDay: String,
        timeZone: TimeZone,
        now: Date
    ) async throws -> HealthHistoryGroupData {
        if !supports(.stepCount) && !engine.authorizationReadTypes().contains(.workoutType()) {
            return HealthHistoryGroupData(availability: .unsupported)
        }
        let steps: [HealthStepDayValue]
        if supports(.stepCount) {
            steps = try await engine.fetchStepStatistics(start: start, end: endExclusive, timeZone: timeZone)
        } else {
            steps = []
        }
        let workouts: [HealthWorkoutValue]
        if engine.authorizationReadTypes().contains(.workoutType()) {
            workouts = try await engine.fetchWorkouts(
                start: start.addingTimeInterval(-86_400),
                end: endExclusive.addingTimeInterval(86_400)
            )
        } else {
            workouts = []
        }
        let walkingWorkouts = workouts.filter { $0.activityType == .walking }
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        let stepsByDay = Dictionary(grouping: steps) { step in
            HealthHistoryDates.dayString(
                from: calendar.startOfDay(for: step.dayStart),
                timeZone: timeZone
            )
        }.mapValues { $0.reduce(0) { $0 + $1.steps } }

        var walkingByDay: [String: Double] = [:]
        var associations: [String: [HealthHistoryBucketRef]] = [:]
        for workout in walkingWorkouts {
            let input = MovementWorkoutInput(
                start: workout.start,
                end: workout.end,
                activeDurationSeconds: workout.duration,
                pausedIntervals: workout.pauses
            )
            let allocation = HealthHistoryMovementReducer.walkingMinutesByDay(
                workout: input,
                timeZone: timeZone
            )
            var refs: [HealthHistoryBucketRef] = []
            for (day, minutes) in allocation {
                walkingByDay[day, default: 0] += minutes
                if day >= startDay && day <= endDay {
                    refs.append(HealthHistoryBucketRef(group: .dailyMovement, key: day))
                }
            }
            if !refs.isEmpty {
                associations[workout.uuid] = refs
            }
        }
        var dayKeys = Set(stepsByDay.keys).union(walkingByDay.keys)
            .filter { $0 >= startDay && $0 <= endDay }
        // Ensure empty window still reports accurate availability.
        dayKeys = dayKeys.filter { (stepsByDay[$0] != nil) || (walkingByDay[$0] != nil) }
        let dayInputs = dayKeys.sorted().map { day -> MovementDayInput in
            let hasSteps = stepsByDay[day] != nil
            let walking = walkingByDay[day]
            let stepsValue = stepsByDay[day].map { Int($0.rounded()) }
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
            timeZone: timeZone,
            computedAt: now
        )
        let dates = dayKeys.sorted()
        return HealthHistoryGroupData(
            dailyMovement: records,
            sampleBuckets: associations,
            availability: records.isEmpty ? .none : .full,
            coverageStart: dates.first,
            coverageEnd: dates.last,
            earliestReadableDay: dates.first
        )
    }

    private func fetchWorkoutsWindow(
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
        var associations: [String: [HealthHistoryBucketRef]] = [:]
        for workout in values where workout.activityType == .walking {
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
        let days = records.map { HealthHistoryDates.dayString(
            from: HealthHistoryDates.parseInstant($0.startAt) ?? start,
            timeZone: timeZone
        ) }.sorted()
        return HealthHistoryGroupData(
            workouts: records,
            sampleBuckets: associations,
            availability: records.isEmpty ? .none : .full,
            coverageStart: days.first,
            coverageEnd: days.last,
            earliestReadableDay: days.first
        )
    }

    private func makeWorkoutRecord(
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

    private func fetchMeasurementsWindow(
        start: Date,
        endExclusive: Date,
        timeZone: TimeZone,
        now: Date,
        startDay: String,
        endDay: String
    ) async throws -> HealthHistoryGroupData {
        let measurementIdentifiers: [HKQuantityTypeIdentifier] = [
            .bodyFatPercentage, .leanBodyMass, .vo2Max, .heartRateRecoveryOneMinute,
        ]
        if !measurementIdentifiers.contains(where: { supports($0) }) {
            return HealthHistoryGroupData(availability: .unsupported)
        }
        let (records, partial) = try await measurementRecords(
            start: start,
            end: endExclusive,
            timeZone: timeZone,
            now: now
        )
        let dates = records.compactMap { record -> String? in
            guard let date = HealthHistoryDates.parseInstant(record.startAt) else { return nil }
            return HealthHistoryDates.dayString(from: date, timeZone: timeZone)
        }.sorted()
        let hasBody = records.contains { $0.recordType == .bodyFatPercentage || $0.recordType == .leanBodyMassKg }
        let hasVo2 = records.contains { $0.recordType == .vo2Max }
        let hasRecovery = records.contains { $0.recordType == .heartRateRecoveryOneMinute }
        let availability: HealthHistoryAvailability
        if records.isEmpty {
            availability = partial ? .partial : .none
        } else if hasBody && hasVo2 && hasRecovery && !partial {
            availability = .full
        } else {
            availability = .partial
        }
        var associations: [String: [HealthHistoryBucketRef]] = [:]
        for record in records {
            if let date = HealthHistoryDates.parseInstant(record.startAt) {
                let day = HealthHistoryDates.dayString(from: date, timeZone: timeZone)
                associations[record.sampleId] = [HealthHistoryBucketRef(group: .measurements, key: day)]
            }
        }
        return HealthHistoryGroupData(
            measurements: records,
            sampleBuckets: associations,
            availability: availability,
            coverageStart: dates.first ?? startDay,
            coverageEnd: dates.last ?? endDay,
            earliestReadableDay: dates.first
        )
    }

    private func measurementRecords(
        start: Date,
        end: Date,
        timeZone: TimeZone,
        now: Date
    ) async throws -> ([DiscreteMeasurementRecord], Bool) {
        var partial = false
        func quantity(_ identifier: HKQuantityTypeIdentifier) async -> [HealthQuantitySampleValue] {
            guard supports(identifier) else { return [] }
            do {
                return try await engine.fetchQuantitySamples(identifier: identifier, start: start, end: end)
            } catch {
                partial = true
                return []
            }
        }
        let weights = await quantity(.bodyMass)
        let bodyFat = await quantity(.bodyFatPercentage)
        let lean = await quantity(.leanBodyMass)
        let vo2 = await quantity(.vo2Max)
        let recovery = await quantity(.heartRateRecoveryOneMinute)

        var workouts: [HealthWorkoutValue] = []
        if engine.authorizationReadTypes().contains(.workoutType()) {
            workouts = (try? await engine.fetchWorkouts(start: start, end: end)) ?? []
        }
        let associations = workouts.map {
            WorkoutAssociationInput(sampleId: $0.uuid, start: $0.start, end: $0.end)
        }

        let composition = HealthHistoryBodyCompositionReducer.reduce(
            weights: weights.map {
                WeightSampleInput(
                    sampleId: $0.uuid,
                    date: $0.start,
                    weightKg: $0.value,
                    sourceName: $0.sourceName,
                    sourceBundle: $0.sourceBundle
                )
            },
            bodyFat: bodyFat.map {
                BodyFatSampleInput(
                    sampleId: $0.uuid,
                    date: $0.start,
                    fatPercentagePoints: $0.value,
                    sourceName: $0.sourceName,
                    sourceBundle: $0.sourceBundle
                )
            },
            leanMass: lean.map {
                LeanMassSampleInput(
                    sampleId: $0.uuid,
                    date: $0.start,
                    leanMassKg: $0.value,
                    sourceName: $0.sourceName,
                    sourceBundle: $0.sourceBundle
                )
            },
            computedAt: now
        )
        let cardioInputs: [CardioSampleInput] = vo2.map {
            CardioSampleInput(
                sampleId: $0.uuid,
                recordType: .vo2Max,
                date: $0.start,
                value: $0.value,
                sourceName: $0.sourceName,
                sourceBundle: $0.sourceBundle,
                vo2MaxMethod: $0.vo2MaxMethod,
                workoutSampleId: $0.externalWorkoutId
            )
        } + recovery.map {
            CardioSampleInput(
                sampleId: $0.uuid,
                recordType: .heartRateRecoveryOneMinute,
                date: $0.start,
                value: $0.value,
                sourceName: $0.sourceName,
                sourceBundle: $0.sourceBundle,
                workoutSampleId: $0.externalWorkoutId
            )
        }
        let cardio = HealthHistoryCardioReducer.reduce(
            samples: cardioInputs,
            workouts: associations,
            computedAt: now
        )
        let records = (composition.allRecords + cardio).sorted {
            if $0.startAt != $1.startAt { return $0.startAt < $1.startAt }
            return $0.id < $1.id
        }
        return (records, partial)
    }

    private func fetchOvernightWindow(
        startDay: String,
        endDay: String,
        timeZone: TimeZone,
        now: Date
    ) async throws -> HealthHistoryGroupData {
        if !engine.authorizationReadTypes().contains(HKCategoryType(.sleepAnalysis))
            && !supports(.respiratoryRate) && !supports(.appleSleepingWristTemperature) {
            return HealthHistoryGroupData(availability: .unsupported)
        }
        guard let start = HealthHistoryDates.parseDay(startDay, timeZone: timeZone),
              let end = HealthHistoryDates.parseDay(endDay, timeZone: timeZone) else {
            return HealthHistoryGroupData(availability: .none)
        }
        let startOfStart = HealthHistoryDates.startOfDay(for: start, timeZone: timeZone)
        let endOfEnd = HealthHistoryDates.startOfDay(for: end, timeZone: timeZone)
        let lower = startOfStart.addingTimeInterval(-6 * 3600)
        let upper = endOfEnd.addingTimeInterval(12 * 3600)
        let fetched = await overnightInputs(lower: lower, upper: upper)
        var records: [OvernightVitalsRecord] = []
        var associations: [String: [HealthHistoryBucketRef]] = [:]
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)

        for segment in fetched.sleep {
            let wake = wakeDayString(for: segment.start, timeZone: timeZone)
            associations[segment.uuid] = [HealthHistoryBucketRef(group: .overnightVitals, key: wake)]
        }
        for sample in fetched.respiratory {
            let wake = wakeDayString(for: sample.start, timeZone: timeZone)
            associations[sample.uuid] = [HealthHistoryBucketRef(group: .overnightVitals, key: wake)]
        }
        for sample in fetched.wrist {
            let wake = wakeDayString(for: sample.start, timeZone: timeZone)
            associations[sample.uuid] = [HealthHistoryBucketRef(group: .overnightVitals, key: wake)]
        }

        var day = startOfStart
        while day <= endOfEnd {
            let wakeDay = HealthHistoryDates.dayString(from: day, timeZone: timeZone)
            let reduction = HealthHistoryOvernightReducer.reduce(
                wakeDate: day,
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
                        date: $0.start,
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
            if hasSleep || record.respiratoryRateMedianBreathsPerMin != nil || record.wristTemperatureCelsius != nil {
                records.append(record)
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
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
            earliestReadableDay: dates.first
        )
    }

    private struct OvernightFetched {
        var sleep: [HealthSleepValue] = []
        var respiratory: [HealthQuantitySampleValue] = []
        var wrist: [HealthQuantitySampleValue] = []
        var partial = false
    }

    private func overnightInputs(lower: Date, upper: Date) async -> OvernightFetched {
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
        if supports(.respiratoryRate) {
            do {
                fetched.respiratory = try await engine.fetchQuantitySamples(
                    identifier: .respiratoryRate,
                    start: lower,
                    end: upper
                )
            } catch {
                fetched.partial = true
            }
        }
        if supports(.appleSleepingWristTemperature) {
            do {
                fetched.wrist = try await engine.fetchQuantitySamples(
                    identifier: .appleSleepingWristTemperature,
                    start: lower,
                    end: upper
                )
            } catch {
                fetched.partial = true
            }
        } else {
            fetched.partial = true
        }
        return fetched
    }

    private func wakeDayString(for date: Date, timeZone: TimeZone) -> String {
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

    // MARK: Incremental catch-up

    func fetchIncremental(
        anchors: [String: String],
        timeZone: TimeZone,
        now: Date
    ) async throws -> HealthHistoryIncrementalSnapshot {
        guard isHealthDataAvailable else {
            return HealthHistoryIncrementalSnapshot(anchors: anchors, permissionLost: true)
        }
        var newAnchors = anchors
        var additions = HealthHistoryGroupData()
        var associations: [String: [HealthHistoryBucketRef]] = [:]
        var changedDays: [String: [String]] = [:]
        var deletedSampleIds: [String] = []
        var explicitWorkoutDeletions: [String] = []
        var explicitMeasurementDeletions: [HealthHistoryMeasurementDelete] = []
        var affectedRefs: [HealthHistoryBucketRef] = []
        var uncertain = Set<HealthHistoryGroup>()

        func addChangedDay(group: HealthHistoryGroup, day: String) {
            changedDays[group.rawValue, default: []].append(day)
        }

        for identifier in Self.quantityIdentifierOrder {
            guard supports(identifier) else { continue }
            let key = identifier.rawValue
            let priorString = anchors[key]
            let priorData = priorString.flatMap { Data(base64Encoded: $0) }
            let result: HealthAnchoredQuantityResult
            do {
                result = try await engine.fetchAnchoredQuantity(
                    identifier: identifier,
                    anchorData: priorData
                )
            } catch {
                uncertain.insert(group(for: identifier))
                continue
            }
            // First observation is an anchor snapshot. Existing history is
            // covered by backfill plus the recent overlap window.
            let processChanges = priorString != nil
            if let data = result.newAnchorData {
                newAnchors[key] = data.base64EncodedString()
            }
            guard processChanges else { continue }

            let group = group(for: identifier)
            if identifier == .stepCount {
                for sample in result.additions {
                    let day = HealthHistoryDates.dayString(from: sample.start, timeZone: timeZone)
                    let ref = HealthHistoryBucketRef(group: .dailyMovement, key: day)
                    associations[sample.uuid] = [ref]
                    affectedRefs.append(ref)
                    addChangedDay(group: .dailyMovement, day: day)
                }
                deletedSampleIds.append(contentsOf: result.deletedUUIDs)
                continue
            }

            if identifier == .bodyMass {
                for sample in result.additions {
                    let day = HealthHistoryDates.dayString(from: sample.start, timeZone: timeZone)
                    associations[sample.uuid] = [HealthHistoryBucketRef(group: .measurements, key: day)]
                    addChangedDay(group: .measurements, day: day)
                }
                for uuid in result.deletedUUIDs {
                    deletedSampleIds.append(uuid)
                }
                continue
            }

            if identifier == .respiratoryRate || identifier == .appleSleepingWristTemperature {
                for sample in result.additions {
                    let wakeDay = wakeDayString(for: sample.start, timeZone: timeZone)
                    let ref = HealthHistoryBucketRef(group: .overnightVitals, key: wakeDay)
                    associations[sample.uuid] = [ref]
                    affectedRefs.append(ref)
                    addChangedDay(group: .overnightVitals, day: wakeDay)
                }
                deletedSampleIds.append(contentsOf: result.deletedUUIDs)
                continue
            }

            // Discrete measurements: body fat, lean mass, VO2 max, HR recovery.
            let measurementType: DiscreteMeasurementType
            switch identifier {
            case .bodyFatPercentage: measurementType = .bodyFatPercentage
            case .leanBodyMass: measurementType = .leanBodyMassKg
            case .vo2Max: measurementType = .vo2Max
            default: measurementType = .heartRateRecoveryOneMinute
            }
            var changedMeasurementDays = Set<String>()
            for sample in result.additions {
                let day = HealthHistoryDates.dayString(from: sample.start, timeZone: timeZone)
                associations[sample.uuid] = [HealthHistoryBucketRef(group: .measurements, key: day)]
                changedMeasurementDays.insert(day)
            }
            for uuid in result.deletedUUIDs {
                deletedSampleIds.append(uuid)
                explicitMeasurementDeletions.append(
                    HealthHistoryMeasurementDelete(recordType: measurementType, sampleId: uuid)
                )
            }
            for day in changedMeasurementDays.sorted() {
                addChangedDay(group: .measurements, day: day)
            }
        }

        // Sleep anchored query.
        let sleepKey = "sleepAnalysis"
        let sleepPrior = anchors[sleepKey]
        do {
            let result = try await engine.fetchAnchoredSleep(
                anchorData: sleepPrior.flatMap { Data(base64Encoded: $0) }
            )
            if let data = result.newAnchorData {
                newAnchors[sleepKey] = data.base64EncodedString()
            }
            if sleepPrior != nil {
                for sample in result.additions {
                    let wakeDay = wakeDayString(for: sample.start, timeZone: timeZone)
                    let ref = HealthHistoryBucketRef(group: .overnightVitals, key: wakeDay)
                    associations[sample.uuid] = [ref]
                    affectedRefs.append(ref)
                    addChangedDay(group: .overnightVitals, day: wakeDay)
                }
                deletedSampleIds.append(contentsOf: result.deletedUUIDs)
            }
        } catch {
            uncertain.insert(.overnightVitals)
        }

        // Workout anchored query.
        let workoutKey = "workout"
        let workoutPrior = anchors[workoutKey]
        do {
            let result = try await engine.fetchAnchoredWorkouts(
                anchorData: workoutPrior.flatMap { Data(base64Encoded: $0) }
            )
            if let data = result.newAnchorData {
                newAnchors[workoutKey] = data.base64EncodedString()
            }
            if workoutPrior != nil {
                for workout in result.additions {
                    let record = makeWorkoutRecord(workout, now: now)
                    additions.workouts.append(record)
                    let day = HealthHistoryDates.dayString(from: workout.start, timeZone: timeZone)
                    addChangedDay(group: .workouts, day: day)
                    if workout.activityType == .walking {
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
                        for dayKey in allocation.keys.sorted() {
                            let ref = HealthHistoryBucketRef(group: .dailyMovement, key: dayKey)
                            refs.append(ref)
                            affectedRefs.append(ref)
                            addChangedDay(group: .dailyMovement, day: dayKey)
                        }
                        if !refs.isEmpty {
                            associations[workout.uuid] = refs
                        }
                    }
                }
                for uuid in result.deletedUUIDs {
                    explicitWorkoutDeletions.append(uuid)
                    deletedSampleIds.append(uuid)
                }
            }
        } catch {
            uncertain.insert(.workouts)
        }

        // Rebuild affected measurement days through the same pairing reducer.
        let measurementDays = Set(changedDays[HealthHistoryGroup.measurements.rawValue] ?? [])
        if !measurementDays.isEmpty {
            for day in measurementDays.sorted().prefix(14) {
                guard let dayStart = HealthHistoryDates.parseDay(day, timeZone: timeZone) else { continue }
                let dayEnd = HealthHistoryDates.addingDays(1, to: dayStart, timeZone: timeZone)
                let (records, _) = try await measurementRecords(
                    start: dayStart.addingTimeInterval(-3600),
                    end: dayEnd.addingTimeInterval(3600),
                    timeZone: timeZone,
                    now: now
                )
                additions.measurements.append(contentsOf: records)
            }
        }

        let uniqueDeleted = Array(Set(deletedSampleIds)).sorted()
        let uniqueRefs = Array(Set(affectedRefs)).sorted {
            if $0.group.rawValue != $1.group.rawValue { return $0.group.rawValue < $1.group.rawValue }
            return $0.key < $1.key
        }
        additions.availability = .full
        additions.sampleBuckets = associations
        return HealthHistoryIncrementalSnapshot(
            anchors: newAnchors,
            additions: additions,
            changedSampleAssociations: associations,
            changedSampleDaysByGroup: changedDays,
            deletedSampleIds: uniqueDeleted,
            explicitWorkoutDeletions: explicitWorkoutDeletions,
            explicitMeasurementDeletions: explicitMeasurementDeletions,
            affectedBucketRefs: uniqueRefs,
            uncertaintyGroups: Array(uncertain).sorted { $0.rawValue < $1.rawValue },
            permissionLost: false
        )
    }

    private func group(for identifier: HKQuantityTypeIdentifier) -> HealthHistoryGroup {
        switch identifier {
        case .stepCount: return .dailyMovement
        case .bodyMass, .bodyFatPercentage, .leanBodyMass, .vo2Max, .heartRateRecoveryOneMinute:
            return .measurements
        case .respiratoryRate, .appleSleepingWristTemperature:
            return .overnightVitals
        default:
            return .measurements
        }
    }

    // MARK: Rebuild affected buckets

    func rebuildBuckets(
        refs: [HealthHistoryBucketRef],
        timeZone: TimeZone,
        now: Date
    ) async throws -> HealthHistoryRebuiltBuckets {
        var rebuilt = HealthHistoryRebuiltBuckets()
        let uniqueRefs = Array(Set(refs))
        for ref in uniqueRefs {
            switch ref.group {
            case .dailyMovement:
                guard let day = HealthHistoryDates.parseDay(ref.key, timeZone: timeZone) else { continue }
                let start = HealthHistoryDates.startOfDay(for: day, timeZone: timeZone)
                let end = HealthHistoryDates.addingDays(1, to: start, timeZone: timeZone)
                let data = try await fetchDailyMovement(
                    start: start,
                    endExclusive: end,
                    startDay: ref.key,
                    endDay: ref.key,
                    timeZone: timeZone,
                    now: now
                )
                if let record = data.dailyMovement.first {
                    rebuilt.records.dailyMovement.append(record)
                } else {
                    rebuilt.deletedRefs.append(ref)
                }
            case .overnightVitals:
                guard let day = HealthHistoryDates.parseDay(ref.key, timeZone: timeZone) else { continue }
                let data = try await fetchOvernightWindow(
                    startDay: ref.key,
                    endDay: ref.key,
                    timeZone: timeZone,
                    now: now
                )
                if let record = data.overnightVitals.first {
                    rebuilt.records.overnightVitals.append(record)
                } else {
                    rebuilt.deletedRefs.append(ref)
                }
            case .measurements:
                guard let day = HealthHistoryDates.parseDay(ref.key, timeZone: timeZone) else { continue }
                let start = HealthHistoryDates.startOfDay(for: day, timeZone: timeZone)
                let end = HealthHistoryDates.addingDays(1, to: start, timeZone: timeZone)
                let (records, _) = try await measurementRecords(
                    start: start.addingTimeInterval(-3600),
                    end: end.addingTimeInterval(3600),
                    timeZone: timeZone,
                    now: now
                )
                rebuilt.records.measurements.append(contentsOf: records)
            case .workouts:
                continue
            }
        }
        return rebuilt
    }
}
