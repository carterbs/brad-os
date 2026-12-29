import Foundation

/// API error codes matching server responses
public enum APIErrorCode: String, Codable, Sendable {
    case notFound = "NOT_FOUND"
    case validationError = "VALIDATION_ERROR"
    case conflict = "CONFLICT"
    case forbidden = "FORBIDDEN"
    case internalError = "INTERNAL_ERROR"
    case networkError = "NETWORK_ERROR"
    case decodingError = "DECODING_ERROR"
    case unknown = "UNKNOWN_ERROR"
    case healthSyncNotConfigured = "HEALTH_SYNC_NOT_CONFIGURED"
    case staleGeneration = "STALE_GENERATION"
    case deletionPending = "DELETION_PENDING"
    case notEnrolled = "NOT_ENROLLED"
    case payloadTooLarge = "PAYLOAD_TOO_LARGE"
    case reportingTimeZoneMismatch = "REPORTING_TIME_ZONE_MISMATCH"
    case mealPlanningPaused = "MEAL_PLANNING_PAUSED"
    case vacationPolicyConflict = "VACATION_POLICY_CONFLICT"
    case weekInPast = "WEEK_IN_PAST"
    case sessionConflict = "SESSION_CONFLICT"
    case vacationUnavailable = "VACATION_UNAVAILABLE"
}

/// Structured details returned with conflict and policy errors.
public struct APIErrorDetails: Codable, Equatable, Sendable {
    public let currentRevision: Int?
    public let snapshot: VacationSnapshot?
    public let weekStart: String?
    public let policyRevision: Int?
    public let awayDayIndices: [Int]?
    public let vacationPause: WorkoutVacationPause?

    public init(
        currentRevision: Int? = nil,
        snapshot: VacationSnapshot? = nil,
        weekStart: String? = nil,
        policyRevision: Int? = nil,
        awayDayIndices: [Int]? = nil,
        vacationPause: WorkoutVacationPause? = nil
    ) {
        self.currentRevision = currentRevision
        self.snapshot = snapshot
        self.weekStart = weekStart
        self.policyRevision = policyRevision
        self.awayDayIndices = awayDayIndices
        self.vacationPause = vacationPause
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let snake = try decoder.container(keyedBy: SnakeCodingKeys.self)
        currentRevision = try container.decodeIfPresent(Int.self, forKey: .currentRevision)
            ?? snake.decodeIfPresent(Int.self, forKey: .current_revision)
        snapshot = try container.decodeIfPresent(VacationSnapshot.self, forKey: .snapshot)
        weekStart = try container.decodeIfPresent(String.self, forKey: .weekStart)
            ?? snake.decodeIfPresent(String.self, forKey: .week_start)
        policyRevision = try container.decodeIfPresent(Int.self, forKey: .policyRevision)
            ?? snake.decodeIfPresent(Int.self, forKey: .policy_revision)
        awayDayIndices = try container.decodeIfPresent([Int].self, forKey: .awayDayIndices)
            ?? snake.decodeIfPresent([Int].self, forKey: .away_day_indices)
        vacationPause = try container.decodeIfPresent(WorkoutVacationPause.self, forKey: .vacationPause)
    }

    public enum CodingKeys: String, CodingKey {
        case currentRevision, snapshot, weekStart, policyRevision, awayDayIndices, vacationPause
    }

    private enum SnakeCodingKeys: String, CodingKey {
        case current_revision, week_start, policy_revision, away_day_indices
    }
}

/// Structured API error with code and message
public struct APIError: Error, LocalizedError, Sendable {
    public let code: APIErrorCode
    public let message: String
    public let statusCode: Int?
    public let details: APIErrorDetails?

    public var errorDescription: String? { message }

    public init(
        code: APIErrorCode,
        message: String,
        statusCode: Int? = nil,
        details: APIErrorDetails? = nil
    ) {
        self.code = code
        self.message = message
        self.statusCode = statusCode
        self.details = details
    }

    // MARK: - Computed Properties

    public var isValidationError: Bool {
        code == .validationError
    }

    public var isNotFoundError: Bool {
        code == .notFound
    }

    public var isNetworkError: Bool {
        code == .networkError
    }

    // MARK: - Convenience Initializers

    public static func notFound(_ message: String) -> APIError {
        APIError(code: .notFound, message: message, statusCode: 404)
    }

    public static func validation(_ message: String) -> APIError {
        APIError(code: .validationError, message: message, statusCode: 400)
    }

    public static func conflict(_ message: String) -> APIError {
        APIError(code: .conflict, message: message, statusCode: 409)
    }

    public static func forbidden(_ message: String) -> APIError {
        APIError(code: .forbidden, message: message, statusCode: 403)
    }

    public static func internalError(_ message: String) -> APIError {
        APIError(code: .internalError, message: message, statusCode: 500)
    }

    public static func network(_ error: Error) -> APIError {
        APIError(code: .networkError, message: error.localizedDescription, statusCode: nil)
    }

    public static func decoding(_ error: Error) -> APIError {
        APIError(code: .decodingError, message: "Failed to decode response: \(String(describing: error))", statusCode: nil)
    }

    public static func unknown(_ message: String, statusCode: Int? = nil) -> APIError {
        APIError(code: .unknown, message: message, statusCode: statusCode)
    }
}
