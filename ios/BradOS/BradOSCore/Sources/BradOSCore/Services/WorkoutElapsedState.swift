import Foundation

public enum WorkoutElapsedStatus: String, Codable, Equatable, Sendable {
    case active
    case ended
}

/// The authoritative workout identity and start time used by the Watch display.
public struct WorkoutElapsedState: Codable, Equatable, Sendable {
    public let workoutId: String
    public let startedAt: Date?
    public let status: WorkoutElapsedStatus
    public let revision: UInt64

    public init(
        workoutId: String,
        startedAt: Date?,
        status: WorkoutElapsedStatus,
        revision: UInt64
    ) {
        self.workoutId = workoutId
        self.startedAt = startedAt
        self.status = status
        self.revision = revision
    }

    public var isActive: Bool { status == .active }

    /// A Watch joining late should record the lift's original start time.
    public func healthKitStartDate(at now: Date) -> Date {
        guard isActive, let startedAt else { return now }
        return min(startedAt, now)
    }

    public func elapsedSeconds(at now: Date) -> Int? {
        guard isActive, let startedAt else { return nil }
        return max(0, Int(now.timeIntervalSince(startedAt)))
    }

    public func formattedElapsedTime(at now: Date) -> String? {
        guard let elapsedSeconds = elapsedSeconds(at: now) else { return nil }
        return String(format: "%02d:%02d", elapsedSeconds / 60, elapsedSeconds % 60)
    }

    /// Millisecond wall-clock revisions remain ordered across app launches.
    public static func nextRevision(at now: Date, after previous: UInt64) -> UInt64 {
        let milliseconds = max(0, now.timeIntervalSince1970 * 1_000)
        let clockRevision = UInt64(milliseconds)
        let nextRevision = previous == UInt64.max ? previous : previous + 1
        return max(clockRevision, nextRevision)
    }
}

/// Rejects delayed updates that could revive an ended workout or replace a newer workout.
public enum WorkoutElapsedStateReducer {
    public static func apply(
        _ incoming: WorkoutElapsedState,
        to current: WorkoutElapsedState?
    ) -> WorkoutElapsedState {
        guard let current else { return incoming }

        if incoming.workoutId == current.workoutId {
            if current.status == .ended && incoming.status == .active {
                return current
            }
            if incoming.status == .ended && current.status == .active {
                return WorkoutElapsedState(
                    workoutId: incoming.workoutId,
                    startedAt: current.startedAt ?? incoming.startedAt,
                    status: .ended,
                    revision: max(incoming.revision, current.revision)
                )
            }
            if incoming.revision > current.revision {
                return WorkoutElapsedState(
                    workoutId: incoming.workoutId,
                    startedAt: current.startedAt ?? incoming.startedAt,
                    status: incoming.status,
                    revision: incoming.revision
                )
            }
            return current
        } else if let incomingStart = incoming.startedAt,
                  let currentStart = current.startedAt,
                  incomingStart != currentStart {
            return incomingStart > currentStart ? incoming : current
        }

        return incoming.revision > current.revision ? incoming : current
    }
}

/// The complete application-context value. Updating either field preserves the other.
public struct WorkoutApplicationContext: Codable, Equatable, Sendable {
    public private(set) var restTimerSnapshot: RestTimerSnapshot
    public private(set) var workoutElapsedState: WorkoutElapsedState?

    public init(
        restTimerSnapshot: RestTimerSnapshot = .empty,
        workoutElapsedState: WorkoutElapsedState? = nil
    ) {
        self.restTimerSnapshot = restTimerSnapshot
        self.workoutElapsedState = workoutElapsedState
    }

    public static let empty = WorkoutApplicationContext()

    public func applying(restTimerSnapshot incoming: RestTimerSnapshot) -> WorkoutApplicationContext {
        var updated = self
        updated.restTimerSnapshot = RestTimerSnapshotReducer.apply(incoming, to: restTimerSnapshot)
        return updated
    }

    public func applying(workoutElapsedState incoming: WorkoutElapsedState) -> WorkoutApplicationContext {
        var updated = self
        updated.workoutElapsedState = WorkoutElapsedStateReducer.apply(incoming, to: workoutElapsedState)
        return updated
    }
}
