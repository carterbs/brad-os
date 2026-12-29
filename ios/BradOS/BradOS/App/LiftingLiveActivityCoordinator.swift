import ActivityKit
import Combine
import Foundation
import BradOSCore

@MainActor
final class LiftingLiveActivityCoordinator: ObservableObject {
    private static let detailsPreferenceKey = "brad_os_lifting_live_activity_show_details"
    private static let dismissedWorkoutKey = "brad_os_lifting_live_activity_dismissed_workout"
    private static let lastRequestedWorkoutKey = "brad_os_lifting_live_activity_last_requested_workout"

    @Published private(set) var showsPrivateWorkoutDetails: Bool

    private let userDefaults: UserDefaults
    private var lastVerifiedWorkout: Workout?
    private var lastRestTimerSnapshot = RestTimerSnapshot.empty
    private var restTimerAdvancementBaseline: Workout?
    private var rejectedRestTimerIDs: [String: Set<UUID>] = [:]
    private var lastVerifiedAt: Date?
    private var lastRevisions: [String: UInt64] = [:]
    private var observedActivityIDs: Set<String> = []
    private var updateTask: Task<Void, Never>?
    private var launchReconciliationTask: Task<Void, Never>?

    init(userDefaults: UserDefaults = .standard, reconcileOnLaunch: Bool = true) {
        self.userDefaults = userDefaults
        self.showsPrivateWorkoutDetails = userDefaults.bool(forKey: Self.detailsPreferenceKey)
        if reconcileOnLaunch {
            launchReconciliationTask = Task { @MainActor [weak self] in
                await self?.markExistingActivitiesUnavailable()
            }
        }
    }

    func hasActivity(forWorkoutId workoutId: String) -> Bool {
        Activity<LiftingWorkoutActivityAttributes>.activities.contains {
            $0.attributes.workoutId == workoutId && $0.activityState == .active
        }
    }

    func reconcile(workout: Workout, restTimerSnapshot: RestTimerSnapshot, verifiedAt: Date = Date()) async {
        await enqueue { coordinator in
            coordinator.lastRestTimerSnapshot = RestTimerSnapshotReducer.apply(
                restTimerSnapshot,
                to: coordinator.lastRestTimerSnapshot
            )
            await coordinator.applyWorkout(workout, verifiedAt: verifiedAt)
        }
    }

    func reconcileRestTimer(_ snapshot: RestTimerSnapshot) async {
        await enqueue { coordinator in
            let latestSnapshot = RestTimerSnapshotReducer.apply(snapshot, to: coordinator.lastRestTimerSnapshot)
            guard latestSnapshot != coordinator.lastRestTimerSnapshot else { return }
            coordinator.lastRestTimerSnapshot = latestSnapshot
            guard let workout = coordinator.lastVerifiedWorkout,
                  let verifiedAt = coordinator.lastVerifiedAt else { return }
            await coordinator.applyWorkout(workout, verifiedAt: verifiedAt)
        }
    }

    func markUnavailable(forWorkoutId workoutId: String, requestedAt: Date) async {
        await enqueue { coordinator in
            if coordinator.lastVerifiedWorkout?.id == workoutId {
                if let verifiedAt = coordinator.lastVerifiedAt, requestedAt < verifiedAt { return }
                coordinator.lastVerifiedWorkout = nil
                coordinator.lastVerifiedAt = requestedAt
            }
            await coordinator.markActivitiesUnavailable(forWorkoutId: workoutId)
        }
    }

    func setShowsPrivateWorkoutDetails(_ showsDetails: Bool) async {
        userDefaults.set(showsDetails, forKey: Self.detailsPreferenceKey)
        showsPrivateWorkoutDetails = showsDetails
        await enqueue { coordinator in
            if let workout = coordinator.lastVerifiedWorkout,
               let verifiedAt = coordinator.lastVerifiedAt {
                await coordinator.applyWorkout(workout, verifiedAt: verifiedAt)
            } else if !coordinator.showsPrivateWorkoutDetails {
                await coordinator.redactExistingActivities()
            }
        }
    }

    private func applyWorkout(_ workout: Workout, verifiedAt: Date) async {
        if let lastVerifiedAt, verifiedAt < lastVerifiedAt { return }
        let previousWorkout = restTimerAdvancementBaseline?.id == workout.id
            ? restTimerAdvancementBaseline
            : nil
        let restTimerProjection = restTimerForProjection(
            for: workout,
            after: previousWorkout
        )
        guard let content = makeContent(
            workout: workout,
            restTimer: restTimerProjection.timer,
            previousWorkout: previousWorkout,
            verifiedAt: verifiedAt
        ) else {
            restTimerAdvancementBaseline = nil
            if lastVerifiedWorkout?.id == workout.id {
                lastVerifiedWorkout = nil
                lastVerifiedAt = verifiedAt
            }
            await endActivities(forWorkoutId: workout.id)
            return
        }

        lastVerifiedWorkout = workout
        if !restTimerProjection.wasSuperseded {
            restTimerAdvancementBaseline = workout
        }
        lastVerifiedAt = verifiedAt
        if userDefaults.string(forKey: Self.dismissedWorkoutKey) != workout.id {
            userDefaults.removeObject(forKey: Self.dismissedWorkoutKey)
        }
        await applyVerifiedContent(content)
    }

    private func makeContent(
        workout: Workout,
        restTimer: RestTimerState?,
        previousWorkout: Workout?,
        verifiedAt: Date
    ) -> LiftingLiveActivityContent? {
        let previous = max(
            lastRevisions[workout.id] ?? 0,
            Activity<LiftingWorkoutActivityAttributes>.activities
                .filter { $0.attributes.workoutId == workout.id }
                .map { $0.content.state.revision }
                .max() ?? 0
        )
        let revision = LiftingLiveActivityStateReducer.nextRevision(at: verifiedAt, after: previous)
        guard let content = LiftingLiveActivityStateReducer.project(
            workout: workout,
            timer: restTimer,
            previousWorkout: previousWorkout,
            revision: revision,
            verifiedAt: verifiedAt,
            showsPrivateDetails: showsPrivateWorkoutDetails
        ) else { return nil }
        lastRevisions[workout.id] = revision
        return content
    }

    private func restTimerForProjection(
        for workout: Workout,
        after previousWorkout: Workout?
    ) -> (timer: RestTimerState?, wasSuperseded: Bool) {
        guard let timer = lastRestTimerSnapshot.timer else {
            return (nil, false)
        }
        if rejectedRestTimerIDs[workout.id]?.contains(timer.id) == true {
            return (nil, true)
        }
        if let previousWorkout,
           LiftingLiveActivityStateReducer.isRestTimerSuperseded(
               timer,
               after: previousWorkout,
               by: workout
           ) {
            rejectedRestTimerIDs[workout.id, default: []].insert(timer.id)
            return (nil, true)
        }
        return (timer, false)
    }

    private func applyVerifiedContent(_ content: LiftingLiveActivityContent) async {
        let activityList = Activity<LiftingWorkoutActivityAttributes>.activities
        for activity in activityList where activity.attributes.workoutId != content.workoutId {
            await end(activity)
        }

        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            await endActivities(forWorkoutId: content.workoutId)
            return
        }
        guard userDefaults.string(forKey: Self.dismissedWorkoutKey) != content.workoutId else { return }

        let matching = Activity<LiftingWorkoutActivityAttributes>.activities
            .filter { $0.attributes.workoutId == content.workoutId }
        if let activity = matching.first {
            for duplicate in matching.dropFirst() {
                await end(duplicate)
            }
            userDefaults.set(content.workoutId, forKey: Self.lastRequestedWorkoutKey)
            let nextContent = LiftingLiveActivityStateReducer.apply(content, to: activity.content.state)
            guard nextContent != activity.content.state else { return }
            await activity.update(activityContent(nextContent))
            observeDismissal(of: activity)
            return
        }

        guard userDefaults.string(forKey: Self.lastRequestedWorkoutKey) != content.workoutId else { return }
        guard let startedAt = content.startedAt else { return }
        let attributes = LiftingWorkoutActivityAttributes(
            workoutId: content.workoutId,
            startedAt: startedAt
        )
        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: activityContent(content),
                pushType: nil
            )
            userDefaults.set(content.workoutId, forKey: Self.lastRequestedWorkoutKey)
            observeDismissal(of: activity)
        } catch {
            DebugLogger.error(
                "Could not start lifting Live Activity: \(error)",
                attributes: ["source": "LiftingLiveActivityCoordinator"]
            )
        }
    }

    private func markActivitiesUnavailable(forWorkoutId workoutId: String) async {
        let matching = Activity<LiftingWorkoutActivityAttributes>.activities
            .filter { $0.attributes.workoutId == workoutId }
        for activity in matching {
            let current = activity.content.state
            let revision = LiftingLiveActivityStateReducer.nextRevision(
                at: Date(),
                after: max(lastRevisions[workoutId] ?? 0, current.revision)
            )
            let unavailable = LiftingLiveActivityStateReducer.marking(
                .unavailable,
                on: current,
                revision: revision,
                at: Date()
            )
            lastRevisions[workoutId] = revision
            await activity.update(activityContent(unavailable))
        }
    }

    private func markExistingActivitiesUnavailable() async {
        let activities = Activity<LiftingWorkoutActivityAttributes>.activities
        var retainedWorkoutIds: Set<String> = []
        for activity in activities {
            let workoutId = activity.attributes.workoutId
            if retainedWorkoutIds.insert(workoutId).inserted {
                await markActivitiesUnavailable(forWorkoutId: workoutId)
            } else {
                await end(activity)
            }
            observeDismissal(of: activity)
        }
    }

    private func redactExistingActivities() async {
        let activities = Activity<LiftingWorkoutActivityAttributes>.activities
        for activity in activities {
            let state = activity.content.state
            let revision = LiftingLiveActivityStateReducer.nextRevision(
                at: Date(),
                after: max(lastRevisions[state.workoutId] ?? 0, state.revision)
            )
            let redacted = LiftingLiveActivityStateReducer.marking(
                .unavailable,
                on: state,
                revision: revision,
                at: Date()
            )
            lastRevisions[state.workoutId] = revision
            await activity.update(activityContent(redacted))
        }
    }

    private func endActivities(forWorkoutId workoutId: String) async {
        let activities = Activity<LiftingWorkoutActivityAttributes>.activities
            .filter { $0.attributes.workoutId == workoutId }
        for activity in activities {
            await end(activity)
        }
    }

    private func end(_ activity: Activity<LiftingWorkoutActivityAttributes>) async {
        await activity.end(nil, dismissalPolicy: .immediate)
    }

    private func activityContent(
        _ state: LiftingLiveActivityContent
    ) -> ActivityContent<LiftingLiveActivityContent> {
        let staleDate = LiftingLiveActivityStateReducer.refreshDate(for: state, at: Date())
        return ActivityContent(state: state, staleDate: staleDate)
    }

    private func observeDismissal(of activity: Activity<LiftingWorkoutActivityAttributes>) {
        let id = activity.id
        guard observedActivityIDs.insert(id).inserted else { return }
        let workoutId = activity.attributes.workoutId
        Task { @MainActor [weak self] in
            defer { self?.observedActivityIDs.remove(id) }
            for await state in activity.activityStateUpdates {
                guard state == .dismissed else {
                    if state == .ended { return }
                    continue
                }
                self?.userDefaults.set(workoutId, forKey: Self.dismissedWorkoutKey)
                if self?.lastVerifiedWorkout?.id == workoutId {
                    self?.lastVerifiedWorkout = nil
                }
                return
            }
        }
    }

    private func waitForLaunchReconciliation() async {
        await launchReconciliationTask?.value
        launchReconciliationTask = nil
    }

    private func enqueue(_ action: @escaping @MainActor (LiftingLiveActivityCoordinator) async -> Void) async {
        let previousTask = updateTask
        let nextTask = Task { @MainActor [weak self] in
            await previousTask?.value
            guard let self else { return }
            await waitForLaunchReconciliation()
            await action(self)
        }
        updateTask = nextTask
        await nextTask.value
    }
}
