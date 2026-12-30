import Foundation

/// The shared, absolute state for one workout rest timer.
public struct RestTimerState: Codable, Equatable, Identifiable, Sendable {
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

    /// Remaining whole seconds, rounded up so devices display the same countdown.
    public func remainingSeconds(at now: Date) -> Int {
        let remaining = deadline.timeIntervalSince(now)
        guard remaining > 0 else { return 0 }
        return Int(ceil(remaining))
    }

    public func isComplete(at now: Date) -> Bool {
        now >= deadline
    }

    /// Elapsed seconds for progress and overtime display.
    public func elapsedSeconds(at now: Date) -> Int {
        guard isComplete(at: now) else {
            return max(0, targetSeconds - remainingSeconds(at: now))
        }
        return targetSeconds + max(0, Int(now.timeIntervalSince(deadline)))
    }
}

/// Ordered latest-state update sent from iPhone to Watch. A nil timer is a clear tombstone.
public struct RestTimerSnapshot: Codable, Equatable, Sendable {
    public let revision: UInt64
    public let timer: RestTimerState?

    /// Identifies the exact logged set, including when this is its dismissal.
    public let sourceOperationId: String?

    public init(revision: UInt64, timer: RestTimerState?, sourceOperationId: String? = nil) {
        self.sourceOperationId = sourceOperationId
        self.revision = revision
        self.timer = timer
    }

    public static let empty = RestTimerSnapshot(revision: 0, timer: nil)
}

/// Applies snapshots in revision order so delayed WatchConnectivity messages cannot roll state back.
public enum RestTimerSnapshotReducer {
    public static func apply(
        _ incoming: RestTimerSnapshot,
        to current: RestTimerSnapshot?
    ) -> RestTimerSnapshot {
        guard let current else { return incoming }
        return incoming.revision > current.revision ? incoming : current
    }
}
