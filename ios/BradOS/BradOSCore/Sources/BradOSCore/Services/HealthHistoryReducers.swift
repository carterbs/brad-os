import CryptoKit
import Foundation

// MARK: - Shared reducer constants

public enum HealthHistoryReducerVersion {
    public static let current = "health-history-v1"
}

public func healthHistoryStableUUID(_ seed: String) -> String {
    let digest = SHA256.hash(data: Data(seed.utf8))
    var bytes = Array(digest.prefix(16))
    // Set RFC 4122 variant and version 5-style bits for a stable UUID string.
    bytes[6] = (bytes[6] & 0x0F) | 0x50
    bytes[8] = (bytes[8] & 0x3F) | 0x80
    let hex = bytes.map { String(format: "%02x", $0) }.joined()
    let groups = [
        hex.prefix(8),
        hex.dropFirst(8).prefix(4),
        hex.dropFirst(12).prefix(4),
        hex.dropFirst(16).prefix(4),
        hex.dropFirst(20).prefix(12),
    ].map(String.init)
    return groups.joined(separator: "-")
}

// MARK: - Movement reducer

public struct MovementInterval: Hashable, Sendable {
    public let start: Date
    public let end: Date

    public init(start: Date, end: Date) {
        self.start = start
        self.end = end
    }
}

public struct MovementWorkoutInput: Hashable, Sendable {
    public let start: Date
    public let end: Date
    public let activeDurationSeconds: Double
    public let pausedIntervals: [MovementInterval]

    public init(
        start: Date,
        end: Date,
        activeDurationSeconds: Double,
        pausedIntervals: [MovementInterval] = []
    ) {
        self.start = start
        self.end = end
        self.activeDurationSeconds = activeDurationSeconds
        self.pausedIntervals = pausedIntervals
    }
}

public struct MovementDayInput: Hashable, Sendable {
    public let date: String
    public let mergedSteps: Int?
    public let walkingMinutes: Double?
    public let coverage: HealthCoverageState
    public let hasStepSamples: Bool

    public init(
        date: String,
        mergedSteps: Int?,
        walkingMinutes: Double?,
        coverage: HealthCoverageState,
        hasStepSamples: Bool = true
    ) {
        self.date = date
        self.mergedSteps = mergedSteps
        self.walkingMinutes = walkingMinutes
        self.coverage = coverage
        self.hasStepSamples = hasStepSamples
    }
}

public enum HealthHistoryMovementReducer {
    /// Remove pause intervals from the wall-clock window, then allocate reported
    /// active duration proportionally across each local calendar day.
    ///
    /// When no pause events exist, the full wall-clock window is scaled to the
    /// reported active duration (documented fallback allocation rule). Every
    /// second is attributed to exactly one local day, including across DST and
    /// midnight.
    public static func walkingMinutesByDay(
        workout: MovementWorkoutInput,
        timeZone: TimeZone
    ) -> [String: Double] {
        let wallStart = min(workout.start, workout.end)
        let wallEnd = max(workout.start, workout.end)
        guard wallEnd > wallStart else { return [:] }

        let pauses = workout.pausedIntervals
            .map { MovementInterval(start: max(min($0.start, $0.end), wallStart), end: min(max($0.start, $0.end), wallEnd)) }
            .filter { $0.end > $0.start }
            .sorted { $0.start < $1.start }
        let activeIntervals = subtractPauses(
            from: MovementInterval(start: wallStart, end: wallEnd),
            pauses: pauses
        )
        let activeWallSeconds = activeIntervals.reduce(0.0) { $0 + $1.end.timeIntervalSince($1.start) }
        guard activeWallSeconds > 0 else { return [:] }

        let reportedActive = workout.activeDurationSeconds > 0
            ? min(workout.activeDurationSeconds, activeWallSeconds)
            : activeWallSeconds
        let scale = reportedActive / activeWallSeconds

        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        var minutesByDay: [String: Double] = [:]
        for interval in activeIntervals {
            var cursor = interval.start
            while cursor < interval.end {
                let dayStart = calendar.startOfDay(for: cursor)
                let nextDay = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)
                let segmentEnd = min(interval.end, nextDay > cursor ? nextDay : interval.end)
                let seconds = segmentEnd.timeIntervalSince(cursor)
                if seconds > 0 {
                    let key = HealthHistoryDates.dayString(from: cursor, timeZone: timeZone)
                    minutesByDay[key, default: 0] += seconds * scale / 60.0
                }
                cursor = segmentEnd
            }
        }
        return minutesByDay
    }

    private static func subtractPauses(
        from interval: MovementInterval,
        pauses: [MovementInterval]
    ) -> [MovementInterval] {
        var result: [MovementInterval] = []
        var cursor = interval.start
        for pause in pauses {
            if pause.start > cursor {
                result.append(MovementInterval(start: cursor, end: min(pause.start, interval.end)))
            }
            cursor = max(cursor, pause.end)
            if cursor >= interval.end { break }
        }
        if cursor < interval.end {
            result.append(MovementInterval(start: cursor, end: interval.end))
        }
        return result.filter { $0.end > $0.start }
    }

    /// Merge walking minutes from multiple workouts (each allocated once).
    public static func dailyWalkingMinutes(
        workouts: [MovementWorkoutInput],
        timeZone: TimeZone
    ) -> [String: Double] {
        var totals: [String: Double] = [:]
        for workout in workouts {
            for (day, minutes) in walkingMinutesByDay(workout: workout, timeZone: timeZone) {
                totals[day, default: 0] += minutes
            }
        }
        return totals
    }

    public static func buildRecords(
        days: [MovementDayInput],
        timeZone: TimeZone,
        computedAt: Date,
        reducerVersion: String = HealthHistoryReducerVersion.current
    ) -> [DailyMovementRecord] {
        let zoneName = timeZone.identifier
        let computed = HealthHistoryDates.instantString(from: computedAt)
        return days
            .filter { $0.hasStepSamples || $0.walkingMinutes != nil }
            .sorted { $0.date < $1.date }
            .map { day in
                DailyMovementRecord(
                    date: day.date,
                    reportingTimeZone: zoneName,
                    steps: day.mergedSteps,
                    walkingMinutes: day.walkingMinutes,
                    coverage: day.coverage,
                    reducerVersion: reducerVersion,
                    computedAt: computed
                )
            }
    }
}

// MARK: - Body composition reducer

public struct WeightSampleInput: Hashable, Sendable {
    public let sampleId: String
    public let date: Date
    public let weightKg: Double
    public let sourceName: String
    public let sourceBundle: String?
    public let correlationId: String?

    public init(
        sampleId: String,
        date: Date,
        weightKg: Double,
        sourceName: String,
        sourceBundle: String? = nil,
        correlationId: String? = nil
    ) {
        self.sampleId = sampleId
        self.date = date
        self.weightKg = weightKg
        self.sourceName = sourceName
        self.sourceBundle = sourceBundle
        self.correlationId = correlationId
    }
}

public struct BodyFatSampleInput: Hashable, Sendable {
    public let sampleId: String
    public let date: Date
    public let fatPercentagePoints: Double
    public let sourceName: String
    public let sourceBundle: String?
    public let correlationId: String?

    public init(
        sampleId: String,
        date: Date,
        fatPercentagePoints: Double,
        sourceName: String,
        sourceBundle: String? = nil,
        correlationId: String? = nil
    ) {
        self.sampleId = sampleId
        self.date = date
        self.fatPercentagePoints = fatPercentagePoints
        self.sourceName = sourceName
        self.sourceBundle = sourceBundle
        self.correlationId = correlationId
    }
}

public struct LeanMassSampleInput: Hashable, Sendable {
    public let sampleId: String
    public let date: Date
    public let leanMassKg: Double
    public let sourceName: String
    public let sourceBundle: String?
    public let correlationId: String?

    public init(
        sampleId: String,
        date: Date,
        leanMassKg: Double,
        sourceName: String,
        sourceBundle: String? = nil,
        correlationId: String? = nil
    ) {
        self.sampleId = sampleId
        self.date = date
        self.leanMassKg = leanMassKg
        self.sourceName = sourceName
        self.sourceBundle = sourceBundle
        self.correlationId = correlationId
    }
}

public struct BodyCompositionReduction: Sendable {
    public let bodyFatRecords: [DiscreteMeasurementRecord]
    public let leanMassRecords: [DiscreteMeasurementRecord]

    public var allRecords: [DiscreteMeasurementRecord] {
        (bodyFatRecords + leanMassRecords).sorted {
            if $0.startAt != $1.startAt { return $0.startAt < $1.startAt }
            return $0.id < $1.id
        }
    }
}

public enum HealthHistoryBodyCompositionReducer {
    public static let pairingToleranceSeconds: TimeInterval = 120

    private static func sourceKey(_ sourceName: String, _ sourceBundle: String?) -> String {
        "\(sourceName)|\(sourceBundle ?? "")"
    }

    private static func matches(
        dateA: Date,
        correlationA: String?,
        sourceA: String,
        dateB: Date,
        correlationB: String?,
        sourceB: String
    ) -> Bool {
        guard sourceA == sourceB else { return false }
        if let correlationA, let correlationB, !correlationA.isEmpty, correlationA == correlationB {
            return true
        }
        return abs(dateA.timeIntervalSince(dateB)) <= pairingToleranceSeconds
    }

    public static func reduce(
        weights: [WeightSampleInput],
        bodyFat: [BodyFatSampleInput],
        leanMass: [LeanMassSampleInput],
        computedAt: Date,
        reducerVersion: String = HealthHistoryReducerVersion.current
    ) -> BodyCompositionReduction {
        let computed = HealthHistoryDates.instantString(from: computedAt)

        let fatRecords = bodyFat.map { sample in
            DiscreteMeasurementRecord(
                recordType: .bodyFatPercentage,
                sampleId: sample.sampleId,
                startAt: HealthHistoryDates.instantString(from: sample.date),
                endAt: HealthHistoryDates.instantString(from: sample.date),
                sourceName: sample.sourceName,
                sourceBundle: sample.sourceBundle,
                fatPercentagePoints: sample.fatPercentagePoints,
                context: MeasurementContext(derived: false),
                computedAt: computed
            )
        }

        let directLeanRecords = leanMass.map { sample in
            DiscreteMeasurementRecord(
                recordType: .leanBodyMassKg,
                sampleId: sample.sampleId,
                startAt: HealthHistoryDates.instantString(from: sample.date),
                endAt: HealthHistoryDates.instantString(from: sample.date),
                sourceName: sample.sourceName,
                sourceBundle: sample.sourceBundle,
                leanMassKg: sample.leanMassKg,
                context: MeasurementContext(derived: false),
                computedAt: computed
            )
        }

        // Pair each weigh-in with at most one fat reading and vice versa.
        var fatCandidatesByWeight: [Int: [Int]] = [:]
        var weightCandidatesByFat: [Int: [Int]] = [:]
        for (weightIndex, weight) in weights.enumerated() {
            for (fatIndex, fat) in bodyFat.enumerated() {
                guard matches(
                    dateA: weight.date,
                    correlationA: weight.correlationId,
                    sourceA: sourceKey(weight.sourceName, weight.sourceBundle),
                    dateB: fat.date,
                    correlationB: fat.correlationId,
                    sourceB: sourceKey(fat.sourceName, fat.sourceBundle)
                ) else { continue }
                fatCandidatesByWeight[weightIndex, default: []].append(fatIndex)
                weightCandidatesByFat[fatIndex, default: []].append(weightIndex)
            }
        }

        var derivedRecords: [DiscreteMeasurementRecord] = []
        for (weightIndex, weight) in weights.enumerated() {
            guard let fatCandidates = fatCandidatesByWeight[weightIndex],
                  fatCandidates.count == 1,
                  let fatIndex = fatCandidates.first,
                  weightCandidatesByFat[fatIndex]?.count == 1 else {
                continue
            }
            let fat = bodyFat[fatIndex]
            let matchingDirectLean = leanMass.filter { lean in
                matches(
                    dateA: weight.date,
                    correlationA: weight.correlationId,
                    sourceA: sourceKey(weight.sourceName, weight.sourceBundle),
                    dateB: lean.date,
                    correlationB: lean.correlationId,
                    sourceB: sourceKey(lean.sourceName, lean.sourceBundle)
                )
            }
            // Direct lean mass for this weigh-in always wins over derivation.
            guard matchingDirectLean.isEmpty else { continue }
            let fatFreeMass = weight.weightKg * (1.0 - fat.fatPercentagePoints / 100.0)
            guard fatFreeMass.isFinite, fatFreeMass > 0 else { continue }
            let derivedId = healthHistoryStableUUID(
                "derived-lean|\(weight.sampleId)|\(fat.sampleId)"
            )
            derivedRecords.append(
                DiscreteMeasurementRecord(
                    recordType: .leanBodyMassKg,
                    sampleId: derivedId,
                    startAt: HealthHistoryDates.instantString(from: weight.date),
                    endAt: HealthHistoryDates.instantString(from: weight.date),
                    sourceName: weight.sourceName,
                    sourceBundle: weight.sourceBundle,
                    leanMassKg: fatFreeMass,
                    context: MeasurementContext(
                        derived: true,
                        pairedWeightSampleId: weight.sampleId,
                        derivedFromWeightSampleId: weight.sampleId
                    ),
                    computedAt: computed
                )
            )
        }

        return BodyCompositionReduction(
            bodyFatRecords: fatRecords.sorted { $0.id < $1.id },
            leanMassRecords: (directLeanRecords + derivedRecords).sorted {
                if $0.startAt != $1.startAt { return $0.startAt < $1.startAt }
                return $0.id < $1.id
            }
        )
    }
}

// MARK: - Cardio reducer

public struct CardioSampleInput: Hashable, Sendable {
    public let sampleId: String
    public let recordType: DiscreteMeasurementType
    public let date: Date
    public let value: Double
    public let sourceName: String
    public let sourceBundle: String?
    public let vo2MaxMethod: String?
    public let workoutSampleId: String?

    public init(
        sampleId: String,
        recordType: DiscreteMeasurementType,
        date: Date,
        value: Double,
        sourceName: String,
        sourceBundle: String? = nil,
        vo2MaxMethod: String? = nil,
        workoutSampleId: String? = nil
    ) {
        self.sampleId = sampleId
        self.recordType = recordType
        self.date = date
        self.value = value
        self.sourceName = sourceName
        self.sourceBundle = sourceBundle
        self.vo2MaxMethod = vo2MaxMethod
        self.workoutSampleId = workoutSampleId
    }
}

public struct WorkoutAssociationInput: Hashable, Sendable {
    public let sampleId: String
    public let start: Date
    public let end: Date

    public init(sampleId: String, start: Date, end: Date) {
        self.sampleId = sampleId
        self.start = start
        self.end = end
    }
}

public enum HealthHistoryCardioReducer {
    public static let fallbackAssociationWindowSeconds: TimeInterval = 15 * 60

    public static func reduce(
        samples: [CardioSampleInput],
        workouts: [WorkoutAssociationInput],
        computedAt: Date,
        reducerVersion: String = HealthHistoryReducerVersion.current
    ) -> [DiscreteMeasurementRecord] {
        let computed = HealthHistoryDates.instantString(from: computedAt)
        let workoutIds = Set(workouts.map(\.sampleId))
        return samples.map { sample in
            var linkedWorkout = sample.workoutSampleId.flatMap { workoutIds.contains($0) ? $0 : nil }
            if linkedWorkout == nil,
               sample.recordType == .heartRateRecoveryOneMinute {
                let candidates = workouts.filter { workout in
                    let start = min(workout.start, workout.end)
                    let end = max(workout.start, workout.end)
                    let lower = end.addingTimeInterval(-1)
                    let upper = end.addingTimeInterval(fallbackAssociationWindowSeconds)
                    if sample.date >= lower && sample.date <= upper { return true }
                    return sample.date >= start && sample.date <= end
                }
                if candidates.count == 1 {
                    linkedWorkout = candidates[0].sampleId
                }
            }
            var context: MeasurementContext?
            if sample.recordType == .vo2Max {
                context = MeasurementContext(vo2MaxMethod: sample.vo2MaxMethod)
            } else {
                context = MeasurementContext(workoutSampleId: linkedWorkout)
            }
            return DiscreteMeasurementRecord(
                recordType: sample.recordType,
                sampleId: sample.sampleId,
                startAt: HealthHistoryDates.instantString(from: sample.date),
                endAt: HealthHistoryDates.instantString(from: sample.date),
                sourceName: sample.sourceName,
                sourceBundle: sample.sourceBundle,
                vo2MaxMlKgMin: sample.recordType == .vo2Max ? sample.value : nil,
                heartRateRecoveryBpm: sample.recordType == .heartRateRecoveryOneMinute ? sample.value : nil,
                context: context,
                computedAt: computed
            )
        }
    }
}

// MARK: - Overnight vitals reducer

public enum SleepSegmentKind: String, Hashable, Sendable {
    case asleep
    case inBed
    case awake
}

public struct SleepSegmentInput: Hashable, Sendable {
    public let start: Date
    public let end: Date
    public let kind: SleepSegmentKind
    public let sourceName: String
    public let sourceBundle: String?

    public init(
        start: Date,
        end: Date,
        kind: SleepSegmentKind,
        sourceName: String,
        sourceBundle: String? = nil
    ) {
        self.start = start
        self.end = end
        self.kind = kind
        self.sourceName = sourceName
        self.sourceBundle = sourceBundle
    }
}

public struct RespiratorySampleInput: Hashable, Sendable {
    public let date: Date
    public let breathsPerMinute: Double
    public let sourceName: String
    public let sourceBundle: String?

    public init(
        date: Date,
        breathsPerMinute: Double,
        sourceName: String,
        sourceBundle: String? = nil
    ) {
        self.date = date
        self.breathsPerMinute = breathsPerMinute
        self.sourceName = sourceName
        self.sourceBundle = sourceBundle
    }
}

public struct WristTemperatureSampleInput: Hashable, Sendable {
    public let date: Date
    public let celsius: Double
    public let sourceName: String
    public let sourceBundle: String?
    public let deviceRevision: String?

    public init(
        date: Date,
        celsius: Double,
        sourceName: String,
        sourceBundle: String? = nil,
        deviceRevision: String? = nil
    ) {
        self.date = date
        self.celsius = celsius
        self.sourceName = sourceName
        self.sourceBundle = sourceBundle
        self.deviceRevision = deviceRevision
    }
}

public struct OvernightVitalsReduction: Sendable {
    public let record: OvernightVitalsRecord
    public let sleepIntervals: [MovementInterval]
    public let baselineSourceKey: String?
}

public struct NightlyTemperatureObservation: Hashable, Sendable {
    public let wakeDate: String
    public let sourceKey: String
    public let celsius: Double

    public init(wakeDate: String, sourceKey: String, celsius: Double) {
        self.wakeDate = wakeDate
        self.sourceKey = sourceKey
        self.celsius = celsius
    }
}

public enum HealthHistoryOvernightReducer {
    public static let baselineWindowNights = 28
    public static let minimumBaselineNights = 7

    private struct Component {
        var intervals: [MovementInterval]
        var sources: Set<String>
        var totalDuration: TimeInterval
        var start: Date
        var end: Date
    }

    private static func mergedDuration(_ intervals: [MovementInterval]) -> TimeInterval {
        let sorted = intervals.sorted { $0.start < $1.start }
        var total: TimeInterval = 0
        var currentStart: Date?
        var currentEnd: Date?
        for interval in sorted {
            guard let start = currentStart, let end = currentEnd else {
                currentStart = interval.start
                currentEnd = interval.end
                continue
            }
            if interval.start <= end {
                currentEnd = max(end, interval.end)
            } else {
                total += end.timeIntervalSince(start)
                currentStart = interval.start
                currentEnd = interval.end
            }
        }
        if let start = currentStart, let end = currentEnd {
            total += end.timeIntervalSince(start)
        }
        return total
    }

    public static func wristBaselineSourceKey(
        sourceName: String?,
        sourceBundle: String?,
        deviceRevision: String?
    ) -> String? {
        guard let sourceName, !sourceName.isEmpty else { return nil }
        return "\(sourceName)|\(sourceBundle ?? "")|\(deviceRevision ?? "")"
    }

    public static func reduce(
        wakeDate: Date,
        timeZone: TimeZone,
        sleepSegments: [SleepSegmentInput],
        respiratorySamples: [RespiratorySampleInput],
        wristTemperatures: [WristTemperatureSampleInput],
        computedAt: Date,
        reducerVersion: String = HealthHistoryReducerVersion.current
    ) -> OvernightVitalsReduction {
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        let wakeStart = calendar.startOfDay(for: wakeDate)
        let windowStart = wakeStart.addingTimeInterval(-6 * 3600)
        let windowEnd = wakeStart.addingTimeInterval(12 * 3600)
        let wakeDateString = HealthHistoryDates.dayString(from: wakeStart, timeZone: timeZone)

        let asleep = sleepSegments
            .filter { $0.kind == .asleep }
            .compactMap { segment -> (MovementInterval, String)? in
                let start = max(min(segment.start, segment.end), windowStart)
                let end = min(max(segment.start, segment.end), windowEnd)
                guard end > start else { return nil }
                return (MovementInterval(start: start, end: end), segment.sourceName)
            }
            .sorted { $0.0.start < $1.0.start }

        // Merge overlapping stages first so overlapping sleep stages cannot
        // duplicate observations inside a single composite interval.
        var components: [Component] = []
        for (interval, source) in asleep {
            if var last = components.last, interval.start <= last.end {
                last.intervals.append(interval)
                last.sources.insert(source)
                last.end = max(last.end, interval.end)
                last.totalDuration = mergedDuration(last.intervals)
                components[components.count - 1] = last
            } else {
                components.append(
                    Component(
                        intervals: [interval],
                        sources: [source],
                        totalDuration: interval.end.timeIntervalSince(interval.start),
                        start: interval.start,
                        end: interval.end
                    )
                )
            }
        }

        let main = components.max { lhs, rhs in
            if lhs.totalDuration != rhs.totalDuration {
                return lhs.totalDuration < rhs.totalDuration
            }
            return lhs.start > rhs.start
        }

        var mergedIntervals: [MovementInterval] = []
        if let main {
            for interval in main.intervals.sorted(by: { $0.start < $1.start }) {
                if let last = mergedIntervals.last, interval.start <= last.end {
                    mergedIntervals[mergedIntervals.count - 1] = MovementInterval(
                        start: last.start,
                        end: max(last.end, interval.end)
                    )
                } else {
                    mergedIntervals.append(interval)
                }
            }
        }
        let selectedSources = main?.sources ?? []
        let sleepStart = mergedIntervals.first?.start
        let sleepEnd = mergedIntervals.last?.end

        let eligibleRespiratory = respiratorySamples.filter { sample in
            guard selectedSources.contains(sample.sourceName) else { return false }
            return mergedIntervals.contains { sample.date >= $0.start && sample.date <= $0.end }
        }
        let respiratoryValues = eligibleRespiratory.map(\.breathsPerMinute).sorted()
        let respiratoryMedian: Double?
        if respiratoryValues.isEmpty {
            respiratoryMedian = nil
        } else {
            let count = respiratoryValues.count
            if count % 2 == 1 {
                respiratoryMedian = respiratoryValues[count / 2]
            } else {
                respiratoryMedian = (respiratoryValues[count / 2 - 1] + respiratoryValues[count / 2]) / 2.0
            }
        }

        let wristCandidates = wristTemperatures.filter { sample in
            let isWatch = sample.sourceName.localizedCaseInsensitiveContains("watch")
            guard isWatch, sample.date >= windowStart, sample.date <= windowEnd else {
                return false
            }
            if let sleepStart, let sleepEnd {
                return sample.date >= sleepStart.addingTimeInterval(-3600)
                    && sample.date <= sleepEnd.addingTimeInterval(3600)
            }
            return true
        }
        let selectedTemperature = wristCandidates.sorted { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            return lhs.sourceName < rhs.sourceName
        }.first

        let sleepSource = main?.sources.sorted().first
        let sourceName = selectedTemperature?.sourceName ?? sleepSource
        let sourceBundle = selectedTemperature?.sourceBundle
            ?? sleepSegments.first(where: { $0.sourceName == sleepSource })?.sourceBundle

        let record = OvernightVitalsRecord(
            wakeDate: wakeDateString,
            reportingTimeZone: timeZone.identifier,
            sleepStartAt: sleepStart.map(HealthHistoryDates.instantString),
            sleepEndAt: sleepEnd.map(HealthHistoryDates.instantString),
            respiratoryRateMedianBreathsPerMin: respiratoryMedian,
            respiratoryRateSampleCount: respiratoryMedian == nil ? nil : eligibleRespiratory.count,
            wristTemperatureCelsius: selectedTemperature?.celsius,
            sourceName: sourceName,
            sourceBundle: sourceBundle,
            wristTemperatureDeviceRevision: selectedTemperature?.deviceRevision,
            reducerVersion: reducerVersion,
            computedAt: HealthHistoryDates.instantString(from: computedAt)
        )

        let baselineKey = wristBaselineSourceKey(
            sourceName: selectedTemperature?.sourceName ?? sleepSource,
            sourceBundle: sourceBundle,
            deviceRevision: selectedTemperature?.deviceRevision
        )

        return OvernightVitalsReduction(
            record: record,
            sleepIntervals: mergedIntervals,
            baselineSourceKey: baselineKey
        )
    }

    /// BradOS wrist-temperature deviation from the prior 28-night rolling
    /// median, requiring seven prior nights from the same source/device identity.
    public static func bradOSDeviation(
        currentCelsius: Double,
        currentSourceKey: String,
        priorNights: [NightlyTemperatureObservation]
    ) -> Double? {
        let compatible = priorNights
            .filter { $0.sourceKey == currentSourceKey }
            .reduce(into: [String: Double]()) { dict, observation in
                dict[observation.wakeDate] = observation.celsius
            }
            .map { (wakeDate: $0.key, celsius: $0.value) }
            .sorted { $0.wakeDate < $1.wakeDate }
        let window = Array(compatible.suffix(baselineWindowNights))
        guard window.count >= minimumBaselineNights else { return nil }
        let values = window.map(\.celsius).sorted()
        let count = values.count
        let median: Double
        if count % 2 == 1 {
            median = values[count / 2]
        } else {
            median = (values[count / 2 - 1] + values[count / 2]) / 2.0
        }
        return currentCelsius - median
    }
}

// MARK: - Activity reconciliation

public enum HealthHistoryReconciliation {
    private struct FallbackCandidate {
        let legacyIndex: Int
        let importedIndex: Int
        let signals: Int
    }

    public static func reconcile(
        legacy: [LegacyActivityProjection],
        imported: [ImportedWorkoutRecord],
        timeZone: TimeZone
    ) -> [ReconciledActivity] {
        var output: [ReconciledActivity] = []
        var matchedLegacyIndices = Set<Int>()
        var matchedImportedIndices = Set<Int>()
        var ambiguousLegacyIndices = Set<Int>()
        var ambiguousImportedIndices = Set<Int>()

        let legacyById = Dictionary(uniqueKeysWithValues: legacy.enumerated().map { ($1.id, $0) })

        // 1. Exact provider identity from canonicalMatch.
        for (importedIndex, workout) in imported.enumerated() {
            guard let match = workout.canonicalMatch,
                  let legacyIndex = legacyById[match.canonicalId] else { continue }
            let item = legacy[legacyIndex]
            let matchesProvider = (match.provider == item.provider || match.provider == "brados" && item.kind == "lift" || match.provider == "strava" && item.kind == "ride")
            guard matchesProvider else { continue }
            matchedLegacyIndices.insert(legacyIndex)
            matchedImportedIndices.insert(importedIndex)
            output.append(
                matchedActivity(legacy: item, imported: workout, confidence: match.confidence)
            )
        }

        // 1b. Exact allowlisted external provider ID (for example a Strava ID).
        for (importedIndex, workout) in imported.enumerated()
        where !matchedImportedIndices.contains(importedIndex) && workout.activityType == .cycling {
            guard let externalId = workout.externalId, !externalId.isEmpty else { continue }
            let candidates = legacy.enumerated().filter { offset, item in
                guard !matchedLegacyIndices.contains(offset), item.kind == "ride" else { return false }
                if let strava = item.stravaId, String(strava) == externalId { return true }
                return item.sourceIdentities?.values.contains(externalId) == true
            }
            if candidates.count == 1, let match = candidates.first {
                matchedLegacyIndices.insert(match.offset)
                matchedImportedIndices.insert(importedIndex)
                output.append(
                    matchedActivity(legacy: match.element, imported: workout, confidence: "high")
                )
            }
        }

        // 2. Same-family fallback matching with unique mutual candidates.
        var candidatesByImported: [Int: [FallbackCandidate]] = [:]
        var candidatesByLegacy: [Int: [FallbackCandidate]] = [:]
        for (legacyIndex, item) in legacy.enumerated() where !matchedLegacyIndices.contains(legacyIndex) {
            for (importedIndex, workout) in imported.enumerated() where !matchedImportedIndices.contains(importedIndex) {
                let familyMatches: Bool
                switch (item.kind, workout.activityType) {
                case ("lift", .strength), ("ride", .cycling):
                    familyMatches = true
                default:
                    familyMatches = false
                }
                guard familyMatches else { continue }
                let signals: Int
                if item.kind == "ride" {
                    signals = rideSignals(legacy: item, imported: workout)
                } else {
                    signals = liftSignals(legacy: item, imported: workout, timeZone: timeZone)
                }
                guard signals >= 2 else { continue }
                let candidate = FallbackCandidate(
                    legacyIndex: legacyIndex,
                    importedIndex: importedIndex,
                    signals: signals
                )
                candidatesByImported[importedIndex, default: []].append(candidate)
                candidatesByLegacy[legacyIndex, default: []].append(candidate)
            }
        }

        for (importedIndex, candidates) in candidatesByImported {
            if candidates.count > 1 {
                ambiguousImportedIndices.insert(importedIndex)
                for candidate in candidates {
                    ambiguousLegacyIndices.insert(candidate.legacyIndex)
                }
            }
        }
        for (legacyIndex, candidates) in candidatesByLegacy where candidates.count > 1 {
            ambiguousLegacyIndices.insert(legacyIndex)
            for candidate in candidates {
                ambiguousImportedIndices.insert(candidate.importedIndex)
            }
        }
        for (legacyIndex, candidates) in candidatesByLegacy {
            guard candidates.count == 1, let candidate = candidates.first else { continue }
            guard candidatesByImported[candidate.importedIndex]?.count == 1 else { continue }
            matchedLegacyIndices.insert(legacyIndex)
            matchedImportedIndices.insert(candidate.importedIndex)
        }

        for (legacyIndex, candidates) in candidatesByLegacy where candidates.count == 1 {
            guard let candidate = candidates.first,
                  candidatesByImported[candidate.importedIndex]?.count == 1,
                  matchedLegacyIndices.contains(legacyIndex) else { continue }
            let item = legacy[legacyIndex]
            let workout = imported[candidate.importedIndex]
            output.append(
                matchedActivity(
                    legacy: item,
                    imported: workout,
                    confidence: candidate.signals >= 3 ? "high" : "medium"
                )
            )
        }

        for (importedIndex, workout) in imported.enumerated() where !matchedImportedIndices.contains(importedIndex) {
            let date = HealthHistoryDates.parseInstant(workout.startAt) ?? Date(timeIntervalSince1970: 0)
            output.append(
                ReconciledActivity(
                    id: "health-\(workout.sampleId)",
                    date: date,
                    title: workout.activityType.title,
                    activityType: workout.activityType,
                    sourceLabel: workout.sourceName ?? "Apple Health",
                    provider: "healthkit",
                    canonicalId: nil,
                    healthSampleId: workout.sampleId,
                    durationSeconds: workout.durationSeconds,
                    distanceMeters: workout.distanceMeters,
                    environment: workout.environment,
                    isMatched: false,
                    matchConfidence: nil,
                    isAmbiguous: ambiguousImportedIndices.contains(importedIndex)
                )
            )
        }

        for (legacyIndex, item) in legacy.enumerated() where !matchedLegacyIndices.contains(legacyIndex) {
            let date = HealthHistoryDates.parseInstant(item.startAt) ?? Date(timeIntervalSince1970: 0)
            let durationSeconds = item.durationMinutes.map { Double($0) * 60 }
            let type: WorkoutActivityType = item.kind == "lift" ? .strength : .cycling
            output.append(
                ReconciledActivity(
                    id: "legacy-\(item.id)",
                    date: date,
                    title: item.name,
                    activityType: type,
                    sourceLabel: item.kind == "lift" ? "BradOS" : "Strava",
                    provider: item.provider,
                    canonicalId: item.id,
                    healthSampleId: nil,
                    durationSeconds: durationSeconds,
                    distanceMeters: item.distanceMeters,
                    environment: .unknown,
                    isMatched: false,
                    matchConfidence: nil,
                    isAmbiguous: ambiguousLegacyIndices.contains(legacyIndex)
                )
            )
        }

        return output.sorted { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            return lhs.id < rhs.id
        }
    }

    private static func matchedActivity(
        legacy: LegacyActivityProjection,
        imported: ImportedWorkoutRecord,
        confidence: String
    ) -> ReconciledActivity {
        let date = HealthHistoryDates.parseInstant(legacy.startAt)
            ?? HealthHistoryDates.parseInstant(imported.startAt)
            ?? Date(timeIntervalSince1970: 0)
        if legacy.kind == "lift" {
            return ReconciledActivity(
                id: "canonical-\(legacy.id)",
                date: date,
                title: legacy.name,
                activityType: .strength,
                sourceLabel: "BradOS",
                provider: "brados",
                canonicalId: legacy.id,
                healthSampleId: imported.sampleId,
                durationSeconds: imported.durationSeconds,
                distanceMeters: imported.distanceMeters,
                environment: imported.environment,
                isMatched: true,
                matchConfidence: confidence,
                isAmbiguous: false
            )
        }
        let legacyDuration = legacy.durationMinutes.map { Double($0) * 60 }
        return ReconciledActivity(
            id: "canonical-\(legacy.id)",
            date: date,
            title: legacy.name,
            activityType: .cycling,
            sourceLabel: "Strava",
            provider: "strava",
            canonicalId: legacy.id,
            healthSampleId: imported.sampleId,
            durationSeconds: legacyDuration ?? imported.durationSeconds,
            distanceMeters: legacy.distanceMeters ?? imported.distanceMeters,
            environment: imported.environment,
            isMatched: true,
            matchConfidence: confidence,
            isAmbiguous: false
        )
    }

    private static func rideSignals(
        legacy: LegacyActivityProjection,
        imported: ImportedWorkoutRecord
    ) -> Int {
        guard let legacyStart = HealthHistoryDates.parseInstant(legacy.startAt),
              let importedStart = HealthHistoryDates.parseInstant(imported.startAt),
              let importedEnd = HealthHistoryDates.parseInstant(imported.endAt) else {
            return 0
        }
        let legacyDuration = legacy.durationMinutes.map { Double($0) * 60 }
        let legacyEnd = HealthHistoryDates.parseInstant(legacy.endAt ?? "")
            ?? legacyDuration.map { legacyStart.addingTimeInterval($0) }
            ?? legacyStart
        let tolerance: TimeInterval = 10 * 60
        let overlap = min(legacyEnd, importedEnd).timeIntervalSince(max(legacyStart, importedStart)) > 0
        let startClose = abs(legacyStart.timeIntervalSince(importedStart)) <= tolerance
        let endClose = abs(legacyEnd.timeIntervalSince(importedEnd)) <= tolerance
        let timeSignal = overlap || startClose || endClose

        var durationSignal = false
        if let legacyDuration, legacyDuration > 0, imported.durationSeconds > 0 {
            let diff = abs(legacyDuration - imported.durationSeconds)
            let threshold = max(300, 0.15 * max(legacyDuration, imported.durationSeconds))
            durationSignal = diff <= threshold
        }
        var distanceSignal = false
        if let legacyDistance = legacy.distanceMeters,
           let importedDistance = imported.distanceMeters,
           legacyDistance > 0, importedDistance > 0 {
            let diff = abs(legacyDistance - importedDistance)
            let threshold = max(500, 0.15 * max(legacyDistance, importedDistance))
            distanceSignal = diff <= threshold
        }
        guard timeSignal, durationSignal || distanceSignal else { return 0 }
        return 1 + (durationSignal ? 1 : 0) + (distanceSignal ? 1 : 0)
    }

    private static func liftSignals(
        legacy: LegacyActivityProjection,
        imported: ImportedWorkoutRecord,
        timeZone: TimeZone
    ) -> Int {
        guard let legacyStart = HealthHistoryDates.parseInstant(legacy.startAt),
              let importedStart = HealthHistoryDates.parseInstant(imported.startAt),
              let importedEnd = HealthHistoryDates.parseInstant(imported.endAt) else {
            return 0
        }
        let sameDay = HealthHistoryDates.dayString(from: legacyStart, timeZone: timeZone)
            == HealthHistoryDates.dayString(from: importedStart, timeZone: timeZone)
        let tolerance: TimeInterval = 30 * 60
        let closeEnd = abs(importedEnd.timeIntervalSince(legacyStart)) <= tolerance
        let closeStart = abs(importedStart.timeIntervalSince(legacyStart)) <= tolerance
        let contains = importedStart <= legacyStart && legacyStart <= importedEnd
        guard sameDay, closeEnd || closeStart || contains else { return 0 }
        return 2
    }
}
