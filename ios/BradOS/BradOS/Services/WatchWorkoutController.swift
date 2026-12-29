import HealthKit
import WatchConnectivity
import Foundation
import BradOSCore

// MARK: - Shared Types (iOS <-> WatchOS)

enum WorkoutCommand: String, Codable {
    case start
    case end
}

struct WatchWorkoutSummary: Codable {}

@MainActor
protocol WatchWorkoutSession: AnyObject {
    var activationState: WCSessionActivationState { get }
    var isReachable: Bool { get }
    var isPaired: Bool { get }
    var isWatchAppInstalled: Bool { get }

    func sendMessage(
        _ message: [String: Any],
        replyHandler: (([String: Any]) -> Void)?,
        errorHandler: ((Error) -> Void)?
    )
    func updateApplicationContext(_ applicationContext: [String: Any]) throws
    func queueWorkoutCommand(_ message: [String: Any])
}

extension WCSession: WatchWorkoutSession {
    func queueWorkoutCommand(_ message: [String: Any]) {
        transferUserInfo(message)
    }
}

// MARK: - WatchWorkoutController

/// Controls workout session mirroring between iPhone and Apple Watch
/// Uses WatchConnectivity to send commands from iOS to Watch
/// The Watch receives commands and manages the actual workout session
@MainActor
class WatchWorkoutController: NSObject, ObservableObject {

    // MARK: - Published Properties

    @Published var isWorkoutActive = false
    @Published var currentHeartRate: Double = 0
    @Published var isWatchReachable = false
    @Published var isWatchPairedButUnreachable = false
    @Published private(set) var completedWorkout: Workout?
    @Published private var pendingSetWrites: [String: Set<String>] = [:]

    // MARK: - Private Properties

    private var wcSession: (any WatchWorkoutSession)?
    private let defaults: UserDefaults
    private var activeWorkoutContext: WatchWorkoutContext?
    private var finishingWorkoutIds: Set<String> = []
    private var onWorkoutCompleted: ((Workout) -> Void)?
    private var startingWatchWorkoutId: String?
    private var restTimerSnapshotProvider: (() -> RestTimerSnapshot)?
    var applicationContextState = WorkoutApplicationContext.empty
    let watchPresentation: WatchWorkoutPresentationBridge
    private let applicationContextStorageKey = "brad_os_phone_watch_application_context"
    let workoutReadCoordinator = WorkoutReadCoordinator()

    // MARK: - Initialization

    override convenience init() {
        self.init(onWorkoutCompleted: { _ in })
    }

    convenience init(onWorkoutCompleted: @escaping (Workout) -> Void) {
        self.init(
            defaults: .standard,
            session: nil,
            onWorkoutCompleted: onWorkoutCompleted
        )
        setupWatchConnectivity()
    }

    init(
        defaults: UserDefaults,
        session: (any WatchWorkoutSession)?,
        onWorkoutCompleted: ((Workout) -> Void)? = nil,
        watchPresentation: WatchWorkoutPresentationBridge? = nil
    ) {
        self.defaults = defaults
        wcSession = session
        self.onWorkoutCompleted = onWorkoutCompleted
        self.watchPresentation = watchPresentation ?? WatchWorkoutPresentationBridge()
        super.init()
        if let data = defaults.data(forKey: applicationContextStorageKey),
           let storedState = try? JSONDecoder().decode(WorkoutApplicationContext.self, from: data) {
            applicationContextState = storedState
        }
        applicationContextState = self.watchPresentation.syncScope(on: applicationContextState)
        WatchSchedulePublicationHub.shared.receiver = self
    }

    // MARK: - WatchConnectivity Setup

    private func setupWatchConnectivity() {
        guard !SyntheticQAConfiguration.isEnabled
                || ProcessInfo.processInfo.environment["BRAD_OS_SYNTHETIC_PAIRED_WATCH"] == "1" else { return }
        guard WCSession.isSupported() else {
            DebugLogger.info("WatchConnectivity not supported", attributes: ["source": "WatchWorkoutController"])
            return
        }

        let session = WCSession.default
        wcSession = session
        session.delegate = self
        session.activate()

        DebugLogger.info("WatchConnectivity session activating...", attributes: ["source": "WatchWorkoutController"])
    }

    // MARK: - Public Methods

    private func startMirroredWorkout(session: any WatchWorkoutSession, state: WorkoutElapsedState) {
        guard startingWatchWorkoutId == nil else { return }
        let workoutId = state.workoutId
        startingWatchWorkoutId = workoutId
        var message: [String: Any] = ["command": WorkoutCommand.start.rawValue, "workoutId": workoutId]
        // The start command can arrive before the separate application context.
        message[WCMessageKey.workoutElapsedState] = try? JSONEncoder().encode(state)
        session.sendMessage(
            message,
            replyHandler: { [weak self] reply in
                let started = reply["success"] as? Bool == true
                Task { @MainActor in
                    self?.finishWatchStart(workoutId: workoutId, started: started)
                }
            },
            errorHandler: { [weak self] error in
                DebugLogger.error(
                    "Failed to start Watch workout: \(error)",
                    attributes: ["source": "WatchWorkoutController"]
                )
                Task { @MainActor in
                    self?.recordConnectivityFailure(.start)
                    self?.finishWatchStart(workoutId: workoutId, started: false)
                }
            }
        )
    }

    private func finishWatchStart(workoutId: String, started: Bool) {
        startingWatchWorkoutId = nil
        if applicationContextState.workoutElapsedState?.workoutId == workoutId,
           applicationContextState.workoutElapsedState?.isActive == true {
            isWorkoutActive = started
        }
    }

    func isWritingSets(for workoutId: String) -> Bool {
        pendingSetWrites[workoutId]?.isEmpty == false
    }

    func isFinishingWorkout(_ workoutId: String) -> Bool {
        finishingWorkoutIds.contains(workoutId)
    }

    func beginSetWrite(workoutId: String, itemId: String) -> Bool {
        guard !finishingWorkoutIds.contains(workoutId) else { return false }
        let inserted = pendingSetWrites[workoutId, default: []].insert(itemId).inserted
        if inserted {
            _ = workoutReadCoordinator.invalidateReads(for: workoutId)
        }
        return inserted
    }

    func endSetWrite(workoutId: String, itemId: String) {
        guard var writes = pendingSetWrites[workoutId] else { return }
        writes.remove(itemId)
        pendingSetWrites[workoutId] = writes.isEmpty ? nil : writes
    }

    private func beginWorkoutTransition(id: String) throws {
        guard !isWritingSets(for: id), finishingWorkoutIds.insert(id).inserted else {
            throw WorkoutCompletionError.inProgress
        }
        _ = workoutReadCoordinator.invalidateReads(for: id)
    }

    func skipWorkout(id: String, apiClient: any APIClientProtocol) async throws -> Workout {
        try beginWorkoutTransition(id: id)
        defer { finishingWorkoutIds.remove(id) }
        return try await apiClient.skipWorkout(id: id)
    }

    func completeWorkout(
        id: String,
        apiClient: any APIClientProtocol,
        requiresFinishedSets: Bool = false
    ) async throws -> Workout {
        try beginWorkoutTransition(id: id)
        defer { finishingWorkoutIds.remove(id) }

        let completed: Workout
        if requiresFinishedSets {
            let current = try await apiClient.getWorkout(id: id)
            guard current.id == id else { throw WorkoutCompletionError.unavailable }
            if current.status == .completed {
                completed = current
            } else {
                guard current.status == .inProgress else { throw WorkoutCompletionError.unavailable }
                guard current.hasFinishedSets else {
                    sendWorkoutContext(from: current)
                    throw WorkoutCompletionError.unfinishedSets
                }
                completed = try await apiClient.completeWorkout(id: id)
            }
        } else {
            completed = try await apiClient.completeWorkout(id: id)
        }

        guard completed.id == id, completed.status == .completed else { throw WorkoutCompletionError.unavailable }
        _ = workoutReadCoordinator.invalidateReads(for: id)
        onWorkoutCompleted?(completed)
        completedWorkout = completed
        if let current = applicationContextState.workoutElapsedState,
           current.isActive, current.workoutId != completed.id {
            return completed
        }
        sendWorkoutElapsedState(from: completed)
        return completed
    }

    func workoutCompletionReply(for workoutId: String, apiClient: any APIClientProtocol) async -> [String: Any] {
        if let current = applicationContextState.workoutElapsedState,
           current.isActive, current.workoutId != workoutId {
            return ["success": false, "error": WorkoutCompletionError.unavailable.localizedDescription]
        }

        do {
            _ = try await completeWorkout(id: workoutId, apiClient: apiClient, requiresFinishedSets: true)
            var reply: [String: Any] = ["success": true]
            if applicationContextState.workoutElapsedState?.workoutId == workoutId,
               let data = try? JSONEncoder().encode(applicationContextState) {
                reply[WCMessageKey.applicationState] = data
            }
            return reply
        } catch let error as WorkoutCompletionError {
            return ["success": false, "error": error.localizedDescription]
        } catch {
            DebugLogger.error(
                "Failed to complete workout from Watch: \(error)",
                attributes: ["source": "WatchWorkoutController"]
            )
            recordConnectivityFailure(.end, errorType: .workout)
            return ["success": false, "error": "Brad OS couldn't save the workout. Try again."]
        }
    }

    /// Send end workout command to Apple Watch
    /// Watch will finish tracking and send back summary
    func endWorkout() async throws {
        guard let session = wcSession, session.activationState == .activated,
              session.isPaired, session.isWatchAppInstalled else { return }
        guard isWorkoutActive || startingWatchWorkoutId != nil else { return }

        let message = ["command": WorkoutCommand.end.rawValue]

        if session.isReachable {
            _ = try await sendMessageAsync(session: session, message: message)
            isWorkoutActive = false
        } else {
            session.queueWorkoutCommand(message)
            isWorkoutActive = false
        }
    }

    /// Cancel the workout without waiting for summary
    func cancelWorkout() {
        Task { try? await endWorkout() }

        DebugLogger.info("Workout cancelled", attributes: ["source": "WatchWorkoutController"])
    }

    // MARK: - Workout Context Methods

    /// Keep the current workout available when the Watch app opens or reconnects.
    func sendWorkoutContext(from workout: Workout) {
        guard workout.status == .inProgress else { return }
        let currentState = applicationContextState.workoutElapsedState
        let elapsedState = currentState?.workoutId == workout.id
                && currentState?.startedAt == workout.startedAt
                && currentState?.isActive == true
            ? currentState
            : sendWorkoutElapsedState(from: workout)
        guard let elapsedState,
              elapsedState.isActive,
              elapsedState.workoutId == workout.id else { return }

        activeWorkoutContext = WatchWorkoutContext(
            workoutId: workout.id,
            dayName: workout.planDayName ?? "Workout",
            exercises: (workout.exercises ?? []).map { exercise in
                WatchExerciseInfo(
                    exerciseId: exercise.exerciseId,
                    name: exercise.exerciseName,
                    totalSets: exercise.totalSets,
                    completedSets: exercise.completedSets,
                    sets: exercise.sets.map { set in
                        WatchSetInfo(
                            setId: set.id,
                            targetReps: set.targetReps,
                            targetWeight: set.targetWeight,
                            status: set.status.rawValue
                        )
                    }
                )
            },
            elapsedState: elapsedState
        )
        applicationContextState = watchPresentation.recordingActiveWorkout(
            workout,
            watchContext: activeWorkoutContext,
            elapsed: elapsedState,
            rest: applicationContextState.restTimerSnapshot,
            in: applicationContextState
        )
        publishApplicationContext()

        syncActiveWorkout(startIfNeeded: !isWorkoutActive)
    }

    private func syncActiveWorkout(startIfNeeded: Bool) {
        guard let session = wcSession, session.activationState == .activated,
              session.isPaired, session.isWatchAppInstalled, session.isReachable,
              let context = activeWorkoutContext,
              let elapsed = applicationContextState.workoutElapsedState,
              elapsed.isActive, elapsed.workoutId == context.workoutId else { return }

        do {
            let data = try JSONEncoder().encode(context)
            let message: [String: Any] = [WCMessageKey.workoutContext: data]
            session.sendMessage(message, replyHandler: nil, errorHandler: { [weak self] error in
                DebugLogger.error("Failed to send workout context: \(error)", attributes: ["source": "WatchWorkoutController"])
                Task { @MainActor in
                    self?.recordConnectivityFailure(.delivery)
                }
            })
        } catch {
            DebugLogger.error("Failed to encode workout context: \(error)", attributes: ["source": "WatchWorkoutController"])
            recordConnectivityFailure(.delivery)
        }

        if startIfNeeded {
            startMirroredWorkout(session: session, state: elapsed)
        }
    }

    /// Publish the server-backed workout identity, start time, and active or ended status.
    @discardableResult
    func sendWorkoutElapsedState(from workout: Workout) -> WorkoutElapsedState? {
        let status: WorkoutElapsedStatus
        switch workout.status {
        case .pending:
            return applicationContextState.workoutElapsedState
        case .inProgress:
            status = .active
        case .completed, .skipped:
            status = .ended
        }

        let previousRevision = applicationContextState.workoutElapsedState?.revision ?? 0
        let incoming = WorkoutElapsedState(
            workoutId: workout.id,
            startedAt: workout.startedAt,
            status: status,
            revision: WorkoutElapsedState.nextRevision(at: Date(), after: previousRevision)
        )
        let updated = applicationContextState.applying(workoutElapsedState: incoming)
        guard updated != applicationContextState else { return applicationContextState.workoutElapsedState }
        applicationContextState = updated
        if let elapsedState = updated.workoutElapsedState,
           !elapsedState.isActive || elapsedState.workoutId != activeWorkoutContext?.workoutId {
            activeWorkoutContext = nil
        }
        if status == .ended {
            applicationContextState = watchPresentation.recordingTerminalWorkout(
                workout,
                in: applicationContextState
            )
        }
        publishApplicationContext()
        return applicationContextState.workoutElapsedState
    }

    func setRestTimerSnapshotProvider(_ provider: @escaping () -> RestTimerSnapshot) {
        restTimerSnapshotProvider = provider
    }

    /// Publish and queue the authoritative latest timer state for activation and reconnection recovery.
    func sendRestTimerSnapshot(_ snapshot: RestTimerSnapshot) {
        let updated = applicationContextState.applying(restTimerSnapshot: snapshot)
        guard updated != applicationContextState else { return }
        applicationContextState = updated
        publishApplicationContext()

        guard let session = wcSession, session.isReachable,
              let data = try? JSONEncoder().encode(snapshot) else { return }
        let message: [String: Any] = [WCMessageKey.restTimerEvent: data]
        session.sendMessage(message, replyHandler: nil, errorHandler: { [weak self] error in
            DebugLogger.error(
                "Failed to send rest timer snapshot: \(error)",
                attributes: ["source": "WatchWorkoutController"]
            )
            Task { @MainActor in
                self?.recordConnectivityFailure(.delivery)
            }
        })
    }

    /// Build the reply for the Watch's application/rest recovery request.
    /// The full exercise context is returned only when it matches the current active workout.
    func makeRestTimerSyncReply() -> [String: Any] {
        if let snapshot = restTimerSnapshotProvider?() {
            applicationContextState = applicationContextState.applying(restTimerSnapshot: snapshot)
        }
        applicationContextState = watchPresentation.syncScope(on: applicationContextState)
        guard let data = try? JSONEncoder().encode(applicationContextState) else {
            return ["received": false]
        }
        defaults.set(data, forKey: applicationContextStorageKey)
        var reply: [String: Any] = [WCMessageKey.applicationState: data]
        if let context = currentMatchedActiveWorkoutContext(),
           let contextData = try? JSONEncoder().encode(context) {
            reply[WCMessageKey.workoutContext] = contextData
        }
        return reply
    }

    // MARK: - Private Helpers

    private func currentMatchedActiveWorkoutContext() -> WatchWorkoutContext? {
        guard !applicationContextState.watchPresentationIsCleared,
              let elapsed = applicationContextState.workoutElapsedState,
              elapsed.isActive,
              let context = activeWorkoutContext,
              context.workoutId == elapsed.workoutId else { return nil }
        if let active = applicationContextState.watchActiveSnapshot {
            guard active.status == .active, active.workoutId == elapsed.workoutId else { return nil }
        }
        if let contextElapsed = context.elapsedState {
            guard contextElapsed.isActive, contextElapsed.workoutId == elapsed.workoutId else { return nil }
        }
        return context
    }

    private func sendMessageAsync(
        session: any WatchWorkoutSession,
        message: [String: Any]
    ) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: Any], Error>) in
            session.sendMessage(
                message,
                replyHandler: { continuation.resume(returning: $0) },
                errorHandler: { continuation.resume(throwing: $0) }
            )
        }
    }

    private func syncRestTimerSnapshot() {
        guard let snapshot = restTimerSnapshotProvider?() else { return }
        sendRestTimerSnapshot(snapshot)
    }

    func watchConnectionDidChange() {
        guard let session = wcSession, session.activationState == .activated else { return }
        let wasReachable = isWatchReachable
        isWatchReachable = session.isPaired && session.isWatchAppInstalled && session.isReachable
        isWatchPairedButUnreachable = session.isPaired && !isWatchReachable
        syncRestTimerSnapshot()
        publishApplicationContext()
        if isWatchReachable, !wasReachable {
            syncActiveWorkout(startIfNeeded: true)
        }
    }

    func publishApplicationContext() {
        applicationContextState = watchPresentation.syncScope(on: applicationContextState)
        guard let data = try? JSONEncoder().encode(applicationContextState) else {
            DebugLogger.error(
                "Failed to encode workout application context",
                attributes: ["source": "WatchWorkoutController"]
            )
            recordConnectivityFailure(.delivery)
            return
        }
        defaults.set(data, forKey: applicationContextStorageKey)

        guard let session = wcSession, session.activationState == .activated,
              session.isPaired, session.isWatchAppInstalled else { return }
        let message: [String: Any] = [WCMessageKey.applicationState: data]
        do {
            try session.updateApplicationContext(message)
            if session.isReachable {
                session.sendMessage(message, replyHandler: nil, errorHandler: { [weak self] error in
                    DebugLogger.error(
                        "Failed to send workout application context: \(error)",
                        attributes: ["source": "WatchWorkoutController"]
                    )
                    Task { @MainActor in
                        self?.recordConnectivityFailure(.delivery)
                    }
                })
            }
        } catch {
            DebugLogger.error(
                "Failed to publish workout application context: \(error)",
                attributes: ["source": "WatchWorkoutController"]
            )
            recordConnectivityFailure(.delivery)
        }
    }

    private func recordConnectivityFailure(
        _ operation: TelemetryOperation,
        errorType: TelemetryErrorCategory = .network
    ) {
        let attributes = TelemetryAttributes(
            operation: operation,
            outcome: .error,
            errorType: errorType,
            dependency: .watchConnectivity,
            target: .watch,
            source: .watchConnectivity
        )
        Telemetry.recordEvent(.iosWorkoutFailed, attributes: attributes)
        Telemetry.count(.bradIosWorkouts, attributes: attributes)
    }
}

// MARK: - WCSessionDelegate

extension WatchWorkoutController: WCSessionDelegate {

    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        Task { @MainActor in
            if let error = error {
                DebugLogger.error("WCSession activation failed: \(error)", attributes: ["source": "WatchWorkoutController"])
                self.recordConnectivityFailure(.delivery)
                return
            }

            self.watchConnectionDidChange()

            DebugLogger.info("WCSession activated:", attributes: ["source": "WatchWorkoutController"])
            DebugLogger.info("  - Paired: \(session.isPaired)")
            DebugLogger.info("  - Watch app installed: \(session.isWatchAppInstalled)")
            DebugLogger.info("  - Reachable: \(session.isReachable)")
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {
        Task { @MainActor in
            self.isWatchReachable = false
            self.isWorkoutActive = false
        }
    }

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        DebugLogger.info("WCSession deactivated", attributes: ["source": "WatchWorkoutController"])
        // Reactivate for future use
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in
            self.watchConnectionDidChange()
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in
            self.watchConnectionDidChange()
            #if DEBUG
            let reachable = session.isReachable
            DebugLogger.info("Watch reachability changed: \(reachable)", attributes: ["source": "WatchWorkoutController"])
            #endif
        }
    }

    /// Receive messages from Watch (e.g., workout summary, heart rate updates)
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        Task { @MainActor in
            handleIncomingMessage(message)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        Task { @MainActor in
            _ = handleIncomingTelemetryMessage(userInfo)
        }
    }

    @discardableResult
    func handleIncomingTelemetryMessage(_ message: [String: Any]) -> Bool {
        guard let telemetryData = message[WCMessageKey.telemetryBatch] as? Data else {
            return false
        }
        TelemetryBootstrap.relayWatchTelemetry(telemetryData)
        return true
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        Task { @MainActor in
            if let workoutId = message[WCMessageKey.completeWorkoutRequest] as? String {
                let reply = await self.workoutCompletionReply(for: workoutId, apiClient: APIClient.shared)
                replyHandler(reply)
                return
            }
            if message["restTimerSyncRequest"] as? Bool == true {
                let reply = self.makeRestTimerSyncReply()
                if let received = reply["received"] as? Bool, !received {
                    replyHandler(reply)
                    return
                }
                if let data = reply[WCMessageKey.applicationState] as? Data {
                    try? session.updateApplicationContext([WCMessageKey.applicationState: data])
                }
                replyHandler(reply)
                self.syncActiveWorkout(startIfNeeded: !self.isWorkoutActive)
                return
            }
            handleIncomingMessage(message)
            replyHandler(["received": true])
        }
    }

    @MainActor
    private func handleIncomingMessage(_ message: [String: Any]) {
        if handleIncomingTelemetryMessage(message) {
            return
        }
        if message["restTimerSyncRequest"] as? Bool == true {
            syncRestTimerSnapshot()
        }

        // Handle heart rate updates
        if let heartRate = message["heartRate"] as? Double {
            currentHeartRate = heartRate
        }

        // Handle workout summary
        if (message["summary"] as? Data) != nil {
            isWorkoutActive = false

            DebugLogger.info("Received workout summary from Watch", attributes: ["source": "WatchWorkoutController"])
        }

        // Handle workout state changes
        if let isActive = message["isWorkoutActive"] as? Bool {
            isWorkoutActive = isActive && applicationContextState.workoutElapsedState?.isActive == true
        }

        // Handle set log request from Watch
        if let requestData = message[WCMessageKey.setLogRequest] as? Data,
           let request = try? JSONDecoder().decode(WatchSetLogRequest.self, from: requestData),
           let workoutState = applicationContextState.workoutElapsedState,
           workoutState.isActive,
           request.matchesWorkout(workoutState.workoutId) {
            NotificationCenter.default.post(
                name: .watchSetLogRequested,
                object: nil,
                userInfo: [
                    "workoutId": workoutState.workoutId,
                    "setId": request.setId,
                    "exerciseId": request.exerciseId,
                ]
            )

            DebugLogger.info("Watch requested set log: \(request.setId)", attributes: ["source": "WatchWorkoutController"])
        }
    }
}

private enum WorkoutCompletionError: LocalizedError {
    case inProgress
    case unavailable
    case unfinishedSets

    var errorDescription: String? {
        switch self {
        case .inProgress: return "Brad OS is still saving changes. Try again in a moment."
        case .unavailable: return "This workout is no longer active on your iPhone."
        case .unfinishedSets: return "Log or skip the remaining sets before completing this workout."
        }
    }
}
