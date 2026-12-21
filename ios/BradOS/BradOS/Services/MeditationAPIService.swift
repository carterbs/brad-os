import Foundation
import BradOSCore

protocol MeditationSessionAPIClient: Sendable {
    func createMeditationSession(_ session: MeditationSession) async throws -> MeditationSession
    func getLatestMeditationSession() async throws -> MeditationSession?
}

extension APIClient: MeditationSessionAPIClient {}

/// Service for meditation-related API operations
/// Wraps APIClient for meditation-specific functionality
@MainActor
final class MeditationAPIService: ObservableObject {
    static let shared = MeditationAPIService()

    // MARK: - Dependencies

    private let apiClient: any MeditationSessionAPIClient
    private let userDefaults: UserDefaults

    // MARK: - Offline Queue

    /// Sessions waiting to be uploaded when network becomes available
    private var pendingUploads: [MeditationSession] = []
    static let pendingUploadsKey = "meditation-pending-uploads"
    private var uploadsInFlight: [String: Task<MeditationSession, Error>] = [:]

    // MARK: - Initialization

    init(
        apiClient: any MeditationSessionAPIClient = APIClient.shared,
        userDefaults: UserDefaults = .standard
    ) {
        self.apiClient = apiClient
        self.userDefaults = userDefaults
        loadPendingUploads()
    }

    // MARK: - Session Creation

    /// Persist a completed session before clearing active recovery state or starting its upload.
    func persistPendingSession(_ session: MeditationSession) throws {
        guard !pendingUploads.contains(where: { $0.id == session.id }) else { return }

        let updatedUploads = pendingUploads + [session]
        try persistPendingUploads(updatedUploads)
        pendingUploads = updatedUploads
    }

    /// Persist completion before clearing only its matching active recovery state.
    func persistCompletedSession(_ session: MeditationSession, storage: MeditationStorage) throws {
        try persistPendingSession(session)

        guard let recoveryState = storage.loadMeditationState(),
              matches(recoveryState, completedSession: session) else {
            return
        }

        storage.clearMeditationState()
    }

    /// Save a completed meditation session to the server
    /// - Parameter session: The session to save
    /// - Returns: The saved session with server-assigned ID
    func saveSession(_ session: MeditationSession) async throws -> MeditationSession {
        guard !SyntheticQAConfiguration.isEnabled else {
            throw APIError.forbidden("Meditation uploads are disabled in synthetic QA mode")
        }
        try persistPendingSession(session)
        let savedSession = try await upload(session)

        // Try to upload any older pending sessions after this save is confirmed.
        await uploadPendingSessions()

        return savedSession
    }

    // MARK: - Session Fetching

    /// Fetch the latest meditation session from the server
    func fetchLatestSession() async throws -> MeditationSession? {
        try await apiClient.getLatestMeditationSession()
    }

    // MARK: - Offline Queue Management

    /// Attempt to upload any pending sessions
    func uploadPendingSessions() async {
        guard !SyntheticQAConfiguration.isEnabled else { return }
        let sessions = pendingUploads
        for session in sessions {
            // A foreground retry can suspend on an earlier session while a manual retry
            // confirms a later one. Recheck the live queue before dispatching this snapshot.
            guard pendingUploads.contains(where: { $0.id == session.id }) else { continue }

            do {
                _ = try await upload(session)
            } catch {
                // Keep unconfirmed sessions queued and continue with the rest.
            }
        }
    }

    private func upload(_ session: MeditationSession) async throws -> MeditationSession {
        if let uploadTask = uploadsInFlight[session.id] {
            let savedSession = try await uploadTask.value
            return try confirmed(savedSession, matches: session)
        }

        let uploadTask = Task { try await apiClient.createMeditationSession(session) }
        uploadsInFlight[session.id] = uploadTask

        do {
            let response = try await uploadTask.value
            let savedSession = try confirmed(response, matches: session)
            uploadsInFlight.removeValue(forKey: session.id)
            try removePendingSession(id: session.id)
            return savedSession
        } catch {
            uploadsInFlight.removeValue(forKey: session.id)
            throw error
        }
    }

    private func confirmed(
        _ savedSession: MeditationSession,
        matches pendingSession: MeditationSession
    ) throws -> MeditationSession {
        guard savedSession.id == pendingSession.id else {
            throw APIError.unknown("The server returned a different meditation session identifier.")
        }
        return savedSession
    }

    private func matches(
        _ recoveryState: MeditationSessionPersisted,
        completedSession: MeditationSession
    ) -> Bool {
        guard recoveryState.status == .active || recoveryState.status == .paused,
              recoveryState.durationMinutes == completedSession.plannedDurationSeconds / 60 else {
            return false
        }

        if completedSession.sessionType == "basic-breathing" {
            return recoveryState.guidedScriptId == nil
        }

        let guidedPrefix = "reactivity-"
        guard completedSession.sessionType.hasPrefix(guidedPrefix) else { return false }
        let scriptId = String(completedSession.sessionType.dropFirst(guidedPrefix.count))
        return !scriptId.isEmpty && recoveryState.guidedScriptId == scriptId
    }

    // MARK: - Persistence for Pending Uploads

    private func removePendingSession(id: String) throws {
        let updatedUploads = pendingUploads.filter { $0.id != id }
        guard updatedUploads.count != pendingUploads.count else { return }

        try persistPendingUploads(updatedUploads)
        pendingUploads = updatedUploads
    }

    private func persistPendingUploads(_ sessions: [MeditationSession]) throws {
        let data = try JSONEncoder().encode(sessions)
        userDefaults.set(data, forKey: Self.pendingUploadsKey)
    }

    private func loadPendingUploads() {
        guard !SyntheticQAConfiguration.isEnabled else { return }
        guard let data = userDefaults.data(forKey: Self.pendingUploadsKey) else {
            return
        }

        do {
            pendingUploads = try JSONDecoder().decode([MeditationSession].self, from: data)
        } catch {
            DebugLogger.error("Failed to load pending uploads: \(error)", attributes: ["source": "MeditationAPIService"])
            pendingUploads = []
        }
    }
}
