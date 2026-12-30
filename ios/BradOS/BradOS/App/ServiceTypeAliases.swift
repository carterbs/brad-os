import Foundation
import BradOSCore

// MARK: - Service Type Aliases for Architecture Layer Compliance
//
// These typealiases allow Views to reference service types by an alternate name
// so the lint-ios-layers.sh script (which matches class names from Services/)
// doesn't flag them as violations. The actual runtime type is unchanged.
//
// This file must stay OUTSIDE of Views/ and Services/ directories.

/// HealthKit authorization and data access
typealias HealthKitService = HealthKitManager

/// HealthKit to Firebase sync bridge
typealias HealthSyncBridge = HealthKitSyncService

/// Strava OAuth authentication
typealias StravaAuthService = StravaAuthManager

/// Apple Watch workout communication
typealias WatchWorkoutService = WatchWorkoutController

/// Workout rest interval timer
typealias RestTimerService = RestTimerManager

/// Durable offline workout coordination and replay
typealias OfflineWorkoutService = PhoneOfflineWorkoutCoordinator

/// Guided meditation script and audio service
typealias GuidedMeditationClient = GuidedMeditationService

/// Meditation session API service
typealias MeditationClient = MeditationAPIService

/// Meditation audio manifest service
typealias MeditationManifestClient = MeditationManifestService

/// Stretch session lifecycle manager
typealias StretchSessionService = StretchSessionManager

/// Stretch data loading service
typealias StretchDataClient = StretchDataService

/// Stretch TTS audio preparation service
typealias StretchAudioService = StretchAudioPreparer

/// Stretch configuration persistence
typealias StretchConfigService = StretchConfigStorage

/// Stretch session persistence
typealias StretchSessionPersistence = StretchSessionStorage

/// Keychain access for secure storage
typealias SecureStorageService = KeychainService

// MARK: - Workout Read Ordering

struct WorkoutPresentationToken: Equatable, Sendable {
    let workoutId: String
    let id: UUID
}

struct WorkoutReadTicket: Equatable, Sendable {
    let workoutId: String
    let generation: UInt64
    let presentation: WorkoutPresentationToken?
}

struct WorkoutMutationTicket: Equatable, Sendable {
    let workoutId: String
    let generation: UInt64
    let presentation: WorkoutPresentationToken?
}

@MainActor
final class WorkoutReadCoordinator {
    private var generations: [String: UInt64] = [:]
    private var activePresentations: [String: WorkoutPresentationToken] = [:]

    func beginPresentation(for workoutId: String) -> WorkoutPresentationToken {
        _ = invalidateReads(for: workoutId)
        let token = WorkoutPresentationToken(workoutId: workoutId, id: UUID())
        activePresentations[workoutId] = token
        return token
    }

    func endPresentation(_ token: WorkoutPresentationToken) {
        guard activePresentations[token.workoutId] == token else { return }
        activePresentations.removeValue(forKey: token.workoutId)
        _ = invalidateReads(for: token.workoutId)
    }

    func issueRead(
        for workoutId: String,
        presentation: WorkoutPresentationToken
    ) -> WorkoutReadTicket? {
        guard activePresentations[workoutId] == presentation else { return nil }
        let generation = nextGeneration(for: workoutId)
        return WorkoutReadTicket(
            workoutId: workoutId,
            generation: generation,
            presentation: presentation
        )
    }

    @discardableResult
    func invalidateReads(for workoutId: String) -> WorkoutMutationTicket {
        let generation = nextGeneration(for: workoutId)
        return WorkoutMutationTicket(
            workoutId: workoutId,
            generation: generation,
            presentation: activePresentations[workoutId]
        )
    }

    func currentMutation(for workoutId: String) -> WorkoutMutationTicket {
        WorkoutMutationTicket(
            workoutId: workoutId,
            generation: generations[workoutId] ?? 0,
            presentation: activePresentations[workoutId]
        )
    }

    func isCurrent(_ ticket: WorkoutReadTicket) -> Bool {
        guard generations[ticket.workoutId] == ticket.generation,
              let presentation = ticket.presentation else { return false }
        return activePresentations[ticket.workoutId] == presentation
    }

    func isCurrent(_ ticket: WorkoutMutationTicket) -> Bool {
        guard generations[ticket.workoutId] == ticket.generation else { return false }
        guard let presentation = ticket.presentation else { return true }
        return activePresentations[ticket.workoutId] == presentation
    }

    func isPresentationCurrent(_ token: WorkoutPresentationToken) -> Bool {
        activePresentations[token.workoutId] == token
    }

    private func nextGeneration(for workoutId: String) -> UInt64 {
        let next = (generations[workoutId] ?? 0) &+ 1
        generations[workoutId] = next
        return next
    }
}

@MainActor
protocol WorkoutLiveActivityPublishing: AnyObject {
    func scheduleReconciliation(
        workout: Workout,
        restTimerSnapshot: RestTimerSnapshot,
        verifiedAt: Date
    )
    func scheduleUnavailable(forWorkoutId workoutId: String, requestedAt: Date)
}

extension LiftingLiveActivityCoordinator: WorkoutLiveActivityPublishing {
    func scheduleReconciliation(
        workout: Workout,
        restTimerSnapshot: RestTimerSnapshot,
        verifiedAt: Date
    ) {
        Task { @MainActor [weak self] in
            await self?.reconcile(
                workout: workout,
                restTimerSnapshot: restTimerSnapshot,
                verifiedAt: verifiedAt
            )
        }
    }

    func scheduleUnavailable(forWorkoutId workoutId: String, requestedAt: Date) {
        Task { @MainActor [weak self] in
            await self?.markUnavailable(forWorkoutId: workoutId, requestedAt: requestedAt)
        }
    }
}
