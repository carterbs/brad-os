import Foundation

public enum HealthExplorerLoadState: Equatable, Sendable {
    case idle
    case loading
    case loaded
    case failed(String)
}

public enum HealthHistoryAccessState: Equatable, Sendable {
    case unknown
    case notConfigured
    case notEnrolled
    case disabled
    case enabled
    case deletionPending
    case failed(String)
}

public enum HealthSourceKind: String, Codable, CaseIterable, Hashable, Sendable {
    case dailyMovement
    case workouts
    case measurements
    case overnightVitals
    case hrv
    case restingHeartRate
    case sleep
    case weight
    case training
    case cyclingVO2Max

    public var title: String {
        switch self {
        case .dailyMovement: return "Daily movement"
        case .workouts: return "Workouts"
        case .measurements: return "Body & cardio measurements"
        case .overnightVitals: return "Overnight vitals"
        case .hrv: return "HRV"
        case .restingHeartRate: return "Resting heart rate"
        case .sleep: return "Sleep"
        case .weight: return "Weight"
        case .training: return "Training consistency"
        case .cyclingVO2Max: return "Cycling VO₂ estimate"
        }
    }
}

public enum HealthSourceState: Equatable, Sendable {
    case loading
    case available
    case partial
    case empty
    case notEnrolled
    case unavailable
    case failed(String)

    public var isUnavailable: Bool {
        switch self {
        case .notEnrolled, .unavailable, .failed: return true
        default: return false
        }
    }
}

public struct HealthSourceCoverage: Equatable, Hashable, Sendable {
    public let source: HealthSourceKind
    public let state: HealthCoverageState
    public let availability: HealthHistoryAvailability?
    public let requestedStartDay: String
    public let requestedEndDay: String
    public let coveredStartDay: String?
    public let coveredEndDay: String?
    public let sampleCount: Int
    public let note: String?

    public init(
        source: HealthSourceKind,
        state: HealthCoverageState,
        availability: HealthHistoryAvailability? = nil,
        requestedStartDay: String,
        requestedEndDay: String,
        coveredStartDay: String? = nil,
        coveredEndDay: String? = nil,
        sampleCount: Int = 0,
        note: String? = nil
    ) {
        self.source = source
        self.state = state
        self.availability = availability
        self.requestedStartDay = requestedStartDay
        self.requestedEndDay = requestedEndDay
        self.coveredStartDay = coveredStartDay
        self.coveredEndDay = coveredEndDay
        self.sampleCount = sampleCount
        self.note = note
    }
}

public struct HealthDataCoverage: Equatable, Hashable, Sendable {
    public let window: HealthRangeWindow
    public let sources: [HealthSourceCoverage]
    public let overallState: HealthCoverageState
    public let notes: [String]

    public init(
        window: HealthRangeWindow,
        sources: [HealthSourceCoverage],
        overallState: HealthCoverageState,
        notes: [String] = []
    ) {
        self.window = window
        self.sources = sources
        self.overallState = overallState
        self.notes = notes
    }

    public func source(_ source: HealthSourceKind) -> HealthSourceCoverage? {
        sources.first { $0.source == source }
    }
}

public enum HealthFreshnessState: Hashable, Sendable {
    case fresh
    case stale
    case neverSynced
    case notEnrolled
    case unavailable
}

public struct HealthFreshness: Hashable, Sendable {
    public let state: HealthFreshnessState
    public let lastSyncedAt: Date?
    public let lastSyncedAtString: String?
    public let reportingTimeZoneIdentifier: String
    public let sourceSummary: String
    public let isBackfilling: Bool
    public let backfillProgress: String?
    public let coverageNotes: [String]

    public init(
        state: HealthFreshnessState,
        lastSyncedAt: Date?,
        lastSyncedAtString: String?,
        reportingTimeZoneIdentifier: String,
        sourceSummary: String,
        isBackfilling: Bool = false,
        backfillProgress: String? = nil,
        coverageNotes: [String] = []
    ) {
        self.state = state
        self.lastSyncedAt = lastSyncedAt
        self.lastSyncedAtString = lastSyncedAtString
        self.reportingTimeZoneIdentifier = reportingTimeZoneIdentifier
        self.sourceSummary = sourceSummary
        self.isBackfilling = isBackfilling
        self.backfillProgress = backfillProgress
        self.coverageNotes = coverageNotes
    }
}

public enum HealthMetricDisplayState: Equatable, Sendable {
    case loading
    case available
    case knownZero
    case partial
    case stale
    case empty
    case notEnrolled
    case unavailable
    case failed(String)
}

public enum HealthMetricCoverageState: String, Codable, Hashable, Sendable {
    case full
    case partial
    case none
    case unavailable
}

public struct HealthMetricCoverage: Equatable, Hashable, Sendable {
    public let state: HealthMetricCoverageState
    public let sampleCount: Int
    public let coveredDayCount: Int?
    public let requestedDayCount: Int?
    public let firstDate: Date?
    public let lastDate: Date?
    public let note: String?

    public init(
        state: HealthMetricCoverageState,
        sampleCount: Int,
        coveredDayCount: Int? = nil,
        requestedDayCount: Int? = nil,
        firstDate: Date? = nil,
        lastDate: Date? = nil,
        note: String? = nil
    ) {
        self.state = state
        self.sampleCount = sampleCount
        self.coveredDayCount = coveredDayCount
        self.requestedDayCount = requestedDayCount
        self.firstDate = firstDate
        self.lastDate = lastDate
        self.note = note
    }
}

public struct HealthMetricSample: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let metricID: HealthMetricID
    public let date: Date
    public let value: Double
    public let unit: String
    public let sourceLabel: String?
    public let method: String?
    public let isDerived: Bool
    public let isPartial: Bool
    public let relatedWorkoutSampleID: String?
    public let relatedWorkoutTitle: String?
    public let note: String?

    public init(
        id: String,
        metricID: HealthMetricID,
        date: Date,
        value: Double,
        unit: String? = nil,
        sourceLabel: String? = nil,
        method: String? = nil,
        isDerived: Bool = false,
        isPartial: Bool = false,
        relatedWorkoutSampleID: String? = nil,
        relatedWorkoutTitle: String? = nil,
        note: String? = nil
    ) {
        self.id = id
        self.metricID = metricID
        self.date = date
        self.value = value
        self.unit = unit ?? metricID.unit
        self.sourceLabel = sourceLabel
        self.method = method
        self.isDerived = isDerived
        self.isPartial = isPartial
        self.relatedWorkoutSampleID = relatedWorkoutSampleID
        self.relatedWorkoutTitle = relatedWorkoutTitle
        self.note = note
    }
}

public enum HealthChartGranularity: String, Codable, Hashable, Sendable {
    case reading
    case day
    case week
    case month
}

public struct HealthChartPoint: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let date: Date
    public let endDate: Date
    public let value: Double
    public let unit: String
    public let sampleCount: Int
    public let granularity: HealthChartGranularity
    public let sourceLabel: String?
    public let isDerived: Bool
    public let isPartial: Bool
    public let connectsToPrevious: Bool
    public let accessibilityLabel: String

    public init(
        id: String,
        date: Date,
        endDate: Date,
        value: Double,
        unit: String,
        sampleCount: Int = 1,
        granularity: HealthChartGranularity,
        sourceLabel: String? = nil,
        isDerived: Bool = false,
        isPartial: Bool = false,
        connectsToPrevious: Bool = false,
        accessibilityLabel: String
    ) {
        self.id = id
        self.date = date
        self.endDate = endDate
        self.value = value
        self.unit = unit
        self.sampleCount = sampleCount
        self.granularity = granularity
        self.sourceLabel = sourceLabel
        self.isDerived = isDerived
        self.isPartial = isPartial
        self.connectsToPrevious = connectsToPrevious
        self.accessibilityLabel = accessibilityLabel
    }
}

public enum HealthMetricComparisonKind: String, Codable, Hashable, Sendable {
    case baseline
    case priorPeriod
}

public struct HealthMetricComparison: Equatable, Hashable, Sendable {
    public let kind: HealthMetricComparisonKind
    public let label: String
    public let currentValue: Double
    public let referenceValue: Double
    public let absoluteDifference: Double
    public let percentDifference: Double?
    public let referenceStartDate: Date?
    public let referenceEndDate: Date?

    public init(
        kind: HealthMetricComparisonKind,
        label: String,
        currentValue: Double,
        referenceValue: Double,
        absoluteDifference: Double,
        percentDifference: Double? = nil,
        referenceStartDate: Date? = nil,
        referenceEndDate: Date? = nil
    ) {
        self.kind = kind
        self.label = label
        self.currentValue = currentValue
        self.referenceValue = referenceValue
        self.absoluteDifference = absoluteDifference
        self.percentDifference = percentDifference
        self.referenceStartDate = referenceStartDate
        self.referenceEndDate = referenceEndDate
    }
}

public struct HealthMetricBaseline: Equatable, Hashable, Sendable {
    public let label: String
    public let value: Double
    public let difference: Double
    public let percentDifference: Double?
    public let sourceNote: String?

    public init(
        label: String,
        value: Double,
        difference: Double,
        percentDifference: Double? = nil,
        sourceNote: String? = nil
    ) {
        self.label = label
        self.value = value
        self.difference = difference
        self.percentDifference = percentDifference
        self.sourceNote = sourceNote
    }
}

public struct HealthMetricSupplementaryReading: Equatable, Hashable, Sendable {
    public let label: String
    public let value: Double
    public let unit: String
    public let date: Date?
    public let note: String?

    public init(
        label: String,
        value: Double,
        unit: String,
        date: Date? = nil,
        note: String? = nil
    ) {
        self.label = label
        self.value = value
        self.unit = unit
        self.date = date
        self.note = note
    }
}

public struct HealthMetricProvenance: Equatable, Hashable, Sendable {
    public let sourceLabels: [String]
    public let method: String?
    public let derivation: String?
    public let freshness: HealthFreshness
    public let coverageNote: String?

    public init(
        sourceLabels: [String],
        method: String? = nil,
        derivation: String? = nil,
        freshness: HealthFreshness,
        coverageNote: String? = nil
    ) {
        self.sourceLabels = sourceLabels
        self.method = method
        self.derivation = derivation
        self.freshness = freshness
        self.coverageNote = coverageNote
    }
}

public struct HealthMetricSummary: Identifiable, Equatable, Sendable {
    public var id: HealthMetricID { metricID }
    public let metricID: HealthMetricID
    public let title: String
    public let unit: String
    public let aggregatedUnit: String
    public let precision: Int
    public let state: HealthMetricDisplayState
    public let latest: HealthMetricSample?
    public let latestAvailable: HealthMetricSample?
    public let isLatestOutsideSelectedRange: Bool
    public let aggregateValue: Double?
    public let aggregateLabel: String?
    public let comparison: HealthMetricComparison?
    public let baseline: HealthMetricBaseline?
    public let supplementary: [HealthMetricSupplementaryReading]
    public let sourceSummary: String?
    public let coverage: HealthMetricCoverage
    public let chartPoints: [HealthChartPoint]
    public let note: String?

    public init(
        metricID: HealthMetricID,
        state: HealthMetricDisplayState,
        latest: HealthMetricSample?,
        latestAvailable: HealthMetricSample?,
        isLatestOutsideSelectedRange: Bool,
        aggregateValue: Double? = nil,
        aggregateLabel: String? = nil,
        comparison: HealthMetricComparison? = nil,
        baseline: HealthMetricBaseline? = nil,
        supplementary: [HealthMetricSupplementaryReading] = [],
        sourceSummary: String? = nil,
        coverage: HealthMetricCoverage,
        chartPoints: [HealthChartPoint],
        note: String? = nil
    ) {
        self.metricID = metricID
        self.title = metricID.title
        self.unit = metricID.unit
        self.aggregatedUnit = metricID.aggregatedUnit
        self.precision = metricID.precision
        self.state = state
        self.latest = latest
        self.latestAvailable = latestAvailable
        self.isLatestOutsideSelectedRange = isLatestOutsideSelectedRange
        self.aggregateValue = aggregateValue
        self.aggregateLabel = aggregateLabel
        self.comparison = comparison
        self.baseline = baseline
        self.supplementary = supplementary
        self.sourceSummary = sourceSummary
        self.coverage = coverage
        self.chartPoints = chartPoints
        self.note = note
    }
}

public struct HealthMetricDetail: Equatable, Sendable {
    public let metricID: HealthMetricID
    public let summary: HealthMetricSummary
    public let chartPoints: [HealthChartPoint]
    public let samples: [HealthMetricSample]
    public let baseline: HealthMetricBaseline?
    public let comparison: HealthMetricComparison?
    public let supplementary: [HealthMetricSupplementaryReading]
    public let coverage: HealthMetricCoverage
    public let provenance: HealthMetricProvenance
    public let sleepNights: [HealthSleepNight]
    public let bodyComposition: HealthBodyCompositionBreakdown?

    public init(
        metricID: HealthMetricID,
        summary: HealthMetricSummary,
        chartPoints: [HealthChartPoint],
        samples: [HealthMetricSample],
        baseline: HealthMetricBaseline? = nil,
        comparison: HealthMetricComparison? = nil,
        supplementary: [HealthMetricSupplementaryReading] = [],
        coverage: HealthMetricCoverage,
        provenance: HealthMetricProvenance,
        sleepNights: [HealthSleepNight] = [],
        bodyComposition: HealthBodyCompositionBreakdown? = nil
    ) {
        self.metricID = metricID
        self.summary = summary
        self.chartPoints = chartPoints
        self.samples = samples
        self.baseline = baseline
        self.comparison = comparison
        self.supplementary = supplementary
        self.coverage = coverage
        self.provenance = provenance
        self.sleepNights = sleepNights
        self.bodyComposition = bodyComposition
    }
}

public enum HealthActivityKind: String, Codable, CaseIterable, Hashable, Sendable {
    case lifting
    case cycling
    case walking
    case stretching
    case meditation
    case hiking
    case running
    case swimming
    case yoga
    case other

    public var title: String {
        switch self {
        case .lifting: return "Lifting"
        case .cycling: return "Cycling"
        case .walking: return "Walking"
        case .stretching: return "Stretching"
        case .meditation: return "Meditation"
        case .hiking: return "Hiking"
        case .running: return "Running"
        case .swimming: return "Swimming"
        case .yoga: return "Yoga"
        case .other: return "Other activity"
        }
    }
}

public struct HealthActivityBreakdownItem: Identifiable, Equatable, Hashable, Sendable {
    public var id: HealthActivityKind { kind }
    public let kind: HealthActivityKind
    public let durationSeconds: Double
    public let activityCount: Int

    public init(kind: HealthActivityKind, durationSeconds: Double, activityCount: Int) {
        self.kind = kind
        self.durationSeconds = durationSeconds
        self.activityCount = activityCount
    }
}

public struct HealthRecentActivity: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let kind: HealthActivityKind
    public let date: Date
    public let durationSeconds: Double?
    public let sourceLabel: String
    public let provider: String?
    public let canonicalID: String?
    public let healthSampleID: String?
    public let isMatched: Bool
    public let isAmbiguous: Bool

    public init(
        id: String,
        title: String,
        kind: HealthActivityKind,
        date: Date,
        durationSeconds: Double?,
        sourceLabel: String,
        provider: String? = nil,
        canonicalID: String? = nil,
        healthSampleID: String? = nil,
        isMatched: Bool = false,
        isAmbiguous: Bool = false
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.date = date
        self.durationSeconds = durationSeconds
        self.sourceLabel = sourceLabel
        self.provider = provider
        self.canonicalID = canonicalID
        self.healthSampleID = healthSampleID
        self.isMatched = isMatched
        self.isAmbiguous = isAmbiguous
    }
}
