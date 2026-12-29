import Foundation

public enum VacationCoverageStatus: String, Codable, Equatable, Sendable {
    case complete
    case partial
    case unknown
}

public enum VacationLiftCoverage: String, Codable, Equatable, Sendable {
    case complete
    case unknown
}

public struct VacationRideCoverage: Codable, Equatable, Sendable {
    public let status: VacationCoverageStatus
    public let coveredFrom: String?
    public let coveredThrough: String?
    public let unknownDates: [String]
    public let verifiedThrough: String?
    public let cacheFetchedAt: Date?

    public init(
        status: VacationCoverageStatus,
        coveredFrom: String?,
        coveredThrough: String?,
        unknownDates: [String],
        verifiedThrough: String?,
        cacheFetchedAt: Date?
    ) {
        self.status = status
        self.coveredFrom = coveredFrom
        self.coveredThrough = coveredThrough
        self.unknownDates = unknownDates
        self.verifiedThrough = verifiedThrough
        self.cacheFetchedAt = cacheFetchedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        status = try container.decode(VacationCoverageStatus.self, forKey: .status)
        coveredFrom = try container.decodeIfPresent(String.self, forKey: .coveredFrom)
        coveredThrough = try container.decodeIfPresent(String.self, forKey: .coveredThrough)
        unknownDates = try container.decodeIfPresent([String].self, forKey: .unknownDates) ?? []
        verifiedThrough = try container.decodeIfPresent(String.self, forKey: .verifiedThrough)
        cacheFetchedAt = try container.decodeIfPresent(Date.self, forKey: .cacheFetchedAt)
    }

    public enum CodingKeys: String, CodingKey {
        case status, coveredFrom, coveredThrough, unknownDates, verifiedThrough, cacheFetchedAt
    }
}

public struct VacationTrainingPreview: Codable, Equatable, Sendable {
    public let changedDates: [String]
    public let pausedDatesBefore: [String]
    public let pausedDatesAfter: [String]
    public let liftCoverage: VacationLiftCoverage
    public let liftIds: [String]
    public let rideIds: [String]
    public let inProgressWorkoutIds: [String]
    public let rideCoverage: VacationRideCoverage

    public init(
        changedDates: [String],
        pausedDatesBefore: [String],
        pausedDatesAfter: [String],
        liftCoverage: VacationLiftCoverage,
        liftIds: [String],
        rideIds: [String],
        inProgressWorkoutIds: [String],
        rideCoverage: VacationRideCoverage
    ) {
        self.changedDates = changedDates
        self.pausedDatesBefore = pausedDatesBefore
        self.pausedDatesAfter = pausedDatesAfter
        self.liftCoverage = liftCoverage
        self.liftIds = liftIds
        self.rideIds = rideIds
        self.inProgressWorkoutIds = inProgressWorkoutIds
        self.rideCoverage = rideCoverage
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        changedDates = try container.decodeIfPresent([String].self, forKey: .changedDates) ?? []
        pausedDatesBefore = try container.decodeIfPresent([String].self, forKey: .pausedDatesBefore) ?? []
        pausedDatesAfter = try container.decodeIfPresent([String].self, forKey: .pausedDatesAfter) ?? []
        liftCoverage = try container.decodeIfPresent(VacationLiftCoverage.self, forKey: .liftCoverage) ?? .unknown
        liftIds = try container.decodeIfPresent([String].self, forKey: .liftIds) ?? []
        rideIds = try container.decodeIfPresent([String].self, forKey: .rideIds) ?? []
        inProgressWorkoutIds = try container.decodeIfPresent([String].self, forKey: .inProgressWorkoutIds) ?? []
        rideCoverage = try container.decode(VacationRideCoverage.self, forKey: .rideCoverage)
    }

    public enum CodingKeys: String, CodingKey {
        case changedDates, pausedDatesBefore, pausedDatesAfter, liftCoverage
        case liftIds, rideIds, inProgressWorkoutIds, rideCoverage
    }
}

public struct VacationMealsWeekPreview: Codable, Equatable, Sendable {
    public let weekStart: String
    public let awayDayIndices: [Int]

    public init(weekStart: String, awayDayIndices: [Int]) {
        self.weekStart = weekStart
        self.awayDayIndices = awayDayIndices
    }
}

public struct VacationMealsPreview: Codable, Equatable, Sendable {
    public let changedDates: [String]
    public let pausedDatesBefore: [String]
    public let pausedDatesAfter: [String]
    public let weeks: [VacationMealsWeekPreview]

    public init(
        changedDates: [String],
        pausedDatesBefore: [String],
        pausedDatesAfter: [String],
        weeks: [VacationMealsWeekPreview]
    ) {
        self.changedDates = changedDates
        self.pausedDatesBefore = pausedDatesBefore
        self.pausedDatesAfter = pausedDatesAfter
        self.weeks = weeks
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        changedDates = try container.decodeIfPresent([String].self, forKey: .changedDates) ?? []
        pausedDatesBefore = try container.decodeIfPresent([String].self, forKey: .pausedDatesBefore) ?? []
        pausedDatesAfter = try container.decodeIfPresent([String].self, forKey: .pausedDatesAfter) ?? []
        weeks = try container.decodeIfPresent([VacationMealsWeekPreview].self, forKey: .weeks) ?? []
    }

    public enum CodingKeys: String, CodingKey {
        case changedDates, pausedDatesBefore, pausedDatesAfter, weeks
    }
}

/// Read-only change preview returned by POST /vacations/preview.
public struct VacationPreview: Codable, Equatable, Sendable {
    public let action: VacationAction
    public let revision: Int
    public let planningDate: String
    public let planningTimeZone: String
    public let verifiedAt: Date
    public let effectiveDate: String
    public let days: Int
    public let returnDate: String?
    public let phaseBefore: VacationPhase
    public let phaseAfter: VacationPhase
    public let windowsBefore: [VacationWindow]
    public let windowsAfter: [VacationWindow]
    public let targetWindow: VacationWindow?
    public let training: VacationTrainingPreview
    public let meals: VacationMealsPreview
    public let unchanged: [String]

    public init(
        action: VacationAction,
        revision: Int,
        planningDate: String,
        planningTimeZone: String,
        verifiedAt: Date,
        effectiveDate: String,
        days: Int,
        returnDate: String?,
        phaseBefore: VacationPhase,
        phaseAfter: VacationPhase,
        windowsBefore: [VacationWindow],
        windowsAfter: [VacationWindow],
        targetWindow: VacationWindow?,
        training: VacationTrainingPreview,
        meals: VacationMealsPreview,
        unchanged: [String]
    ) {
        self.action = action
        self.revision = revision
        self.planningDate = planningDate
        self.planningTimeZone = planningTimeZone
        self.verifiedAt = verifiedAt
        self.effectiveDate = effectiveDate
        self.days = days
        self.returnDate = returnDate
        self.phaseBefore = phaseBefore
        self.phaseAfter = phaseAfter
        self.windowsBefore = windowsBefore
        self.windowsAfter = windowsAfter
        self.targetWindow = targetWindow
        self.training = training
        self.meals = meals
        self.unchanged = unchanged
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        action = try container.decode(VacationAction.self, forKey: .action)
        revision = try container.decode(Int.self, forKey: .revision)
        planningDate = try container.decode(String.self, forKey: .planningDate)
        planningTimeZone = try container.decode(String.self, forKey: .planningTimeZone)
        verifiedAt = try container.decode(Date.self, forKey: .verifiedAt)
        effectiveDate = try container.decode(String.self, forKey: .effectiveDate)
        days = try container.decode(Int.self, forKey: .days)
        returnDate = try container.decodeIfPresent(String.self, forKey: .returnDate)
        phaseBefore = try container.decode(VacationPhase.self, forKey: .phaseBefore)
        phaseAfter = try container.decode(VacationPhase.self, forKey: .phaseAfter)
        windowsBefore = try container.decode([VacationWindow].self, forKey: .windowsBefore)
        windowsAfter = try container.decode([VacationWindow].self, forKey: .windowsAfter)
        targetWindow = try container.decodeIfPresent(VacationWindow.self, forKey: .targetWindow)
        training = try container.decode(VacationTrainingPreview.self, forKey: .training)
        meals = try container.decode(VacationMealsPreview.self, forKey: .meals)
        unchanged = try container.decodeIfPresent([String].self, forKey: .unchanged) ?? []
    }

    public enum CodingKeys: String, CodingKey {
        case action, revision, planningDate, planningTimeZone, verifiedAt, effectiveDate, days, returnDate
        case phaseBefore, phaseAfter, windowsBefore, windowsAfter, targetWindow, training, meals, unchanged
    }
}
