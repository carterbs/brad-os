import Foundation
import Testing
@testable import BradOSCore

@Suite("VacationViewModel")
@MainActor
struct VacationViewModelTests {
    private static let newYork = TimeZone(identifier: "America/New_York") ?? .gmt

    private func snapshot(
        revision: Int = 3,
        planningDate: String = "2027-01-20",
        windows: [VacationWindow]? = nil
    ) -> VacationSnapshot {
        VacationSnapshot(
            revision: revision,
            planningDate: planningDate,
            planningTimeZone: "America/New_York",
            verifiedAt: Date(timeIntervalSince1970: 1_800_000_000),
            windows: windows ?? [
                VacationWindow(
                    id: "window-1",
                    startDate: "2027-01-16",
                    lastAwayDate: "2027-01-24",
                    scopes: [.training, .meals]
                )
            ]
        )
    }

    private func date(_ iso: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: iso))
    }

    private func makeScopedCache() throws -> (VacationCacheService, MealPlanCacheScope) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let baseURL = try #require(URL(string: "https://api.example.test/api/prod"))
        let scope = try #require(MealPlanCacheScope(
            installationIdentifier: "51d1a6c4-727c-4b24-bf53-63e05d6a5e2b",
            apiBaseURL: baseURL
        ))
        let cache = VacationCacheService(containerURL: dir)
        #expect(cache.activate(scope: scope))
        return (cache, scope)
    }

    @Test("Warm tab visits share one policy fetch and revalidate after five minutes or a forced refresh")
    func warmVisitsSharePolicy() async throws {
        let now = try date("2027-01-20T15:00:00Z")
        let clock = VacationTestClock(now)
        let (cache, _) = try makeScopedCache()
        cache.cache(snapshot(revision: 2))
        let server = VacationTestServer(snapshot: snapshot())
        server.snapshotDelayNanoseconds = 20_000_000
        let mock = MockAPIClient()
        mock.vacationSnapshotHandler = { try await server.read() }
        let vm = VacationViewModel(apiClient: mock, cacheService: cache, now: { clock.now() })
        #expect(vm.snapshot?.revision == 2)
        #expect(vm.isStale)
        async let first: Void = vm.loadIfNeeded()
        async let second: Void = vm.loadIfNeeded()
        for _ in 0..<100 where !vm.isRefreshing { await Task.yield() }
        try #require(vm.isRefreshing)
        await vm.refreshForForeground()
        _ = await (first, second)
        #expect(vm.snapshot?.revision == 3)
        clock.set(now.addingTimeInterval(299))
        await vm.loadIfNeeded()
        #expect(mock.capturedVacationSnapshotRequestCount == 1)
        clock.set(now.addingTimeInterval(300))
        await vm.loadIfNeeded()
        await vm.refresh()
        #expect(mock.capturedVacationSnapshotRequestCount == 3)
        vm.resetForScopeChange()
        await vm.loadIfNeeded()
        #expect(mock.capturedVacationSnapshotRequestCount == 4)
    }

    @Test("loads verified policy, derives eligibility, and caches it")
    func loadsVerifiedPolicyAndDerivesEligibility() async throws {
        let now = try date("2027-01-20T15:00:00Z")
        let (cache, _) = try makeScopedCache()
        let mock = MockAPIClient()
        mock.mockVacationSnapshot = snapshot()
        let vm = VacationViewModel(apiClient: mock, cacheService: cache, now: { now })

        await vm.load()

        #expect(vm.snapshot?.revision == 3)
        #expect(vm.state.phase == .active)
        #expect(vm.planningDate == "2027-01-20")
        #expect(vm.planningTimeZone.identifier == "America/New_York")
        #expect(vm.isTrainingPausedToday)
        #expect(vm.isMealPlanningPausedToday)
        #expect(vm.pausedScopesToday == [.training, .meals])
        #expect(vm.activeWindow?.id == "window-1")
        #expect(vm.returnDate == "2027-01-25")
        #expect(vm.isPolicyUnknown == false)
        #expect(!vm.isShowingCachedSnapshot)
        #expect(!vm.isStale)
        #expect(cache.getCachedSnapshot()?.snapshot.revision == 3)
    }

    @Test("failed refresh keeps cached confirmed state and labels it stale")
    func failedRefreshKeepsStaleCachedState() async throws {
        let now = try date("2027-01-20T15:00:00Z")
        let (cache, _) = try makeScopedCache()
        cache.cache(snapshot())
        let mock = MockAPIClient()
        mock.shouldFail = true
        let vm = VacationViewModel(apiClient: mock, cacheService: cache, now: { now })

        await vm.load()

        #expect(vm.snapshot?.revision == 3)
        #expect(vm.state.phase == .active)
        #expect(vm.isShowingCachedSnapshot)
        #expect(vm.isStale)
        #expect(vm.error != nil)
        #expect(!vm.isPolicyUnknown)
    }

    @Test("unavailable policy without cache defaults to ordinary off behavior")
    func unavailablePolicyDefaultsToOff() async throws {
        let now = try date("2027-01-20T15:00:00Z")
        let mock = MockAPIClient()
        mock.shouldFail = true
        let vm = VacationViewModel(apiClient: mock, now: { now })

        await vm.load()

        #expect(vm.snapshot == nil)
        #expect(vm.state.phase == .off)
        #expect(vm.isPolicyUnknown)
        #expect(vm.isPolicyUnavailable)
        #expect(!vm.showsStaleWarning)
        #expect(!vm.isTrainingPausedToday)
        #expect(!vm.isMealPlanningPausedToday)
        #expect(vm.error != nil)
    }

    @Test("forced refresh restores cached active dates before a failed fetch")
    func forcedRefreshRestoresCachedActivePolicy() async throws {
        let now = try date("2027-01-20T15:00:00Z")
        let (cache, _) = try makeScopedCache()
        cache.cache(snapshot())
        let mock = MockAPIClient()
        mock.shouldFail = true
        let vm = VacationViewModel(apiClient: mock, cacheService: cache, now: { now })

        await vm.refresh()

        #expect(vm.snapshot?.revision == 3)
        #expect(vm.state.phase == .active)
        #expect(vm.isShowingCachedSnapshot)
        #expect(vm.isStale)
        #expect(vm.showsStaleWarning)
        #expect(vm.error != nil)
        #expect(!vm.isPolicyUnavailable)
    }

    @Test("cached off policy stays off without a stale warning")
    func cachedOffPolicyDoesNotWarnAsStale() async throws {
        let now = try date("2027-01-20T15:00:00Z")
        let (cache, _) = try makeScopedCache()
        cache.cache(snapshot(revision: 0, windows: []))
        let mock = MockAPIClient()
        mock.shouldFail = true
        let vm = VacationViewModel(apiClient: mock, cacheService: cache, now: { now })

        await vm.load()

        #expect(vm.snapshot?.revision == 0)
        #expect(vm.state.phase == .off)
        #expect(vm.isShowingCachedSnapshot)
        #expect(!vm.showsStaleWarning)
        #expect(!vm.isPolicyUnavailable)
    }

    @Test("planning date rolls over automatically at home-zone midnight across travel")
    func planningDateRollsOverAcrossTravel() async throws {
        let initial = try date("2027-01-24T20:00:00Z")
        let stillAwayInLisbon = try date("2027-01-25T00:30:00Z")
        let afterNewYorkMidnight = try date("2027-01-25T05:00:00Z")
        let clock = VacationTestClock(initial)
        let mock = MockAPIClient()
        mock.mockVacationSnapshot = snapshot()
        let vm = VacationViewModel(apiClient: mock, now: { clock.now() })

        await vm.load()
        #expect(vm.planningDate == "2027-01-24")
        #expect(vm.state.phase == .active)
        #expect(vm.isTrainingPausedToday)

        clock.set(stillAwayInLisbon)
        vm.rolloverIfNeeded()
        #expect(vm.planningDate == "2027-01-24")
        #expect(vm.state.phase == .active)
        #expect(vm.isTrainingPausedToday)

        clock.set(afterNewYorkMidnight)
        vm.rolloverIfNeeded()
        #expect(vm.planningDate == "2027-01-25")
        #expect(vm.state.phase == .returned)
        #expect(!vm.isTrainingPausedToday)
        #expect(!vm.isMealPlanningPausedToday)
        #expect(vm.state.returnDate == "2027-01-25")
    }

    @Test("save requires verified readback and retries with the same mutation id")
    func saveWaitsForReadbackAndRetriesIdempotently() async throws {
        let now = try date("2027-01-15T15:00:00Z")
        let initial = snapshot(revision: 0, planningDate: "2027-01-15", windows: [])
        let saved = snapshot(revision: 1, planningDate: "2027-01-15")
        let server = VacationTestServer(snapshot: initial)
        server.mutationResult = .snapshot(saved)
        let mock = MockAPIClient()
        mock.vacationSnapshotHandler = { try await server.read() }
        mock.vacationMutationHandler = { try await server.mutate($0) }
        let vm = VacationViewModel(apiClient: mock, now: { now })
        await vm.load()
        server.failNextSnapshotReads = 1

        let change = VacationChangeRequest(
            action: .create,
            startDate: "2027-01-16",
            lastAwayDate: "2027-01-24",
            scopes: [.training, .meals]
        )
        let request = VacationMutationRequest(expectedRevision: 0, mutationId: "mutation-1", change: change)

        let first = await vm.save(request)
        #expect(first == .verificationPending(mutationId: "mutation-1"))
        #expect(vm.snapshot?.revision == 0)
        #expect(vm.state.phase == .off)
        #expect(vm.pendingMutation?.mutationId == "mutation-1")

        let second = await vm.retryPendingMutation()
        #expect(second == .saved(saved))
        #expect(vm.snapshot?.revision == 1)
        #expect(vm.state.phase == .upcoming)
        #expect(vm.pendingMutation == nil)
        let ids = server.mutationIds()
        #expect(ids == ["mutation-1", "mutation-1"])
    }

    @Test("first-use recovery fetches policy before a verified save")
    func firstUseRecoveryAllowsVerifiedSave() async throws {
        let now = try date("2027-01-15T15:00:00Z")
        let initial = snapshot(revision: 0, planningDate: "2027-01-15", windows: [])
        let saved = snapshot(revision: 1, planningDate: "2027-01-15")
        let server = VacationTestServer(snapshot: initial)
        server.mutationResult = .snapshot(saved)
        let mock = MockAPIClient()
        mock.shouldFail = true
        let vm = VacationViewModel(apiClient: mock, now: { now })
        await vm.load()
        #expect(vm.snapshot == nil)
        #expect(vm.state.phase == .off)

        mock.shouldFail = false
        mock.vacationSnapshotHandler = { try await server.read() }
        mock.vacationMutationHandler = { try await server.mutate($0) }
        let change = VacationChangeRequest(
            action: .create,
            startDate: "2027-01-16",
            lastAwayDate: "2027-01-24",
            scopes: [.training, .meals]
        )
        let outcome = await vm.save(
            VacationMutationRequest(expectedRevision: 0, mutationId: "first-use-1", change: change)
        )

        #expect(outcome == .saved(saved))
        #expect(vm.snapshot == saved)
        #expect(vm.state.phase == .upcoming)
        #expect(vm.pendingMutation == nil)
        #expect(server.mutationIds() == ["first-use-1"])
    }

    @Test("first-use save without a verified policy never reports saved")
    func firstUseUnavailableSaveRejectsWithoutOptimisticState() async throws {
        let now = try date("2027-01-15T15:00:00Z")
        let mock = MockAPIClient()
        mock.shouldFail = true
        let vm = VacationViewModel(apiClient: mock, now: { now })
        await vm.load()
        let change = VacationChangeRequest(
            action: .create,
            startDate: "2027-01-16",
            lastAwayDate: "2027-01-24",
            scopes: [.training]
        )
        let request = VacationMutationRequest(expectedRevision: 0, mutationId: "first-use-unavailable", change: change)

        let outcome = await vm.save(request)

        #expect(outcome == .rejected(code: .vacationUnavailable, message: "Verified vacation policy is unavailable."))
        #expect(vm.snapshot == nil)
        #expect(vm.state.phase == .off)
        #expect(vm.pendingMutation == nil)
        #expect(vm.lastSaveOutcome == outcome)
        #expect(mock.capturedVacationMutationRequests.isEmpty)
    }

    @Test("ambiguous save failure never claims saved from an unrelated revision")
    func ambiguousFailureNeverClaimsSavedFromUnrelatedRevision() async throws {
        let now = try date("2027-01-15T15:00:00Z")
        let initial = snapshot(revision: 0, planningDate: "2027-01-15", windows: [])
        let latest = snapshot(
            revision: 2,
            planningDate: "2027-01-15",
            windows: [VacationWindow(id: "other-device", startDate: "2027-01-18", lastAwayDate: "2027-01-20", scopes: [.meals])]
        )
        let server = VacationTestServer(snapshot: initial)
        server.mutationResult = .error(APIError.network(URLError(.timedOut)))
        let mock = MockAPIClient()
        mock.vacationSnapshotHandler = { try await server.read() }
        mock.vacationMutationHandler = { try await server.mutate($0) }
        let vm = VacationViewModel(apiClient: mock, now: { now })
        await vm.load()
        server.setCurrent(latest)

        let request = VacationMutationRequest(
            expectedRevision: 0,
            mutationId: "ambiguous-1",
            action: .create,
            startDate: "2027-01-16",
            lastAwayDate: "2027-01-17",
            scopes: [.training]
        )
        let outcome = await vm.save(request)

        #expect(outcome == .verificationPending(mutationId: "ambiguous-1"))
        #expect(vm.snapshot?.revision == 0)
        #expect(vm.pendingMutation?.mutationId == "ambiguous-1")
        #expect(vm.lastSaveOutcome == nil)

        server.mutationResult = .conflict(latest)
        let retry = await vm.retryPendingMutation()
        #expect(retry == .conflict(latest))
        #expect(vm.snapshot == latest)
        #expect(vm.pendingMutation == nil)
    }

    @Test("duplicate save taps issue one mutation and no optimistic state")
    func duplicateSaveTapsIssueOneMutation() async throws {
        let now = try date("2027-01-15T15:00:00Z")
        let initial = snapshot(revision: 0, planningDate: "2027-01-15", windows: [])
        let saved = snapshot(revision: 1, planningDate: "2027-01-15")
        let server = VacationTestServer(snapshot: initial)
        server.mutationResult = .snapshot(saved)
        server.mutationDelayNanoseconds = 120_000_000
        let mock = MockAPIClient()
        mock.vacationSnapshotHandler = { try await server.read() }
        mock.vacationMutationHandler = { try await server.mutate($0) }
        let vm = VacationViewModel(apiClient: mock, now: { now })
        await vm.load()
        let change = VacationChangeRequest(
            action: .create,
            startDate: "2027-01-16",
            lastAwayDate: "2027-01-24",
            scopes: [.training, .meals]
        )

        let firstTask = Task { @MainActor in
            await vm.save(VacationMutationRequest(expectedRevision: 0, mutationId: "duplicate-1", change: change))
        }
        await Task.yield()
        let secondTask = Task { @MainActor in
            await vm.save(VacationMutationRequest(expectedRevision: 0, mutationId: "duplicate-2", change: change))
        }
        let first = await firstTask.value
        let second = await secondTask.value

        #expect(server.mutationIds().count == 1)
        #expect(second == .verificationPending(mutationId: "duplicate-1"))
        #expect(first == .saved(saved))
        #expect(vm.snapshot?.revision == 1)
    }

    @Test("stale revision conflict surfaces latest verified snapshot without overwrite")
    func conflictSurfacesLatestSnapshot() async throws {
        let now = try date("2027-01-15T15:00:00Z")
        let initial = snapshot(revision: 2, planningDate: "2027-01-15", windows: [])
        let latest = snapshot(
            revision: 4,
            planningDate: "2027-01-15",
            windows: [VacationWindow(id: "other-device", startDate: "2027-01-18", lastAwayDate: "2027-01-20", scopes: [.meals])]
        )
        let server = VacationTestServer(snapshot: initial)
        server.mutationResult = .conflict(latest)
        let mock = MockAPIClient()
        mock.vacationSnapshotHandler = { try await server.read() }
        mock.vacationMutationHandler = { try await server.mutate($0) }
        let vm = VacationViewModel(apiClient: mock, now: { now })
        await vm.load()

        let request = VacationMutationRequest(
            expectedRevision: 2,
            mutationId: "stale-1",
            action: .create,
            startDate: "2027-01-16",
            lastAwayDate: "2027-01-17",
            scopes: [.training]
        )
        let outcome = await vm.save(request)

        #expect(outcome == .conflict(latest))
        #expect(vm.conflictSnapshot == latest)
        #expect(vm.snapshot == latest)
        #expect(vm.pendingMutation == nil)
        #expect(vm.error != nil)
    }

    @Test("preview is read-only and rejected mutations preserve confirmed state")
    func previewIsReadOnlyAndRejectedSavePreservesState() async throws {
        let now = try date("2027-01-15T15:00:00Z")
        let initial = snapshot(revision: 2, planningDate: "2027-01-15", windows: [])
        let server = VacationTestServer(snapshot: initial)
        let mock = MockAPIClient()
        mock.vacationSnapshotHandler = { try await server.read() }
        mock.vacationPreviewHandler = { change in
            VacationPreview(
                action: change.action,
                revision: 2,
                planningDate: "2027-01-15",
                planningTimeZone: "America/New_York",
                verifiedAt: now,
                effectiveDate: "2027-01-15",
                days: 9,
                returnDate: "2027-01-25",
                phaseBefore: .off,
                phaseAfter: .upcoming,
                windowsBefore: [],
                windowsAfter: [VacationWindow(id: "window-1", startDate: "2027-01-16", lastAwayDate: "2027-01-24", scopes: [.training, .meals])],
                targetWindow: VacationWindow(id: "window-1", startDate: "2027-01-16", lastAwayDate: "2027-01-24", scopes: [.training, .meals]),
                training: VacationTrainingPreview(
                    changedDates: ["2027-01-16"],
                    pausedDatesBefore: [],
                    pausedDatesAfter: ["2027-01-16"],
                    liftCoverage: .complete,
                    liftIds: ["lift-1"],
                    rideIds: [],
                    inProgressWorkoutIds: [],
                    rideCoverage: VacationRideCoverage(
                        status: .complete,
                        coveredFrom: "2027-01-01",
                        coveredThrough: "2027-01-31",
                        unknownDates: [],
                        verifiedThrough: "2027-01-31",
                        cacheFetchedAt: now
                    )
                ),
                meals: VacationMealsPreview(changedDates: [], pausedDatesBefore: [], pausedDatesAfter: [], weeks: []),
                unchanged: ["Stored meal plans"]
            )
        }
        mock.shouldFail = false
        let vm = VacationViewModel(apiClient: mock, now: { now })
        await vm.load()

        let change = VacationChangeRequest(
            action: .create,
            startDate: "2027-01-16",
            lastAwayDate: "2027-01-24",
            scopes: [.training, .meals]
        )
        let preview = await vm.preview(change)
        #expect(preview?.days == 9)
        #expect(vm.preview?.days == 9)
        #expect(vm.snapshot?.revision == 2)
        #expect(vm.state.phase == .off)

        mock.vacationMutationHandler = { _ in throw APIError(code: .validationError, message: "Vacation dates must be ordered", statusCode: 400) }
        let outcome = await vm.save(VacationMutationRequest(expectedRevision: 2, mutationId: "invalid-1", change: change))
        #expect(outcome == .rejected(code: .validationError, message: "Vacation dates must be ordered"))
        #expect(vm.snapshot?.revision == 2)
        #expect(vm.state.phase == .off)
    }

    @Test("late responses and scope changes cannot resurrect an older policy")
    func lateResponsesAndScopeChangesIgnored() async throws {
        let now = try date("2027-01-15T15:00:00Z")
        let (cache, _) = try makeScopedCache()
        let older = snapshot(revision: 2, planningDate: "2027-01-15", windows: [])
        let newer = snapshot(revision: 5, planningDate: "2027-01-15")
        let server = VacationTestServer(snapshot: newer)
        server.snapshotDelayNanoseconds = 100_000_000
        let mock = MockAPIClient()
        mock.vacationSnapshotHandler = { try await server.read() }
        let vm = VacationViewModel(apiClient: mock, cacheService: cache, now: { now })

        let loadTask = Task { await vm.load() }
        await Task.yield()
        vm.resetForScopeChange()
        await loadTask.value

        #expect(vm.snapshot == nil)
        #expect(cache.getCachedSnapshot() == nil)

        server.snapshotDelayNanoseconds = 0
        await vm.load(forceRefresh: true)
        #expect(vm.snapshot == newer)
        _ = vm.applyVerifiedSnapshot(older, cached: false)
        #expect(vm.snapshot == newer)
    }
}

private final class VacationTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) {
        self.value = value
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Date) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

private final class VacationTestServer: @unchecked Sendable {
    enum MutationResult: Sendable {
        case snapshot(VacationSnapshot)
        case conflict(VacationSnapshot)
        case error(APIError)
    }

    private let lock = NSLock()
    private var current: VacationSnapshot
    private var mutations: [String] = []
    var mutationResult: MutationResult = .error(APIError.internalError("not configured"))
    var mutationDelayNanoseconds: UInt64 = 0
    var snapshotDelayNanoseconds: UInt64 = 0
    var failNextSnapshotReads = 0

    init(snapshot: VacationSnapshot) {
        self.current = snapshot
    }

    func read() async throws -> VacationSnapshot {
        let delay = snapshotDelayNanoseconds
        if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
        lock.lock()
        defer { lock.unlock() }
        if failNextSnapshotReads > 0 {
            failNextSnapshotReads -= 1
            throw APIError.network(URLError(.timedOut))
        }
        return current
    }

    func mutate(_ request: VacationMutationRequest) async throws -> VacationSnapshot {
        let delay = mutationDelayNanoseconds
        if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
        lock.lock()
        defer { lock.unlock() }
        mutations.append(request.mutationId)
        switch mutationResult {
        case .snapshot(let snapshot):
            current = snapshot
            return snapshot
        case .conflict(let latest):
            current = latest
            throw APIError(
                code: .conflict,
                message: "Vacation policy changed; review the latest verified revision before saving.",
                statusCode: 409,
                details: APIErrorDetails(currentRevision: latest.revision, snapshot: latest)
            )
        case .error(let error):
            throw error
        }
    }

    func mutationIds() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return mutations
    }

    func setCurrent(_ snapshot: VacationSnapshot) {
        lock.lock()
        current = snapshot
        lock.unlock()
    }
}
