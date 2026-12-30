import Foundation

// MARK: - Enums

public enum HealthHistoryGroup: String, Codable, CaseIterable, Sendable {
    case dailyMovement
    case workouts
    case measurements
    case overnightVitals

    public var title: String {
        switch self {
        case .dailyMovement: return "Daily movement"
        case .workouts: return "Workouts"
        case .measurements: return "Body & cardio"
        case .overnightVitals: return "Overnight vitals"
        }
    }
}

public enum HealthHistoryAvailability: String, Codable, Sendable {
    case full
    case partial
    case none
    case unsupported
    case error
}

public enum HealthCoverageState: String, Codable, Sendable {
    case full
    case partial
    case none
}

public enum WorkoutActivityType: String, Codable, CaseIterable, Sendable {
    case walking
    case hiking
    case running
    case cycling
    case swimming
    case strength
    case yoga
    case other

    public var title: String {
        switch self {
        case .walking: return "Walk"
        case .hiking: return "Hike"
        case .running: return "Run"
        case .cycling: return "Ride"
        case .swimming: return "Swim"
        case .strength: return "Strength"
        case .yoga: return "Yoga"
        case .other: return "Other"
        }
    }

    public var iconName: String {
        switch self {
        case .walking: return "figure.walk"
        case .hiking: return "figure.hiking"
        case .running: return "figure.run"
        case .cycling: return "figure.outdoor.cycle"
        case .swimming: return "figure.pool.swim"
        case .strength: return "dumbbell.fill"
        case .yoga: return "figure.yoga"
        case .other: return "figure.mixed.cardio"
        }
    }
}

public enum WorkoutEnvironment: String, Codable, Sendable {
    case indoor
    case outdoor
    case unknown
}

public enum DiscreteMeasurementType: String, Codable, CaseIterable, Sendable {
    case bodyFatPercentage
    case leanBodyMassKg
    case vo2Max
    case heartRateRecoveryOneMinute

    public var title: String {
        switch self {
        case .bodyFatPercentage: return "Body fat"
        case .leanBodyMassKg: return "Lean mass"
        case .vo2Max: return "Cardio fitness"
        case .heartRateRecoveryOneMinute: return "Heart-rate recovery"
        }
    }

    public var unit: String {
        switch self {
        case .bodyFatPercentage: return "%"
        case .leanBodyMassKg: return "kg"
        case .vo2Max: return "mL/kg/min"
        case .heartRateRecoveryOneMinute: return "bpm"
        }
    }
}

// MARK: - API DTOs

public struct CanonicalMatch: Codable, Hashable, Sendable {
    public let provider: String
    public let canonicalId: String
    public let canonicalType: String
    public let confidence: String

    public init(provider: String, canonicalId: String, canonicalType: String, confidence: String) {
        self.provider = provider
        self.canonicalId = canonicalId
        self.canonicalType = canonicalType
        self.confidence = confidence
    }
}

public struct DailyMovementRecord: Codable, Hashable, Identifiable, Sendable {
    public var id: String { date }
    public let date: String
    public let reportingTimeZone: String
    public let steps: Int?
    public let walkingMinutes: Double?
    public let coverage: HealthCoverageState
    public let reducerVersion: String
    public let computedAt: String

    public init(
        date: String,
        reportingTimeZone: String,
        steps: Int?,
        walkingMinutes: Double?,
        coverage: HealthCoverageState,
        reducerVersion: String,
        computedAt: String
    ) {
        self.date = date
        self.reportingTimeZone = reportingTimeZone
        self.steps = steps
        self.walkingMinutes = walkingMinutes
        self.coverage = coverage
        self.reducerVersion = reducerVersion
        self.computedAt = computedAt
    }
}

public struct ImportedWorkoutRecord: Codable, Hashable, Identifiable, Sendable {
    public var id: String { sampleId }
    public let sampleId: String
    public let activityType: WorkoutActivityType
    public let startAt: String
    public let endAt: String
    public let durationSeconds: Double
    public let distanceMeters: Double?
    public let environment: WorkoutEnvironment
    public let sourceBundle: String?
    public let sourceName: String?
    public let externalId: String?
    public let canonicalMatch: CanonicalMatch?
    public let reducerVersion: String
    public let computedAt: String

    public init(
        sampleId: String,
        activityType: WorkoutActivityType,
        startAt: String,
        endAt: String,
        durationSeconds: Double,
        distanceMeters: Double?,
        environment: WorkoutEnvironment,
        sourceBundle: String?,
        sourceName: String?,
        externalId: String?,
        canonicalMatch: CanonicalMatch?,
        reducerVersion: String,
        computedAt: String
    ) {
        self.sampleId = sampleId
        self.activityType = activityType
        self.startAt = startAt
        self.endAt = endAt
        self.durationSeconds = durationSeconds
        self.distanceMeters = distanceMeters
        self.environment = environment
        self.sourceBundle = sourceBundle
        self.sourceName = sourceName
        self.externalId = externalId
        self.canonicalMatch = canonicalMatch
        self.reducerVersion = reducerVersion
        self.computedAt = computedAt
    }
}

public struct MeasurementContext: Codable, Hashable, Sendable {
    public let vo2MaxMethod: String?
    public let derived: Bool?
    public let pairedWeightSampleId: String?
    public let derivedFromWeightSampleId: String?
    public let workoutSampleId: String?
    public let deviceRevision: String?

    public init(
        vo2MaxMethod: String? = nil,
        derived: Bool? = nil,
        pairedWeightSampleId: String? = nil,
        derivedFromWeightSampleId: String? = nil,
        workoutSampleId: String? = nil,
        deviceRevision: String? = nil
    ) {
        self.vo2MaxMethod = vo2MaxMethod
        self.derived = derived
        self.pairedWeightSampleId = pairedWeightSampleId
        self.derivedFromWeightSampleId = derivedFromWeightSampleId
        self.workoutSampleId = workoutSampleId
        self.deviceRevision = deviceRevision
    }
}

public struct DiscreteMeasurementRecord: Codable, Hashable, Identifiable, Sendable {
    public var id: String { "\(recordType.rawValue)_\(sampleId)" }
    public let recordType: DiscreteMeasurementType
    public let sampleId: String
    public let startAt: String
    public let endAt: String
    public let sourceName: String?
    public let sourceBundle: String?
    public let fatPercentagePoints: Double?
    public let leanMassKg: Double?
    public let vo2MaxMlKgMin: Double?
    public let heartRateRecoveryBpm: Double?
    public let context: MeasurementContext?
    public let computedAt: String

    public var value: Double? {
        switch recordType {
        case .bodyFatPercentage: return fatPercentagePoints
        case .leanBodyMassKg: return leanMassKg
        case .vo2Max: return vo2MaxMlKgMin
        case .heartRateRecoveryOneMinute: return heartRateRecoveryBpm
        }
    }

    public init(
        recordType: DiscreteMeasurementType,
        sampleId: String,
        startAt: String,
        endAt: String,
        sourceName: String?,
        sourceBundle: String?,
        fatPercentagePoints: Double? = nil,
        leanMassKg: Double? = nil,
        vo2MaxMlKgMin: Double? = nil,
        heartRateRecoveryBpm: Double? = nil,
        context: MeasurementContext? = nil,
        computedAt: String
    ) {
        self.recordType = recordType
        self.sampleId = sampleId
        self.startAt = startAt
        self.endAt = endAt
        self.sourceName = sourceName
        self.sourceBundle = sourceBundle
        self.fatPercentagePoints = fatPercentagePoints
        self.leanMassKg = leanMassKg
        self.vo2MaxMlKgMin = vo2MaxMlKgMin
        self.heartRateRecoveryBpm = heartRateRecoveryBpm
        self.context = context
        self.computedAt = computedAt
    }
}

public struct OvernightVitalsRecord: Codable, Hashable, Identifiable, Sendable {
    public var id: String { wakeDate }
    public let wakeDate: String
    public let reportingTimeZone: String
    public let sleepStartAt: String?
    public let sleepEndAt: String?
    public let respiratoryRateMedianBreathsPerMin: Double?
    public let respiratoryRateSampleCount: Int?
    public let wristTemperatureCelsius: Double?
    public let sourceName: String?
    public let sourceBundle: String?
    public let wristTemperatureDeviceRevision: String?
    public let reducerVersion: String
    public let computedAt: String

    func preservingSleepAndRespiratory(from existing: OvernightVitalsRecord?) -> OvernightVitalsRecord {
        guard let existing else { return self }
        let sleep = existing.sleepStartAt == nil ? self : existing
        let respiratory = existing.respiratoryRateMedianBreathsPerMin == nil ? self : existing
        return OvernightVitalsRecord(
            wakeDate: wakeDate,
            reportingTimeZone: reportingTimeZone,
            sleepStartAt: sleep.sleepStartAt,
            sleepEndAt: sleep.sleepEndAt,
            respiratoryRateMedianBreathsPerMin: respiratory.respiratoryRateMedianBreathsPerMin,
            respiratoryRateSampleCount: respiratory.respiratoryRateSampleCount,
            wristTemperatureCelsius: wristTemperatureCelsius,
            sourceName: sourceName,
            sourceBundle: sourceBundle,
            wristTemperatureDeviceRevision: wristTemperatureDeviceRevision,
            reducerVersion: reducerVersion,
            computedAt: computedAt
        )
    }

    public init(
        wakeDate: String,
        reportingTimeZone: String,
        sleepStartAt: String?,
        sleepEndAt: String?,
        respiratoryRateMedianBreathsPerMin: Double?,
        respiratoryRateSampleCount: Int?,
        wristTemperatureCelsius: Double?,
        sourceName: String?,
        sourceBundle: String?,
        wristTemperatureDeviceRevision: String?,
        reducerVersion: String,
        computedAt: String
    ) {
        self.wakeDate = wakeDate
        self.reportingTimeZone = reportingTimeZone
        self.sleepStartAt = sleepStartAt
        self.sleepEndAt = sleepEndAt
        self.respiratoryRateMedianBreathsPerMin = respiratoryRateMedianBreathsPerMin
        self.respiratoryRateSampleCount = respiratoryRateSampleCount
        self.wristTemperatureCelsius = wristTemperatureCelsius
        self.sourceName = sourceName
        self.sourceBundle = sourceBundle
        self.wristTemperatureDeviceRevision = wristTemperatureDeviceRevision
        self.reducerVersion = reducerVersion
        self.computedAt = computedAt
    }
}

public struct SyncGroupState: Codable, Hashable, Sendable {
    public let group: HealthHistoryGroup
    public let availability: HealthHistoryAvailability
    public let coverageStart: String?
    public let coverageEnd: String?
    public let lastSuccessfulCommitAt: String?
    public let reducerVersion: String?
    public let progress: String?

    public init(
        group: HealthHistoryGroup,
        availability: HealthHistoryAvailability,
        coverageStart: String?,
        coverageEnd: String?,
        lastSuccessfulCommitAt: String?,
        reducerVersion: String?,
        progress: String?
    ) {
        self.group = group
        self.availability = availability
        self.coverageStart = coverageStart
        self.coverageEnd = coverageEnd
        self.lastSuccessfulCommitAt = lastSuccessfulCommitAt
        self.reducerVersion = reducerVersion
        self.progress = progress
    }
}

public struct HealthHistorySyncStatus: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let configured: Bool
    public let enrolled: Bool
    public let enabled: Bool
    public let generation: Int
    public let reportingTimeZone: String?
    public let lastSuccessfulCommitAt: String?
    public let deletionPending: Bool
    public let disconnectedAt: String?
    public let groups: [String: SyncGroupState]

    public init(
        schemaVersion: Int,
        configured: Bool,
        enrolled: Bool,
        enabled: Bool,
        generation: Int,
        reportingTimeZone: String?,
        lastSuccessfulCommitAt: String?,
        deletionPending: Bool,
        disconnectedAt: String?,
        groups: [String: SyncGroupState] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.configured = configured
        self.enrolled = enrolled
        self.enabled = enabled
        self.generation = generation
        self.reportingTimeZone = reportingTimeZone
        self.lastSuccessfulCommitAt = lastSuccessfulCommitAt
        self.deletionPending = deletionPending
        self.disconnectedAt = disconnectedAt
        self.groups = groups
    }
}

public struct HealthHistoryEnrollment: Codable, Hashable, Sendable {
    public let generation: Int
    public let reportingTimeZone: String
    public let enabled: Bool
    public let enrolledAt: String

    public init(generation: Int, reportingTimeZone: String, enabled: Bool, enrolledAt: String) {
        self.generation = generation
        self.reportingTimeZone = reportingTimeZone
        self.enabled = enabled
        self.enrolledAt = enrolledAt
    }
}

public struct HealthHistoryBatchResponse: Codable, Hashable, Sendable {
    public let committed: Bool
    public let replayed: Bool
    public let requestId: String
    public let generation: Int
    public let committedAt: String
    public let written: Int
    public let deleted: Int
    public let group: SyncGroupState?

    public init(
        committed: Bool,
        replayed: Bool,
        requestId: String,
        generation: Int,
        committedAt: String,
        written: Int,
        deleted: Int,
        group: SyncGroupState?
    ) {
        self.committed = committed
        self.replayed = replayed
        self.requestId = requestId
        self.generation = generation
        self.committedAt = committedAt
        self.written = written
        self.deleted = deleted
        self.group = group
    }
}

public struct HealthHistoryPage<Item: Codable & Sendable>: Codable, Sendable {
    public let items: [Item]
    public let nextCursor: String?

    public init(items: [Item], nextCursor: String?) {
        self.items = items
        self.nextCursor = nextCursor
    }
}

public struct HealthHistoryProgress: Codable, Hashable, Sendable {
    public let group: HealthHistoryGroup
    public let availability: HealthHistoryAvailability
    public let coverageStart: String?
    public let coverageEnd: String?
    public let reducerVersion: String?
    public let progress: String?

    public init(
        group: HealthHistoryGroup,
        availability: HealthHistoryAvailability,
        coverageStart: String?,
        coverageEnd: String?,
        reducerVersion: String?,
        progress: String?
    ) {
        self.group = group
        self.availability = availability
        self.coverageStart = coverageStart
        self.coverageEnd = coverageEnd
        self.reducerVersion = reducerVersion
        self.progress = progress
    }
}

public struct HealthHistoryBatchWrites: Codable, Equatable, Sendable {
    public var dailyMovement: [DailyMovementRecord]?
    public var workouts: [ImportedWorkoutRecord]?
    public var measurements: [DiscreteMeasurementRecord]?
    public var overnightVitals: [OvernightVitalsRecord]?

    public init(
        dailyMovement: [DailyMovementRecord]? = nil,
        workouts: [ImportedWorkoutRecord]? = nil,
        measurements: [DiscreteMeasurementRecord]? = nil,
        overnightVitals: [OvernightVitalsRecord]? = nil
    ) {
        self.dailyMovement = dailyMovement
        self.workouts = workouts
        self.measurements = measurements
        self.overnightVitals = overnightVitals
    }
}

public struct HealthHistoryMeasurementDelete: Codable, Hashable, Sendable {
    public let recordType: DiscreteMeasurementType
    public let sampleId: String

    public init(recordType: DiscreteMeasurementType, sampleId: String) {
        self.recordType = recordType
        self.sampleId = sampleId
    }
}

public struct HealthHistoryBatchDeletes: Codable, Equatable, Sendable {
    public var dailyMovement: [String]?
    public var workouts: [String]?
    public var measurements: [HealthHistoryMeasurementDelete]?
    public var overnightVitals: [String]?

    public init(
        dailyMovement: [String]? = nil,
        workouts: [String]? = nil,
        measurements: [HealthHistoryMeasurementDelete]? = nil,
        overnightVitals: [String]? = nil
    ) {
        self.dailyMovement = dailyMovement
        self.workouts = workouts
        self.measurements = measurements
        self.overnightVitals = overnightVitals
    }
}

public struct HealthHistoryBatchRequest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let generation: Int
    public let requestId: String
    public let sequence: Int
    public let reportingTimeZone: String
    public let progress: HealthHistoryProgress?
    public let writes: HealthHistoryBatchWrites?
    public let deletes: HealthHistoryBatchDeletes?

    public init(
        schemaVersion: Int = 1,
        generation: Int,
        requestId: String,
        sequence: Int,
        reportingTimeZone: String,
        progress: HealthHistoryProgress? = nil,
        writes: HealthHistoryBatchWrites? = nil,
        deletes: HealthHistoryBatchDeletes? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.generation = generation
        self.requestId = requestId
        self.sequence = sequence
        self.reportingTimeZone = reportingTimeZone
        self.progress = progress
        self.writes = writes
        self.deletes = deletes
    }

    /// Bind a batch to its allocated monotonic sequence. Request IDs include
    /// the sequence so a new attempt with new data is not collapsed into an
    /// older compacted receipt, while retries of the same pending batch keep
    /// the same replay identity.
    public func withSequence(_ sequence: Int) -> HealthHistoryBatchRequest {
        HealthHistoryBatchRequest(
            schemaVersion: schemaVersion,
            generation: generation,
            requestId: healthHistoryStableUUID("\(requestId)|\(sequence)"),
            sequence: sequence,
            reportingTimeZone: reportingTimeZone,
            progress: progress,
            writes: writes,
            deletes: deletes
        )
    }
}

public struct LegacyActivityProjection: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let kind: String
    public let provider: String
    public let name: String
    public let startAt: String
    public let endAt: String?
    public let durationMinutes: Int?
    public let distanceMeters: Double?
    public let stravaId: Int?
    public let sourceIdentities: [String: String]?

    public init(
        id: String,
        kind: String,
        provider: String,
        name: String,
        startAt: String,
        endAt: String?,
        durationMinutes: Int?,
        distanceMeters: Double?,
        stravaId: Int?,
        sourceIdentities: [String: String]?
    ) {
        self.id = id
        self.kind = kind
        self.provider = provider
        self.name = name
        self.startAt = startAt
        self.endAt = endAt
        self.durationMinutes = durationMinutes
        self.distanceMeters = distanceMeters
        self.stravaId = stravaId
        self.sourceIdentities = sourceIdentities
    }
}

public struct LegacyActivitiesResponse: Codable, Sendable {
    public let legacyOwnerConfigured: Bool
    public let activities: [LegacyActivityProjection]

    public init(legacyOwnerConfigured: Bool, activities: [LegacyActivityProjection]) {
        self.legacyOwnerConfigured = legacyOwnerConfigured
        self.activities = activities
    }
}

public struct HealthHistoryDeleteResult: Codable, Sendable {
    public let deleted: Int
    public let deletionPending: Bool
    public let status: HealthHistorySyncStatus

    public init(deleted: Int, deletionPending: Bool, status: HealthHistorySyncStatus) {
        self.deleted = deleted
        self.deletionPending = deletionPending
        self.status = status
    }
}

// MARK: - Local preview and reconciliation models

public struct HealthHistoryPreview: Codable, Hashable, Sendable {
    public struct GroupPreview: Codable, Hashable, Sendable {
        public let group: HealthHistoryGroup
        public let availability: HealthHistoryAvailability
        public let sampleCount: Int
        public let bucketCount: Int
        public let dateStart: String?
        public let dateEnd: String?
        public let message: String?

        public init(
            group: HealthHistoryGroup,
            availability: HealthHistoryAvailability,
            sampleCount: Int,
            bucketCount: Int,
            dateStart: String?,
            dateEnd: String?,
            message: String? = nil
        ) {
            self.group = group
            self.availability = availability
            self.sampleCount = sampleCount
            self.bucketCount = bucketCount
            self.dateStart = dateStart
            self.dateEnd = dateEnd
            self.message = message
        }
    }

    public let generatedAt: String
    public let reportingTimeZone: String
    public let windowDays: Int
    public let groups: [GroupPreview]

    public init(
        generatedAt: String,
        reportingTimeZone: String,
        windowDays: Int,
        groups: [GroupPreview]
    ) {
        self.generatedAt = generatedAt
        self.reportingTimeZone = reportingTimeZone
        self.windowDays = windowDays
        self.groups = groups
    }
}

public struct ReconciledActivity: Hashable, Identifiable, Sendable {
    public let id: String
    public let date: Date
    public let title: String
    public let activityType: WorkoutActivityType
    public let sourceLabel: String
    public let provider: String?
    public let canonicalId: String?
    public let healthSampleId: String?
    public let durationSeconds: Double?
    public let distanceMeters: Double?
    public let environment: WorkoutEnvironment
    public let isMatched: Bool
    public let matchConfidence: String?
    public let isAmbiguous: Bool

    public init(
        id: String,
        date: Date,
        title: String,
        activityType: WorkoutActivityType,
        sourceLabel: String,
        provider: String?,
        canonicalId: String?,
        healthSampleId: String?,
        durationSeconds: Double?,
        distanceMeters: Double?,
        environment: WorkoutEnvironment,
        isMatched: Bool,
        matchConfidence: String?,
        isAmbiguous: Bool
    ) {
        self.id = id
        self.date = date
        self.title = title
        self.activityType = activityType
        self.sourceLabel = sourceLabel
        self.provider = provider
        self.canonicalId = canonicalId
        self.healthSampleId = healthSampleId
        self.durationSeconds = durationSeconds
        self.distanceMeters = distanceMeters
        self.environment = environment
        self.isMatched = isMatched
        self.matchConfidence = matchConfidence
        self.isAmbiguous = isAmbiguous
    }
}

// MARK: - Date utilities

public enum HealthHistoryDates {
    public static func calendar(timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return calendar
    }

    public static func dateFormatter(_ format: String, timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter
    }

    // Foundation formatters are mutable. Keep them private to the calling thread
    // and retain only its most recent reporting zone. Never cache health values.
    private final class Formatters {
        private static let key = "BradOSCore.HealthHistoryDates.Formatters"

        static var current: Formatters {
            let storage = Thread.current.threadDictionary
            if let existing = storage[key] as? Formatters { return existing }
            let formatters = Formatters()
            storage[key] = formatters
            return formatters
        }

        lazy var fractional: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            formatter.timeZone = .gmt
            return formatter
        }()

        lazy var plain: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return formatter
        }()

        private var dayFormatter: DateFormatter?

        func day(in zone: TimeZone) -> DateFormatter {
            if let dayFormatter, dayFormatter.timeZone == zone { return dayFormatter }
            let formatter = HealthHistoryDates.dateFormatter("yyyy-MM-dd", timeZone: zone)
            dayFormatter = formatter
            return formatter
        }
    }

    public static func dayString(from date: Date, timeZone: TimeZone) -> String {
        Formatters.current.day(in: timeZone).string(from: date)
    }

    public static func parseDay(_ value: String, timeZone: TimeZone) -> Date? {
        Formatters.current.day(in: timeZone).date(from: value)
    }

    public static func instantString(from date: Date) -> String {
        Formatters.current.fractional.string(from: date)
    }

    public static func parseInstant(_ value: String) -> Date? {
        let formatters = Formatters.current
        return formatters.fractional.date(from: value)
            ?? formatters.plain.date(from: value)
            ?? formatters.day(in: .gmt).date(from: value)
    }

    public static func startOfDay(for date: Date, timeZone: TimeZone) -> Date {
        calendar(timeZone: timeZone).startOfDay(for: date)
    }

    public static func addingDays(_ days: Int, to date: Date, timeZone: TimeZone) -> Date {
        calendar(timeZone: timeZone).date(byAdding: .day, value: days, to: date) ?? date
    }
}
