import Foundation

public struct HealthWeightRecord: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let date: String
    public let weightLbs: Double
    public let source: String?
    public let syncedAt: String?

    public init(
        id: String,
        date: String,
        weightLbs: Double,
        source: String? = nil,
        syncedAt: String? = nil
    ) {
        self.id = id
        self.date = date
        self.weightLbs = weightLbs
        self.source = source
        self.syncedAt = syncedAt
    }
}

public struct HealthRecoveryBaseline: Codable, Hashable, Sendable {
    public let hrvMedian: Double
    public let hrvStdDev: Double
    public let rhrMedian: Double
    public let calculatedAt: String?
    public let sampleCount: Int?

    public init(
        hrvMedian: Double,
        hrvStdDev: Double,
        rhrMedian: Double,
        calculatedAt: String? = nil,
        sampleCount: Int? = nil
    ) {
        self.hrvMedian = hrvMedian
        self.hrvStdDev = hrvStdDev
        self.rhrMedian = rhrMedian
        self.calculatedAt = calculatedAt
        self.sampleCount = sampleCount
    }
}

public struct HealthCyclingVO2MaxRecord: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let date: String
    public let value: Double
    public let method: String?
    public let sourcePower: Double?
    public let sourceWeight: Double?
    public let activityId: String?

    public init(
        id: String,
        date: String,
        value: Double,
        method: String? = nil,
        sourcePower: Double? = nil,
        sourceWeight: Double? = nil,
        activityId: String? = nil
    ) {
        self.id = id
        self.date = date
        self.value = value
        self.method = method
        self.sourcePower = sourcePower
        self.sourceWeight = sourceWeight
        self.activityId = activityId
    }
}

public enum HealthTrainingKind: String, Codable, CaseIterable, Hashable, Sendable {
    case lift
    case ride
    case stretch
    case meditation

    public var title: String {
        switch self {
        case .lift: return "Lift"
        case .ride: return "Ride"
        case .stretch: return "Stretch"
        case .meditation: return "Meditation"
        }
    }
}

public enum HealthTrainingEntryStatus: String, Codable, Hashable, Sendable {
    case completed
    case missed
    case pending
    case planned
    case fulfilled
    case paused
}

public enum HealthTrainingAdherence: String, Codable, Hashable, Sendable {
    case completed
    case missed
    case excluded
}

public struct HealthTrainingEntry: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let date: String
    public let time: Date?
    public let minutes: Int?
    public let name: String
    public let kind: HealthTrainingKind
    public let status: HealthTrainingEntryStatus
    public let reason: String
    public let credit: Int
    public let scheduledDate: String?
    public let planId: String?
    public let adherence: HealthTrainingAdherence

    public init(
        id: String,
        date: String,
        time: Date? = nil,
        minutes: Int? = nil,
        name: String,
        kind: HealthTrainingKind,
        status: HealthTrainingEntryStatus,
        reason: String,
        credit: Int,
        scheduledDate: String? = nil,
        planId: String? = nil,
        adherence: HealthTrainingAdherence = .excluded
    ) {
        self.id = id
        self.date = date
        self.time = time
        self.minutes = minutes
        self.name = name
        self.kind = kind
        self.status = status
        self.reason = reason
        self.credit = credit
        self.scheduledDate = scheduledDate
        self.planId = planId
        self.adherence = adherence
    }
}

public struct HealthTrainingSummary: Codable, Hashable, Sendable {
    public let today: String
    public let timeZone: String
    public let current: Int
    public let best: Int
    public let completed: Int
    public let resolved: Int
    public let pending: Int
    public let percent: Int?
    public let revision: String?
    public let coverageStart: String?
    public let verifiedThrough: String?
    public let delayed: Bool
    public let todayCredit: Int

    public init(
        today: String,
        timeZone: String,
        current: Int,
        best: Int,
        completed: Int,
        resolved: Int,
        pending: Int,
        percent: Int?,
        revision: String? = nil,
        coverageStart: String? = nil,
        verifiedThrough: String? = nil,
        delayed: Bool = false,
        todayCredit: Int = 0
    ) {
        self.today = today
        self.timeZone = timeZone
        self.current = current
        self.best = best
        self.completed = completed
        self.resolved = resolved
        self.pending = pending
        self.percent = percent
        self.revision = revision
        self.coverageStart = coverageStart
        self.verifiedThrough = verifiedThrough
        self.delayed = delayed
        self.todayCredit = todayCredit
    }
}

public extension HealthTrainingSummary {
    static let empty = HealthTrainingSummary(
        today: "",
        timeZone: "",
        current: 0,
        best: 0,
        completed: 0,
        resolved: 0,
        pending: 0,
        percent: nil
    )
}

public struct HealthTrainingCalendar: Codable, Hashable, Sendable {
    public let summary: HealthTrainingSummary
    public let entries: [HealthTrainingEntry]
    public let weekly: [String: [String: Int]]
    public let monthly: [String: [String: Int]]

    public init(
        summary: HealthTrainingSummary,
        entries: [HealthTrainingEntry],
        weekly: [String: [String: Int]] = [:],
        monthly: [String: [String: Int]] = [:]
    ) {
        self.summary = summary
        self.entries = entries
        self.weekly = weekly
        self.monthly = monthly
    }
}

public struct HealthTrainingSummaryData: Equatable, Sendable {
    public let currentStreak: Int
    public let bestStreak: Int
    public let periodCompleted: Int
    public let periodEligible: Int
    public let periodAdherencePercent: Int?
    public let last28DayCompleted: Int
    public let last28DayResolved: Int
    public let last28DayPercent: Int?
    public let pendingCount: Int
    public let todayCredit: Int
    public let isDelayed: Bool
    public let todayDate: Date?
    public let coverageStartDate: Date?
    public let verifiedThroughDate: Date?
    public let timeZoneIdentifier: String
    public let todayString: String

    public init(
        currentStreak: Int,
        bestStreak: Int,
        periodCompleted: Int,
        periodEligible: Int,
        periodAdherencePercent: Int?,
        last28DayCompleted: Int,
        last28DayResolved: Int,
        last28DayPercent: Int?,
        pendingCount: Int,
        todayCredit: Int,
        isDelayed: Bool,
        todayDate: Date?,
        coverageStartDate: Date?,
        verifiedThroughDate: Date?,
        timeZoneIdentifier: String,
        todayString: String
    ) {
        self.currentStreak = currentStreak
        self.bestStreak = bestStreak
        self.periodCompleted = periodCompleted
        self.periodEligible = periodEligible
        self.periodAdherencePercent = periodAdherencePercent
        self.last28DayCompleted = last28DayCompleted
        self.last28DayResolved = last28DayResolved
        self.last28DayPercent = last28DayPercent
        self.pendingCount = pendingCount
        self.todayCredit = todayCredit
        self.isDelayed = isDelayed
        self.todayDate = todayDate
        self.coverageStartDate = coverageStartDate
        self.verifiedThroughDate = verifiedThroughDate
        self.timeZoneIdentifier = timeZoneIdentifier
        self.todayString = todayString
    }
}

public struct HealthTrainingDay: Identifiable, Equatable, Sendable {
    public var id: String { dateString }
    public let date: Date
    public let dateString: String
    public let entries: [HealthTrainingEntry]

    public init(date: Date, dateString: String, entries: [HealthTrainingEntry]) {
        self.date = date
        self.dateString = dateString
        self.entries = entries
    }

    public var completedKinds: [HealthTrainingKind] {
        Array(Set(entries.filter { $0.status == .completed }.map(\.kind))).sorted { $0.rawValue < $1.rawValue }
    }

    public var scheduledSessionKinds: [HealthTrainingKind] {
        let kinds = entries
            .filter { $0.scheduledDate != nil && ($0.kind == .lift || $0.kind == .ride) }
            .map(\.kind)
        return Array(Set(kinds)).sorted { $0.rawValue < $1.rawValue }
    }

    public var hasCompletedLiftOrRide: Bool {
        entries.contains {
            $0.status == .completed && ($0.kind == .lift || $0.kind == .ride)
        }
    }

    public var hasPending: Bool {
        entries.contains { $0.status == .pending }
    }

    public var isRestOrNoPlan: Bool {
        scheduledSessionKinds.isEmpty && !hasCompletedLiftOrRide
    }
}

public struct HealthSleepNight: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { dateString }
    public let date: Date
    public let dateString: String
    public let totalSleepMinutes: Int
    public let coreMinutes: Int
    public let deepMinutes: Int
    public let remMinutes: Int
    public let awakeMinutes: Int
    public let sleepEfficiency: Double
    public let sourceLabel: String?

    public init(
        date: Date,
        dateString: String,
        totalSleepMinutes: Int,
        coreMinutes: Int,
        deepMinutes: Int,
        remMinutes: Int,
        awakeMinutes: Int,
        sleepEfficiency: Double,
        sourceLabel: String? = nil
    ) {
        self.date = date
        self.dateString = dateString
        self.totalSleepMinutes = totalSleepMinutes
        self.coreMinutes = coreMinutes
        self.deepMinutes = deepMinutes
        self.remMinutes = remMinutes
        self.awakeMinutes = awakeMinutes
        self.sleepEfficiency = sleepEfficiency
        self.sourceLabel = sourceLabel
    }

    public var totalHours: Double { Double(totalSleepMinutes) / 60.0 }
    public var coreHours: Double { Double(coreMinutes) / 60.0 }
    public var deepHours: Double { Double(deepMinutes) / 60.0 }
    public var remHours: Double { Double(remMinutes) / 60.0 }
    public var hasStageBreakdown: Bool { coreMinutes + deepMinutes + remMinutes > 0 }
    public var isComplete: Bool { totalSleepMinutes > 0 }
}

public struct HealthBodyCompositionBreakdown: Equatable, Hashable, Sendable {
    public let date: Date
    public let sourceLabel: String
    public let weightLbs: Double?
    public let bodyFatPercentage: Double?
    public let leanMassKg: Double?
    public let isLeanMassDerived: Bool
    public let note: String?

    public init(
        date: Date,
        sourceLabel: String,
        weightLbs: Double? = nil,
        bodyFatPercentage: Double? = nil,
        leanMassKg: Double? = nil,
        isLeanMassDerived: Bool = false,
        note: String? = nil
    ) {
        self.date = date
        self.sourceLabel = sourceLabel
        self.weightLbs = weightLbs
        self.bodyFatPercentage = bodyFatPercentage
        self.leanMassKg = leanMassKg
        self.isLeanMassDerived = isLeanMassDerived
        self.note = note
    }
}

public struct HealthOverviewData: Equatable, Sendable {
    public let window: HealthRangeWindow
    public let pinnedMetrics: [HealthMetricSummary]
    public let trainingSummary: HealthTrainingSummaryData?
    public let latestActivity: HealthRecentActivity?
    public let freshness: HealthFreshness
    public let coverage: HealthDataCoverage
    public let state: HealthSourceState
    public let notes: [String]

    public init(
        window: HealthRangeWindow,
        pinnedMetrics: [HealthMetricSummary],
        trainingSummary: HealthTrainingSummaryData?,
        latestActivity: HealthRecentActivity?,
        freshness: HealthFreshness,
        coverage: HealthDataCoverage,
        state: HealthSourceState,
        notes: [String] = []
    ) {
        self.window = window
        self.pinnedMetrics = pinnedMetrics
        self.trainingSummary = trainingSummary
        self.latestActivity = latestActivity
        self.freshness = freshness
        self.coverage = coverage
        self.state = state
        self.notes = notes
    }
}

public struct HealthTrainingData: Equatable, Sendable {
    public let window: HealthRangeWindow
    public let summary: HealthTrainingSummaryData?
    public let entries: [HealthTrainingEntry]
    public let days: [HealthTrainingDay]
    public let confirmedActivities: [HealthRecentActivity]
    public let uncertainActivities: [HealthRecentActivity]
    public let totalRecordedSeconds: Double
    public let uncertainRecordedSeconds: Double
    public let breakdown: [HealthActivityBreakdownItem]
    public let latestActivity: HealthRecentActivity?
    public let coverage: HealthDataCoverage
    public let state: HealthSourceState
    public let summaryState: HealthSourceState
    public let calendarState: HealthSourceState
    public let notes: [String]

    public init(
        window: HealthRangeWindow,
        summary: HealthTrainingSummaryData?,
        entries: [HealthTrainingEntry],
        days: [HealthTrainingDay],
        confirmedActivities: [HealthRecentActivity],
        uncertainActivities: [HealthRecentActivity],
        totalRecordedSeconds: Double,
        uncertainRecordedSeconds: Double,
        breakdown: [HealthActivityBreakdownItem],
        latestActivity: HealthRecentActivity?,
        coverage: HealthDataCoverage,
        state: HealthSourceState,
        summaryState: HealthSourceState,
        calendarState: HealthSourceState,
        notes: [String] = []
    ) {
        self.window = window
        self.summary = summary
        self.entries = entries
        self.days = days
        self.confirmedActivities = confirmedActivities
        self.uncertainActivities = uncertainActivities
        self.totalRecordedSeconds = totalRecordedSeconds
        self.uncertainRecordedSeconds = uncertainRecordedSeconds
        self.breakdown = breakdown
        self.latestActivity = latestActivity
        self.coverage = coverage
        self.state = state
        self.summaryState = summaryState
        self.calendarState = calendarState
        self.notes = notes
    }
}

public struct HealthRecoveryData: Equatable, Sendable {
    public let window: HealthRangeWindow
    public let baseline: HealthRecoveryBaseline?
    public let sleep: HealthMetricDetail
    public let hrv: HealthMetricDetail
    public let restingHeartRate: HealthMetricDetail
    public let respiratoryRate: HealthMetricDetail
    public let wristTemperature: HealthMetricDetail
    public let sleepNights: [HealthSleepNight]
    public let averageSleepHours: Double?
    public let averageSleepNightCount: Int
    public let lastNight: HealthSleepNight?
    public let coverage: HealthDataCoverage
    public let notes: [String]

    public init(
        window: HealthRangeWindow,
        baseline: HealthRecoveryBaseline?,
        sleep: HealthMetricDetail,
        hrv: HealthMetricDetail,
        restingHeartRate: HealthMetricDetail,
        respiratoryRate: HealthMetricDetail,
        wristTemperature: HealthMetricDetail,
        sleepNights: [HealthSleepNight],
        averageSleepHours: Double?,
        averageSleepNightCount: Int,
        lastNight: HealthSleepNight?,
        coverage: HealthDataCoverage,
        notes: [String] = []
    ) {
        self.window = window
        self.baseline = baseline
        self.sleep = sleep
        self.hrv = hrv
        self.restingHeartRate = restingHeartRate
        self.respiratoryRate = respiratoryRate
        self.wristTemperature = wristTemperature
        self.sleepNights = sleepNights
        self.averageSleepHours = averageSleepHours
        self.averageSleepNightCount = averageSleepNightCount
        self.lastNight = lastNight
        self.coverage = coverage
        self.notes = notes
    }
}

public struct HealthBodyData: Equatable, Sendable {
    public let window: HealthRangeWindow
    public let weight: HealthMetricDetail
    public let bodyFat: HealthMetricDetail
    public let leanMass: HealthMetricDetail
    public let composition: HealthBodyCompositionBreakdown?
    public let coverage: HealthDataCoverage
    public let notes: [String]

    public init(
        window: HealthRangeWindow,
        weight: HealthMetricDetail,
        bodyFat: HealthMetricDetail,
        leanMass: HealthMetricDetail,
        composition: HealthBodyCompositionBreakdown?,
        coverage: HealthDataCoverage,
        notes: [String] = []
    ) {
        self.window = window
        self.weight = weight
        self.bodyFat = bodyFat
        self.leanMass = leanMass
        self.composition = composition
        self.coverage = coverage
        self.notes = notes
    }
}

public struct HealthCardioData: Equatable, Sendable {
    public let window: HealthRangeWindow
    public let steps: HealthMetricDetail
    public let walkingMinutes: HealthMetricDetail
    public let heartRateRecovery: HealthMetricDetail
    public let cardioFitness: HealthMetricDetail
    public let cyclingVO2Max: HealthMetricDetail
    public let coverage: HealthDataCoverage
    public let notes: [String]

    public init(
        window: HealthRangeWindow,
        steps: HealthMetricDetail,
        walkingMinutes: HealthMetricDetail,
        heartRateRecovery: HealthMetricDetail,
        cardioFitness: HealthMetricDetail,
        cyclingVO2Max: HealthMetricDetail,
        coverage: HealthDataCoverage,
        notes: [String] = []
    ) {
        self.window = window
        self.steps = steps
        self.walkingMinutes = walkingMinutes
        self.heartRateRecovery = heartRateRecovery
        self.cardioFitness = cardioFitness
        self.cyclingVO2Max = cyclingVO2Max
        self.coverage = coverage
        self.notes = notes
    }
}
