import Foundation

public enum LiftingLiveActivityFreshness: String, Codable, Equatable, Hashable, Sendable {
    case verified
    case stale
    case unavailable
}

public enum LiftingLiveActivityStatus: String, Codable, Equatable, Hashable, Sendable {
    case ready
    case resting
    case allSetsComplete
}

/// The read-only, privacy-filtered state shared with the iOS Live Activity.
public struct LiftingLiveActivityContent: Codable, Equatable, Hashable, Sendable {
    public let workoutId: String
    public let revision: UInt64
    public let freshness: LiftingLiveActivityFreshness
    public let status: LiftingLiveActivityStatus
    public let verifiedAt: Date?
    public let startedAt: Date?
    public let hasNextSet: Bool
    public let exerciseId: String?
    public let exerciseName: String?
    public let setNumber: Int?
    public let totalSets: Int?
    public let targetReps: Int?
    public let targetWeight: Double?
    public let restStartedAt: Date?
    public let restDeadline: Date?
    public let showsPrivateDetails: Bool

    fileprivate init(
        workoutId: String,
        revision: UInt64,
        freshness: LiftingLiveActivityFreshness,
        status: LiftingLiveActivityStatus,
        verifiedAt: Date?,
        startedAt: Date?,
        hasNextSet: Bool,
        exerciseId: String?,
        exerciseName: String?,
        setNumber: Int?,
        totalSets: Int?,
        targetReps: Int?,
        targetWeight: Double?,
        restStartedAt: Date?,
        restDeadline: Date?,
        showsPrivateDetails: Bool
    ) {
        self.workoutId = workoutId
        self.revision = revision
        self.freshness = freshness
        self.status = status
        self.verifiedAt = verifiedAt
        self.startedAt = startedAt
        self.hasNextSet = hasNextSet
        self.exerciseId = exerciseId
        self.exerciseName = exerciseName
        self.setNumber = setNumber
        self.totalSets = totalSets
        self.targetReps = targetReps
        self.targetWeight = targetWeight
        self.restStartedAt = restStartedAt
        self.restDeadline = restDeadline
        self.showsPrivateDetails = showsPrivateDetails
    }
}

/// Projects only server-confirmed workout state and a matching persisted rest timer.
public enum LiftingLiveActivityStateReducer {
    private static let freshnessGracePeriod: TimeInterval = 300

    private struct OrderedSet {
        let exercise: WorkoutExercise
        let set: WorkoutSet
    }

    public static func project(
        workout: Workout,
        timer: RestTimerState?,
        previousWorkout: Workout? = nil,
        revision: UInt64,
        verifiedAt: Date,
        showsPrivateDetails: Bool
    ) -> LiftingLiveActivityContent? {
        guard workout.status == .inProgress, let startedAt = workout.startedAt else { return nil }

        let orderedSets = (workout.exercises ?? []).flatMap { exercise in
            exercise.sets
                .filter { $0.workoutId == workout.id && $0.exerciseId == exercise.exerciseId }
                .map { OrderedSet(exercise: exercise, set: $0) }
        }
        let nextSet = orderedSets.first { $0.set.status == .pending }
        let currentTimer = validTimer(
            timer,
            for: workout,
            in: orderedSets,
            previousWorkout: previousWorkout
        )
        let status: LiftingLiveActivityStatus
        if currentTimer != nil {
            status = .resting
        } else if nextSet != nil {
            status = .ready
        } else {
            status = .allSetsComplete
        }

        let setCount = nextSet.map { item in
            max(item.exercise.totalSets, item.exercise.sets.count)
        }
        return LiftingLiveActivityContent(
            workoutId: workout.id,
            revision: revision,
            freshness: .verified,
            status: status,
            verifiedAt: verifiedAt,
            startedAt: startedAt,
            hasNextSet: nextSet != nil,
            exerciseId: showsPrivateDetails ? nextSet?.exercise.exerciseId : nil,
            exerciseName: showsPrivateDetails ? nextSet?.exercise.exerciseName : nil,
            setNumber: nextSet?.set.setNumber,
            totalSets: setCount,
            targetReps: showsPrivateDetails ? nextSet?.set.targetReps : nil,
            targetWeight: showsPrivateDetails ? nextSet?.set.targetWeight : nil,
            restStartedAt: currentTimer?.startedAt,
            restDeadline: currentTimer?.deadline,
            showsPrivateDetails: showsPrivateDetails
        )
    }

    public static func apply(
        _ incoming: LiftingLiveActivityContent,
        to current: LiftingLiveActivityContent?
    ) -> LiftingLiveActivityContent {
        guard let current else { return incoming }
        guard current.workoutId == incoming.workoutId,
              incoming.revision > current.revision else { return current }
        if let currentVerifiedAt = current.verifiedAt,
           let incomingVerifiedAt = incoming.verifiedAt,
           incomingVerifiedAt < currentVerifiedAt {
            return current
        }
        return incoming
    }

    public static func marking(
        _ freshness: LiftingLiveActivityFreshness,
        on content: LiftingLiveActivityContent,
        revision: UInt64,
        at date: Date
    ) -> LiftingLiveActivityContent {
        LiftingLiveActivityContent(
            workoutId: content.workoutId,
            revision: revision,
            freshness: freshness,
            status: content.status,
            verifiedAt: freshness == .verified ? date : nil,
            startedAt: content.startedAt,
            hasNextSet: freshness == .unavailable ? false : content.hasNextSet,
            exerciseId: nil,
            exerciseName: nil,
            setNumber: freshness == .unavailable ? nil : content.setNumber,
            totalSets: freshness == .unavailable ? nil : content.totalSets,
            targetReps: nil,
            targetWeight: nil,
            restStartedAt: freshness == .unavailable ? nil : content.restStartedAt,
            restDeadline: freshness == .unavailable ? nil : content.restDeadline,
            showsPrivateDetails: false
        )
    }

    public static func nextRevision(at date: Date, after previous: UInt64) -> UInt64 {
        WorkoutElapsedState.nextRevision(at: date, after: previous)
    }

    public static func isRestTimerSuperseded(
        _ timer: RestTimerState,
        after previousWorkout: Workout,
        by workout: Workout
    ) -> Bool {
        guard timer.workoutId == workout.id,
              previousWorkout.id == workout.id,
              previousWorkout.status == .inProgress,
              workout.status == .inProgress,
              previousWorkout.exercises != nil,
              workout.exercises != nil else { return false }

        let previouslyCompletedIDs = Set(
            flattenedSets(in: previousWorkout)
                .filter { $0.status == .completed }
                .map(\.id)
        )
        let newlyCompletedSets = flattenedSets(in: workout).filter {
            $0.status == .completed && !previouslyCompletedIDs.contains($0.id)
        }
        guard !newlyCompletedSets.isEmpty else { return false }

        return !newlyCompletedSets.contains { set in
            set.exerciseId == timer.exerciseId && set.setNumber == timer.setNumber
        }
    }

    public static func staleDate(for content: LiftingLiveActivityContent) -> Date? {
        guard content.freshness != .unavailable,
              let verifiedAt = content.verifiedAt else { return nil }

        let verifiedFreshnessDeadline = verifiedAt.addingTimeInterval(freshnessGracePeriod)
        guard let restDeadline = content.restDeadline else { return verifiedFreshnessDeadline }
        return max(
            verifiedFreshnessDeadline,
            restDeadline.addingTimeInterval(freshnessGracePeriod)
        )
    }

    /// ActivityKit re-renders the widget when the content reaches its refresh date.
    /// During a confirmed rest this is the rest deadline, which precedes the data's freshness limit.
    public static func refreshDate(for content: LiftingLiveActivityContent) -> Date? {
        if let deadline = content.restDeadline,
           let verifiedAt = content.verifiedAt,
           verifiedAt < deadline {
            return deadline
        }
        return staleDate(for: content)
    }

    /// Uses the rest deadline only while it is still ahead of the publication time.
    /// A refresh published after expiry instead uses the existing freshness boundary.
    public static func refreshDate(
        for content: LiftingLiveActivityContent,
        at publicationDate: Date
    ) -> Date? {
        if let deadline = content.restDeadline,
           let verifiedAt = content.verifiedAt,
           verifiedAt < deadline,
           publicationDate < deadline {
            return deadline
        }
        return staleDate(for: content)
    }

    /// Computes the time-based presentation from the persisted deadline without changing workout state.
    public static func displayedStatus(
        for content: LiftingLiveActivityContent,
        at date: Date,
        isStale: Bool
    ) -> LiftingLiveActivityStatus? {
        guard content.freshness == .verified,
              let freshnessLimit = staleDate(for: content),
              date < freshnessLimit else { return nil }

        if let restDeadline = content.restDeadline {
            if date < restDeadline {
                return isStale ? nil : .resting
            }
            if refreshDate(for: content) == restDeadline {
                return content.hasNextSet ? .ready : .allSetsComplete
            }
        }
        guard !isStale else { return nil }
        return content.hasNextSet ? .ready : .allSetsComplete
    }

    private static func validTimer(
        _ timer: RestTimerState?,
        for workout: Workout,
        in orderedSets: [OrderedSet],
        previousWorkout: Workout?
    ) -> RestTimerState? {
        guard let timer,
              timer.workoutId == workout.id,
              timer.targetSeconds > 0,
              timer.deadline > timer.startedAt,
              orderedSets.contains(where: {
                  $0.exercise.exerciseId == timer.exerciseId
                      && $0.set.setNumber == timer.setNumber
                      && $0.set.status == .completed
              }) else { return nil }

        if let previousWorkout,
           isRestTimerSuperseded(timer, after: previousWorkout, by: workout) {
            return nil
        }
        return timer
    }

    private static func flattenedSets(in workout: Workout) -> [WorkoutSet] {
        (workout.exercises ?? []).flatMap { exercise in
            exercise.sets.filter {
                $0.workoutId == workout.id && $0.exerciseId == exercise.exerciseId
            }
        }
    }
}

public enum LiftingWorkoutActivityRoute {
    public static func url(workoutId: String) -> URL? {
        guard !workoutId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let encodedId = workoutId.addingPercentEncoding(withAllowedCharacters: identifierCharacters) else {
            return nil
        }

        var components = URLComponents()
        components.scheme = "brados"
        components.host = "lifting"
        components.percentEncodedPath = "/workout/\(encodedId)"
        return components.url
    }

    public static func workoutId(from url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "brados",
              components.host == "lifting",
              components.query == nil,
              components.fragment == nil else { return nil }

        let path = components.percentEncodedPath.split(separator: "/")
        guard path.count == 2,
              path[0] == "workout",
              let workoutId = String(path[1]).removingPercentEncoding,
              !workoutId.isEmpty,
              !workoutId.contains("/") else { return nil }
        return workoutId
    }

    private static let identifierCharacters = CharacterSet.alphanumerics
        .union(CharacterSet(charactersIn: "-._~"))
}
