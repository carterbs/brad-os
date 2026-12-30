import HealthKit
import WatchConnectivity
import Foundation

// MARK: - Shared Types (must match iOS definitions)

enum WorkoutCommand: String, Codable {
    case start
    case end
}

struct WatchWorkoutSummary: Codable {
}

// MARK: - WorkoutManager

/// Manages workout sessions on Apple Watch
/// Receives commands from iPhone via WatchConnectivity and tracks heart rate, calories, duration
@MainActor
class WorkoutManager: NSObject, ObservableObject {

    // MARK: - Published Properties

    @Published var heartRate: Double = 0
    @Published var maxHeartRate: Double = 0
    @Published var activeCalories: Double = 0
    @Published var elapsedTime: TimeInterval = 0
    @Published var isWorkoutActive = false
    @Published var workoutContext: WatchWorkoutContext?
    @Published var currentExerciseIndex: Int = 0
    @Published var restTimerSnapshot: RestTimerSnapshot?
    @Published var restTimerNow = Date()
    @Published var workoutElapsedState: WorkoutElapsedState?
    @Published var workoutElapsedNow = Date()
    @Published var isCompletingWorkout = false
    @Published var workoutCompletionError: String?
    @Published var offlineState = WatchOfflineWorkoutState()
    @Published private(set) var watchPlanState: WatchPlanRootState?

    // MARK: - Private Properties

    let healthStore = HKHealthStore()
    var isStartingWorkout = false
    var isEndingWorkout = false
    #if !targetEnvironment(simulator)
    var session: HKWorkoutSession?
    var builder: HKLiveWorkoutBuilder?
    #endif
    var startDate: Date?
    var elapsedTimer: Timer?
    var restTimer: Timer?
    var workoutElapsedTimer: Timer?
    var wcSession: WCSession?
    var workoutTraceContext: TelemetryTraceContext?
    var healthSessionOwner: WatchHealthSessionOwner = .none
    var offlineWorkout: WatchOfflineWorkoutController?
    var presentationController: (any WatchPresentationControlling)?
    var timelineReloader: any WatchTimelineReloading

    let restTimerStorageKey = "brad_os_watch_rest_timer_snapshot"
    let workoutElapsedStorageKey = "brad_os_watch_workout_elapsed_state"

    var restTimerActive: Bool {
        guard restTimerSnapshot?.timer != nil else { return false }
        guard let authority = activeWorkoutAuthority else { return true }
        guard case .confirmed(let active) = authority else { return false }
        return active.isResting
    }
    var activeWorkoutAuthority: WatchWorkoutAuthority? {
        presentationController?.activeWorkoutAuthority
    }
    var activeWorkoutPresentation: WatchActivePresentation? {
        guard case .some(.confirmed(let active)) = activeWorkoutAuthority else { return nil }
        return active
    }
    var hasActiveWorkoutPresentation: Bool {
        if offlineState.activeAttemptId != nil { return true }
        let legacyID = workoutContext?.workoutId ?? workoutElapsedState?.workoutId
        if offlineState.hasLocalCompletedAttempt(forWorkoutId: legacyID) { return false }
        switch activeWorkoutAuthority {
        case .some(.confirmed):
            return true
        case .some(.ended):
            return false
        case .some(.uncertain(let uncertain)):
            guard hasValidLiveWorkoutSession else { return false }
            guard let workoutId = uncertain.workoutId else { return true }
            return workoutElapsedState?.workoutId == workoutId
                || workoutContext?.workoutId == workoutId
        case .some(.inactive), .none:
            return hasValidLiveWorkoutSession
        }
    }
    var restTimerTarget: Int { restTimerSnapshot?.timer?.targetSeconds ?? 0 }
    var restTimerElapsed: Int { restTimerSnapshot?.timer?.elapsedSeconds(at: restTimerNow) ?? 0 }
    var restTimerRemaining: Int { restTimerSnapshot?.timer?.remainingSeconds(at: restTimerNow) ?? 0 }
    var restTimerComplete: Bool { restTimerSnapshot?.timer?.isComplete(at: restTimerNow) ?? false }
    var restExerciseName: String? { restTimerSnapshot?.timer?.exerciseName }

    private var hasValidLiveWorkoutSession: Bool {
        guard isWorkoutActive else { return false }
        guard let elapsed = workoutElapsedState else { return true }
        guard elapsed.isActive else { return false }
        if let contextId = workoutContext?.workoutId, contextId != elapsed.workoutId {
            return false
        }
        return true
    }

    // MARK: - Initialization

    override init() {
        timelineReloader = WidgetCenterTimelineReloader()
        super.init()
        configureSystemIntegrations()
    }

    init(
        presentationController: (any WatchPresentationControlling)?,
        timelineReloader: (any WatchTimelineReloading)? = nil,
        configureSystemIntegrations: Bool = true
    ) {
        self.presentationController = presentationController
        self.timelineReloader = timelineReloader ?? WidgetCenterTimelineReloader()
        super.init()
        if configureSystemIntegrations {
            self.configureSystemIntegrations()
        }
    }

    private func configureSystemIntegrations() {
        reconcilePresentation()
        reconcileRestTimer()
        reconcileWorkoutElapsedState()
        setupWatchConnectivity()
        WatchTelemetryBootstrap.setup(session: wcSession)
        WatchTelemetryBootstrap.setActiveSession(isWorkoutActive || workoutElapsedState?.isActive == true)
        requestHealthKitAuthorization()
        setupOfflineWorkout()
    }

    func syncPresentationState(reload: Bool) {
        let state = presentationController?.planState
        if state != watchPlanState {
            watchPlanState = state
        }
        reconcileWorkoutContextAuthority()
        if reload {
            timelineReloader.reloadNextResumeTimeline()
        }
    }

    // MARK: - Setup

    private func setupWatchConnectivity() {
        guard WCSession.isSupported() else { return }

        wcSession = WCSession.default
        wcSession?.delegate = self
        wcSession?.activate()

        #if DEBUG
        print("[WorkoutManager] WatchConnectivity session activating...")
        #endif
    }

    private func requestHealthKitAuthorization() {
        let typesToRead: Set<HKObjectType> = [
            HKQuantityType(.heartRate),
            HKQuantityType(.activeEnergyBurned),
            HKQuantityType(.stepCount)
        ]

        let typesToWrite: Set<HKSampleType> = [
            HKQuantityType(.activeEnergyBurned),
            HKQuantityType.workoutType()
        ]

        healthStore.requestAuthorization(toShare: typesToWrite, read: typesToRead) { [weak self] success, error in
            if let error = error {
                #if DEBUG
                print("[WorkoutManager] HealthKit authorization failed: \(error)")
                #endif
            } else {
                #if DEBUG
                print("[WorkoutManager] HealthKit authorized: \(success)")
                #endif
                if success {
                    Task { @MainActor in
                        self?.timelineReloader.reloadNextResumeTimeline()
                    }
                }
            }
        }
    }

    // MARK: - Public Methods

    /// Start a strength training workout
    func startWorkout(workoutId: String? = nil) async throws {
        guard !isWorkoutActive, !isStartingWorkout else { return }
        if healthSessionOwner == .legacy { return }
        if case .offline = healthSessionOwner { return }
        let now = Date()
        var workoutStartDate = now
        if let workoutId, let workoutElapsedState {
            guard workoutElapsedState.isActive, workoutElapsedState.workoutId == workoutId else { return }
            workoutStartDate = workoutElapsedState.healthKitStartDate(at: now)
        }
        isStartingWorkout = true
        defer { isStartingWorkout = false }
        let span = beginWorkoutSpan(operation: .start)

        // Reset state
        heartRate = 0
        maxHeartRate = 0
        activeCalories = 0
        elapsedTime = 0

        #if !targetEnvironment(simulator)
        let config = HKWorkoutConfiguration()
        config.activityType = .traditionalStrengthTraining
        config.locationType = .indoor

        do {
            session = try HKWorkoutSession(healthStore: healthStore, configuration: config)
            builder = session?.associatedWorkoutBuilder()

            session?.delegate = self
            builder?.delegate = self

            // Set up live data source for heart rate, calories, etc.
            builder?.dataSource = HKLiveWorkoutDataSource(
                healthStore: healthStore,
                workoutConfiguration: config
            )

            startDate = workoutStartDate
            session?.startActivity(with: workoutStartDate)
            try await builder?.beginCollection(at: workoutStartDate)
        } catch {
            recordWorkoutFailure(operation: .start, errorType: .healthkit, span: span)
            throw error
        }
        #else
        startDate = workoutStartDate
        #endif

        isWorkoutActive = true
        healthSessionOwner = .legacy
        startElapsedTimer()
        recordWorkoutStarted(span: span)
        let committed = presentationController?.acceptLocalActivity(
            isActive: true,
            workoutId: workoutId ?? workoutElapsedState?.workoutId ?? workoutContext?.workoutId,
            startedAt: startDate,
            at: Date()
        ) ?? false
        syncPresentationState(reload: committed)
        if let workoutId, let workoutElapsedState,
           !workoutElapsedState.isActive || workoutElapsedState.workoutId != workoutId {
            _ = try await endWorkout()
            return
        }
        sendStateToiPhone()

        #if DEBUG
        print("[WorkoutManager] Workout started")
        #endif
    }

    #if !targetEnvironment(simulator)
    /// Start a workout with a specific configuration (for mirrored sessions)
    func startWorkout(with configuration: HKWorkoutConfiguration) async throws {
        guard healthSessionOwner == .none else { return }
        // Reset state
        heartRate = 0
        maxHeartRate = 0
        activeCalories = 0
        elapsedTime = 0
        let span = beginWorkoutSpan(operation: .start)
        let workoutStartDate = Date()

        do {
            session = try HKWorkoutSession(healthStore: healthStore, configuration: configuration)
            builder = session?.associatedWorkoutBuilder()

            session?.delegate = self
            builder?.delegate = self

            builder?.dataSource = HKLiveWorkoutDataSource(
                healthStore: healthStore,
                workoutConfiguration: configuration
            )

            startDate = workoutStartDate
            session?.startActivity(with: workoutStartDate)
            try await builder?.beginCollection(at: workoutStartDate)

            isWorkoutActive = true
            healthSessionOwner = .legacy
            startElapsedTimer()
            recordWorkoutStarted(span: span)
            let committed = presentationController?.acceptLocalActivity(
                isActive: true,
                workoutId: workoutElapsedState?.workoutId ?? workoutContext?.workoutId,
                startedAt: workoutElapsedState?.startedAt ?? workoutStartDate,
                at: Date()
            ) ?? false
            syncPresentationState(reload: committed)
            sendStateToiPhone()

            #if DEBUG
            print("[WorkoutManager] Mirrored workout started")
            #endif
        } catch {
            recordWorkoutFailure(operation: .start, errorType: .healthkit, span: span)
            healthSessionOwner = .none
            throw error
        }
    }
    #endif

    /// End the workout and send summary back to iOS
    func endWorkout() async throws -> WatchWorkoutSummary {
        guard !isEndingWorkout, isWorkoutActive else { return WatchWorkoutSummary() }
        if case .offline = healthSessionOwner { return WatchWorkoutSummary() }
        isEndingWorkout = true
        defer { isEndingWorkout = false }
        let span = beginWorkoutSpan(operation: .end)
        let endedWorkoutId = workoutContext?.workoutId ?? workoutElapsedState?.workoutId

        #if !targetEnvironment(simulator)
        guard let builder = builder,
              let session = session else {
            recordWorkoutFailure(operation: .end, errorType: .workout, span: span)
            throw NSError(domain: "WorkoutManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "No active workout to end"])
        }

        let endDate = Date()

        // Stop activity
        session.stopActivity(with: endDate)

        // End collection and finish workout
        do {
            try await builder.endCollection(at: endDate)
            _ = try await builder.finishWorkout()
        } catch {
            recordWorkoutFailure(operation: .end, errorType: .healthkit, span: span)
            throw error
        }
        #endif

        // Calculate summary
        let summary = WatchWorkoutSummary()

        #if !targetEnvironment(simulator)
        // End session
        session.end()
        self.session = nil
        self.builder = nil
        #endif

        // Clean up
        stopElapsedTimer()
        recordWorkoutEnded(span: span)
        isWorkoutActive = false
        healthSessionOwner = .none
        workoutContext = nil
        currentExerciseIndex = 0
        if let endedWorkoutId,
           let elapsed = workoutElapsedState,
           elapsed.workoutId == endedWorkoutId,
           elapsed.isActive {
            let ended = WorkoutElapsedState(
                workoutId: elapsed.workoutId,
                startedAt: elapsed.startedAt,
                status: .ended,
                revision: WorkoutElapsedState.nextRevision(at: Date(), after: elapsed.revision)
            )
            _ = handleWorkoutElapsedState(ended, publish: false)
        }
        let committed = presentationController?.acceptTerminal(
            workoutId: endedWorkoutId,
            at: Date()
        ) ?? false
        syncPresentationState(reload: committed)
        // Send summary to iPhone
        sendSummaryToiPhone(summary)

        #if DEBUG
        print("[WorkoutManager] Workout ended - Duration: \(elapsedTime)s, Calories: \(activeCalories)")
        #endif

        return summary
    }
}
