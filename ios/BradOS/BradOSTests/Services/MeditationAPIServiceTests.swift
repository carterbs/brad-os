import Foundation
import Testing
@testable import Brad_OS
import BradOSCore

private actor ControlledMeditationAPIClient: MeditationSessionAPIClient {
    enum Outcome: Sendable {
        case confirmed
        case response(MeditationSession)
        case failure(APIError)
    }

    private var outcomes: [Outcome] = []
    private var requestedSessionIDs: [String] = []
    private var requestGate: AsyncAPICallGate?
    private var requestGates: [String: AsyncAPICallGate] = [:]

    func setOutcomes(_ outcomes: [Outcome]) {
        self.outcomes = outcomes
    }

    func setRequestGate(_ gate: AsyncAPICallGate?) {
        requestGate = gate
    }

    func setRequestGate(_ gate: AsyncAPICallGate?, for sessionID: String) {
        requestGates[sessionID] = gate
    }

    func requestedIDs() -> [String] {
        requestedSessionIDs
    }

    func createMeditationSession(_ session: MeditationSession) async throws -> MeditationSession {
        requestedSessionIDs.append(session.id)
        if let requestGate = requestGates[session.id] ?? requestGate {
            await requestGate.markStarted()
            await requestGate.waitUntilReleased()
        }

        guard !outcomes.isEmpty else { return session }
        switch outcomes.removeFirst() {
        case .confirmed:
            return session
        case .response(let response):
            return response
        case .failure(let error):
            throw error
        }
    }

    func getLatestMeditationSession() async throws -> MeditationSession? {
        nil
    }
}

@Suite @MainActor
struct MeditationAPIServiceTests {
    @Test
    func persistsBreathingAndGuidedSessionsAfterTransportAndRetryableErrors() async {
        guard let store = makeIsolatedDefaults() else {
            Issue.record("Could not create an isolated UserDefaults suite")
            return
        }
        defer { store.defaults.removePersistentDomain(forName: store.name) }

        let breathing = makeSession(id: "breathing-completion", type: "basic-breathing")
        let guided = makeSession(id: "guided-completion", type: "reactivity-grounding")
        let apiClient = ControlledMeditationAPIClient()
        await apiClient.setOutcomes([
            .failure(APIError.network(NSError(domain: "transport", code: -1))),
            .failure(APIError(code: .internalError, message: "Temporary server failure", statusCode: 503)),
        ])
        let service = MeditationAPIService(apiClient: apiClient, userDefaults: store.defaults)

        #expect(await saveFails(service, session: breathing))
        #expect(await saveFails(service, session: guided))
        #expect(pendingSessions(in: store.defaults).map(\.id) == [breathing.id, guided.id])
        #expect(await apiClient.requestedIDs() == [breathing.id, guided.id])
    }

    @Test
    func reloadsPendingSessionsAndRemovesOnlyConfirmedRecords() async {
        guard let store = makeIsolatedDefaults() else {
            Issue.record("Could not create an isolated UserDefaults suite")
            return
        }
        defer { store.defaults.removePersistentDomain(forName: store.name) }

        let breathing = makeSession(id: "breathing-retry", type: "basic-breathing")
        let guided = makeSession(id: "guided-retry", type: "reactivity-grounding")
        let apiClient = ControlledMeditationAPIClient()
        let firstService = MeditationAPIService(apiClient: apiClient, userDefaults: store.defaults)

        await apiClient.setOutcomes([
            .failure(APIError.network(NSError(domain: "transport", code: -1))),
            .failure(APIError(code: .internalError, message: "Temporary server failure", statusCode: 503)),
        ])
        #expect(await saveFails(firstService, session: breathing))
        #expect(await saveFails(firstService, session: guided))

        let relaunchedService = MeditationAPIService(apiClient: apiClient, userDefaults: store.defaults)
        await apiClient.setOutcomes([
            .failure(APIError(code: .internalError, message: "Still unavailable", statusCode: 503)),
            .failure(APIError.network(NSError(domain: "transport", code: -2))),
        ])
        await relaunchedService.uploadPendingSessions()
        #expect(pendingSessions(in: store.defaults).map(\.id) == [breathing.id, guided.id])

        await apiClient.setOutcomes([
            .confirmed,
            .failure(APIError(code: .internalError, message: "Still unavailable", statusCode: 503)),
        ])
        await relaunchedService.uploadPendingSessions()
        #expect(pendingSessions(in: store.defaults).map(\.id) == [guided.id])

        await apiClient.setOutcomes([.confirmed])
        await relaunchedService.uploadPendingSessions()
        #expect(pendingSessions(in: store.defaults).isEmpty)
    }

    @Test
    func retainsPendingSessionWhenSuccessfulResponseHasDifferentIdentifier() async {
        guard let store = makeIsolatedDefaults() else {
            Issue.record("Could not create an isolated UserDefaults suite")
            return
        }
        defer { store.defaults.removePersistentDomain(forName: store.name) }

        let guided = makeSession(id: "guided-request-id", type: "reactivity-grounding")
        let mismatchedResponse = makeSession(id: "different-server-id", type: guided.sessionType)
        let apiClient = ControlledMeditationAPIClient()
        await apiClient.setOutcomes([.response(mismatchedResponse)])
        let service = MeditationAPIService(apiClient: apiClient, userDefaults: store.defaults)

        #expect(await saveFails(service, session: guided))
        #expect(pendingSessions(in: store.defaults).map(\.id) == [guided.id])
    }

    @Test
    func clearsSyncedBreathingRecoveryWithoutDroppingOtherPendingSessions() async throws {
        guard let store = makeIsolatedDefaults() else {
            Issue.record("Could not create an isolated UserDefaults suite")
            return
        }
        defer { store.defaults.removePersistentDomain(forName: store.name) }

        let storage = MeditationStorage(userDefaults: store.defaults)
        let apiClient = ControlledMeditationAPIClient()
        let service = MeditationAPIService(apiClient: apiClient, userDefaults: store.defaults)
        let otherPending = makeSession(id: "other-pending-session", type: "reactivity-grounding")
        let completed = makeSession(id: "completed-breathing-session", type: "basic-breathing")
        try service.persistPendingSession(otherPending)
        storage.saveMeditationState(
            MeditationSessionPersisted(
                status: .active,
                durationMinutes: 5,
                sessionStartedAt: Date(),
                pausedAt: nil,
                pausedElapsed: 0,
                scheduledCues: [],
                guidedScriptId: nil
            )
        )

        try service.persistCompletedSession(completed, storage: storage)
        await apiClient.setOutcomes([
            .confirmed,
            .failure(APIError.network(NSError(domain: "transport", code: -3))),
        ])
        _ = try await service.saveSession(completed)

        let relaunchedService = MeditationAPIService(apiClient: apiClient, userDefaults: store.defaults)
        await apiClient.setOutcomes([
            .failure(APIError.network(NSError(domain: "transport", code: -4))),
        ])
        await relaunchedService.uploadPendingSessions()

        #expect(storage.recoverableSession() == nil)
        #expect(pendingSessions(in: store.defaults).map(\.id) == [otherPending.id])

        storage.saveMeditationState(
            MeditationSessionPersisted(
                status: .active,
                durationMinutes: 5,
                sessionStartedAt: Date(),
                pausedAt: nil,
                pausedElapsed: 0,
                scheduledCues: [],
                guidedScriptId: "different-guided-session"
            )
        )
        let secondBreathing = makeSession(id: "another-breathing-session", type: "basic-breathing")

        try service.persistCompletedSession(secondBreathing, storage: storage)

        #expect(storage.loadMeditationState()?.guidedScriptId == "different-guided-session")
        #expect(pendingSessions(in: store.defaults).map(\.id) == [
            otherPending.id,
            secondBreathing.id,
        ])
    }

    @Test
    func coordinatesForegroundAndManualRetriesForTheSameSession() async throws {
        guard let store = makeIsolatedDefaults() else {
            Issue.record("Could not create an isolated UserDefaults suite")
            return
        }
        defer { store.defaults.removePersistentDomain(forName: store.name) }

        let session = makeSession(id: "overlapping-completion", type: "basic-breathing")
        let requestGate = AsyncAPICallGate()
        let apiClient = ControlledMeditationAPIClient()
        await apiClient.setRequestGate(requestGate)
        let service = MeditationAPIService(apiClient: apiClient, userDefaults: store.defaults)

        let initialSave = Task { try await service.saveSession(session) }
        #expect(await requestGate.waitUntilAllStarted(timeoutNanoseconds: 1_000_000_000))
        #expect(pendingSessions(in: store.defaults).map(\.id) == [session.id])

        let manualRetry = Task { try await service.saveSession(session) }
        let foregroundRetry = Task { await service.uploadPendingSessions() }
        try await Task.sleep(nanoseconds: 20_000_000)
        await requestGate.releaseAll()

        _ = try await initialSave.value
        _ = try await manualRetry.value
        await foregroundRetry.value

        #expect(await apiClient.requestedIDs() == [session.id])
        #expect(pendingSessions(in: store.defaults).isEmpty)
    }

    @Test
    func skipsSessionConfirmedByManualRetryWhileForegroundWaitsOnEarlierUpload() async throws {
        guard let store = makeIsolatedDefaults() else {
            Issue.record("Could not create an isolated UserDefaults suite")
            return
        }
        defer { store.defaults.removePersistentDomain(forName: store.name) }

        let earlierSession = makeSession(id: "earlier-foreground-session", type: "basic-breathing")
        let manuallyRetriedSession = makeSession(id: "manual-confirmed-session", type: "reactivity-grounding")
        let foregroundGate = AsyncAPICallGate()
        let apiClient = ControlledMeditationAPIClient()
        let service = MeditationAPIService(apiClient: apiClient, userDefaults: store.defaults)

        try service.persistPendingSession(earlierSession)
        try service.persistPendingSession(manuallyRetriedSession)
        await apiClient.setOutcomes([.confirmed, .confirmed])
        await apiClient.setRequestGate(foregroundGate, for: earlierSession.id)

        let foregroundRetry = Task { await service.uploadPendingSessions() }
        #expect(await foregroundGate.waitUntilAllStarted(timeoutNanoseconds: 1_000_000_000))
        #expect(await apiClient.requestedIDs() == [earlierSession.id])

        let manualRetry = Task { try await service.saveSession(manuallyRetriedSession) }
        #expect(await waitForPendingIDs([earlierSession.id], in: store.defaults))
        #expect(await apiClient.requestedIDs() == [earlierSession.id, manuallyRetriedSession.id])

        await foregroundGate.releaseAll()
        await foregroundRetry.value
        _ = try await manualRetry.value

        #expect(await apiClient.requestedIDs() == [earlierSession.id, manuallyRetriedSession.id])
        #expect(pendingSessions(in: store.defaults).isEmpty)
    }

    private func makeIsolatedDefaults() -> (name: String, defaults: UserDefaults)? {
        let name = "MeditationAPIServiceTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: name) else { return nil }
        defaults.removePersistentDomain(forName: name)
        return (name, defaults)
    }

    private func makeSession(id: String, type: String) -> MeditationSession {
        MeditationSession(
            id: id,
            completedAt: Date(timeIntervalSince1970: 1_700_000_000),
            sessionType: type,
            plannedDurationSeconds: 300,
            actualDurationSeconds: 285,
            completedFully: false
        )
    }

    private func pendingSessions(in defaults: UserDefaults) -> [MeditationSession] {
        guard let data = defaults.data(forKey: MeditationAPIService.pendingUploadsKey),
              let sessions = try? JSONDecoder().decode([MeditationSession].self, from: data) else {
            return []
        }
        return sessions
    }

    private func waitForPendingIDs(_ expectedIDs: [String], in defaults: UserDefaults) async -> Bool {
        for _ in 0..<100 {
            if pendingSessions(in: defaults).map(\.id) == expectedIDs { return true }
            await Task.yield()
        }

        return pendingSessions(in: defaults).map(\.id) == expectedIDs
    }

    private func saveFails(
        _ service: MeditationAPIService,
        session: MeditationSession
    ) async -> Bool {
        do {
            _ = try await service.saveSession(session)
            return false
        } catch {
            return true
        }
    }
}
