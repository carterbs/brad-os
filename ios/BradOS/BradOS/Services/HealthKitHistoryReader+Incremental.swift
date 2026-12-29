import Foundation
import HealthKit
import BradOSCore

extension HealthKitHistoryReader {

    static let forwardAnchorLimit = 200
    static let maxInitialAnchorPages = 500

    struct AnchorBundle: Codable {
        var anchors: [String: String]
    }

    struct DecodedAnchorBundle {
        let anchors: [String: String]
        let hadBundle: Bool
        let valid: Bool
    }

    struct GroupIncrementalOutcome {
        var bundle: [String: String] = [:]
        var additions = HealthHistoryGroupData()
        var associations: [String: [HealthHistoryBucketRef]] = [:]
        var changedDays: [String: [String]] = [:]
        var deletedSampleIds: [String] = []
        var explicitWorkoutDeletions: [String] = []
        var explicitMeasurementDeletions: [HealthHistoryMeasurementDelete] = []
        var affectedRefs: [HealthHistoryBucketRef] = []
        var uncertain = false
        var hasMore = false
    }

    func decodeAnchorBundle(_ raw: String?) -> DecodedAnchorBundle {
        guard let raw else { return DecodedAnchorBundle(anchors: [:], hadBundle: false, valid: true) }
        guard let data = raw.data(using: .utf8),
              let bundle = try? JSONDecoder().decode(AnchorBundle.self, from: data) else {
            return DecodedAnchorBundle(anchors: [:], hadBundle: true, valid: false)
        }
        return DecodedAnchorBundle(anchors: bundle.anchors, hadBundle: true, valid: true)
    }

    func encodeAnchorBundle(_ anchors: [String: String]) -> String? {
        guard let data = try? JSONEncoder().encode(AnchorBundle(anchors: anchors)) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func trackedTypes(for group: HealthHistoryGroup) -> Bool {
        switch group {
        case .dailyMovement:
            return supports(.stepCount)
        case .measurements:
            return supports(.bodyMass) || supports(.bodyFatPercentage)
                || supports(.leanBodyMass) || supports(.vo2Max)
                || supports(.heartRateRecoveryOneMinute)
        case .overnightVitals:
            return supports(.respiratoryRate) || supports(.appleSleepingWristTemperature)
                || engine.authorizationReadTypes().contains(HKCategoryType(.sleepAnalysis))
        case .workouts:
            return engine.authorizationReadTypes().contains(.workoutType())
        }
    }

    // MARK: Initial anchors (before backfill)

    func establishInitialAnchors(
        timeZone: TimeZone,
        now: Date
    ) async throws -> [String: String] {
        guard isHealthDataAvailable else { return [:] }
        var result: [String: String] = [:]
        for group in HealthHistoryGroup.allCases where trackedTypes(for: group) {
            var bundle: [String: String] = [:]
            switch group {
            case .dailyMovement:
                bundle["stepCount"] = try await initialQuantityAnchor(.stepCount)
            case .measurements:
                let identifiers: [HKQuantityTypeIdentifier] = [
                    .bodyMass, .bodyFatPercentage, .leanBodyMass, .vo2Max,
                    .heartRateRecoveryOneMinute,
                ]
                for identifier in identifiers where supports(identifier) {
                    bundle[identifier.rawValue] = try await initialQuantityAnchor(identifier)
                }
            case .overnightVitals:
                if supports(.respiratoryRate) {
                    bundle["respiratoryRate"] = try await initialQuantityAnchor(.respiratoryRate)
                }
                if supports(.appleSleepingWristTemperature) {
                    bundle["appleSleepingWristTemperature"] = try await initialQuantityAnchor(
                        .appleSleepingWristTemperature
                    )
                }
                if engine.authorizationReadTypes().contains(HKCategoryType(.sleepAnalysis)) {
                    bundle["sleepAnalysis"] = try await initialSleepAnchor()
                }
            case .workouts:
                bundle["workout"] = try await initialWorkoutAnchor()
            }
            if let encoded = encodeAnchorBundle(bundle) {
                result[group.rawValue] = encoded
            }
        }
        return result
    }

    private func initialQuantityAnchor(_ identifier: HKQuantityTypeIdentifier) async throws -> String {
        var anchor: Data?
        for _ in 0..<Self.maxInitialAnchorPages {
            let result = try await engine.fetchAnchoredQuantity(
                identifier: identifier,
                anchorData: anchor,
                limit: Self.forwardAnchorLimit
            )
            anchor = result.newAnchorData
            if !result.reachedLimit { break }
        }
        return anchor?.base64EncodedString() ?? ""
    }

    private func initialSleepAnchor() async throws -> String {
        var anchor: Data?
        for _ in 0..<Self.maxInitialAnchorPages {
            let result = try await engine.fetchAnchoredSleep(
                anchorData: anchor,
                limit: Self.forwardAnchorLimit
            )
            anchor = result.newAnchorData
            if !result.reachedLimit { break }
        }
        return anchor?.base64EncodedString() ?? ""
    }

    private func initialWorkoutAnchor() async throws -> String {
        var anchor: Data?
        for _ in 0..<Self.maxInitialAnchorPages {
            let result = try await engine.fetchAnchoredWorkouts(
                anchorData: anchor,
                limit: Self.forwardAnchorLimit
            )
            anchor = result.newAnchorData
            if !result.reachedLimit { break }
        }
        return anchor?.base64EncodedString() ?? ""
    }

    // MARK: Bounded incremental catch-up
    struct IncrementalAccumulator {
        var additions = HealthHistoryGroupData()
        var associations: [String: [HealthHistoryBucketRef]] = [:]
        var changedDays: [String: [String]] = [:]
        var deletedSampleIds: [String] = []
        var workoutDeletions: [String] = []
        var measurementDeletions: [HealthHistoryMeasurementDelete] = []
        var affectedRefs: [HealthHistoryBucketRef] = []

        mutating func merge(_ outcome: GroupIncrementalOutcome) {
            additions.workouts.append(contentsOf: outcome.additions.workouts)
            additions.measurements.append(contentsOf: outcome.additions.measurements)
            for (key, refs) in outcome.associations {
                associations[key] = refs
            }
            for (group, days) in outcome.changedDays {
                changedDays[group, default: []].append(contentsOf: days)
            }
            deletedSampleIds.append(contentsOf: outcome.deletedSampleIds)
            workoutDeletions.append(contentsOf: outcome.explicitWorkoutDeletions)
            measurementDeletions.append(contentsOf: outcome.explicitMeasurementDeletions)
            affectedRefs.append(contentsOf: outcome.affectedRefs)
        }
    }

    func fetchIncremental(
        anchors: [String: String],
        timeZone: TimeZone,
        now: Date
    ) async throws -> HealthHistoryIncrementalSnapshot {
        guard isHealthDataAvailable else {
            return HealthHistoryIncrementalSnapshot(anchors: anchors, permissionLost: true)
        }
        var newAnchors: [String: String] = [:]
        var accumulator = IncrementalAccumulator()
        var uncertain: [HealthHistoryGroup] = []
        var hasMore = false

        for group in HealthHistoryGroup.allCases where trackedTypes(for: group) {
            let decoded = decodeAnchorBundle(anchors[group.rawValue])
            let outcome = await fetchGroupChanges(
                group: group,
                decoded: decoded,
                timeZone: timeZone,
                now: now
            )
            accumulator.merge(outcome)
            hasMore = hasMore || outcome.hasMore
            if outcome.uncertain {
                uncertain.append(group)
            } else if let encoded = encodeAnchorBundle(outcome.bundle) {
                newAnchors[group.rawValue] = encoded
            }
        }
        var additions = accumulator.additions
        additions.availability = .full
        additions.sampleBuckets = accumulator.associations
        return HealthHistoryIncrementalSnapshot(
            anchors: newAnchors,
            additions: additions,
            changedSampleAssociations: accumulator.associations,
            changedSampleDaysByGroup: accumulator.changedDays,
            deletedSampleIds: Array(Set(accumulator.deletedSampleIds)).sorted(),
            explicitWorkoutDeletions: accumulator.workoutDeletions,
            explicitMeasurementDeletions: accumulator.measurementDeletions,
            affectedBucketRefs: Array(Set(accumulator.affectedRefs)),
            uncertaintyGroups: uncertain,
            permissionLost: false,
            hasMoreChanges: hasMore
        )
    }

    private func fetchGroupChanges(
        group: HealthHistoryGroup,
        decoded: DecodedAnchorBundle,
        timeZone: TimeZone,
        now: Date
    ) async -> GroupIncrementalOutcome {
        var outcome = GroupIncrementalOutcome()
        outcome.bundle = decoded.anchors
        let processChanges = decoded.hadBundle
        do {
            switch group {
            case .dailyMovement:
                try await fetchStepChanges(
                    outcome: &outcome,
                    processChanges: processChanges,
                    timeZone: timeZone
                )
            case .measurements:
                try await fetchMeasurementChanges(
                    outcome: &outcome,
                    processChanges: processChanges,
                    timeZone: timeZone,
                    now: now
                )
            case .overnightVitals:
                try await fetchOvernightChanges(
                    outcome: &outcome,
                    processChanges: processChanges,
                    timeZone: timeZone
                )
            case .workouts:
                try await fetchWorkoutChanges(
                    outcome: &outcome,
                    processChanges: processChanges,
                    timeZone: timeZone,
                    now: now
                )
            }
        } catch {
            outcome.uncertain = true
        }
        return outcome
    }

    private func fetchStepChanges(
        outcome: inout GroupIncrementalOutcome,
        processChanges: Bool,
        timeZone: TimeZone
    ) async throws {
        guard supports(.stepCount) else { return }
        let result = try await engine.fetchAnchoredQuantity(
            identifier: .stepCount,
            anchorData: anchorData(outcome.bundle["stepCount"]),
            limit: Self.forwardAnchorLimit
        )
        outcome.hasMore = outcome.hasMore || result.reachedLimit
        outcome.bundle["stepCount"] = result.newAnchorData?.base64EncodedString() ?? ""
        guard processChanges else { return }
        for sample in result.additions {
            let day = HealthHistoryDates.dayString(from: sample.start, timeZone: timeZone)
            let ref = HealthHistoryBucketRef(group: .dailyMovement, key: day)
            outcome.associations[sample.uuid] = [ref]
            outcome.affectedRefs.append(ref)
            outcome.changedDays[HealthHistoryGroup.dailyMovement.rawValue, default: []].append(day)
        }
        outcome.deletedSampleIds.append(contentsOf: result.deletedUUIDs)
    }

    private func fetchMeasurementChanges(
        outcome: inout GroupIncrementalOutcome,
        processChanges: Bool,
        timeZone: TimeZone,
        now: Date
    ) async throws {
        let identifiers: [HKQuantityTypeIdentifier] = [
            .bodyMass, .bodyFatPercentage, .leanBodyMass, .vo2Max,
            .heartRateRecoveryOneMinute,
        ]
        var changedDays = Set<String>()
        for identifier in identifiers where supports(identifier) {
            let result = try await engine.fetchAnchoredQuantity(
                identifier: identifier,
                anchorData: anchorData(outcome.bundle[identifier.rawValue]),
                limit: Self.forwardAnchorLimit
            )
            outcome.hasMore = outcome.hasMore || result.reachedLimit
            outcome.bundle[identifier.rawValue] = result.newAnchorData?.base64EncodedString() ?? ""
            guard processChanges else { continue }
            processMeasurementType(
                identifier: identifier,
                result: result,
                outcome: &outcome,
                changedDays: &changedDays,
                timeZone: timeZone
            )
        }
        if processChanges && !changedDays.isEmpty {
            outcome.additions.measurements = try await measurementRecordsForDays(
                changedDays,
                timeZone: timeZone,
                now: now
            )
        }
    }

    private func processMeasurementType(
        identifier: HKQuantityTypeIdentifier,
        result: HealthAnchoredQuantityResult,
        outcome: inout GroupIncrementalOutcome,
        changedDays: inout Set<String>,
        timeZone: TimeZone
    ) {
        let recordType = measurementType(for: identifier)
        for sample in result.additions {
            let day = HealthHistoryDates.dayString(from: sample.start, timeZone: timeZone)
            outcome.associations[sample.uuid] = [
                HealthHistoryBucketRef(group: .measurements, key: day)
            ]
            changedDays.insert(day)
        }
        for uuid in result.deletedUUIDs {
            outcome.deletedSampleIds.append(uuid)
            if let recordType {
                outcome.explicitMeasurementDeletions.append(
                    HealthHistoryMeasurementDelete(recordType: recordType, sampleId: uuid)
                )
            }
        }
    }

    private func measurementType(
        for identifier: HKQuantityTypeIdentifier
    ) -> DiscreteMeasurementType? {
        switch identifier {
        case .bodyFatPercentage: return .bodyFatPercentage
        case .leanBodyMass: return .leanBodyMassKg
        case .vo2Max: return .vo2Max
        case .heartRateRecoveryOneMinute: return .heartRateRecoveryOneMinute
        default: return nil
        }
    }

    private func measurementRecordsForDays(
        _ days: Set<String>,
        timeZone: TimeZone,
        now: Date
    ) async throws -> [DiscreteMeasurementRecord] {
        var byId: [String: DiscreteMeasurementRecord] = [:]
        for day in days.sorted().prefix(14) {
            guard let dayStart = HealthHistoryDates.parseDay(day, timeZone: timeZone) else { continue }
            let dayEnd = HealthHistoryDates.addingDays(1, to: dayStart, timeZone: timeZone)
            let (records, _) = try await measurementRecords(
                start: dayStart.addingTimeInterval(-3600),
                end: dayEnd.addingTimeInterval(3600),
                timeZone: timeZone,
                now: now
            )
            for record in records {
                byId[record.id] = record
            }
        }
        return byId.values.sorted {
            if $0.startAt != $1.startAt { return $0.startAt < $1.startAt }
            return $0.id < $1.id
        }
    }

    private func fetchOvernightChanges(
        outcome: inout GroupIncrementalOutcome,
        processChanges: Bool,
        timeZone: TimeZone
    ) async throws {
        let identifiers: [HKQuantityTypeIdentifier] = [
            .respiratoryRate, .appleSleepingWristTemperature,
        ]
        for identifier in identifiers where supports(identifier) {
            let result = try await engine.fetchAnchoredQuantity(
                identifier: identifier,
                anchorData: anchorData(outcome.bundle[identifier.rawValue]),
                limit: Self.forwardAnchorLimit
            )
            outcome.hasMore = outcome.hasMore || result.reachedLimit
            outcome.bundle[identifier.rawValue] = result.newAnchorData?.base64EncodedString() ?? ""
            guard processChanges else { continue }
            processOvernightQuantity(result, outcome: &outcome, timeZone: timeZone)
        }
        if engine.authorizationReadTypes().contains(HKCategoryType(.sleepAnalysis)) {
            let sleepResult = try await engine.fetchAnchoredSleep(
                anchorData: anchorData(outcome.bundle["sleepAnalysis"]),
                limit: Self.forwardAnchorLimit
            )
            outcome.hasMore = outcome.hasMore || sleepResult.reachedLimit
            outcome.bundle["sleepAnalysis"] = sleepResult.newAnchorData?.base64EncodedString() ?? ""
            if processChanges {
                processSleepChanges(sleepResult, outcome: &outcome, timeZone: timeZone)
            }
        }
    }

    private func processOvernightQuantity(
        _ result: HealthAnchoredQuantityResult,
        outcome: inout GroupIncrementalOutcome,
        timeZone: TimeZone
    ) {
        for sample in result.additions {
            let wakeDay = overnightQuantityWakeDay(for: sample, timeZone: timeZone)
            let ref = HealthHistoryBucketRef(group: .overnightVitals, key: wakeDay)
            outcome.associations[sample.uuid] = [ref]
            outcome.affectedRefs.append(ref)
            outcome.changedDays[HealthHistoryGroup.overnightVitals.rawValue, default: []].append(wakeDay)
        }
        outcome.deletedSampleIds.append(contentsOf: result.deletedUUIDs)
    }

    private func processSleepChanges(
        _ result: HealthAnchoredSleepResult,
        outcome: inout GroupIncrementalOutcome,
        timeZone: TimeZone
    ) {
        for sample in result.additions {
            let wakeDay = wakeDayString(for: sample.start, timeZone: timeZone)
            let ref = HealthHistoryBucketRef(group: .overnightVitals, key: wakeDay)
            outcome.associations[sample.uuid] = [ref]
            outcome.affectedRefs.append(ref)
            outcome.changedDays[HealthHistoryGroup.overnightVitals.rawValue, default: []].append(wakeDay)
        }
        outcome.deletedSampleIds.append(contentsOf: result.deletedUUIDs)
    }

    private func fetchWorkoutChanges(
        outcome: inout GroupIncrementalOutcome,
        processChanges: Bool,
        timeZone: TimeZone,
        now: Date
    ) async throws {
        guard engine.authorizationReadTypes().contains(.workoutType()) else { return }
        let result = try await engine.fetchAnchoredWorkouts(
            anchorData: anchorData(outcome.bundle["workout"]),
            limit: Self.forwardAnchorLimit
        )
        outcome.hasMore = outcome.hasMore || result.reachedLimit
        outcome.bundle["workout"] = result.newAnchorData?.base64EncodedString() ?? ""
        guard processChanges else { return }
        for workout in result.additions {
            processAddedWorkout(workout, outcome: &outcome, timeZone: timeZone, now: now)
        }
        outcome.explicitWorkoutDeletions.append(contentsOf: result.deletedUUIDs)
        outcome.deletedSampleIds.append(contentsOf: result.deletedUUIDs)
    }

    private func processAddedWorkout(
        _ workout: HealthWorkoutValue,
        outcome: inout GroupIncrementalOutcome,
        timeZone: TimeZone,
        now: Date
    ) {
        outcome.additions.workouts.append(makeWorkoutRecord(workout, now: now))
        let day = HealthHistoryDates.dayString(from: workout.start, timeZone: timeZone)
        outcome.changedDays[HealthHistoryGroup.workouts.rawValue, default: []].append(day)
        guard workout.activityType == .walking else { return }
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
            outcome.affectedRefs.append(ref)
            outcome.changedDays[HealthHistoryGroup.dailyMovement.rawValue, default: []].append(dayKey)
        }
        if !refs.isEmpty {
            outcome.associations[workout.uuid] = refs
        }
    }

    private func anchorData(_ base64: String?) -> Data? {
        guard let base64, !base64.isEmpty else { return nil }
        return Data(base64Encoded: base64)
    }
}
