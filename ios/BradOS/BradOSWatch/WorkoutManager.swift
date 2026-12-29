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

    // MARK: - Private Properties

    private let healthStore = HKHealthStore()
    private var isStartingWorkout = false
    private var isEndingWorkout = false
    #if !targetEnvironment(simulator)
    private var session: HKWorkoutSession?
    private var builder: HKLiveWorkoutBuilder?
    #endif
    var startDate: Date?
    var elapsedTimer: Timer?
    var restTimer: Timer?
    var workoutElapsedTimer: Timer?
    var wcSession: WCSession?
    var workoutTraceContext: TelemetryTraceContext?

    let restTimerStorageKey = "brad_os_watch_rest_timer_snapshot"
    let workoutElapsedStorageKey = "brad_os_watch_workout_elapsed_state"

    var restTimerActive: Bool { restTimerSnapshot?.timer != nil }
    var restTimerTarget: Int { restTimerSnapshot?.timer?.targetSeconds ?? 0 }
    var restTimerElapsed: Int { restTimerSnapshot?.timer?.elapsedSeconds(at: restTimerNow) ?? 0 }
    var restTimerRemaining: Int { restTimerSnapshot?.timer?.remainingSeconds(at: restTimerNow) ?? 0 }
    var restTimerComplete: Bool { restTimerSnapshot?.timer?.isComplete(at: restTimerNow) ?? false }
    var restExerciseName: String? { restTimerSnapshot?.timer?.exerciseName }

    // MARK: - Initialization

    override init() {
        super.init()
        reconcileRestTimer()
        reconcileWorkoutElapsedState()
        setupWatchConnectivity()
        WatchTelemetryBootstrap.setup(session: wcSession)
        WatchTelemetryBootstrap.setActiveSession(isWorkoutActive || workoutElapsedState?.isActive == true)
        requestHealthKitAuthorization()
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
            HKQuantityType(.activeEnergyBurned)
        ]

        let typesToWrite: Set<HKSampleType> = [
            HKQuantityType(.activeEnergyBurned),
            HKQuantityType.workoutType()
        ]

        healthStore.requestAuthorization(toShare: typesToWrite, read: typesToRead) { success, error in
            if let error = error {
                #if DEBUG
                print("[WorkoutManager] HealthKit authorization failed: \(error)")
                #endif
            } else {
                #if DEBUG
                print("[WorkoutManager] HealthKit authorized: \(success)")
                #endif
            }
        }
    }

    // MARK: - Public Methods

    /// Start a strength training workout
    func startWorkout(workoutId: String? = nil) async throws {
        guard !isWorkoutActive, !isStartingWorkout else { return }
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
        startElapsedTimer()
        recordWorkoutStarted(span: span)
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
        // Reset state
        heartRate = 0
        maxHeartRate = 0
        activeCalories = 0
        elapsedTime = 0
        let span = beginWorkoutSpan(operation: .start)

        do {
            session = try HKWorkoutSession(healthStore: healthStore, configuration: configuration)
            builder = session?.associatedWorkoutBuilder()

            session?.delegate = self
            builder?.delegate = self

            builder?.dataSource = HKLiveWorkoutDataSource(
                healthStore: healthStore,
                workoutConfiguration: configuration
            )

            let workoutStartDate = Date()
            startDate = workoutStartDate
            session?.startActivity(with: workoutStartDate)
            try await builder?.beginCollection(at: workoutStartDate)

            isWorkoutActive = true
            startElapsedTimer()
            recordWorkoutStarted(span: span)
            sendStateToiPhone()

            #if DEBUG
            print("[WorkoutManager] Mirrored workout started")
            #endif
        } catch {
            recordWorkoutFailure(operation: .start, errorType: .healthkit, span: span)
            throw error
        }
    }
    #endif

    /// End the workout and send summary back to iOS
    func endWorkout() async throws -> WatchWorkoutSummary {
        guard !isEndingWorkout, isWorkoutActive else { return WatchWorkoutSummary() }
        isEndingWorkout = true
        defer { isEndingWorkout = false }
        let span = beginWorkoutSpan(operation: .end)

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
        workoutContext = nil
        currentExerciseIndex = 0
        // Send summary to iPhone
        sendSummaryToiPhone(summary)

        #if DEBUG
        print("[WorkoutManager] Workout ended - Duration: \(elapsedTime)s, Calories: \(activeCalories)")
        #endif

        return summary
    }
}
