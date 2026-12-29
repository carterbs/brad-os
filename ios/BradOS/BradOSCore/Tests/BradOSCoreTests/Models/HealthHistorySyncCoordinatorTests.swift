import Foundation
import Testing
@testable import BradOSCore

private let zone = TimeZone(identifier: "America/New_York")!
private let fixedNow = HealthHistoryDates.parseDay("2026-03-15", timeZone: zone)!
    .addingTimeInterval(12 * 3600)
private let sampleUUID = "123e4567-e89b-42d3-a456-426614174000"

private func makeMeasurement(_ id: String = sampleUUID, date: String = "2026-03-10T12:00:00.000Z") -> DiscreteMeasurementRecord {
    DiscreteMeasurementRecord(
        recordType: .vo2Max,
        sampleId: id,
        startAt: date,
        endAt: date,
        sourceName: "Apple Watch",
        sourceBundle: nil,
        vo2MaxMlKgMin: 41.5,
        context: MeasurementContext(vo2MaxMethod: "Watch"),
        computedAt: date
    )
}

private func makeMovement(date: String, steps: Int = 8000) -> DailyMovementRecord {
    DailyMovementRecord(
        date: date,
        reportingTimeZone: "America/New_York",
        steps: steps,
        walkingMinutes: 20,
        coverage: .full,
        reducerVersion: "v1",
        computedAt: "2026-03-15T12:00:00.000Z"
    )
}

private final class FakeHistoryDataSource: HealthHistoryLocalDataSource, @unchecked Sendable {
    private let lock = NSLock()
    var previewResult: HealthHistoryPreview
    var earliest: [HealthHistoryGroup: String?]
    var windows: [String: HealthHistoryGroupData] = [:]
    var windowErrors: [String: Error] = [:]
    var windowCalls: [(HealthHistoryGroup, String, String)] = []
    var incrementalSnapshots: [HealthHistoryIncrementalSnapshot] = []
    var incrementalError: Error?
    var incrementalCalls = 0
    var rebuildResult = HealthHistoryRebuiltBuckets()
    var rebuildError: Error?
    var rebuildCalls: [[HealthHistoryBucketRef]] = []
    var initialAnchors: [String: String] = [:]
    var establishError: Error?
    var events: [String] = []

    init(
        previewResult: HealthHistoryPreview = HealthHistoryPreview(
            generatedAt: "2026-03-15T12:00:00.000Z",
            reportingTimeZone: "America/New_York",
            windowDays: 30,
            groups: [
                .init(
                    group: .dailyMovement,
                    availability: .full,
                    sampleCount: 30,
                    bucketCount: 30,
                    dateStart: "2026-02-14",
                    dateEnd: "2026-03-15"
                ),
                .init(
                    group: .workouts,
                    availability: .full,
                    sampleCount: 4,
                    bucketCount: 4,
                    dateStart: "2026-02-20",
                    dateEnd: "2026-03-10"
                ),
                .init(
                    group: .measurements,
                    availability: .partial,
                    sampleCount: 2,
                    bucketCount: 2,
                    dateStart: "2026-03-10",
                    dateEnd: "2026-03-12"
                ),
                .init(
                    group: .overnightVitals,
                    availability: .none,
                    sampleCount: 0,
                    bucketCount: 0,
                    dateStart: nil,
                    dateEnd: nil
                ),
            ]
        ),
        earliest: [HealthHistoryGroup: String?] = [
            .dailyMovement: "2026-01-15",
            .workouts: "2026-01-20",
            .measurements: "2026-02-01",
            .overnightVitals: nil,
        ]
    ) {
        self.previewResult = previewResult
        self.earliest = earliest
    }

    func requestHistoryAuthorization() async throws -> HealthHistoryAuthorizationResult {
        HealthHistoryAuthorizationResult(
            supportedGroups: HealthHistoryGroup.allCases,
            unsupportedGroups: []
        )
    }

    func preview(windowDays: Int, timeZone: TimeZone, now: Date) async throws -> HealthHistoryPreview {
        previewResult
    }

    func earliestReadableDay(for group: HealthHistoryGroup, timeZone: TimeZone) async -> String? {
        lock.lock()
        defer { lock.unlock() }
        return earliest[group] ?? nil
    }

    func fetchWindow(
        group: HealthHistoryGroup,
        startDay: String,
        endDay: String,
        timeZone: TimeZone,
        now: Date
    ) async throws -> HealthHistoryGroupData {
        lock.lock()
        events.append("window:\(group.rawValue)")
        windowCalls.append((group, startDay, endDay))
        let key = "\(group.rawValue)|\(startDay)|\(endDay)"
        let error = windowErrors[key]
        let data = windows[key]
        lock.unlock()
        if let error { throw error }
        return data ?? .init(availability: .full, coverageStart: startDay, coverageEnd: endDay)
    }

    func fetchIncremental(
        anchors: [String: String],
        timeZone: TimeZone,
        now: Date
    ) async throws -> HealthHistoryIncrementalSnapshot {
        lock.lock()
        incrementalCalls += 1
        let error = incrementalError
        let snapshot = incrementalSnapshots.isEmpty
            ? HealthHistoryIncrementalSnapshot(anchors: anchors)
            : incrementalSnapshots.removeFirst()
        lock.unlock()
        if let error { throw error }
        return snapshot
    }

    func establishInitialAnchors(
        timeZone: TimeZone,
        now: Date
    ) async throws -> [String: String] {
        lock.lock()
        events.append("anchors")
        let error = establishError
        let anchors = initialAnchors
        lock.unlock()
        if let error { throw error }
        return anchors
    }

    func rebuildBuckets(
        refs: [HealthHistoryBucketRef],
        timeZone: TimeZone,
        now: Date
    ) async throws -> HealthHistoryRebuiltBuckets {
        lock.lock()
        rebuildCalls.append(refs)
        let error = rebuildError
        let result = rebuildResult
        lock.unlock()
        if let error { throw error }
        return result
    }
}

private final class FakeHistoryServer: @unchecked Sendable {
    struct StoredBatch {
        let request: HealthHistoryBatchRequest
        let response: HealthHistoryBatchResponse
    }

    private let lock = NSLock()
    private var generation = 0
    private var enabled = true
    private var lastAppliedSequence = 0
    private(set) var stored: [String: StoredBatch] = [:]
    private(set) var requestOrder: [String] = []
    var failCommit: ((HealthHistoryBatchRequest) -> Error?)?
    var failBeforeApply: ((HealthHistoryBatchRequest) -> Error?)?
    var onCommit: ((HealthHistoryBatchRequest) -> Void)?
    var failDeleteCount = 0
    private(set) var deleteCallGenerations: [Int] = []
    private(set) var disconnectGenerations: [Int] = []
    var currentGeneration: Int {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    func enroll(_ timeZone: String) throws -> HealthHistoryEnrollment {
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        enabled = true
        lastAppliedSequence = 0
        return HealthHistoryEnrollment(
            generation: generation,
            reportingTimeZone: timeZone,
            enabled: true,
            enrolledAt: "2026-03-15T12:00:00.000Z"
        )
    }

    func commit(_ request: HealthHistoryBatchRequest) throws -> HealthHistoryBatchResponse {
        lock.lock()
        if request.generation != generation {
            lock.unlock()
            throw HealthHistoryTransportError.staleGeneration
        }
        let failure = failCommit
        let callback = onCommit
        if let existing = stored[request.requestId] {
            lock.unlock()
            return HealthHistoryBatchResponse(
                committed: true,
                replayed: true,
                requestId: existing.response.requestId,
                generation: existing.response.generation,
                committedAt: existing.response.committedAt,
                written: existing.response.written,
                deleted: existing.response.deleted,
                group: request.progress.map { progress in
                    SyncGroupState(
                        group: progress.group,
                        availability: progress.availability,
                        coverageStart: progress.coverageStart,
                        coverageEnd: progress.coverageEnd,
                        lastSuccessfulCommitAt: existing.response.committedAt,
                        reducerVersion: progress.reducerVersion,
                        progress: progress.progress
                    )
                }
            )
        }
        if request.sequence <= lastAppliedSequence {
            lock.unlock()
            return HealthHistoryBatchResponse(
                committed: true,
                replayed: true,
                requestId: request.requestId,
                generation: request.generation,
                committedAt: "2026-03-15T12:00:00.000Z",
                written: 0,
                deleted: 0,
                group: nil
            )
        }
        if request.sequence != lastAppliedSequence + 1 {
            lock.unlock()
            throw HealthHistoryTransportError.conflict("SEQUENCE_GAP")
        }
        if let beforeApply = failBeforeApply?(request) {
            lock.unlock()
            throw beforeApply
        }
        lastAppliedSequence = request.sequence
        let failureAfterApply = failure
        let timestamp = "2026-03-15T12:00:00.000Z"
        let written = Self.writeCount(request.writes)
        let deleted = Self.deleteCount(request.deletes)
        let response = HealthHistoryBatchResponse(
            committed: true,
            replayed: false,
            requestId: request.requestId,
            generation: generation,
            committedAt: timestamp,
            written: written,
            deleted: deleted,
            group: request.progress.map { progress in
                SyncGroupState(
                    group: progress.group,
                    availability: progress.availability,
                    coverageStart: progress.coverageStart,
                    coverageEnd: progress.coverageEnd,
                    lastSuccessfulCommitAt: timestamp,
                    reducerVersion: progress.reducerVersion,
                    progress: progress.progress
                )
            }
        )
        // Apply first, then optionally throw to simulate a lost acknowledgement.
        stored[request.requestId] = StoredBatch(request: request, response: response)
        requestOrder.append(request.requestId)
        let shouldThrowBefore = failureAfterApply?(request)
        lock.unlock()
        callback?(request)
        if let shouldThrowBefore { throw shouldThrowBefore }
        return response
    }

    func setFailCommit(_ closure: ((HealthHistoryBatchRequest) -> Error?)?) {
        lock.lock()
        defer { lock.unlock() }
        failCommit = closure
    }

    func setFailBeforeApply(_ closure: ((HealthHistoryBatchRequest) -> Error?)?) {
        lock.lock()
        defer { lock.unlock() }
        failBeforeApply = closure
    }

    func disconnect(generation requestGeneration: Int) throws -> HealthHistorySyncStatus {
        lock.lock()
        disconnectGenerations.append(requestGeneration)
        if requestGeneration != generation {
            lock.unlock()
            throw HealthHistoryTransportError.staleGeneration
        }
        generation += 1
        enabled = false
        lastAppliedSequence = 0
        let status = HealthHistorySyncStatus(
            schemaVersion: 1,
            configured: true,
            enrolled: true,
            enabled: false,
            generation: generation,
            reportingTimeZone: "America/New_York",
            lastSuccessfulCommitAt: nil,
            deletionPending: false,
            disconnectedAt: "2026-03-15T12:00:00.000Z",
            groups: [:]
        )
        lock.unlock()
        return status
    }

    func deleteData(generation requestGeneration: Int) throws -> HealthHistoryDeleteResult {
        lock.lock()
        deleteCallGenerations.append(requestGeneration)
        if requestGeneration != generation {
            lock.unlock()
            throw HealthHistoryTransportError.staleGeneration
        }
        generation += 1
        enabled = false
        lastAppliedSequence = 0
        if failDeleteCount > 0 {
            failDeleteCount -= 1
            let pendingStatus = HealthHistorySyncStatus(
                schemaVersion: 1,
                configured: true,
                enrolled: true,
                enabled: false,
                generation: generation,
                reportingTimeZone: "America/New_York",
                lastSuccessfulCommitAt: nil,
                deletionPending: true,
                disconnectedAt: "2026-03-15T12:00:00.000Z",
                groups: [:]
            )
            lock.unlock()
            return HealthHistoryDeleteResult(deleted: 0, deletionPending: true, status: pendingStatus)
        }
        let deleted = stored.count
        stored.removeAll()
        requestOrder.removeAll()
        let status = HealthHistorySyncStatus(
            schemaVersion: 1,
            configured: true,
            enrolled: true,
            enabled: false,
            generation: generation,
            reportingTimeZone: "America/New_York",
            lastSuccessfulCommitAt: nil,
            deletionPending: false,
            disconnectedAt: "2026-03-15T12:00:00.000Z",
            groups: [:]
        )
        lock.unlock()
        return HealthHistoryDeleteResult(deleted: deleted, deletionPending: false, status: status)
    }

    func setGenerationForTesting(_ value: Int) {
        lock.lock()
        defer { lock.unlock() }
        generation = value
    }

    private static func writeCount(_ writes: HealthHistoryBatchWrites?) -> Int {
        guard let writes else { return 0 }
        return (writes.dailyMovement?.count ?? 0)
            + (writes.workouts?.count ?? 0)
            + (writes.measurements?.count ?? 0)
            + (writes.overnightVitals?.count ?? 0)
    }

    private static func deleteCount(_ deletes: HealthHistoryBatchDeletes?) -> Int {
        guard let deletes else { return 0 }
        return (deletes.dailyMovement?.count ?? 0)
            + (deletes.workouts?.count ?? 0)
            + (deletes.measurements?.count ?? 0)
            + (deletes.overnightVitals?.count ?? 0)
    }
}

private final class ToggleHealthHistoryStateStore: HealthHistoryStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: HealthHistorySyncState?
    var failSaves = false
    var saveCount = 0

    func load() throws -> HealthHistorySyncState? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func save(_ state: HealthHistorySyncState) throws {
        lock.lock()
        defer { lock.unlock() }
        if failSaves {
            throw NSError(domain: "HealthHistoryStore", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Protected data unavailable",
            ])
        }
        saveCount += 1
        stored = state
    }

    func clear() throws {
        lock.lock()
        defer { lock.unlock() }
        stored = nil
    }
}

private final class FakeTransport: HealthHistoryTransport, @unchecked Sendable {
    let server: FakeHistoryServer
    var enrollError: Error?
    var overnightVitals: [OvernightVitalsRecord] = []
    init(server: FakeHistoryServer) {
        self.server = server
    }

    func enroll(reportingTimeZone: String) async throws -> HealthHistoryEnrollment {
        if let enrollError { throw enrollError }
        return try server.enroll(reportingTimeZone)
    }

    func commit(_ request: HealthHistoryBatchRequest) async throws -> HealthHistoryBatchResponse {
        try server.commit(request)
    }

    func storedOvernightVitals(startDay: String, endDay: String) async throws -> [OvernightVitalsRecord] {
        overnightVitals.filter { $0.wakeDate >= startDay && $0.wakeDate <= endDay }
    }

    func disconnect(generation: Int) async throws -> HealthHistorySyncStatus {
        try server.disconnect(generation: generation)
    }

    func deleteData(generation: Int) async throws -> HealthHistoryDeleteResult {
        try server.deleteData(generation: generation)
    }
}

private func makeCoordinator(
    accountUid: String = "owner-uid",
    dataSource: FakeHistoryDataSource,
    server: FakeHistoryServer,
    store: HealthHistoryStateStoring
) -> HealthHistorySyncCoordinator {
    HealthHistorySyncCoordinator(
        accountUid: accountUid,
        dataSource: dataSource,
        transport: FakeTransport(server: server),
        store: store,
        timeZone: zone,
        now: { fixedNow }
    )
}

@Suite("HealthHistorySyncCoordinator")
struct HealthHistorySyncCoordinatorTests {

    @Test("resume repairs existing wrist temperatures once without overwriting other overnight measurements")
    func repairsExistingWristTemperatureHistory() async throws {
        let source = FakeHistoryDataSource()
        source.earliest = [.overnightVitals: "2026-02-14"]
        let server = FakeHistoryServer()
        let transport = FakeTransport(server: server)
        let enrollment = try server.enroll(zone.identifier)
        let window = "2026-02-14|2026-03-15"
        var state = HealthHistorySyncState(accountUid: "owner-uid")
        state.reportingTimeZone = zone.identifier
        state.generation = enrollment.generation
        state.enabled = true
        state.enrolled = true
        state.previewStartDay = "2026-02-14"
        state.enableDay = "2026-03-15"
        state.checkpoints[HealthHistoryGroup.overnightVitals.rawValue] = .init(
            earliestReadableDay: "2026-02-14",
            availability: .partial,
            coverageStart: "2026-02-14",
            coverageEnd: "2026-03-15",
            completedWindowKeys: [window]
        )
        transport.overnightVitals = [overnightRecord("2026-03-09", temperature: nil, breaths: 14)]
        source.windows["overnightVitals|\(window)"] = .init(overnightVitals: [
            overnightRecord("2026-03-09", temperature: 35.5, breaths: nil),
            overnightRecord("2026-03-10", temperature: nil, breaths: 16)
        ])
        let store = InMemoryHealthHistoryStateStore(initialState: state)
        let coordinator = HealthHistorySyncCoordinator(
            accountUid: "owner-uid", dataSource: source, transport: transport,
            store: store, timeZone: zone, now: { fixedNow }
        )

        await coordinator.resumeIfNeeded()
        let writes = server.stored.values.flatMap { $0.request.writes?.overnightVitals ?? [] }
        #expect(writes.count == 1)
        #expect(writes.first?.wristTemperatureCelsius == 35.5)
        #expect(writes.first?.respiratoryRateMedianBreathsPerMin == 14)
        #expect(writes.first?.sleepStartAt == transport.overnightVitals.first?.sleepStartAt)
        #expect(await coordinator.stateSnapshot().hasPendingWristTemperatureRepair == false)

        let requestCount = server.requestOrder.count
        await coordinator.resumeIfNeeded()
        #expect(server.requestOrder.count == requestCount)
    }

    private func overnightRecord(_ day: String, temperature: Double?, breaths: Double?) -> OvernightVitalsRecord {
        OvernightVitalsRecord(
            wakeDate: day, reportingTimeZone: zone.identifier,
            sleepStartAt: breaths.map { _ in "\(day)T03:00:00.000Z" },
            sleepEndAt: breaths.map { _ in "\(day)T11:00:00.000Z" },
            respiratoryRateMedianBreathsPerMin: breaths,
            respiratoryRateSampleCount: breaths.map { _ in 10 },
            wristTemperatureCelsius: temperature,
            sourceName: "Apple Watch", sourceBundle: nil, wristTemperatureDeviceRevision: "watch9,1",
            reducerVersion: "v1", computedAt: "\(day)T12:00:00.000Z"
        )
    }

    @Test("preview reports readable coverage without uploading")
    func previewDoesNotUpload() async throws {
        let source = FakeHistoryDataSource()
        let server = FakeHistoryServer()
        let store = InMemoryHealthHistoryStateStore()
        let coordinator = makeCoordinator(dataSource: source, server: server, store: store)

        let preview = try await coordinator.preparePreview()
        #expect(preview.groups.count == 4)
        #expect(preview.groups.first { $0.group == .dailyMovement }?.bucketCount == 30)
        #expect(server.requestOrder.isEmpty)
        let state = await coordinator.stateSnapshot()
        #expect(state.generation == 0)
        #expect(state.lastPreview != nil)
    }

    @Test("enable pins the reporting zone and backfills month windows newest to oldest")
    func backfillWindowsNewestToOldest() async throws {
        let source = FakeHistoryDataSource()
        source.windows["dailyMovement|2026-02-14|2026-03-15"] = .init(
            dailyMovement: [makeMovement(date: "2026-03-01")],
            availability: .full,
            coverageStart: "2026-02-14",
            coverageEnd: "2026-03-15"
        )
        source.windows["dailyMovement|2026-02-01|2026-02-13"] = .init(
            dailyMovement: [makeMovement(date: "2026-02-05")],
            availability: .full,
            coverageStart: "2026-02-01",
            coverageEnd: "2026-02-13"
        )
        source.windows["dailyMovement|2026-01-15|2026-01-31"] = .init(
            dailyMovement: [makeMovement(date: "2026-01-20")],
            availability: .full,
            coverageStart: "2026-01-15",
            coverageEnd: "2026-01-31"
        )
        // Other groups stop early with no readable samples.
        source.earliest[.workouts] = nil
        source.earliest[.measurements] = nil
        source.earliest[.overnightVitals] = nil
        let server = FakeHistoryServer()
        let store = InMemoryHealthHistoryStateStore()
        let coordinator = makeCoordinator(dataSource: source, server: server, store: store)

        _ = try await coordinator.preparePreview()
        let status = try await coordinator.enableCloudSync(previewConfirmed: true)
        #expect(status.enabled)
        #expect(status.generation == 1)
        #expect(status.reportingTimeZone == "America/New_York")

        let dailyCalls = source.windowCalls
            .filter { $0.0 == .dailyMovement }
            .map { "\($0.1)|\($0.2)" }
        #expect(Array(dailyCalls.prefix(3)) == [
            "2026-02-14|2026-03-15",
            "2026-02-01|2026-02-13",
            "2026-01-15|2026-01-31",
        ])
        let state = await coordinator.stateSnapshot()
        #expect(state.checkpoints[HealthHistoryGroup.dailyMovement.rawValue]?.completedWindowKeys.count == 3)
        #expect(state.sampleBuckets.isEmpty)
    }

    @Test("partial group failure keeps other groups moving and resumes with the same request IDs")
    func partialFailureAndResume() async throws {
        let source = FakeHistoryDataSource()
        source.earliest[.workouts] = "2026-02-20"
        source.earliest[.measurements] = "2026-03-01"
        source.earliest[.overnightVitals] = nil
        source.windows["dailyMovement|2026-02-14|2026-03-15"] = .init(
            dailyMovement: [makeMovement(date: "2026-03-01")],
            availability: .full,
            coverageStart: "2026-02-14",
            coverageEnd: "2026-03-15"
        )
        source.windows["measurements|2026-02-14|2026-03-15"] = .init(
            measurements: [makeMeasurement()],
            availability: .partial,
            coverageStart: "2026-03-01",
            coverageEnd: "2026-03-15"
        )
        source.windows["workouts|2026-02-14|2026-03-15"] = .init(
            workouts: [
                ImportedWorkoutRecord(
                    sampleId: sampleUUID,
                    activityType: .walking,
                    startAt: "2026-03-10T12:00:00.000Z",
                    endAt: "2026-03-10T12:30:00.000Z",
                    durationSeconds: 1800,
                    distanceMeters: 2000,
                    environment: .outdoor,
                    sourceBundle: nil,
                    sourceName: "Apple Watch",
                    externalId: nil,
                    canonicalMatch: nil,
                    reducerVersion: "v1",
                    computedAt: "2026-03-15T12:00:00.000Z"
                )
            ],
            availability: .full,
            coverageStart: "2026-02-14",
            coverageEnd: "2026-03-15"
        )
        let server = FakeHistoryServer()
        let store = InMemoryHealthHistoryStateStore()
        server.setFailCommit { request in
            if request.progress?.group == .workouts {
                return HealthHistoryTransportError.network("offline")
            }
            return nil
        }
        let coordinator = makeCoordinator(dataSource: source, server: server, store: store)
        _ = try await coordinator.preparePreview()
        _ = try await coordinator.enableCloudSync(previewConfirmed: true)

        let failedState = await coordinator.stateSnapshot()
        #expect(failedState.checkpoints[HealthHistoryGroup.dailyMovement.rawValue]?.completedWindowKeys.count == 3)
        #expect(failedState.pendingBatches[HealthHistoryGroup.workouts.rawValue]?.isEmpty == false)
        #expect(failedState.pendingBatches[HealthHistoryGroup.measurements.rawValue]?.isEmpty == false)
        #expect(failedState.checkpoints[HealthHistoryGroup.measurements.rawValue]?.completedWindowKeys.isEmpty == true)
        #expect(failedState.pendingWork)
        let failedRequest = failedState.pendingBatches[HealthHistoryGroup.workouts.rawValue]?.first?.request

        // Process exits and resumes with a fresh coordinator from persisted state.
        server.setFailCommit(nil)
        let resumed = makeCoordinator(dataSource: source, server: server, store: store)
        await resumed.syncNow()
        let resumedState = await resumed.stateSnapshot()
        #expect(resumedState.pendingBatches.isEmpty)
        #expect(resumedState.checkpoints[HealthHistoryGroup.workouts.rawValue]?.completedWindowKeys
            .contains("2026-02-14|2026-03-15") == true)
        #expect(resumedState.checkpoints[HealthHistoryGroup.measurements.rawValue]?.completedWindowKeys
            .contains("2026-02-14|2026-03-15") == true)
        #expect(server.requestOrder.contains(failedRequest?.requestId ?? ""))
        #expect(server.stored[failedRequest?.requestId ?? ""] != nil)
    }

    @Test("pending batch survives process interruption and lost acknowledgement")
    func interruptedAcknowledgementReplay() async throws {
        let source = FakeHistoryDataSource()
        source.earliest[.workouts] = nil
        source.earliest[.measurements] = nil
        source.earliest[.overnightVitals] = nil
        source.windows["dailyMovement|2026-02-14|2026-03-15"] = .init(
            dailyMovement: [makeMovement(date: "2026-03-01")],
            availability: .full,
            coverageStart: "2026-02-14",
            coverageEnd: "2026-03-15"
        )
        let server = FakeHistoryServer()
        let store = InMemoryHealthHistoryStateStore()
        var observedPendingInsideCommit = false
        server.onCommit = { _ in
            if let saved = try? store.load(),
               saved.pendingBatches[HealthHistoryGroup.dailyMovement.rawValue]?.isEmpty == false {
                observedPendingInsideCommit = true
            }
        }
        var failedOnce = false
        server.setFailCommit { request in
            if request.progress?.group == .dailyMovement && !failedOnce {
                failedOnce = true
                return HealthHistoryTransportError.network("response lost")
            }
            return nil
        }
        let coordinator = makeCoordinator(dataSource: source, server: server, store: store)
        _ = try await coordinator.preparePreview()
        _ = try await coordinator.enableCloudSync(previewConfirmed: true)
        #expect(observedPendingInsideCommit)

        let firstState = await coordinator.stateSnapshot()
        let pendingRequest = firstState.pendingBatches[HealthHistoryGroup.dailyMovement.rawValue]?.first?.request
        #expect(pendingRequest != nil)
        #expect((pendingRequest?.sequence ?? 0) > 0)

        // Server had already applied the request before the transport error.
        let storedCount = server.stored.count
        server.setFailCommit(nil)
        let resumed = makeCoordinator(dataSource: source, server: server, store: store)
        await resumed.syncNow()
        let resumedState = await resumed.stateSnapshot()
        #expect(resumedState.pendingBatches.isEmpty)
        #expect(
            resumedState.checkpoints[HealthHistoryGroup.dailyMovement.rawValue]?.completedWindowKeys
                .contains("2026-02-14|2026-03-15") == true
        )
        #expect(server.stored.count >= storedCount)
        #expect(server.requestOrder.filter { $0 == pendingRequest?.requestId }.count == 1)
        #expect(server.stored[pendingRequest?.requestId ?? ""]?.request.sequence == pendingRequest?.sequence)
    }

    @Test("late old samples reopen an older completed window")
    func lateOldSampleReopensWindow() async throws {
        let source = FakeHistoryDataSource()
        source.earliest[.workouts] = nil
        source.earliest[.measurements] = nil
        source.earliest[.overnightVitals] = nil
        source.windows["dailyMovement|2026-02-14|2026-03-15"] = .init(
            dailyMovement: [makeMovement(date: "2026-03-01")],
            availability: .full,
            coverageStart: "2026-02-14",
            coverageEnd: "2026-03-15"
        )
        source.windows["dailyMovement|2026-02-01|2026-02-13"] = .init(
            dailyMovement: [makeMovement(date: "2026-02-05")],
            availability: .full,
            coverageStart: "2026-02-01",
            coverageEnd: "2026-02-13"
        )
        source.windows["dailyMovement|2026-01-15|2026-01-31"] = .init(
            dailyMovement: [makeMovement(date: "2026-01-20")],
            availability: .full,
            coverageStart: "2026-01-15",
            coverageEnd: "2026-01-31"
        )
        let server = FakeHistoryServer()
        let store = InMemoryHealthHistoryStateStore()
        let coordinator = makeCoordinator(dataSource: source, server: server, store: store)
        _ = try await coordinator.preparePreview()
        _ = try await coordinator.enableCloudSync(previewConfirmed: true)

        source.incrementalSnapshots = [
            HealthHistoryIncrementalSnapshot(
                anchors: ["dailyMovement": "anchor-2"],
                changedSampleDaysByGroup: ["dailyMovement": ["2026-02-05"]]
            )
        ]
        await coordinator.runIncrementalNow()
        let reopened = await coordinator.stateSnapshot()
        #expect(
            reopened.checkpoints[HealthHistoryGroup.dailyMovement.rawValue]?.reopenedWindowKeys
                .contains("2026-02-01|2026-02-13") == true
        )
        #expect(
            reopened.checkpoints[HealthHistoryGroup.dailyMovement.rawValue]?.completedWindowKeys
                .contains("2026-02-01|2026-02-13") == false
        )

        let callCountBefore = source.windowCalls.count
        await coordinator.runBackfillNow()
        let rerunCalls = Array(source.windowCalls.dropFirst(callCountBefore))
        #expect(rerunCalls.contains { $0.0 == .dailyMovement && $0.1 == "2026-02-01" && $0.2 == "2026-02-13" })
        let after = await coordinator.stateSnapshot()
        #expect(after.checkpoints[HealthHistoryGroup.dailyMovement.rawValue]?.reopenedWindowKeys.isEmpty == true)
        #expect(
            after.checkpoints[HealthHistoryGroup.dailyMovement.rawValue]?.completedWindowKeys
                .contains("2026-02-01|2026-02-13") == true
        )
    }

    @Test("incremental rebuilds affected buckets, applies explicit deletion, and advances anchors only after commit")
    func incrementalBucketRebuildAndDeletion() async throws {
        let source = FakeHistoryDataSource()
        source.earliest = Dictionary(uniqueKeysWithValues: HealthHistoryGroup.allCases.map { ($0, nil) })
        let deletedStep = "123e4567-e89b-42d3-a456-426614174077"
        let deletedNight = "123e4567-e89b-42d3-a456-426614174078"
        source.incrementalSnapshots = [
            HealthHistoryIncrementalSnapshot(
                anchors: ["dailyMovement": "anchor-0"],
                changedSampleAssociations: [
                    deletedStep: [HealthHistoryBucketRef(group: .dailyMovement, key: "2026-03-10")],
                    deletedNight: [HealthHistoryBucketRef(group: .overnightVitals, key: "2026-03-10")],
                ]
            ),
            HealthHistoryIncrementalSnapshot(
                anchors: ["dailyMovement": "anchor-1", "workouts": "anchor-w1"],
                additions: HealthHistoryGroupData(measurements: [makeMeasurement()]),
                changedSampleAssociations: [
                    sampleUUID: [HealthHistoryBucketRef(group: .dailyMovement, key: "2026-03-10")]
                ],
                changedSampleDaysByGroup: ["dailyMovement": ["2026-03-10"]],
                deletedSampleIds: [deletedStep, deletedNight],
                explicitMeasurementDeletions: [
                    HealthHistoryMeasurementDelete(
                        recordType: .bodyFatPercentage,
                        sampleId: "123e4567-e89b-42d3-a456-426614174099"
                    )
                ],
                affectedBucketRefs: [
                    HealthHistoryBucketRef(group: .dailyMovement, key: "2026-03-10"),
                    HealthHistoryBucketRef(group: .overnightVitals, key: "2026-03-10"),
                ]
            )
        ]
        source.rebuildResult = HealthHistoryRebuiltBuckets(
            records: HealthHistoryGroupData(
                dailyMovement: [makeMovement(date: "2026-03-10", steps: 4321)]
            ),
            deletedRefs: [HealthHistoryBucketRef(group: .overnightVitals, key: "2026-03-10")]
        )
        let server = FakeHistoryServer()
        let store = InMemoryHealthHistoryStateStore()
        let coordinator = makeCoordinator(dataSource: source, server: server, store: store)
        _ = try await coordinator.preparePreview()
        _ = try await coordinator.enableCloudSync(previewConfirmed: true)

        await coordinator.runIncrementalNow()
        await coordinator.runIncrementalNow()
        let state = await coordinator.stateSnapshot()
        #expect(state.anchors["dailyMovement"] == "anchor-1")
        #expect(state.anchors["workouts"] == "anchor-w1")
        #expect(state.sampleBuckets[sampleUUID]?.first?.key == "2026-03-10")
        #expect(state.sampleBuckets[deletedStep] == nil)
        #expect(state.sampleBuckets[deletedNight] == nil)
        #expect(state.pendingIncremental == nil)
        #expect(state.pendingWork == false)
        #expect(source.rebuildCalls.count == 1)
        #expect(server.stored.values.contains { request in
            request.request.writes?.measurements?.contains { $0.sampleId == sampleUUID } == true
        })
        #expect(server.stored.values.contains { request in
            request.request.writes?.dailyMovement?.contains { $0.date == "2026-03-10" && $0.steps == 4321 } == true
        })
        #expect(server.stored.values.contains { request in
            request.request.deletes?.overnightVitals?.contains("2026-03-10") == true
        })
        #expect(server.stored.values.contains { request in
            request.request.deletes?.measurements?.contains {
                $0.sampleId == "123e4567-e89b-42d3-a456-426614174099"
            } == true
        })
    }

    @Test("permission loss or failed incremental read preserves stored history and anchors")
    func permissionLossPreservesHistory() async throws {
        let source = FakeHistoryDataSource()
        source.earliest = Dictionary(uniqueKeysWithValues: HealthHistoryGroup.allCases.map { ($0, nil) })
        let server = FakeHistoryServer()
        let store = InMemoryHealthHistoryStateStore()
        let coordinator = makeCoordinator(dataSource: source, server: server, store: store)
        _ = try await coordinator.preparePreview()
        _ = try await coordinator.enableCloudSync(previewConfirmed: true)
        let before = await coordinator.stateSnapshot()
        let requestsBefore = server.requestOrder.count
        source.incrementalSnapshots = [
            HealthHistoryIncrementalSnapshot(
                anchors: ["dailyMovement": "anchor-2"],
                deletedSampleIds: ["should-not-delete"],
                permissionLost: true
            )
        ]

        await coordinator.runIncrementalNow()
        let after = await coordinator.stateSnapshot()
        #expect(after.anchors == before.anchors)
        #expect(after.uncertainGroups.count == HealthHistoryGroup.allCases.count)
        #expect(after.pendingWork)
        #expect(server.requestOrder.count == requestsBefore)
        #expect(after.pendingIncremental == nil)

        // A transient source error also preserves data without erasing anchors.
        source.incrementalError = HealthHistoryTransportError.network("unavailable")
        await coordinator.runIncrementalNow()
        let failed = await coordinator.stateSnapshot()
        #expect(failed.anchors == before.anchors)
        #expect(failed.pendingWork)
    }

    @Test("rebuild failure keeps pending work and retries without erasing data")
    func rebuildFailureRetries() async throws {
        let source = FakeHistoryDataSource()
        source.earliest = Dictionary(uniqueKeysWithValues: HealthHistoryGroup.allCases.map { ($0, nil) })
        source.incrementalSnapshots = [
            HealthHistoryIncrementalSnapshot(
                anchors: ["dailyMovement": "anchor-2"],
                affectedBucketRefs: [
                    HealthHistoryBucketRef(group: .dailyMovement, key: "2026-03-10")
                ]
            )
        ]
        source.rebuildError = HealthHistoryTransportError.network("offline")
        let server = FakeHistoryServer()
        let store = InMemoryHealthHistoryStateStore()
        let coordinator = makeCoordinator(dataSource: source, server: server, store: store)
        _ = try await coordinator.preparePreview()
        _ = try await coordinator.enableCloudSync(previewConfirmed: true)

        await coordinator.runIncrementalNow()
        let failed = await coordinator.stateSnapshot()
        #expect(failed.pendingIncremental != nil)
        #expect(failed.anchors["dailyMovement"] == nil)
        #expect(failed.pendingWork)

        source.rebuildError = nil
        source.rebuildResult = HealthHistoryRebuiltBuckets(
            records: HealthHistoryGroupData(
                dailyMovement: [makeMovement(date: "2026-03-10", steps: 9999)]
            )
        )
        await coordinator.runIncrementalNow()
        let retried = await coordinator.stateSnapshot()
        #expect(retried.pendingIncremental == nil)
        #expect(retried.anchors["dailyMovement"] == "anchor-2")
    }

    @Test("stale writer requests stop writing and require explicit re-enrollment")
    func staleGenerationStopsWrites() async throws {
        let source = FakeHistoryDataSource()
        source.earliest[.workouts] = nil
        source.earliest[.measurements] = nil
        source.earliest[.overnightVitals] = nil
        source.windows["dailyMovement|2026-02-14|2026-03-15"] = .init(
            dailyMovement: [makeMovement(date: "2026-03-01")],
            availability: .full,
            coverageStart: "2026-02-14",
            coverageEnd: "2026-03-15"
        )
        let server = FakeHistoryServer()
        let store = InMemoryHealthHistoryStateStore()
        let coordinator = makeCoordinator(dataSource: source, server: server, store: store)
        _ = try await coordinator.preparePreview()
        _ = try await coordinator.enableCloudSync(previewConfirmed: true)
        server.setGenerationForTesting(99)
        await coordinator.syncNow()
        let state = await coordinator.stateSnapshot()
        #expect(state.requiresReenrollment)
        #expect(state.pendingBatches.isEmpty)
        let orderCount = server.requestOrder.count
        await coordinator.syncNow()
        #expect(server.requestOrder.count == orderCount)
    }

    @Test("disconnect and deletion invalidate old pending writes and deletion is retryable")
    func disconnectDeleteRetry() async throws {
        let source = FakeHistoryDataSource()
        source.earliest[.workouts] = nil
        source.earliest[.measurements] = nil
        source.earliest[.overnightVitals] = nil
        source.windows["dailyMovement|2026-02-14|2026-03-15"] = .init(
            dailyMovement: [makeMovement(date: "2026-03-01")],
            availability: .full,
            coverageStart: "2026-02-14",
            coverageEnd: "2026-03-15"
        )
        let server = FakeHistoryServer()
        let store = InMemoryHealthHistoryStateStore()
        let coordinator = makeCoordinator(dataSource: source, server: server, store: store)
        _ = try await coordinator.preparePreview()
        _ = try await coordinator.enableCloudSync(previewConfirmed: true)

        // Stage a pending write, then verify disconnect clears it before the request.
        source.incrementalSnapshots = [
            HealthHistoryIncrementalSnapshot(
                anchors: ["dailyMovement": "anchor-2"],
                additions: HealthHistoryGroupData(measurements: [makeMeasurement()])
            )
        ]
        server.setFailCommit { _ in HealthHistoryTransportError.network("offline") }
        await coordinator.runIncrementalNow()
        let staged = await coordinator.stateSnapshot()
        #expect(staged.pendingIncremental != nil)
        server.setFailCommit(nil)

        var pendingEmptyAtDisconnect = false
        let disconnectStatus = try await coordinator.disconnect()
        if let saved = try? store.load() {
            pendingEmptyAtDisconnect = saved.pendingBatches.isEmpty
                && saved.pendingIncremental == nil
                && saved.anchors.isEmpty
        }
        #expect(pendingEmptyAtDisconnect)
        #expect(disconnectStatus.generation == 2)

        // Deleting with the current generation is retryable when interrupted.
        server.failDeleteCount = 1
        let firstDelete = try await coordinator.deleteImportedData()
        #expect(firstDelete.deletionPending)
        let pendingState = await coordinator.stateSnapshot()
        #expect(pendingState.deletionPending)

        let retried = try await coordinator.retryDeletion()
        #expect(!retried.deletionPending)
        #expect(retried.status.generation == 4)
        let finalState = await coordinator.stateSnapshot()
        #expect(!finalState.deletionPending)
        #expect(finalState.anchors.isEmpty)
    }

    @Test("sign-out and account switching clear anchors and staged work")
    func accountSeparationClearsState() async throws {
        let source = FakeHistoryDataSource()
        source.earliest[.workouts] = nil
        source.earliest[.measurements] = nil
        source.earliest[.overnightVitals] = nil
        source.windows["dailyMovement|2026-02-14|2026-03-15"] = .init(
            dailyMovement: [makeMovement(date: "2026-03-01")],
            availability: .full,
            coverageStart: "2026-02-14",
            coverageEnd: "2026-03-15"
        )
        let server = FakeHistoryServer()
        let store = InMemoryHealthHistoryStateStore()
        let coordinator = makeCoordinator(accountUid: "owner-a", dataSource: source, server: server, store: store)
        _ = try await coordinator.preparePreview()
        _ = try await coordinator.enableCloudSync(previewConfirmed: true)
        let before = await coordinator.stateSnapshot()
        #expect(before.checkpoints.isEmpty == false)

        // Stage pending incremental work, then verify sign-out clears it and
        // prevents any queued upload from running.
        server.setFailCommit { _ in HealthHistoryTransportError.network("offline") }
        source.incrementalSnapshots = [
            HealthHistoryIncrementalSnapshot(
                anchors: ["dailyMovement": "anchor-staged"],
                additions: HealthHistoryGroupData(measurements: [makeMeasurement()])
            )
        ]
        await coordinator.runIncrementalNow()
        let staged = await coordinator.stateSnapshot()
        #expect(staged.pendingIncremental != nil)
        server.setFailCommit(nil)
        let requestsBeforeSignOut = server.requestOrder.count

        await coordinator.signOut()
        #expect(server.requestOrder.count == requestsBeforeSignOut)
        let signedOut = await coordinator.stateSnapshot()
        #expect(signedOut.accountUid == nil)
        #expect(signedOut.checkpoints.isEmpty)
        #expect(signedOut.anchors.isEmpty)
        #expect(signedOut.generation == 0)

        // A different owner cannot inherit persisted state.
        let otherOwner = makeCoordinator(accountUid: "owner-b", dataSource: source, server: server, store: store)
        _ = try await otherOwner.preparePreview()
        _ = try await otherOwner.enableCloudSync(previewConfirmed: true)
        await otherOwner.handleAccountChange(uid: "owner-c")
        let switched = await otherOwner.stateSnapshot()
        #expect(switched.accountUid == "owner-c")
        #expect(switched.generation == 0)
        #expect(switched.checkpoints.isEmpty)
        #expect(switched.pendingBatches.isEmpty)
    }
    @Test("failed durable state writes block queued uploads and surface recoverable errors")
    func durableStateFailureBlocksUpload() async throws {
        let source = FakeHistoryDataSource()
        source.earliest = Dictionary(uniqueKeysWithValues: HealthHistoryGroup.allCases.map { ($0, nil) })
        let server = FakeHistoryServer()
        let store = ToggleHealthHistoryStateStore()
        let coordinator = makeCoordinator(dataSource: source, server: server, store: store)
        _ = try await coordinator.preparePreview()
        _ = try await coordinator.enableCloudSync(previewConfirmed: true)
        let requestsBefore = server.requestOrder.count
        let snapshot = HealthHistoryIncrementalSnapshot(
            anchors: ["measurements": "anchor-after-store-failure"],
            additions: HealthHistoryGroupData(measurements: [makeMeasurement()])
        )

        store.failSaves = true
        source.incrementalSnapshots = [snapshot]
        await coordinator.runIncrementalNow()
        let failed = await coordinator.stateSnapshot()
        #expect(failed.lastError?.contains("could not be saved") == true)
        #expect(failed.pendingWork)
        #expect(failed.pendingIncremental == nil)
        #expect(server.requestOrder.count == requestsBefore)

        store.failSaves = false
        source.incrementalSnapshots = [snapshot]
        await coordinator.runIncrementalNow()
        let recovered = await coordinator.stateSnapshot()
        #expect(recovered.lastError == nil)
        #expect(recovered.pendingWork == false)
        #expect(recovered.anchors["measurements"] == "anchor-after-store-failure")
        #expect(server.requestOrder.count > requestsBefore)
    }

    @Test("uncertainty clears after Health access and a clean source snapshot return")
    func uncertaintyClearsAfterCleanSnapshot() async throws {
        let source = FakeHistoryDataSource()
        source.earliest = Dictionary(uniqueKeysWithValues: HealthHistoryGroup.allCases.map { ($0, nil) })
        let server = FakeHistoryServer()
        let store = InMemoryHealthHistoryStateStore()
        let coordinator = makeCoordinator(dataSource: source, server: server, store: store)
        _ = try await coordinator.preparePreview()
        _ = try await coordinator.enableCloudSync(previewConfirmed: true)
        let before = await coordinator.stateSnapshot()

        source.incrementalSnapshots = [
            HealthHistoryIncrementalSnapshot(
                anchors: ["dailyMovement": "unchanged"],
                permissionLost: true
            )
        ]
        await coordinator.runIncrementalNow()
        let lost = await coordinator.stateSnapshot()
        #expect(lost.uncertainGroups.count == HealthHistoryGroup.allCases.count)
        #expect(lost.anchors == before.anchors)
        #expect(lost.pendingWork)

        let cleanAnchors = Dictionary(
            uniqueKeysWithValues: HealthHistoryGroup.allCases.map { ($0.rawValue, "clean-\($0.rawValue)") }
        )
        source.incrementalSnapshots = [
            HealthHistoryIncrementalSnapshot(anchors: cleanAnchors)
        ]
        await coordinator.runIncrementalNow()
        let recovered = await coordinator.stateSnapshot()
        #expect(recovered.uncertainGroups.isEmpty)
        #expect(recovered.anchors == cleanAnchors)
        #expect(recovered.pendingWork == false)
        #expect(recovered.lastError == nil)
    }

    @Test("initial anchors are established before scanning and old in-flight samples reopen their window")
    func initialAnchorsBeforeScanCatchOldSample() async throws {
        let source = FakeHistoryDataSource()
        source.earliest = [
            .dailyMovement: "2026-01-15",
            .workouts: nil,
            .measurements: nil,
            .overnightVitals: nil,
        ]
        source.initialAnchors = [
            "dailyMovement": "bundle-0",
            "workouts": "bundle-w0",
            "measurements": "bundle-m0",
            "overnightVitals": "bundle-o0",
        ]
        source.windows["dailyMovement|2026-02-14|2026-03-15"] = .init(
            dailyMovement: [makeMovement(date: "2026-03-01")],
            availability: .full,
            coverageStart: "2026-02-14",
            coverageEnd: "2026-03-15"
        )
        source.incrementalSnapshots = [
            HealthHistoryIncrementalSnapshot(
                anchors: [
                    "dailyMovement": "bundle-1",
                    "workouts": "bundle-w1",
                    "measurements": "bundle-m1",
                    "overnightVitals": "bundle-o1",
                ],
                changedSampleDaysByGroup: ["dailyMovement": ["2026-02-05"]],
                affectedBucketRefs: [
                    HealthHistoryBucketRef(group: .dailyMovement, key: "2026-02-05")
                ]
            )
        ]
        source.rebuildResult = HealthHistoryRebuiltBuckets(
            records: HealthHistoryGroupData(
                dailyMovement: [makeMovement(date: "2026-02-05", steps: 7777)]
            )
        )
        let server = FakeHistoryServer()
        let store = InMemoryHealthHistoryStateStore()
        let coordinator = makeCoordinator(dataSource: source, server: server, store: store)
        _ = try await coordinator.preparePreview()
        _ = try await coordinator.enableCloudSync(previewConfirmed: true)

        #expect(source.events.first == "anchors")
        let state = await coordinator.stateSnapshot()
        #expect(state.anchors["dailyMovement"] == "bundle-1")
        #expect(state.checkpoints[HealthHistoryGroup.dailyMovement.rawValue]?.reopenedWindowKeys
            .contains("2026-02-01|2026-02-13") == true)
        #expect(server.stored.values.contains { stored in
            stored.request.writes?.dailyMovement?.contains {
                $0.date == "2026-02-05" && $0.steps == 7777
            } == true
        })

        await coordinator.runBackfillNow()
        #expect(source.windowCalls.contains {
            $0.0 == .dailyMovement && $0.1 == "2026-02-01" && $0.2 == "2026-02-13"
        })
    }
    @Test("failed first-group upload blocks later sequences until the lower batch retries")
    func serializeUploadsInContinuousSequenceOrder() async throws {
        let source = FakeHistoryDataSource()
        source.earliest = [
            .dailyMovement: nil,
            .workouts: "2026-02-20",
            .measurements: "2026-03-01",
            .overnightVitals: nil,
        ]
        source.windows["workouts|2026-02-14|2026-03-15"] = .init(
            workouts: [
                ImportedWorkoutRecord(
                    sampleId: "123e4567-e89b-42d3-a456-4266141740f1",
                    activityType: .walking,
                    startAt: "2026-03-10T12:00:00.000Z",
                    endAt: "2026-03-10T12:30:00.000Z",
                    durationSeconds: 1800,
                    distanceMeters: 2000,
                    environment: .outdoor,
                    sourceBundle: nil,
                    sourceName: "Apple Watch",
                    externalId: nil,
                    canonicalMatch: nil,
                    reducerVersion: "v1",
                    computedAt: "2026-03-15T12:00:00.000Z"
                )
            ],
            availability: .full,
            coverageStart: "2026-02-14",
            coverageEnd: "2026-03-15"
        )
        source.windows["measurements|2026-02-14|2026-03-15"] = .init(
            measurements: [makeMeasurement()],
            availability: .partial,
            coverageStart: "2026-03-01",
            coverageEnd: "2026-03-15"
        )
        let server = FakeHistoryServer()
        let store = InMemoryHealthHistoryStateStore()
        server.setFailBeforeApply { request in
            request.progress?.group == .workouts
                ? HealthHistoryTransportError.network("offline before write")
                : nil
        }
        let coordinator = makeCoordinator(dataSource: source, server: server, store: store)
        _ = try await coordinator.preparePreview()
        _ = try await coordinator.enableCloudSync(previewConfirmed: true)

        let blocked = await coordinator.stateSnapshot()
        let workoutPending = blocked.pendingBatches[HealthHistoryGroup.workouts.rawValue]?.first?.request
        let measurementPending = blocked.pendingBatches[HealthHistoryGroup.measurements.rawValue]?.first?.request
        #expect(workoutPending != nil)
        #expect(measurementPending != nil)
        #expect((workoutPending?.sequence ?? 0) < (measurementPending?.sequence ?? 0))
        #expect(server.requestOrder.isEmpty)
        // Reads for the later group still continued while its upload stayed queued.
        #expect(source.windowCalls.contains {
            $0.0 == .measurements && $0.1 == "2026-02-14" && $0.2 == "2026-03-15"
        })

        server.setFailBeforeApply(nil)
        await coordinator.syncNow()
        let resumed = await coordinator.stateSnapshot()
        #expect(resumed.pendingBatches.isEmpty)
        #expect(resumed.checkpoints[HealthHistoryGroup.workouts.rawValue]?.completedWindowKeys
            .contains("2026-02-14|2026-03-15") == true)
        #expect(resumed.checkpoints[HealthHistoryGroup.measurements.rawValue]?.completedWindowKeys
            .contains("2026-02-14|2026-03-15") == true)
        #expect(server.requestOrder.contains(workoutPending?.requestId ?? ""))
        #expect(server.requestOrder.contains(measurementPending?.requestId ?? ""))
        #expect(server.stored[workoutPending?.requestId ?? ""] != nil)
        #expect(server.stored[measurementPending?.requestId ?? ""] != nil)
    }

    @Test("a stale server generation marks an older phone and clears its queued work")
    func staleWriterDetectedFromServerStatus() async throws {
        let source = FakeHistoryDataSource()
        source.earliest = Dictionary(uniqueKeysWithValues: HealthHistoryGroup.allCases.map { ($0, nil) })
        let server = FakeHistoryServer()
        let store = InMemoryHealthHistoryStateStore()
        let coordinator = makeCoordinator(dataSource: source, server: server, store: store)
        _ = try await coordinator.preparePreview()
        _ = try await coordinator.enableCloudSync(previewConfirmed: true)
        let enabled = await coordinator.stateSnapshot()
        #expect(enabled.enabled)
        await coordinator.noteServerGeneration(enabled.generation + 1)
        let stale = await coordinator.stateSnapshot()
        #expect(stale.requiresReenrollment)
        #expect(stale.pendingBatches.isEmpty)
        #expect(stale.pendingIncremental == nil)
        #expect(stale.lastError?.contains("Another device") == true)
    }
    @Test("an independent read failure does not block another group with no queued upload")
    func readFailureDoesNotBlockOtherGroupUpload() async throws {
        let source = FakeHistoryDataSource()
        source.earliest = [
            .dailyMovement: nil,
            .workouts: "2026-02-20",
            .measurements: "2026-03-01",
            .overnightVitals: nil,
        ]
        source.windowErrors["workouts|2026-02-14|2026-03-15"] = HealthHistoryTransportError.network(
            "read failed"
        )
        source.windows["measurements|2026-02-14|2026-03-15"] = .init(
            measurements: [makeMeasurement()],
            availability: .partial,
            coverageStart: "2026-03-01",
            coverageEnd: "2026-03-15"
        )
        let server = FakeHistoryServer()
        let store = InMemoryHealthHistoryStateStore()
        let coordinator = makeCoordinator(dataSource: source, server: server, store: store)
        _ = try await coordinator.preparePreview()
        _ = try await coordinator.enableCloudSync(previewConfirmed: true)

        let state = await coordinator.stateSnapshot()
        #expect(state.pendingBatches.isEmpty)
        #expect(state.checkpoints[HealthHistoryGroup.measurements.rawValue]?.completedWindowKeys
            .contains("2026-02-14|2026-03-15") == true)
        #expect(server.requestOrder.count >= 1)
        #expect(server.requestOrder.count <= 2)
        #expect(server.stored.values.contains { stored in
            stored.request.writes?.measurements?.contains { $0.sampleId == sampleUUID } == true
        })
    }
}
