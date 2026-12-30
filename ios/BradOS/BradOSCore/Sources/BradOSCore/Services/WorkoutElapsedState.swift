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

/// The complete application-context value. Updating one field preserves the others.
public struct WorkoutApplicationContext: Codable, Equatable, Sendable {
    public private(set) var restTimerSnapshot: RestTimerSnapshot
    public private(set) var workoutElapsedState: WorkoutElapsedState?
    public private(set) var watchPresentationScopeToken: String?
    public private(set) var watchScheduleSnapshot: WatchScheduleSnapshot?
    public private(set) var watchActiveSnapshot: WatchActiveSnapshot?
    public private(set) var watchPresentationIsCleared: Bool
    public private(set) var watchDailyGlanceSnapshot: WatchDailyGlanceSnapshot?

    private enum CodingKeys: String, CodingKey {
        case restTimerSnapshot
        case workoutElapsedState
        case watchPresentationScopeToken
        case watchScheduleSnapshot
        case watchActiveSnapshot
        case watchPresentationIsCleared
        case watchDailyGlanceSnapshot
    }

    public init(
        restTimerSnapshot: RestTimerSnapshot = .empty,
        workoutElapsedState: WorkoutElapsedState? = nil,
        watchPresentationScopeToken: String? = nil,
        watchScheduleSnapshot: WatchScheduleSnapshot? = nil,
        watchActiveSnapshot: WatchActiveSnapshot? = nil,
        watchPresentationIsCleared: Bool = false,
        watchDailyGlanceSnapshot: WatchDailyGlanceSnapshot? = nil
    ) {
        self.restTimerSnapshot = restTimerSnapshot
        self.workoutElapsedState = workoutElapsedState
        self.watchPresentationScopeToken = watchPresentationScopeToken
        self.watchScheduleSnapshot = watchScheduleSnapshot
        self.watchActiveSnapshot = watchActiveSnapshot
        self.watchPresentationIsCleared = watchPresentationIsCleared
        self.watchDailyGlanceSnapshot = watchDailyGlanceSnapshot
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.restTimerSnapshot = try values.decodeIfPresent(
            RestTimerSnapshot.self,
            forKey: .restTimerSnapshot
        ) ?? .empty
        self.workoutElapsedState = try values.decodeIfPresent(
            WorkoutElapsedState.self,
            forKey: .workoutElapsedState
        )
        self.watchPresentationScopeToken = try? values.decodeIfPresent(
            String.self,
            forKey: .watchPresentationScopeToken
        )
        self.watchScheduleSnapshot = try? values.decodeIfPresent(
            WatchScheduleSnapshot.self,
            forKey: .watchScheduleSnapshot
        )
        self.watchActiveSnapshot = try? values.decodeIfPresent(
            WatchActiveSnapshot.self,
            forKey: .watchActiveSnapshot
        )
        self.watchPresentationIsCleared = (try? values.decodeIfPresent(
            Bool.self,
            forKey: .watchPresentationIsCleared
        )) ?? false
        self.watchDailyGlanceSnapshot = try? values.decodeIfPresent(
            WatchDailyGlanceSnapshot.self,
            forKey: .watchDailyGlanceSnapshot
        )
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(restTimerSnapshot, forKey: .restTimerSnapshot)
        try values.encodeIfPresent(workoutElapsedState, forKey: .workoutElapsedState)
        try values.encodeIfPresent(watchPresentationScopeToken, forKey: .watchPresentationScopeToken)
        try values.encodeIfPresent(watchScheduleSnapshot, forKey: .watchScheduleSnapshot)
        try values.encodeIfPresent(watchActiveSnapshot, forKey: .watchActiveSnapshot)
        try values.encodeIfPresent(watchDailyGlanceSnapshot, forKey: .watchDailyGlanceSnapshot)
        if watchPresentationIsCleared {
            try values.encode(true, forKey: .watchPresentationIsCleared)
        }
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

    public func applying(watchPresentationScopeToken scopeToken: String?) -> WorkoutApplicationContext {
        let previous = watchPresentationScopeToken
        guard previous != scopeToken else { return self }
        var updated = self
        updated.watchPresentationScopeToken = scopeToken
        updated.watchScheduleSnapshot = nil
        updated.watchActiveSnapshot = nil
        updated.watchDailyGlanceSnapshot = nil
        if previous != nil || scopeToken == nil {
            updated.watchPresentationIsCleared = true
        }
        return updated
    }

    public func applying(watchScheduleSnapshot incoming: WatchScheduleSnapshot?) -> WorkoutApplicationContext {
        var updated = self
        if let incoming,
           let currentScope = watchPresentationScopeToken,
           currentScope != incoming.scopeToken {
            updated.watchActiveSnapshot = nil
            updated.watchDailyGlanceSnapshot = nil
        }
        updated.watchScheduleSnapshot = incoming.map {
            WatchScheduleReducer.apply($0, to: watchScheduleSnapshot)
        }
        if let incoming {
            updated.watchPresentationScopeToken = incoming.scopeToken
            updated.watchPresentationIsCleared = false
        }
        return updated
    }

    public func applying(watchActiveSnapshot incoming: WatchActiveSnapshot?) -> WorkoutApplicationContext {
        var updated = self
        if let incoming,
           let currentScope = watchPresentationScopeToken,
           currentScope != incoming.scopeToken {
            updated.watchScheduleSnapshot = nil
            updated.watchDailyGlanceSnapshot = nil
        }
        updated.watchActiveSnapshot = incoming.map {
            WatchActiveSnapshotReducer.apply($0, to: watchActiveSnapshot)
        }
        if let incoming {
            updated.watchPresentationScopeToken = incoming.scopeToken
            updated.watchPresentationIsCleared = false
        }
        return updated
    }

    public func applying(watchDailyGlanceSnapshot incoming: WatchDailyGlanceSnapshot?) -> WorkoutApplicationContext {
        var updated = self
        updated.watchDailyGlanceSnapshot = incoming
        return updated
    }

    public func applyingWatchPresentationCleared(_ cleared: Bool = true) -> WorkoutApplicationContext {
        var updated = self
        updated.watchPresentationIsCleared = cleared
        if cleared {
            updated.watchScheduleSnapshot = nil
            updated.watchActiveSnapshot = nil
            updated.watchDailyGlanceSnapshot = nil
        }
        return updated
    }
}

public extension RestTimerSnapshot {
    var watchRestSnapshot: WatchRestSnapshot {
        WatchRestSnapshot(
            revision: revision,
            timer: timer.map { state in
                WatchRestTimer(
                    id: state.id,
                    workoutId: state.workoutId,
                    startedAt: state.startedAt,
                    deadline: state.deadline,
                    targetSeconds: state.targetSeconds,
                    exerciseId: state.exerciseId,
                    exerciseName: state.exerciseName,
                    setNumber: state.setNumber
                )
            }
        )
    }
}

public extension WorkoutElapsedState {
    var watchElapsedSnapshot: WatchElapsedSnapshot {
        WatchElapsedSnapshot(
            workoutId: workoutId,
            startedAt: startedAt,
            status: status == .active ? .active : .ended,
            revision: revision
        )
    }
}

public extension WorkoutApplicationContext {
    var watchPresentationPayload: WatchApplicationContextPayload {
        WatchApplicationContextPayload(
            scopeToken: watchPresentationScopeToken,
            isCleared: watchPresentationIsCleared,
            rest: restTimerSnapshot.watchRestSnapshot,
            elapsed: workoutElapsedState?.watchElapsedSnapshot,
            schedule: watchScheduleSnapshot,
            active: watchActiveSnapshot,
            dailyGlance: watchDailyGlanceSnapshot,
            // A scoped phone context is authoritative. Partial Watch timer updates are independent.
            clearsDailyGlance: watchPresentationScopeToken != nil && watchDailyGlanceSnapshot == nil
        )
    }
}
