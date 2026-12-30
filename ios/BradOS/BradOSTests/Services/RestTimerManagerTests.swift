import Foundation
import XCTest
import Testing
import UserNotifications
@testable import Brad_OS
import BradOSCore

@MainActor
private final class ManualRestTimerClock {
    var now: Date

    init(now: Date) {
        self.now = now
    }
}

@MainActor
private final class RecordingRestTimerNotificationScheduler: RestTimerNotificationScheduling {
    struct ScheduledNotification: Equatable {
        let timerID: UUID
        let deadline: Date
    }

    private(set) var scheduled: [ScheduledNotification] = []
    private(set) var cancelCount = 0
    private(set) var pending: ScheduledNotification?
    private(set) var soundAvailabilityCheckCount = 0
    var notificationsAuthorized = true
    var notificationSoundsEnabled = true
    var defersSoundAvailability = false
    private var deferredSoundCallbacks: [@MainActor (Bool) -> Void] = []

    func schedule(deadline: Date, now: Date, timerID: UUID) {
        let notification = ScheduledNotification(timerID: timerID, deadline: deadline)
        scheduled.append(notification)
        pending = notification
    }

    func cancel() {
        cancelCount += 1
        pending = nil
    }

    func canMakeSound(completion: @escaping @MainActor (Bool) -> Void) {
        soundAvailabilityCheckCount += 1
        if defersSoundAvailability {
            deferredSoundCallbacks.append(completion)
        } else {
            completion(notificationsAuthorized && notificationSoundsEnabled)
        }
    }

    func resolveNextSoundAvailability(_ canMakeSound: Bool) {
        guard !deferredSoundCallbacks.isEmpty else { return }
        deferredSoundCallbacks.removeFirst()(canMakeSound)
    }
}

@MainActor
private final class RecordingRestTimerCompletionCuePlayer: RestTimerCompletionCuePlaying {
    private(set) var playCount = 0

    func playCompletionCue() {
        playCount += 1
    }
}

@MainActor
private final class RestTimerFixture {
    let defaults: MockUserDefaults
    let stateManager: WorkoutStateManager
    let clock: ManualRestTimerClock
    let scheduler: RecordingRestTimerNotificationScheduler
    let cuePlayer: RecordingRestTimerCompletionCuePlayer
    let manager: RestTimerManager
    let workoutID: String

    init(workoutID: String = "workout-1", start: Date = Date(timeIntervalSince1970: 10_000)) {
        self.workoutID = workoutID
        let defaults = MockUserDefaults()
        let clock = ManualRestTimerClock(now: start)
        let scheduler = RecordingRestTimerNotificationScheduler()
        let cuePlayer = RecordingRestTimerCompletionCuePlayer()
        self.defaults = defaults
        self.clock = clock
        self.scheduler = scheduler
        self.cuePlayer = cuePlayer
        stateManager = WorkoutStateManager(userDefaults: defaults)
        stateManager.initializeForWorkout(workoutId: workoutID)
        manager = RestTimerManager(
            stateManager: stateManager,
            userDefaults: defaults,
            clock: { clock.now },
            notificationScheduler: scheduler,
            completionCuePlayer: cuePlayer
        )
        manager.handleSceneActive()
    }

    @discardableResult
    func start(seconds: Int = 30, setNumber: Int = 1) -> Bool {
        manager.start(
            workoutId: workoutID,
            targetSeconds: seconds,
            exerciseId: "exercise-1",
            exerciseName: "Squat",
            setNumber: setNumber
        )
    }
}

private final class TestRestNotificationCenter: RestNotificationCenter {
    var removed: [String] = []
    var added: [UNNotificationRequest] = []

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        #expect(!Thread.isMainThread)
        removed += identifiers
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {}
    func pendingNotificationRequests() async -> [UNNotificationRequest] { [] }
    func add(_ request: UNNotificationRequest) async throws { added.append(request) }
    func clearRestBadge() {}
}

@Test("Notification cleanup stays off the UI thread and a delayed cancel cannot erase newer rest")
func restNotificationOrdering() async throws {
    let center = TestRestNotificationCenter()
    let worker = RestNotificationWorker(center: center)
    let timerID = UUID()
    await worker.replace(revision: 2, timerID: timerID, deadline: Date().addingTimeInterval(75))
    await worker.replace(revision: 1, timerID: nil, deadline: nil)
    let identifier = try #require(center.added.first?.identifier)
    #expect(identifier == "restTimer.\(timerID.uuidString).2")
    #expect(!center.removed.contains(identifier))
    await worker.replace(revision: 3, timerID: nil, deadline: nil)
    #expect(center.removed.contains(identifier))
    await worker.replace(revision: 4, timerID: UUID(), deadline: .distantPast)
    #expect(center.added.count == 1)
}

@Suite("RestTimerManager")
@MainActor
struct RestTimerManagerTests {
    @Test("denied notifications play one foreground cue and suppress the notification path")
    func deniedNotificationsPlayOneForegroundCue() {
        let fixture = RestTimerFixture()
        fixture.scheduler.notificationsAuthorized = false
        #expect(fixture.start(seconds: 30))
        let state = fixture.manager.activeState
        fixture.clock.now = state?.deadline ?? fixture.clock.now

        fixture.manager.tick()
        fixture.manager.tick()

        #expect(fixture.scheduler.soundAvailabilityCheckCount == 1)
        #expect(fixture.cuePlayer.playCount == 1)
        #expect(fixture.scheduler.pending == nil)
        #expect(fixture.stateManager.getTimerState(forWorkoutId: fixture.workoutID)?.id == state?.id)
        #expect(fixture.manager.activeState?.workoutId == fixture.workoutID)

        var presentation: UNNotificationPresentationOptions?
        fixture.manager.handleRestTimerNotification(timerID: state?.id ?? UUID()) { presentation = $0 }
        #expect(presentation?.isEmpty == true)
        #expect(fixture.cuePlayer.playCount == 1)
    }

    @Test("authorized notifications with sounds disabled use one direct foreground cue")
    func authorizedNotificationsWithSoundsDisabledUseDirectCue() {
        let fixture = RestTimerFixture()
        fixture.scheduler.notificationsAuthorized = true
        fixture.scheduler.notificationSoundsEnabled = false
        #expect(fixture.start(seconds: 20))
        let state = fixture.manager.activeState
        fixture.clock.now = state?.deadline ?? fixture.clock.now

        fixture.manager.tick()
        fixture.manager.tick()

        #expect(fixture.scheduler.soundAvailabilityCheckCount == 1)
        #expect(fixture.cuePlayer.playCount == 1)
        #expect(fixture.scheduler.pending == nil)
        #expect(fixture.manager.activeState?.id == state?.id)
        #expect(fixture.manager.activeState?.deadline == state?.deadline)
    }

    @Test("authorized notifications with sounds enabled keep the notification completion path")
    func authorizedNotificationsWithSoundsEnabledKeepNotificationPath() {
        let fixture = RestTimerFixture()
        fixture.scheduler.notificationsAuthorized = true
        fixture.scheduler.notificationSoundsEnabled = true
        #expect(fixture.start(seconds: 20))
        let state = fixture.manager.activeState
        fixture.clock.now = state?.deadline ?? fixture.clock.now

        fixture.manager.tick()
        fixture.manager.tick()

        var presentation: UNNotificationPresentationOptions?
        fixture.manager.handleRestTimerNotification(timerID: state?.id ?? UUID()) { presentation = $0 }

        #expect(fixture.scheduler.soundAvailabilityCheckCount == 1)
        #expect(fixture.cuePlayer.playCount == 0)
        #expect(fixture.scheduler.pending?.timerID == state?.id)
        #expect(fixture.scheduler.pending?.deadline == state?.deadline)
        #expect(presentation?.contains(.sound) == true)
    }

    @Test("permission changes before expiry select the current notification capability")
    func permissionChangesBeforeExpiryAreReadAtCompletion() {
        let fixture = RestTimerFixture()
        fixture.scheduler.notificationsAuthorized = true
        fixture.scheduler.notificationSoundsEnabled = true
        #expect(fixture.start(seconds: 10))
        fixture.scheduler.notificationSoundsEnabled = false
        fixture.clock.now = fixture.manager.activeState?.deadline ?? fixture.clock.now

        fixture.manager.tick()

        #expect(fixture.cuePlayer.playCount == 1)
        #expect(fixture.scheduler.pending == nil)
    }

    @Test("replacement and rescheduling keep timer identity and reject an older settings callback")
    func replacementRejectsOlderSettingsCallback() {
        let fixture = RestTimerFixture()
        fixture.scheduler.defersSoundAvailability = true
        #expect(fixture.start(seconds: 10))
        let firstState = fixture.manager.activeState
        fixture.clock.now = firstState?.deadline ?? fixture.clock.now
        fixture.manager.tick()
        #expect(fixture.scheduler.soundAvailabilityCheckCount == 1)

        fixture.clock.now = fixture.clock.now.addingTimeInterval(1)
        #expect(fixture.start(seconds: 40, setNumber: 2))
        let replacement = fixture.manager.activeState
        fixture.scheduler.resolveNextSoundAvailability(false)

        #expect(fixture.cuePlayer.playCount == 0)
        #expect(replacement?.id != firstState?.id)
        #expect(replacement?.workoutId == fixture.workoutID)
        #expect(fixture.stateManager.getTimerState(forWorkoutId: fixture.workoutID)?.id == replacement?.id)
        #expect(fixture.scheduler.pending?.timerID == replacement?.id)
        #expect(fixture.scheduler.pending?.deadline == replacement?.deadline)

        fixture.clock.now = replacement?.deadline ?? fixture.clock.now
        fixture.manager.tick()
        fixture.scheduler.resolveNextSoundAvailability(false)
        fixture.manager.tick()

        #expect(fixture.cuePlayer.playCount == 1)
        #expect(fixture.scheduler.pending == nil)
        #expect(fixture.manager.activeState?.id == replacement?.id)
    }

    @Test("dismissal rejects a late settings callback and clears only the active timer")
    func dismissalRejectsLateSettingsCallback() {
        let fixture = RestTimerFixture()
        fixture.scheduler.defersSoundAvailability = true
        #expect(fixture.start(seconds: 10))
        fixture.clock.now = fixture.manager.activeState?.deadline ?? fixture.clock.now
        fixture.manager.tick()
        let timerID = fixture.manager.activeState?.id

        fixture.manager.dismiss()
        fixture.scheduler.resolveNextSoundAvailability(false)

        #expect(fixture.cuePlayer.playCount == 0)
        #expect(fixture.manager.activeState == nil)
        #expect(fixture.stateManager.getTimerState(forWorkoutId: fixture.workoutID) == nil)
        #expect(fixture.scheduler.pending == nil)
        var presentation: UNNotificationPresentationOptions?
        fixture.manager.handleRestTimerNotification(timerID: timerID ?? UUID()) { presentation = $0 }
        #expect(presentation?.isEmpty == true)
    }

    @Test("a settings callback from a foreground expiry is ignored after backgrounding")
    func backgroundingRejectsLateSettingsCallback() {
        let fixture = RestTimerFixture()
        fixture.scheduler.defersSoundAvailability = true
        #expect(fixture.start(seconds: 10))
        fixture.clock.now = fixture.manager.activeState?.deadline ?? fixture.clock.now
        fixture.manager.tick()

        fixture.manager.handleBackground()
        fixture.scheduler.resolveNextSoundAvailability(false)
        fixture.manager.handleSceneActive()

        #expect(fixture.cuePlayer.playCount == 0)
        #expect(fixture.scheduler.soundAvailabilityCheckCount == 1)
        #expect(fixture.manager.isComplete)
    }

    @Test("foreground re-entry before expiry reschedules the same deadline and still cues once")
    func foregroundReentryBeforeExpiryKeepsTimerIdentity() {
        let fixture = RestTimerFixture()
        fixture.scheduler.notificationsAuthorized = false
        #expect(fixture.start(seconds: 30))
        let original = fixture.manager.activeState
        fixture.manager.handleBackground()
        fixture.clock.now = fixture.clock.now.addingTimeInterval(20)

        fixture.manager.handleSceneActive()
        #expect(fixture.manager.activeState?.id == original?.id)
        #expect(fixture.scheduler.pending?.timerID == original?.id)
        #expect(fixture.scheduler.pending?.deadline == original?.deadline)

        fixture.clock.now = original?.deadline ?? fixture.clock.now
        fixture.manager.tick()
        fixture.manager.tick()
        #expect(fixture.cuePlayer.playCount == 1)
    }

    @Test("expiry while inactive and re-entry after expiry never replay a cue")
    func foregroundReentryAfterExpiryDoesNotReplayCue() {
        let fixture = RestTimerFixture()
        fixture.scheduler.notificationsAuthorized = false
        #expect(fixture.start(seconds: 30))
        let original = fixture.manager.activeState
        fixture.manager.handleBackground()
        fixture.clock.now = original?.deadline.addingTimeInterval(1) ?? fixture.clock.now

        fixture.manager.handleSceneActive()
        fixture.manager.handleForeground()
        fixture.manager.tick()
        fixture.manager.tick()

        #expect(fixture.manager.isComplete)
        #expect(fixture.cuePlayer.playCount == 0)
        #expect(fixture.scheduler.soundAvailabilityCheckCount == 0)
        #expect(fixture.stateManager.getTimerState(forWorkoutId: fixture.workoutID)?.id == original?.id)
        #expect(fixture.manager.activeState?.deadline == original?.deadline)

        var presentation: UNNotificationPresentationOptions?
        fixture.manager.handleRestTimerNotification(timerID: original?.id ?? UUID()) { presentation = $0 }
        #expect(presentation?.isEmpty == true)
        #expect(fixture.cuePlayer.playCount == 0)
    }

    @Test("foreground expiry publishes one refresh with the existing deadline")
    func foregroundExpiryPublishesOneRefresh() {
        let fixture = RestTimerFixture()
        var snapshots: [RestTimerSnapshot] = []
        fixture.manager.onSnapshotChange = { snapshots.append($0) }
        #expect(fixture.start(seconds: 12))
        let initialSnapshot = fixture.manager.latestSnapshot
        let original = fixture.manager.activeState
        snapshots.removeAll()
        fixture.clock.now = original?.deadline ?? fixture.clock.now

        fixture.manager.tick()
        fixture.manager.tick()
        fixture.manager.handleBackground()
        fixture.manager.handleSceneActive()
        fixture.manager.handleForeground()

        #expect(snapshots.count == 1)
        #expect(snapshots.first?.timer == original)
        #expect(snapshots.first?.revision == initialSnapshot.revision + 1)
        #expect(snapshots.first?.revision == fixture.manager.latestSnapshot.revision)
        #expect(fixture.scheduler.scheduled.count == 1)

        #expect(fixture.start(seconds: 12, setNumber: 2))
        let replacement = fixture.manager.activeState
        snapshots.removeAll()
        fixture.clock.now = replacement?.deadline ?? fixture.clock.now
        fixture.manager.tick()

        #expect(snapshots.count == 1)
        #expect(snapshots.first?.timer == replacement)
    }

    @Test("backgrounding at expiry publishes one refresh without replaying a cue")
    func backgroundingAtExpiryPublishesOneRefresh() {
        let fixture = RestTimerFixture()
        var snapshots: [RestTimerSnapshot] = []
        fixture.manager.onSnapshotChange = { snapshots.append($0) }
        #expect(fixture.start(seconds: 12))
        let original = fixture.manager.activeState
        snapshots.removeAll()
        fixture.clock.now = original?.deadline ?? fixture.clock.now

        fixture.manager.handleBackground()
        fixture.manager.handleSceneActive()
        fixture.manager.handleForeground()
        fixture.manager.tick()

        #expect(snapshots.count == 1)
        #expect(snapshots.first?.timer == original)
        #expect(fixture.scheduler.scheduled.count == 1)
        #expect(fixture.scheduler.soundAvailabilityCheckCount == 0)
        #expect(fixture.cuePlayer.playCount == 0)
    }

    @Test("relaunch after expiry restores the persisted workout and timer without replay")
    func relaunchAfterExpiryPreservesPersistedIdentityWithoutCue() {
        let defaults = MockUserDefaults()
        let stateManager = WorkoutStateManager(userDefaults: defaults)
        stateManager.initializeForWorkout(workoutId: "workout-relaunch")
        let clock = ManualRestTimerClock(now: Date(timeIntervalSince1970: 20_000))
        let firstScheduler = RecordingRestTimerNotificationScheduler()
        let firstManager = RestTimerManager(
            stateManager: stateManager,
            userDefaults: defaults,
            clock: { clock.now },
            notificationScheduler: firstScheduler,
            completionCuePlayer: RecordingRestTimerCompletionCuePlayer()
        )
        firstManager.handleSceneActive()
        #expect(firstManager.start(
            workoutId: "workout-relaunch",
            targetSeconds: 40,
            exerciseId: "exercise-relaunch",
            exerciseName: nil,
            setNumber: 3
        ))
        let original = firstManager.activeState
        clock.now = original?.deadline.addingTimeInterval(5) ?? clock.now

        let relaunchedScheduler = RecordingRestTimerNotificationScheduler()
        let relaunchedCuePlayer = RecordingRestTimerCompletionCuePlayer()
        let relaunched = RestTimerManager(
            stateManager: WorkoutStateManager(userDefaults: defaults),
            userDefaults: defaults,
            clock: { clock.now },
            notificationScheduler: relaunchedScheduler,
            completionCuePlayer: relaunchedCuePlayer
        )
        relaunched.handleSceneActive()

        #expect(relaunched.isComplete)
        #expect(relaunched.activeState?.workoutId == "workout-relaunch")
        #expect(relaunched.activeState?.id == original?.id)
        #expect(relaunched.activeState?.deadline == original?.deadline)
        #expect(relaunchedScheduler.scheduled.isEmpty)
        #expect(relaunchedCuePlayer.playCount == 0)
        #expect(WorkoutStateManager(userDefaults: defaults).getTimerState(forWorkoutId: "workout-relaunch")?.id == original?.id)
    }

    @Test("a timer for another workout is cleared before that workout is shown")
    func staleWorkoutTimerIsRejected() {
        let fixture = RestTimerFixture(workoutID: "workout-old", start: Date(timeIntervalSince1970: 50_000))
        #expect(fixture.start(seconds: 30))

        fixture.manager.reconcile(forWorkoutId: "workout-new")

        #expect(fixture.manager.isActive == false)
        #expect(fixture.stateManager.getTimerState() == nil)
        #expect(fixture.manager.latestSnapshot.timer == nil)
        #expect(fixture.scheduler.pending == nil)
        #expect(fixture.cuePlayer.playCount == 0)
    }
}

final class RestTimerSnapshotHostedRegressionTests: XCTestCase {
    func testDelayedActiveSnapshotCannotOverrideClearTombstone() {
        let start = Date(timeIntervalSince1970: 60_000)
        let active = RestTimerSnapshot(
            revision: 1,
            timer: RestTimerState(
                workoutId: "workout-1",
                startedAt: start,
                targetSeconds: 60,
                exerciseId: "exercise-1",
                setNumber: 1
            )
        )
        let cleared = RestTimerSnapshot(revision: 2, timer: nil)

        XCTAssertEqual(RestTimerSnapshotReducer.apply(active, to: cleared), cleared)
    }
}

@Suite("Rest timer presentation")
struct RestTimerPresentationTests {
    @Test("pointer follows elapsed progress and keeps countdown text stable")
    func pointerTracksElapsedProgress() {
        let presentation = RestTimerPresentation(
            elapsedSeconds: 18,
            targetSeconds: 90,
            isComplete: false
        )

        #expect(abs(presentation.progress - 0.2) < 0.0001)
        #expect(presentation.timeString == "1:12")
        #expect(presentation.statusText == "Resting...")
        #expect(!presentation.isWarning)
        #expect(presentation.accessibilityTime == "1:12 remaining")
    }

    @Test("late rest state keeps the warning threshold and completion fills the scale")
    func warningAndCompletionStates() {
        let warning = RestTimerPresentation(
            elapsedSeconds: 78,
            targetSeconds: 90,
            isComplete: false
        )
        let complete = RestTimerPresentation(
            elapsedSeconds: 102,
            targetSeconds: 90,
            isComplete: true
        )

        #expect(warning.isWarning)
        #expect(warning.timeString == "0:12")
        #expect(complete.progress == 1)
        #expect(complete.timeString == "+0:12")
        #expect(complete.statusText == "Rest Complete!")
        #expect(complete.accessibilityTime == "+0:12 overtime")
    }

    @Test("missing targets keep a zero scale instead of creating a negative pointer")
    func missingTargetIsSafe() {
        let presentation = RestTimerPresentation(
            elapsedSeconds: 15,
            targetSeconds: 0,
            isComplete: false
        )

        #expect(presentation.progress == 0)
        #expect(presentation.timeString == "0:00")
    }
}
