import Foundation

/// A returned row with a null session means the exercise has no logged sets.
/// An omitted row indicates that the comparison could not be read.
public struct PreviousExerciseSessionResult: Codable, Equatable, Sendable {
    public let exerciseId: String
    public let session: PreviousExerciseSession?

    enum CodingKeys: String, CodingKey {
        case exerciseId = "exercise_id"
        case session
    }

    public init(exerciseId: String, session: PreviousExerciseSession?) {
        self.exerciseId = exerciseId
        self.session = session
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        exerciseId = try container.decode(String.self, forKey: .exerciseId)
        session = try container.decode(PreviousExerciseSession?.self, forKey: .session)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(exerciseId, forKey: .exerciseId)
        try container.encode(session, forKey: .session)
    }
}

/// The latest workout session with at least one logged working set for one exercise.
public struct PreviousExerciseSession: Codable, Equatable, Identifiable, Sendable {
    public var id: String { workoutId }

    public let exerciseId: String
    public let workoutId: String
    public let completedAt: Date?
    public let startedAt: Date?
    public let scheduledDate: Date
    public let sets: [PreviousExerciseSet]

    public enum CodingKeys: String, CodingKey {
        case exerciseId = "exercise_id"
        case workoutId = "workout_id"
        case completedAt = "completed_at"
        case startedAt = "started_at"
        case scheduledDate = "scheduled_date"
        case sets
    }

    public init(
        exerciseId: String,
        workoutId: String,
        completedAt: Date?,
        startedAt: Date? = nil,
        scheduledDate: Date,
        sets: [PreviousExerciseSet]
    ) {
        self.exerciseId = exerciseId
        self.workoutId = workoutId
        self.completedAt = completedAt
        self.startedAt = startedAt
        self.scheduledDate = scheduledDate
        self.sets = sets.sorted { $0.setNumber < $1.setNumber }
    }

    /// Effective date used to rank and display this session: the source workout's
    /// completion time, then its start time. Scheduled date is the legacy fallback.
    public var sessionDate: Date {
        completedAt ?? startedAt ?? scheduledDate
    }

    /// Last actual set recorded in this session, not its planned target.
    public var latestRecordedSet: PreviousExerciseSet? {
        sets
            .filter { $0.status == .completed && $0.hasRecordedValues }
            .max { $0.setNumber < $1.setNumber }
    }

    public func set(forNumber number: Int) -> PreviousExerciseSet? {
        sets.first { $0.setNumber == number }
    }

    /// The union of current and previous working-set ordinals, in display order.
    public func alignedSetNumbers(with currentSetNumbers: [Int]) -> [Int] {
        Set(currentSetNumbers + sets.map(\.setNumber)).sorted()
    }
}

/// Read-only actuals and status for a previous working-set position.
public struct PreviousExerciseSet: Codable, Equatable, Identifiable, Sendable {
    public var id: Int { setNumber }

    public let setNumber: Int
    public let status: SetStatus
    public let actualWeight: Double?
    public let actualReps: Int?

    public enum CodingKeys: String, CodingKey {
        case setNumber = "set_number"
        case status
        case actualWeight = "actual_weight"
        case actualReps = "actual_reps"
    }

    public init(setNumber: Int, status: SetStatus, actualWeight: Double?, actualReps: Int?) {
        self.setNumber = setNumber
        self.status = status
        self.actualWeight = actualWeight
        self.actualReps = actualReps
    }

    public var hasRecordedValues: Bool {
        status == .completed && actualWeight != nil && actualReps != nil
    }

    /// A dash marks a missing or incomplete actual; planned targets never appear here.
    public var comparisonText: String {
        switch status {
        case .skipped:
            return "Skipped"
        case .pending:
            return "Not logged"
        case .completed:
            guard hasRecordedValues, let actualWeight, let actualReps else { return "—" }
            return "\(Self.formattedWeight(actualWeight)) × \(actualReps)"
        }
    }

    public var formattedActualWeight: String? {
        guard hasRecordedValues, let actualWeight else { return nil }
        return Self.formattedWeight(actualWeight)
    }

    private static func formattedWeight(_ weight: Double) -> String {
        let value = String(weight)
        return value.hasSuffix(".0") ? String(value.dropLast(2)) : value
    }
}
