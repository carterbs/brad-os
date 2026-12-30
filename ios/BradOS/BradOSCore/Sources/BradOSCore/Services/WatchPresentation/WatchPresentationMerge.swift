import Foundation

/// Decoded presentation fields from the existing WatchConnectivity application context.
public struct WatchApplicationContextPayload: Equatable, Sendable {
    public let scopeToken: String?
    public let isCleared: Bool
    public let rest: WatchRestSnapshot
    public let elapsed: WatchElapsedSnapshot?
    public let schedule: WatchScheduleSnapshot?
    public let active: WatchActiveSnapshot?
    public let dailyGlance: WatchDailyGlanceSnapshot?
    public let clearsDailyGlance: Bool

    public init(
        scopeToken: String? = nil,
        isCleared: Bool = false,
        rest: WatchRestSnapshot = .empty,
        elapsed: WatchElapsedSnapshot? = nil,
        schedule: WatchScheduleSnapshot? = nil,
        active: WatchActiveSnapshot? = nil,
        dailyGlance: WatchDailyGlanceSnapshot? = nil,
        clearsDailyGlance: Bool = false
    ) {
        self.scopeToken = scopeToken
        self.isCleared = isCleared
        self.rest = rest
        self.elapsed = elapsed
        self.schedule = schedule
        self.active = active
        self.dailyGlance = dailyGlance
        self.clearsDailyGlance = clearsDailyGlance
    }
}

public struct WatchPresentationMergeResult: Equatable, Sendable {
    public let snapshot: WatchPresentationSnapshot?
    public let didChange: Bool

    public init(snapshot: WatchPresentationSnapshot?, didChange: Bool) {
        self.snapshot = snapshot
        self.didChange = didChange
    }
}

public enum WatchElapsedSnapshotReducer {
    public static func apply(
        _ incoming: WatchElapsedSnapshot,
        to current: WatchElapsedSnapshot?
    ) -> WatchElapsedSnapshot {
        guard let current else { return incoming }
        if incoming.workoutId == current.workoutId {
            if current.status == .ended && incoming.status == .active { return current }
            if incoming.status == .ended && current.status == .active {
                return WatchElapsedSnapshot(
                    workoutId: incoming.workoutId,
                    startedAt: current.startedAt ?? incoming.startedAt,
                    status: .ended,
                    revision: max(incoming.revision, current.revision)
                )
            }
            if incoming.revision > current.revision {
                return WatchElapsedSnapshot(
                    workoutId: incoming.workoutId,
                    startedAt: current.startedAt ?? incoming.startedAt,
                    status: incoming.status,
                    revision: incoming.revision
                )
            }
            return current
        }
        if let incomingStart = incoming.startedAt,
           let currentStart = current.startedAt,
           incomingStart != currentStart {
            return incomingStart > currentStart ? incoming : current
        }
        return incoming.revision > current.revision ? incoming : current
    }
}

public enum WatchRestSnapshotReducer {
    public static func apply(
        _ incoming: WatchRestSnapshot,
        to current: WatchRestSnapshot?
    ) -> WatchRestSnapshot {
        guard let current else { return incoming }
        return incoming.revision > current.revision ? incoming : current
    }
}

public enum WatchActiveSnapshotReducer {
    public static func apply(
        _ incoming: WatchActiveSnapshot,
        to current: WatchActiveSnapshot?
    ) -> WatchActiveSnapshot {
        guard let current else { return incoming }
        guard incoming.scopeToken == current.scopeToken else { return incoming }
        if incoming.workoutId == current.workoutId {
            return applySameWorkout(incoming, to: current)
        }
        return applyDifferentWorkout(incoming, to: current)
    }

    private static func applySameWorkout(
        _ incoming: WatchActiveSnapshot,
        to current: WatchActiveSnapshot
    ) -> WatchActiveSnapshot {
        if current.status == .ended && incoming.status == .active { return current }
        if incoming.status == .ended && current.status == .active {
            return endedSnapshot(from: incoming, preserving: current)
        }
        if incoming.status == .ended && current.status == .ended {
            guard incoming.revision > current.revision
                    || (incoming.revision == current.revision && incoming.verifiedAt > current.verifiedAt) else {
                return current
            }
            return endedSnapshot(from: incoming, preserving: current)
        }
        guard incoming.revision > current.revision else { return current }
        return incoming
    }

    private static func endedSnapshot(
        from incoming: WatchActiveSnapshot,
        preserving current: WatchActiveSnapshot
    ) -> WatchActiveSnapshot {
        WatchActiveSnapshot(
            scopeToken: current.scopeToken,
            revision: max(incoming.revision, current.revision),
            workoutId: incoming.workoutId,
            status: .ended,
            startedAt: current.startedAt ?? incoming.startedAt,
            verifiedAt: max(incoming.verifiedAt, current.verifiedAt),
            endedAt: incoming.endedAt ?? incoming.verifiedAt,
            terminalOutcome: incoming.terminalOutcome ?? current.terminalOutcome ?? .unknown,
            isLocallyAuthoritative: current.isLocallyAuthoritative || incoming.isLocallyAuthoritative,
            dayName: current.dayName ?? incoming.dayName,
            exercise: .unavailable,
            completedExerciseId: nil,
            completedSetNumber: nil,
            restGeneration: nil
        )
    }

    private static func applyDifferentWorkout(
        _ incoming: WatchActiveSnapshot,
        to current: WatchActiveSnapshot
    ) -> WatchActiveSnapshot {
        if current.status == .ended && incoming.status == .active {
            guard let incomingStart = incoming.startedAt else { return current }
            let terminalDate = current.endedAt ?? current.verifiedAt
            guard incomingStart >= terminalDate else { return current }
            return incoming
        }
        if incoming.status == .ended {
            if let incomingStart = incoming.startedAt, let currentStart = current.startedAt {
                return incomingStart > currentStart ? incoming : current
            }
            guard current.status == .ended, incoming.revision > current.revision else { return current }
            return incoming
        }
        if let incomingStart = incoming.startedAt, let currentStart = current.startedAt,
           incomingStart != currentStart {
            return incomingStart > currentStart ? incoming : current
        }
        return incoming.revision > current.revision ? incoming : current
    }
}

public enum WatchPresentationMerger {
    public static func apply(
        _ payload: WatchApplicationContextPayload,
        scopeToken fallbackScope: String? = nil,
        receivedAt: Date,
        to current: WatchPresentationSnapshot?
    ) -> WatchPresentationMergeResult {
        if payload.isCleared {
            return WatchPresentationMergeResult(snapshot: nil, didChange: current != nil)
        }
        guard let scope = resolvedScope(
            payload: payload,
            fallbackScope: fallbackScope,
            current: current
        ) else {
            return WatchPresentationMergeResult(snapshot: current, didChange: false)
        }
        let existing = current?.scopeToken == scope ? current : nil
        var schedule = existing?.schedule
        if let incoming = payload.schedule, incoming.scopeToken == scope {
            schedule = WatchScheduleReducer.apply(incoming, to: existing?.schedule)
        }
        var elapsed = existing?.elapsed
        if let incoming = payload.elapsed {
            elapsed = WatchElapsedSnapshotReducer.apply(incoming, to: elapsed)
        }
        var active = existing?.active
        if let incoming = payload.active, incoming.scopeToken == scope {
            active = WatchActiveSnapshotReducer.apply(incoming, to: existing?.active)
        }
        active = reconcile(active: active, elapsed: elapsed, receivedAt: receivedAt)
        if active == nil, let elapsed {
            active = derivedActive(from: elapsed, scopeToken: scope, receivedAt: receivedAt)
        }
        var rest = existing?.rest ?? .empty
        if payload.rest.revision > 0 || payload.rest.timer != nil || existing == nil {
            rest = WatchRestSnapshotReducer.apply(payload.rest, to: rest)
        }
        (active, rest) = sanitize(active: active, rest: rest)
        if let active, active.status == .ended, let scheduleSnapshot = schedule {
            let nextRevision = WatchPresentationRevision.next(
                at: receivedAt,
                after: scheduleSnapshot.revision
            )
            schedule = scheduleSnapshot.removingLiftActivity(
                id: active.workoutId, revision: nextRevision,
                generatedAt: receivedAt
            )
        }
        let candidate = WatchPresentationSnapshot(
            scopeToken: scope,
            generatedAt: existing?.generatedAt ?? receivedAt,
            schedule: schedule,
            active: active,
            elapsed: elapsed,
            rest: rest,
            localAuthority: existing?.localAuthority,
            dailyGlance: payload.clearsDailyGlance ? nil : payload.dailyGlance ?? existing?.dailyGlance
        )
        if let existing, existing.hasSamePresentationContent(as: candidate) {
            return WatchPresentationMergeResult(snapshot: existing, didChange: false)
        }
        return WatchPresentationMergeResult(
            snapshot: candidate.withGeneratedAt(receivedAt),
            didChange: true
        )
    }

    public static func applyingLocalAuthority(
        _ authority: WatchLocalWorkoutAuthority?,
        to snapshot: WatchPresentationSnapshot,
        at date: Date
    ) -> WatchPresentationMergeResult {
        let stored = normalizedAuthority(authority)
        if snapshot.localAuthority == stored {
            return WatchPresentationMergeResult(snapshot: snapshot, didChange: false)
        }
        let updated = snapshot.withLocalAuthority(stored).withGeneratedAt(date)
        return WatchPresentationMergeResult(snapshot: updated, didChange: true)
    }

    private static func resolvedScope(
        payload: WatchApplicationContextPayload,
        fallbackScope: String?,
        current: WatchPresentationSnapshot?
    ) -> String? {
        normalizedScope(payload.scopeToken)
            ?? normalizedScope(payload.schedule?.scopeToken)
            ?? normalizedScope(payload.active?.scopeToken)
            ?? normalizedScope(current?.scopeToken)
            ?? normalizedScope(fallbackScope)
    }

    private static func normalizedScope(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func normalizedAuthority(
        _ authority: WatchLocalWorkoutAuthority?
    ) -> WatchLocalWorkoutAuthority? {
        guard let authority,
              authority.isWorkoutActive,
              WatchScheduleItemValidator.isValidIdentifier(authority.workoutId) else { return nil }
        return authority
    }

    private static func reconcile(
        active: WatchActiveSnapshot?,
        elapsed: WatchElapsedSnapshot?,
        receivedAt: Date
    ) -> WatchActiveSnapshot? {
        guard let active else { return nil }
        guard let elapsed, elapsed.workoutId == active.workoutId else { return active }
        if elapsed.status == .ended && active.status == .active {
            return WatchActiveSnapshot(
                scopeToken: active.scopeToken,
                revision: max(active.revision, elapsed.revision),
                workoutId: active.workoutId,
                status: .ended,
                startedAt: active.startedAt ?? elapsed.startedAt,
                verifiedAt: max(active.verifiedAt, receivedAt),
                endedAt: receivedAt,
                terminalOutcome: active.terminalOutcome ?? .unknown,
                isLocallyAuthoritative: active.isLocallyAuthoritative,
                dayName: active.dayName,
                exercise: .unavailable,
                completedExerciseId: nil,
                completedSetNumber: nil,
                restGeneration: nil
            )
        }
        return active
    }

    private static func derivedActive(
        from elapsed: WatchElapsedSnapshot,
        scopeToken: String,
        receivedAt: Date
    ) -> WatchActiveSnapshot {
        WatchActiveSnapshot(
            scopeToken: scopeToken,
            revision: elapsed.revision,
            workoutId: elapsed.workoutId,
            status: elapsed.status,
            startedAt: elapsed.startedAt,
            verifiedAt: receivedAt,
            endedAt: elapsed.status == .ended ? receivedAt : nil,
            terminalOutcome: elapsed.status == .ended ? .unknown : nil,
            isLocallyAuthoritative: false,
            exercise: .unavailable
        )
    }

    private static func sanitize(
        active: WatchActiveSnapshot?,
        rest: WatchRestSnapshot
    ) -> (WatchActiveSnapshot?, WatchRestSnapshot) {
        guard let active else { return (nil, rest) }
        if active.status == .ended {
            return (
                active.withRestGeneration(nil, completedExerciseId: nil, completedSetNumber: nil),
                WatchRestSnapshot(revision: rest.revision, timer: nil)
            )
        }
        guard let timer = rest.timer else {
            let cleaned = active.restGeneration == nil && active.completedExerciseId == nil
                && active.completedSetNumber == nil
                ? active
                : active.withRestGeneration(nil, completedExerciseId: nil, completedSetNumber: nil)
            return (cleaned, rest)
        }
        guard timer.workoutId == active.workoutId else {
            return (
                active.withRestGeneration(nil, completedExerciseId: nil, completedSetNumber: nil),
                WatchRestSnapshot(revision: rest.revision, timer: nil)
            )
        }
        let updated = active.withRestGeneration(
            rest.revision,
            completedExerciseId: timer.exerciseId,
            completedSetNumber: timer.setNumber
        )
        return (updated, rest)
    }
}

public enum WatchSchedulePublicationEvent: Equatable, Sendable {
    case snapshot(WatchScheduleSnapshot)
    case clear
}

@MainActor
public protocol WatchDailyGlancePublicationReceiving: AnyObject {
    func receiveWatchDailyGlancePublication(_ glance: WatchDailyGlanceSnapshot?)
}

@MainActor
public final class WatchDailyGlancePublicationHub {
    public static let shared = WatchDailyGlancePublicationHub()
    public weak var receiver: (any WatchDailyGlancePublicationReceiving)?

    public init() {}

    public func publish(_ glance: WatchDailyGlanceSnapshot?) {
        receiver?.receiveWatchDailyGlancePublication(glance)
    }
}

@MainActor
public protocol WatchSchedulePublicationReceiving: AnyObject {
    func receiveWatchSchedulePublication(_ event: WatchSchedulePublicationEvent)
}

@MainActor
public final class WatchSchedulePublicationHub {
    public static let shared = WatchSchedulePublicationHub()
    public weak var receiver: (any WatchSchedulePublicationReceiving)?

    public init() {}

    public func publish(_ event: WatchSchedulePublicationEvent) {
        receiver?.receiveWatchSchedulePublication(event)
    }
}
