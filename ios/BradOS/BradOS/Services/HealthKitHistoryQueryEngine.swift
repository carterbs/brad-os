import Foundation
import HealthKit
import BradOSCore

// MARK: - Query seam value types

struct HealthStepDayValue: Sendable {
    let dayStart: Date
    let steps: Double
}

struct HealthQuantitySampleValue: Sendable {
    let uuid: String
    let identifier: String
    let start: Date
    let end: Date
    let value: Double
    let sourceName: String
    let sourceBundle: String?
    let externalWorkoutId: String?
    let vo2MaxMethod: String?
    let deviceRevision: String?
}

struct HealthWorkoutValue: Sendable {
    let uuid: String
    let activityType: WorkoutActivityType
    let start: Date
    let end: Date
    let duration: TimeInterval
    let distanceMeters: Double?
    let environment: WorkoutEnvironment
    let sourceName: String
    let sourceBundle: String?
    let externalId: String?
    let pauses: [MovementInterval]
}

struct HealthSleepValue: Sendable {
    let uuid: String
    let start: Date
    let end: Date
    let kind: SleepSegmentKind
    let sourceName: String
    let sourceBundle: String?
}

struct HealthAnchoredQuantityResult: Sendable {
    let additions: [HealthQuantitySampleValue]
    let deletedUUIDs: [String]
    let newAnchorData: Data?
    let reachedLimit: Bool
}

struct HealthAnchoredSleepResult: Sendable {
    let additions: [HealthSleepValue]
    let deletedUUIDs: [String]
    let newAnchorData: Data?
    let reachedLimit: Bool
}

struct HealthAnchoredWorkoutResult: Sendable {
    let additions: [HealthWorkoutValue]
    let deletedUUIDs: [String]
    let newAnchorData: Data?
    let reachedLimit: Bool
}

// MARK: - Injectable query seam

protocol HealthKitHistoryQuerying: AnyObject, Sendable {
    func authorizationReadTypes() -> Set<HKObjectType>
    func requestAuthorization(readTypes: Set<HKObjectType>) async throws
    func earliestPermittedSampleDate() -> Date
    func earliestSampleDate(for group: HealthHistoryGroup, notBefore: Date) async -> Date?
    func fetchStepStatistics(start: Date, end: Date, timeZone: TimeZone) async throws -> [HealthStepDayValue]
    func fetchQuantitySamples(
        identifier: HKQuantityTypeIdentifier,
        start: Date,
        end: Date
    ) async throws -> [HealthQuantitySampleValue]
    func fetchWorkouts(start: Date, end: Date) async throws -> [HealthWorkoutValue]
    func fetchSleepSamples(start: Date, end: Date) async throws -> [HealthSleepValue]
    func fetchAnchoredQuantity(
        identifier: HKQuantityTypeIdentifier,
        anchorData: Data?,
        limit: Int
    ) async throws -> HealthAnchoredQuantityResult
    func fetchAnchoredSleep(
        anchorData: Data?,
        limit: Int
    ) async throws -> HealthAnchoredSleepResult
    func fetchAnchoredWorkouts(
        anchorData: Data?,
        limit: Int
    ) async throws -> HealthAnchoredWorkoutResult
}

// MARK: - Default HealthKit implementation

final class HealthKitHistoryQueryEngine: HealthKitHistoryQuerying, @unchecked Sendable {
    private let healthStore: HKHealthStore

    init(healthStore: HKHealthStore) {
        self.healthStore = healthStore
    }

    private static let quantityIdentifiers: [HKQuantityTypeIdentifier] = [
        .stepCount,
        .bodyMass,
        .bodyFatPercentage,
        .leanBodyMass,
        .vo2Max,
        .heartRateRecoveryOneMinute,
        .respiratoryRate,
        .appleSleepingWristTemperature,
    ]

    func authorizationReadTypes() -> Set<HKObjectType> {
        var types: Set<HKObjectType> = [HKObjectType.workoutType(), HKCategoryType(.sleepAnalysis)]
        for identifier in Self.quantityIdentifiers {
            if let type = HKQuantityType.quantityType(forIdentifier: identifier) {
                types.insert(type)
            }
        }
        return types
    }

    func requestAuthorization(readTypes: Set<HKObjectType>) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            healthStore.requestAuthorization(toShare: [], read: readTypes) { success, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: HealthKitError.noData)
                }
            }
        }
    }

    func earliestPermittedSampleDate() -> Date {
        healthStore.earliestPermittedSampleDate()
    }

    func earliestSampleDate(for group: HealthHistoryGroup, notBefore: Date) async -> Date? {
        var dates: [Date] = []
        let predicate = HKQuery.predicateForSamples(withStart: notBefore, end: nil, options: [])
        let quantityIdentifiers: [HKQuantityTypeIdentifier]
        switch group {
        case .dailyMovement:
            quantityIdentifiers = [.stepCount]
        case .workouts:
            quantityIdentifiers = []
        case .measurements:
            quantityIdentifiers = [.bodyFatPercentage, .leanBodyMass, .vo2Max, .heartRateRecoveryOneMinute]
        case .overnightVitals:
            quantityIdentifiers = [.respiratoryRate, .appleSleepingWristTemperature]
        }
        for identifier in quantityIdentifiers {
            guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else { continue }
            if let date = await Self.earliestSampleDate(sampleType: type, predicate: predicate, store: healthStore) {
                dates.append(date)
            }
        }
        if group == .workouts || group == .dailyMovement {
            if let date = await Self.earliestSampleDate(sampleType: .workoutType(), predicate: predicate, store: healthStore) {
                dates.append(date)
            }
        }
        if group == .overnightVitals,
           let date = await Self.earliestSampleDate(
               sampleType: HKCategoryType(.sleepAnalysis),
               predicate: predicate,
               store: healthStore
           ) {
            dates.append(date)
        }
        return dates.min()
    }

    private static func earliestSampleDate(
        sampleType: HKSampleType,
        predicate: NSPredicate,
        store: HKHealthStore
    ) async -> Date? {
        await withCheckedContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: sampleType,
                predicate: predicate,
                limit: 1,
                sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
            ) { _, samples, _ in
                continuation.resume(returning: samples?.first?.startDate)
            }
            store.execute(query)
        }
    }

    func fetchStepStatistics(
        start: Date,
        end: Date,
        timeZone: TimeZone
    ) async throws -> [HealthStepDayValue] {
        guard let stepType = HKQuantityType.quantityType(forIdentifier: .stepCount) else {
            return []
        }
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        let anchor = calendar.startOfDay(for: start)
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [.strictStartDate])
        let query = HKStatisticsCollectionQuery(
            quantityType: stepType,
            quantitySamplePredicate: predicate,
            options: .cumulativeSum,
            anchorDate: anchor,
            intervalComponents: DateComponents(day: 1)
        )
        return try await withCheckedThrowingContinuation { continuation in
            query.initialResultsHandler = { _, collection, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let collection else {
                    continuation.resume(returning: [])
                    return
                }
                var values: [HealthStepDayValue] = []
                collection.enumerateStatistics(from: start, to: end) { statistics, _ in
                    if let sum = statistics.sumQuantity() {
                        let steps = sum.doubleValue(for: HKUnit.count())
                        if steps.isFinite {
                            values.append(HealthStepDayValue(dayStart: statistics.startDate, steps: steps))
                        }
                    }
                }
                continuation.resume(returning: values)
            }
            healthStore.execute(query)
        }
    }

    func fetchQuantitySamples(
        identifier: HKQuantityTypeIdentifier,
        start: Date,
        end: Date
    ) async throws -> [HealthQuantitySampleValue] {
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else {
            return []
        }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
        let samples: [HKQuantitySample] = try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: type,
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
            ) { _, samples, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                continuation.resume(returning: samples as? [HKQuantitySample] ?? [])
            }
            healthStore.execute(query)
        }
        return samples.compactMap { Self.quantitySampleValue($0, identifier: identifier) }
    }

    func fetchWorkouts(start: Date, end: Date) async throws -> [HealthWorkoutValue] {
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
        let workouts: [HKWorkout] = try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: .workoutType(),
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
            ) { _, samples, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                continuation.resume(returning: samples as? [HKWorkout] ?? [])
            }
            healthStore.execute(query)
        }
        return workouts.map(Self.workoutValue)
    }

    func fetchSleepSamples(start: Date, end: Date) async throws -> [HealthSleepValue] {
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
        let samples: [HKCategorySample] = try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: HKCategoryType(.sleepAnalysis),
                predicate: predicate,
                limit: HKObjectQueryNoLimit,
                sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
            ) { _, samples, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                continuation.resume(returning: samples as? [HKCategorySample] ?? [])
            }
            healthStore.execute(query)
        }
        return samples.compactMap(Self.sleepValue)
    }

    func fetchAnchoredQuantity(
        identifier: HKQuantityTypeIdentifier,
        anchorData: Data?,
        limit: Int
    ) async throws -> HealthAnchoredQuantityResult {
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else {
            return HealthAnchoredQuantityResult(
                additions: [],
                deletedUUIDs: [],
                newAnchorData: anchorData,
                reachedLimit: false
            )
        }
        let anchor = Self.decodeAnchor(anchorData)
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKAnchoredObjectQuery(
                type: type,
                predicate: nil,
                anchor: anchor,
                limit: limit
            ) { _, samples, deleted, newAnchor, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                let additions = (samples as? [HKQuantitySample] ?? []).compactMap {
                    Self.quantitySampleValue($0, identifier: identifier)
                }
                let deletedUUIDs = (deleted ?? []).map(\.uuid.uuidString)
                continuation.resume(
                    returning: HealthAnchoredQuantityResult(
                        additions: additions,
                        deletedUUIDs: deletedUUIDs,
                        newAnchorData: Self.encodeAnchor(newAnchor),
                        reachedLimit: additions.count + deletedUUIDs.count >= limit
                    )
                )
            }
            healthStore.execute(query)
        }
    }

    func fetchAnchoredSleep(
        anchorData: Data?,
        limit: Int
    ) async throws -> HealthAnchoredSleepResult {
        let anchor = Self.decodeAnchor(anchorData)
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKAnchoredObjectQuery(
                type: HKCategoryType(.sleepAnalysis),
                predicate: nil,
                anchor: anchor,
                limit: limit
            ) { _, samples, deleted, newAnchor, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                let additions = (samples as? [HKCategorySample] ?? []).compactMap(Self.sleepValue)
                let deletedUUIDs = (deleted ?? []).map(\.uuid.uuidString)
                continuation.resume(
                    returning: HealthAnchoredSleepResult(
                        additions: additions,
                        deletedUUIDs: deletedUUIDs,
                        newAnchorData: Self.encodeAnchor(newAnchor),
                        reachedLimit: additions.count + deletedUUIDs.count >= limit
                    )
                )
            }
            healthStore.execute(query)
        }
    }

    func fetchAnchoredWorkouts(
        anchorData: Data?,
        limit: Int
    ) async throws -> HealthAnchoredWorkoutResult {
        let anchor = Self.decodeAnchor(anchorData)
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKAnchoredObjectQuery(
                type: .workoutType(),
                predicate: nil,
                anchor: anchor,
                limit: limit
            ) { _, samples, deleted, newAnchor, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                let additions = (samples as? [HKWorkout] ?? []).map(Self.workoutValue)
                let deletedUUIDs = (deleted ?? []).map(\.uuid.uuidString)
                continuation.resume(
                    returning: HealthAnchoredWorkoutResult(
                        additions: additions,
                        deletedUUIDs: deletedUUIDs,
                        newAnchorData: Self.encodeAnchor(newAnchor),
                        reachedLimit: additions.count + deletedUUIDs.count >= limit
                    )
                )
            }
            healthStore.execute(query)
        }
    }

    // MARK: Conversion helpers

    private static func decodeAnchor(_ data: Data?) -> HKQueryAnchor? {
        guard let data else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
    }

    private static func encodeAnchor(_ anchor: HKQueryAnchor?) -> Data? {
        guard let anchor else { return nil }
        if let secure = try? NSKeyedArchiver.archivedData(
            withRootObject: anchor,
            requiringSecureCoding: true
        ) {
            return secure
        }
        return try? NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: false)
    }

    private static func canonicalUnit(for identifier: HKQuantityTypeIdentifier) -> HKUnit? {
        switch identifier {
        case .stepCount:
            return HKUnit.count()
        case .bodyMass, .leanBodyMass:
            return HKUnit.gramUnit(with: .kilo)
        case .bodyFatPercentage:
            return HKUnit.percent()
        case .vo2Max:
            return HKUnit.literUnit(with: .milli).unitDivided(
                by: HKUnit.gramUnit(with: .kilo).unitMultiplied(by: HKUnit.minute())
            )
        case .heartRateRecoveryOneMinute, .respiratoryRate:
            return HKUnit.count().unitDivided(by: HKUnit.minute())
        case .appleSleepingWristTemperature:
            return HKUnit.degreeCelsius()
        default:
            return nil
        }
    }

    private static func quantitySampleValue(
        _ sample: HKQuantitySample,
        identifier: HKQuantityTypeIdentifier
    ) -> HealthQuantitySampleValue? {
        guard let unit = canonicalUnit(for: identifier) else { return nil }
        var value = sample.quantity.doubleValue(for: unit)
        if identifier == .bodyFatPercentage && value <= 1.0 {
            value *= 100
        }
        guard value.isFinite else { return nil }
        let metadata = sample.metadata
        var externalWorkoutId: String?
        for key in ["HKMetadataKeyWorkoutUUID", "HKMetadataKeyAssociatedWorkoutUUID", "workoutUUID"] {
            if let uuid = metadata?[key] as? String, UUID(uuidString: uuid) != nil {
                externalWorkoutId = uuid
                break
            }
        }
        var vo2MaxMethod: String?
        if identifier == .vo2Max,
           let method = metadata?["HKMetadataKeyVO2MaxTestType"] {
            if let string = method as? String {
                vo2MaxMethod = String(string.prefix(128))
            } else if let number = method as? NSNumber {
                vo2MaxMethod = number.stringValue
            }
        }
        return HealthQuantitySampleValue(
            uuid: sample.uuid.uuidString,
            identifier: identifier.rawValue,
            start: sample.startDate,
            end: sample.endDate,
            value: value,
            sourceName: sample.sourceRevision.source.name,
            sourceBundle: sample.sourceRevision.source.bundleIdentifier,
            externalWorkoutId: externalWorkoutId,
            vo2MaxMethod: vo2MaxMethod,
            deviceRevision: identifier == .appleSleepingWristTemperature
                ? ((sample.sourceRevision.productType ?? "").isEmpty
                    ? nil
                    : sample.sourceRevision.productType)
                : nil
        )
    }

    private static func sleepValue(_ sample: HKCategorySample) -> HealthSleepValue? {
        guard let category = HKCategoryValueSleepAnalysis(rawValue: sample.value) else {
            return nil
        }
        let kind: SleepSegmentKind
        switch category {
        case .inBed:
            kind = .inBed
        case .awake:
            kind = .awake
        case .asleepCore, .asleepDeep, .asleepREM, .asleepUnspecified:
            kind = .asleep
        @unknown default:
            kind = .asleep
        }
        return HealthSleepValue(
            uuid: sample.uuid.uuidString,
            start: sample.startDate,
            end: sample.endDate,
            kind: kind,
            sourceName: sample.sourceRevision.source.name,
            sourceBundle: sample.sourceRevision.source.bundleIdentifier
        )
    }

    private static func workoutValue(_ workout: HKWorkout) -> HealthWorkoutValue {
        let activityType: WorkoutActivityType
        switch workout.workoutActivityType {
        case .walking: activityType = .walking
        case .hiking: activityType = .hiking
        case .running: activityType = .running
        case .cycling: activityType = .cycling
        case .swimming: activityType = .swimming
        case .traditionalStrengthTraining, .functionalStrengthTraining: activityType = .strength
        case .yoga: activityType = .yoga
        default: activityType = .other
        }
        let environment: WorkoutEnvironment
        if let indoor = workout.metadata?[HKMetadataKeyIndoorWorkout] as? Bool {
            environment = indoor ? .indoor : .outdoor
        } else if let indoorNumber = workout.metadata?[HKMetadataKeyIndoorWorkout] as? NSNumber {
            environment = indoorNumber.boolValue ? .indoor : .outdoor
        } else {
            environment = .unknown
        }
        let distanceTypes: [HKQuantityTypeIdentifier] = [
            .distanceWalkingRunning, .distanceCycling, .distanceSwimming,
        ]
        var distanceMeters: Double?
        for identifier in distanceTypes {
            guard let type = HKQuantityType.quantityType(forIdentifier: identifier),
                  let stats = workout.statistics(for: type),
                  let quantity = stats.sumQuantity() else { continue }
            let meters = quantity.doubleValue(for: HKUnit.meter())
            if meters.isFinite, meters > 0 {
                distanceMeters = meters
                break
            }
        }
        let pauses = workoutPauses(workout)
        let externalId: String?
        if let raw = workout.metadata?[HKMetadataKeyExternalUUID] as? String,
           raw.count >= 1, raw.count <= 128,
           raw.range(of: "^[A-Za-z0-9._:-]+$", options: .regularExpression) != nil {
            externalId = raw
        } else {
            externalId = nil
        }
        return HealthWorkoutValue(
            uuid: workout.uuid.uuidString,
            activityType: activityType,
            start: workout.startDate,
            end: workout.endDate,
            duration: max(0, workout.duration),
            distanceMeters: distanceMeters,
            environment: environment,
            sourceName: workout.sourceRevision.source.name,
            sourceBundle: workout.sourceRevision.source.bundleIdentifier,
            externalId: externalId,
            pauses: pauses
        )
    }

    private static func workoutPauses(_ workout: HKWorkout) -> [MovementInterval] {
        let events = workout.workoutEvents?.sorted {
            $0.dateInterval.start < $1.dateInterval.start
        } ?? []
        var intervals: [MovementInterval] = []
        var pauseStart: Date?
        for event in events {
            switch event.type {
            case .pause:
                if pauseStart == nil { pauseStart = event.dateInterval.start }
            case .resume:
                if let start = pauseStart {
                    intervals.append(MovementInterval(start: start, end: event.dateInterval.start))
                    pauseStart = nil
                }
            default:
                break
            }
        }
        if let start = pauseStart {
            intervals.append(MovementInterval(start: start, end: workout.endDate))
        }
        return intervals
    }
}
