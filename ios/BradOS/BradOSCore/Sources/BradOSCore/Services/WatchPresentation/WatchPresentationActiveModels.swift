import Foundation

public enum WatchActiveStatus: String, Codable, Hashable, Sendable {
    case active
    case ended
}

public enum WatchTerminalOutcome: String, Codable, Hashable, Sendable {
    case completed
    case skipped
    case cancelled
    case unknown
}

public enum WatchActiveProgress: String, Codable, Hashable, Sendable {
    case pendingSet = "pending_set"
    case allSetsFinished = "all_sets_finished"
    case unavailable
}

public struct WatchActiveExerciseSnapshot: Codable, Equatable, Hashable, Sendable {
    public let progress: WatchActiveProgress
    public let exerciseId: String?
    public let exerciseName: String?
    public let nextSetId: String?
    public let nextSetNumber: Int?
    public let totalSets: Int?

    public init(
        progress: WatchActiveProgress = .unavailable,
        exerciseId: String? = nil,
        exerciseName: String? = nil,
        nextSetId: String? = nil,
        nextSetNumber: Int? = nil,
        totalSets: Int? = nil
    ) {
        self.progress = progress
        self.exerciseId = exerciseId
        self.exerciseName = exerciseName
        self.nextSetId = nextSetId
        self.nextSetNumber = nextSetNumber
        self.totalSets = totalSets
    }

    public var displayExerciseName: String? {
        let trimmed = exerciseName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    public static let unavailable = WatchActiveExerciseSnapshot()
}

public struct WatchActiveSnapshot: Codable, Equatable, Hashable, Sendable {
    public let scopeToken: String
    public let revision: UInt64
    public let workoutId: String
    public let status: WatchActiveStatus
    public let startedAt: Date?
    public let verifiedAt: Date
    public let endedAt: Date?
    public let terminalOutcome: WatchTerminalOutcome?
    public let isLocallyAuthoritative: Bool
    public let dayName: String?
    public let exercise: WatchActiveExerciseSnapshot
    public let completedExerciseId: String?
    public let completedSetNumber: Int?
    public let restGeneration: UInt64?

    public init(
        scopeToken: String,
        revision: UInt64,
        workoutId: String,
        status: WatchActiveStatus,
        startedAt: Date? = nil,
        verifiedAt: Date,
        endedAt: Date? = nil,
        terminalOutcome: WatchTerminalOutcome? = nil,
        isLocallyAuthoritative: Bool = false,
        dayName: String? = nil,
        exercise: WatchActiveExerciseSnapshot = .unavailable,
        completedExerciseId: String? = nil,
        completedSetNumber: Int? = nil,
        restGeneration: UInt64? = nil
    ) {
        self.scopeToken = scopeToken
        self.revision = revision
        self.workoutId = workoutId
        self.status = status
        self.startedAt = startedAt
        self.verifiedAt = verifiedAt
        self.endedAt = endedAt
        self.terminalOutcome = terminalOutcome
        self.isLocallyAuthoritative = isLocallyAuthoritative
        self.dayName = dayName
        self.exercise = exercise
        self.completedExerciseId = completedExerciseId
        self.completedSetNumber = completedSetNumber
        self.restGeneration = restGeneration
    }

    public var displayDayName: String? {
        let trimmed = dayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    public func withRestGeneration(
        _ generation: UInt64?,
        completedExerciseId: String?,
        completedSetNumber: Int?
    ) -> WatchActiveSnapshot {
        WatchActiveSnapshot(
            scopeToken: scopeToken,
            revision: revision,
            workoutId: workoutId,
            status: status,
            startedAt: startedAt,
            verifiedAt: verifiedAt,
            endedAt: endedAt,
            terminalOutcome: terminalOutcome,
            isLocallyAuthoritative: isLocallyAuthoritative,
            dayName: dayName,
            exercise: exercise,
            completedExerciseId: completedExerciseId,
            completedSetNumber: completedSetNumber,
            restGeneration: generation
        )
    }
}

public struct WatchElapsedSnapshot: Codable, Equatable, Sendable {
    public let workoutId: String
    public let startedAt: Date?
    public let status: WatchActiveStatus
    public let revision: UInt64

    public init(
        workoutId: String,
        startedAt: Date?,
        status: WatchActiveStatus,
        revision: UInt64
    ) {
        self.workoutId = workoutId
        self.startedAt = startedAt
        self.status = status
        self.revision = revision
    }
}

public struct WatchRestTimer: Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let workoutId: String
    public let startedAt: Date
    public let deadline: Date
    public let targetSeconds: Int
    public let exerciseId: String
    public let exerciseName: String?
    public let setNumber: Int

    public init(
        id: UUID = UUID(),
        workoutId: String,
        startedAt: Date,
        deadline: Date? = nil,
        targetSeconds: Int,
        exerciseId: String,
        exerciseName: String? = nil,
        setNumber: Int
    ) {
        let safeTarget = max(0, targetSeconds)
        self.id = id
        self.workoutId = workoutId
        self.startedAt = startedAt
        self.deadline = deadline ?? startedAt.addingTimeInterval(TimeInterval(safeTarget))
        self.targetSeconds = safeTarget
        self.exerciseId = exerciseId
        self.exerciseName = exerciseName
        self.setNumber = setNumber
    }

    public func remainingSeconds(at date: Date) -> Int {
        let remaining = deadline.timeIntervalSince(date)
        guard remaining > 0 else { return 0 }
        return Int(ceil(remaining))
    }

    public func isComplete(at date: Date) -> Bool {
        date >= deadline
    }
}

public struct WatchRestSnapshot: Codable, Equatable, Sendable {
    public let revision: UInt64
    public let timer: WatchRestTimer?

    public init(revision: UInt64, timer: WatchRestTimer?) {
        self.revision = revision
        self.timer = timer
    }

    public static let empty = WatchRestSnapshot(revision: 0, timer: nil)
}

public struct WatchLocalWorkoutAuthority: Codable, Equatable, Hashable, Sendable {
    public let workoutId: String
    public let startedAt: Date?
    public let isWorkoutActive: Bool
    public let capturedAt: Date
    public let exercise: WatchActiveExerciseSnapshot?

    public init(
        workoutId: String,
        startedAt: Date? = nil,
        isWorkoutActive: Bool,
        capturedAt: Date,
        exercise: WatchActiveExerciseSnapshot? = nil
    ) {
        self.workoutId = workoutId
        self.startedAt = startedAt
        self.isWorkoutActive = isWorkoutActive
        self.capturedAt = capturedAt
        self.exercise = exercise
    }
}

/// The small versioned presentation cache persisted in the protected Watch app group.
public struct WatchPresentationSnapshot: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let scopeToken: String
    public let generatedAt: Date
    public let schedule: WatchScheduleSnapshot?
    public let active: WatchActiveSnapshot?
    public let elapsed: WatchElapsedSnapshot?
    public let rest: WatchRestSnapshot
    public let localAuthority: WatchLocalWorkoutAuthority?
    public let dailyGlance: WatchDailyGlanceSnapshot?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case scopeToken
        case generatedAt
        case schedule
        case active
        case elapsed
        case rest
        case localAuthority
        case dailyGlance
    }

    public init(
        schemaVersion: Int = WatchPresentationPolicy.schemaVersion,
        scopeToken: String,
        generatedAt: Date,
        schedule: WatchScheduleSnapshot? = nil,
        active: WatchActiveSnapshot? = nil,
        elapsed: WatchElapsedSnapshot? = nil,
        rest: WatchRestSnapshot = .empty,
        localAuthority: WatchLocalWorkoutAuthority? = nil,
        dailyGlance: WatchDailyGlanceSnapshot? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.scopeToken = scopeToken
        self.generatedAt = generatedAt
        self.schedule = schedule
        self.active = active
        self.elapsed = elapsed
        self.rest = rest
        self.localAuthority = localAuthority
        self.dailyGlance = dailyGlance
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = try values.decode(Int.self, forKey: .schemaVersion)
        guard version == WatchPresentationPolicy.schemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: values,
                debugDescription: "Unsupported watch presentation schema version"
            )
        }
        let scope = try values.decode(String.self, forKey: .scopeToken)
        guard !scope.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .scopeToken,
                in: values,
                debugDescription: "Missing watch presentation scope"
            )
        }
        self.schemaVersion = version
        self.scopeToken = scope
        self.generatedAt = try values.decode(Date.self, forKey: .generatedAt)
        self.schedule = try values.decodeIfPresent(WatchScheduleSnapshot.self, forKey: .schedule)
        self.active = try values.decodeIfPresent(WatchActiveSnapshot.self, forKey: .active)
        self.elapsed = try values.decodeIfPresent(WatchElapsedSnapshot.self, forKey: .elapsed)
        self.rest = try values.decodeIfPresent(WatchRestSnapshot.self, forKey: .rest) ?? .empty
        self.localAuthority = try values.decodeIfPresent(
            WatchLocalWorkoutAuthority.self,
            forKey: .localAuthority
        )
        // Optional daily metrics must never invalidate a resumable workout.
        self.dailyGlance = try? values.decodeIfPresent(
            WatchDailyGlanceSnapshot.self,
            forKey: .dailyGlance
        )
    }

    public func withGeneratedAt(_ date: Date) -> WatchPresentationSnapshot {
        WatchPresentationSnapshot(
            schemaVersion: schemaVersion,
            scopeToken: scopeToken,
            generatedAt: date,
            schedule: schedule,
            active: active,
            elapsed: elapsed,
            rest: rest,
            localAuthority: localAuthority,
            dailyGlance: dailyGlance
        )
    }

    public func withLocalAuthority(_ authority: WatchLocalWorkoutAuthority?) -> WatchPresentationSnapshot {
        WatchPresentationSnapshot(
            schemaVersion: schemaVersion,
            scopeToken: scopeToken,
            generatedAt: generatedAt,
            schedule: schedule,
            active: active,
            elapsed: elapsed,
            rest: rest,
            localAuthority: authority,
            dailyGlance: dailyGlance
        )
    }

    public func hasSamePresentationContent(as other: WatchPresentationSnapshot) -> Bool {
        scopeToken == other.scopeToken
            && schedule == other.schedule
            && active == other.active
            && elapsed == other.elapsed
            && rest == other.rest
            && localAuthority == other.localAuthority
            && dailyGlance == other.dailyGlance
    }
}
