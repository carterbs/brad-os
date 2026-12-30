import Foundation
import Testing
@testable import BradOSCore

@Suite("Dashboard request lifetime")
@MainActor
struct DashboardViewModelScopeTests {
    @Test("Changing scope clears saved sessions and previous errors")
    func resetClearsGlanceAndErrors() async {
        let client = MockAPIClient()
        let model = makeModel(client)
        await model.loadDashboard()
        #expect(model.latestMeditationSession != nil)
        #expect(model.latestStretchSession != nil)
        client.shouldFail = true
        await model.loadDashboard()
        #expect(model.workoutError != nil)
        #expect(model.stretchError != nil)

        model.resetForScopeChange()

        #expect(model.latestStretchSession == nil)
        #expect(model.latestMeditationSession == nil)
        #expect(model.activitiesError == nil)
        #expect(model.workoutError == nil)
        #expect(model.scheduleError == nil)
        #expect(model.intervalsPlanError == nil)
        #expect(model.stretchError == nil)
        #expect(model.meditationError == nil)
        #expect(model.error == nil)
    }

    @Test("Late recovery from the old scope cannot replace the new reading")
    func delayedRecovery() async {
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let oldReading = reading(hrv: 41)
        let freshReading = reading(hrv: 75)
        let model = makeModel(MockAPIClient()) {
            started.continuation.finish()
            for await _ in release.stream {}
            return oldReading
        }
        let load = Task { await model.loadDashboard() }
        for await _ in started.stream {}
        model.resetForScopeChange()
        model.latestRecovery = freshReading
        release.continuation.finish()
        await load.value

        #expect(model.latestRecovery == freshReading)
        #expect(model.scheduleGeneration == 0)
        #expect(!model.hasLoadedDashboard)
    }

    @Test("Retired refreshes cannot publish a schedule or restore old sessions")
    func interruptedRefreshes() async throws {
        let client = MockAPIClient()
        // The mock ignores cancellation during its delay and still returns a response.
        client.delay = 30
        let model = makeModel(client)
        let tasks = [
            Task { await model.refreshIntervalsPlan() },
            Task { await model.refreshWorkout() },
            Task { await model.refreshStretch() },
            Task { await model.refreshMeditation() }
        ]
        defer { for task in tasks { task.cancel() } }
        let deadline = ContinuousClock.now + .seconds(2)
        while !allRefreshing(model), ContinuousClock.now < deadline { await Task.yield() }
        try #require(allRefreshing(model))

        model.resetForScopeChange()
        #expect(!model.isLoadingStretch)
        #expect(!model.isLoadingMeditation)
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }

        #expect(model.scheduleGeneration == 0)
        #expect(model.workout == nil)
        #expect(model.intervalsPlan == nil)
        #expect(model.latestStretchSession == nil)
        #expect(model.latestMeditationSession == nil)
    }

    private func allRefreshing(_ model: DashboardViewModel) -> Bool {
        model.isLoadingWorkout && model.isLoadingIntervalsPlan && model.isLoadingStretch && model.isLoadingMeditation
    }

    private func makeModel(
        _ client: MockAPIClient,
        recoveryLoader: (@MainActor () async throws -> RecoveryData?)? = nil
    ) -> DashboardViewModel {
        DashboardViewModel(
            apiClient: client,
            userDefaults: MockUserDefaults(),
            watchPresentation: DashboardWatchPresentation(
                scopeTokenProvider: { nil },
                publishEvent: { _ in },
                publishGlance: { _ in }
            ),
            recoveryLoader: recoveryLoader
        )
    }

    private func reading(hrv: Double) -> RecoveryData {
        RecoveryData.calculate(date: Date(), hrvMs: hrv, hrvBaseline: nil, rhrBpm: nil, sleepMetrics: nil)
    }
}
