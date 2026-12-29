import Foundation

// MARK: - Data source / transport / storage seams

public struct HealthHistoryBucketRef: Codable, Hashable, Sendable {
    public let group: HealthHistoryGroup
    public let key: String

    public init(group: HealthHistoryGroup, key: String) {
        self.group = group
        self.key = key
    }
}

public struct HealthHistoryAuthorizationResult: Codable, Equatable, Sendable {
    public let supportedGroups: [HealthHistoryGroup]
    public let unsupportedGroups: [HealthHistoryGroup]

    public init(
        supportedGroups: [HealthHistoryGroup],
        unsupportedGroups: [HealthHistoryGroup]
    ) {
        self.supportedGroups = supportedGroups
        self.unsupportedGroups = unsupportedGroups
    }
}

public struct HealthHistoryGroupData: Codable, Equatable, Sendable {
    public var dailyMovement: [DailyMovementRecord]
    public var workouts: [ImportedWorkoutRecord]
    public var measurements: [DiscreteMeasurementRecord]
    public var overnightVitals: [OvernightVitalsRecord]
    public var sampleBuckets: [String: [HealthHistoryBucketRef]]
    public var availability: HealthHistoryAvailability
    public var coverageStart: String?
    public var coverageEnd: String?
    public var earliestReadableDay: String?
    public var wristTemperatureReadFailed: Bool?

    public init(
        dailyMovement: [DailyMovementRecord] = [],
        workouts: [ImportedWorkoutRecord] = [],
        measurements: [DiscreteMeasurementRecord] = [],
        overnightVitals: [OvernightVitalsRecord] = [],
        sampleBuckets: [String: [HealthHistoryBucketRef]] = [:],
        availability: HealthHistoryAvailability = .full,
        coverageStart: String? = nil,
        coverageEnd: String? = nil,
        earliestReadableDay: String? = nil,
        wristTemperatureReadFailed: Bool? = nil
    ) {
        self.dailyMovement = dailyMovement
        self.workouts = workouts
        self.measurements = measurements
        self.overnightVitals = overnightVitals
        self.sampleBuckets = sampleBuckets
        self.availability = availability
        self.coverageStart = coverageStart
        self.coverageEnd = coverageEnd
        self.earliestReadableDay = earliestReadableDay
        self.wristTemperatureReadFailed = wristTemperatureReadFailed
    }

    public func isEmpty(for group: HealthHistoryGroup) -> Bool {
        switch group {
        case .dailyMovement: return dailyMovement.isEmpty
        case .workouts: return workouts.isEmpty
        case .measurements: return measurements.isEmpty
        case .overnightVitals: return overnightVitals.isEmpty
        }
    }
}

public struct HealthHistoryIncrementalSnapshot: Codable, Equatable, Sendable {
    public let anchors: [String: String]
    public let additions: HealthHistoryGroupData
    public let changedSampleAssociations: [String: [HealthHistoryBucketRef]]
    public let changedSampleDaysByGroup: [String: [String]]
    public let deletedSampleIds: [String]
    public let explicitWorkoutDeletions: [String]
    public let explicitMeasurementDeletions: [HealthHistoryMeasurementDelete]
    public let affectedBucketRefs: [HealthHistoryBucketRef]
    public let uncertaintyGroups: [HealthHistoryGroup]
    public let permissionLost: Bool
    public let hasMoreChanges: Bool?

    public init(
        anchors: [String: String],
        additions: HealthHistoryGroupData = HealthHistoryGroupData(),
        changedSampleAssociations: [String: [HealthHistoryBucketRef]] = [:],
        changedSampleDaysByGroup: [String: [String]] = [:],
        deletedSampleIds: [String] = [],
        explicitWorkoutDeletions: [String] = [],
        explicitMeasurementDeletions: [HealthHistoryMeasurementDelete] = [],
        affectedBucketRefs: [HealthHistoryBucketRef] = [],
        uncertaintyGroups: [HealthHistoryGroup] = [],
        permissionLost: Bool = false,
        hasMoreChanges: Bool = false
    ) {
        self.anchors = anchors
        self.additions = additions
        self.changedSampleAssociations = changedSampleAssociations
        self.changedSampleDaysByGroup = changedSampleDaysByGroup
        self.deletedSampleIds = deletedSampleIds
        self.explicitWorkoutDeletions = explicitWorkoutDeletions
        self.explicitMeasurementDeletions = explicitMeasurementDeletions
        self.affectedBucketRefs = affectedBucketRefs
        self.uncertaintyGroups = uncertaintyGroups
        self.permissionLost = permissionLost
        self.hasMoreChanges = hasMoreChanges
    }
}

public struct HealthHistoryRebuiltBuckets: Codable, Equatable, Sendable {
    public var records: HealthHistoryGroupData
    /// Only refs the source confirms are now empty because of explicit
    /// deletion. Unavailable/uncertain data is never listed here.
    public var deletedRefs: [HealthHistoryBucketRef]

    public init(
        records: HealthHistoryGroupData = HealthHistoryGroupData(),
        deletedRefs: [HealthHistoryBucketRef] = []
    ) {
        self.records = records
        self.deletedRefs = deletedRefs
    }
}

public protocol HealthHistoryLocalDataSource: Sendable {
    func requestHistoryAuthorization() async throws -> HealthHistoryAuthorizationResult
    func preview(windowDays: Int, timeZone: TimeZone, now: Date) async throws -> HealthHistoryPreview
    func earliestReadableDay(for group: HealthHistoryGroup, timeZone: TimeZone) async -> String?
    func fetchWindow(
        group: HealthHistoryGroup,
        startDay: String,
        endDay: String,
        timeZone: TimeZone,
        now: Date
    ) async throws -> HealthHistoryGroupData
    func fetchIncremental(
        anchors: [String: String],
        timeZone: TimeZone,
        now: Date
    ) async throws -> HealthHistoryIncrementalSnapshot
    func rebuildBuckets(
        refs: [HealthHistoryBucketRef],
        timeZone: TimeZone,
        now: Date
    ) async throws -> HealthHistoryRebuiltBuckets
    /// Capture an initial opaque anchor snapshot before any historical scan.
    func establishInitialAnchors(
        timeZone: TimeZone,
        now: Date
    ) async throws -> [String: String]
}

public extension HealthHistoryLocalDataSource {
    func establishInitialAnchors(
        timeZone: TimeZone,
        now: Date
    ) async throws -> [String: String] {
        [:]
    }
}

public enum HealthHistoryTransportError: Error, Equatable, LocalizedError, Sendable {
    case notConfigured
    case unauthorized
    case staleGeneration
    case deletionPending
    case notEnrolled
    case conflict(String)
    case network(String)
    case server(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Apple Health history sync is not configured on the server"
        case .unauthorized:
            return "Health Sync request was not authorized by App Check"
        case .staleGeneration:
            return "This device is no longer the active writer. Re-enroll to continue."
        case .deletionPending:
            return "Finish deleting imported Health data before syncing again."
        case .notEnrolled:
            return "Enroll before syncing Apple Health history."
        case .conflict(let message):
            return message
        case .network(let message):
            return "Network error: \(message)"
        case .server(let message):
            return "Server error: \(message)"
        }
    }
}

public protocol HealthHistoryTransport: Sendable {
    func enroll(reportingTimeZone: String) async throws -> HealthHistoryEnrollment
    func commit(_ request: HealthHistoryBatchRequest) async throws -> HealthHistoryBatchResponse
    func storedOvernightVitals(startDay: String, endDay: String) async throws -> [OvernightVitalsRecord]
    func disconnect(generation: Int) async throws -> HealthHistorySyncStatus
    func deleteData(generation: Int) async throws -> HealthHistoryDeleteResult
}

public protocol HealthHistoryStateStoring: Sendable {
    func load() throws -> HealthHistorySyncState?
    func save(_ state: HealthHistorySyncState) throws
    func clear() throws
}

public final class InMemoryHealthHistoryStateStore: HealthHistoryStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var state: HealthHistorySyncState?

    public init(initialState: HealthHistorySyncState? = nil) {
        self.state = initialState
    }

    public func load() throws -> HealthHistorySyncState? {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    public func save(_ state: HealthHistorySyncState) throws {
        lock.lock()
        defer { lock.unlock() }
        self.state = state
    }

    public func clear() throws {
        lock.lock()
        defer { lock.unlock() }
        state = nil
    }
}

// MARK: - Persisted state

public struct HealthHistoryGroupCheckpoint: Codable, Equatable, Sendable {
    public var earliestReadableDay: String?
    public var availability: HealthHistoryAvailability
    public var coverageStart: String?
    public var coverageEnd: String?
    public var completedWindowKeys: [String]
    public var reopenedWindowKeys: [String]
    public var wristTemperatureRepairWindows: [String]?

    public init(
        earliestReadableDay: String? = nil,
        availability: HealthHistoryAvailability = .none,
        coverageStart: String? = nil,
        coverageEnd: String? = nil,
        completedWindowKeys: [String] = [],
        reopenedWindowKeys: [String] = []
    ) {
        self.earliestReadableDay = earliestReadableDay
        self.availability = availability
        self.coverageStart = coverageStart
        self.coverageEnd = coverageEnd
        self.completedWindowKeys = completedWindowKeys
        self.reopenedWindowKeys = reopenedWindowKeys
        self.wristTemperatureRepairWindows = nil
    }
}

public enum HealthHistoryPendingBatchKind: Codable, Equatable, Sendable {
    case window(
        group: HealthHistoryGroup,
        windowKey: String,
        earliestReadableDay: String?,
        availability: HealthHistoryAvailability,
        coverageStart: String,
        coverageEnd: String,
        sampleBuckets: [String: [HealthHistoryBucketRef]]
    )
    case recent(group: HealthHistoryGroup)
}

public struct HealthHistoryPendingBatch: Codable, Equatable, Sendable {
    public let request: HealthHistoryBatchRequest
    public let kind: HealthHistoryPendingBatchKind

    public init(request: HealthHistoryBatchRequest, kind: HealthHistoryPendingBatchKind) {
        self.request = request
        self.kind = kind
    }
}

public struct HealthHistorySyncState: Codable, Equatable, Sendable {
    public var accountUid: String?
    public var reportingTimeZone: String?
    public var generation: Int
    public var enrolled: Bool
    public var enabled: Bool
    public var previewStartDay: String?
    public var enableDay: String?
    public var checkpoints: [String: HealthHistoryGroupCheckpoint]
    public var pendingBatches: [String: [HealthHistoryPendingBatch]]
    public var pendingIncremental: HealthHistoryIncrementalSnapshot?
    public var pendingIncrementalRebuilt: HealthHistoryRebuiltBuckets?
    public var anchors: [String: String]
    public var sampleBuckets: [String: [HealthHistoryBucketRef]]
    public var pendingWork: Bool
    public var uncertainGroups: [HealthHistoryGroup]
    public var lastSuccessfulIncrementalAt: Date?
    public var lastError: String?
    public var requiresReenrollment: Bool
    public var deletionPending: Bool
    public var lastPreview: HealthHistoryPreview?
    public var nextSequence: Int?
    public var pendingIncrementalSequences: [Int]?
    public var lastAcknowledgedSequence: Int?

    public var hasPendingWristTemperatureRepair: Bool {
        guard let overnight = checkpoints[HealthHistoryGroup.overnightVitals.rawValue] else { return false }
        return !(overnight.wristTemperatureRepairWindows ?? overnight.completedWindowKeys).isEmpty
    }

    public init(accountUid: String? = nil) {
        self.accountUid = accountUid
        self.reportingTimeZone = nil
        self.generation = 0
        self.enrolled = false
        self.enabled = false
        self.previewStartDay = nil
        self.enableDay = nil
        self.checkpoints = [:]
        self.pendingBatches = [:]
        self.pendingIncremental = nil
        self.pendingIncrementalRebuilt = nil
        self.anchors = [:]
        self.sampleBuckets = [:]
        self.pendingWork = false
        self.uncertainGroups = []
        self.lastSuccessfulIncrementalAt = nil
        self.lastError = nil
        self.requiresReenrollment = false
        self.deletionPending = false
        self.lastPreview = nil
        self.nextSequence = nil
        self.pendingIncrementalSequences = nil
        self.lastAcknowledgedSequence = nil
    }
}

public enum HealthHistoryCoordinatorError: Error, Equatable, LocalizedError, Sendable {
    case accountRequired
    case previewRequired
    case notEnabled
    case persistenceFailed

    public var errorDescription: String? {
        switch self {
        case .accountRequired:
            return "Apple Health history sync is not ready on this device"
        case .previewRequired:
            return "Review the 30-day preview and confirm import first"
        case .notEnabled:
            return "Apple Health history sync is not enabled"
        case .persistenceFailed:
            return "Local Apple Health sync state could not be saved. Unlock the device and try again."
        }
    }
}

// MARK: - Coordinator

public actor HealthHistorySyncCoordinator {

    private struct DayWindow: Equatable, Sendable {
        let startDay: String
        let endDay: String
        var key: String { "\(startDay)|\(endDay)" }
    }

    private static let previewWindowDays = 30
    private static let maxBatchOperations = 200

    private let accountUid: String?
    private let dataSource: HealthHistoryLocalDataSource
    private let transport: HealthHistoryTransport
    private let store: HealthHistoryStateStoring
    private let timeZone: TimeZone
    private let nowProvider: @Sendable () -> Date
    private var state: HealthHistorySyncState
    private var loaded = false
    private var activeSyncTask: Task<Void, Never>?

    public init(
        accountUid: String?,
        dataSource: HealthHistoryLocalDataSource,
        transport: HealthHistoryTransport,
        store: HealthHistoryStateStoring,
        timeZone: TimeZone = .current,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.accountUid = accountUid
        self.dataSource = dataSource
        self.transport = transport
        self.store = store
        self.timeZone = timeZone
        self.nowProvider = now
        self.state = HealthHistorySyncState(accountUid: accountUid)
    }

    // MARK: State lifecycle

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        let stored = try? store.load()
        if let stored, stored.accountUid == accountUid {
            state = stored
        } else {
            state = HealthHistorySyncState(accountUid: accountUid)
            try? store.save(state)
        }
    }

    public func stateSnapshot() -> HealthHistorySyncState {
        ensureLoaded()
        return state
    }

    @discardableResult
    private func save() -> Bool {
        let candidate = state
        do {
            try store.save(candidate)
            return true
        } catch {
            state.lastError = "Local sync state could not be saved: \(error.localizedDescription)"
            state.pendingWork = true
            return false
        }
    }

    /// Persist a candidate state atomically from the coordinator's point of
    /// view: memory advances only after the durable write succeeds.
    @discardableResult
    private func persistCandidate(_ candidate: HealthHistorySyncState) -> Bool {
        do {
            try store.save(candidate)
            state = candidate
            return true
        } catch {
            state.lastError = "Local sync state could not be saved: \(error.localizedDescription)"
            state.pendingWork = true
            return false
        }
    }

    private func allocateSequence(in candidate: inout HealthHistorySyncState) -> Int {
        let sequence = candidate.nextSequence ?? 1
        candidate.nextSequence = sequence + 1
        return sequence
    }

    private func expectedUploadSequence() -> Int {
        (state.lastAcknowledgedSequence ?? 0) + 1
    }

    private func isNextUpload(_ request: HealthHistoryBatchRequest) -> Bool {
        request.sequence == expectedUploadSequence()
    }

    private func markAcknowledged(
        _ candidate: inout HealthHistorySyncState,
        sequence: Int
    ) {
        candidate.lastAcknowledgedSequence = max(
            candidate.lastAcknowledgedSequence ?? 0,
            sequence
        )
    }

    private func currentTimeZone() -> TimeZone {
        if let identifier = state.reportingTimeZone,
           let pinned = TimeZone(identifier: identifier) {
            return pinned
        }
        return timeZone
    }

    /// Detect that another device took over writer identity and invalidate this
    /// phone's queued work instead of waiting for a stale upload attempt.
    public func noteServerGeneration(_ serverGeneration: Int) async {
        ensureLoaded()
        guard state.enrolled, state.generation > 0, serverGeneration > state.generation else {
            return
        }
        var candidate = state
        candidate.requiresReenrollment = true
        candidate.pendingBatches = [:]
        candidate.pendingIncremental = nil
        candidate.pendingIncrementalRebuilt = nil
        candidate.pendingIncrementalSequences = nil
        candidate.pendingWork = false
        candidate.lastError = "Another device is the active writer. Re-enroll this phone to continue."
        _ = persistCandidate(candidate)
    }

    public func handleAccountChange(uid: String?) {
        ensureLoaded()
        if state.accountUid != uid {
            try? store.clear()
            state = HealthHistorySyncState(accountUid: uid)
            save()
        }
    }

    public func signOut() async {
        await cancelActiveSync()
        ensureLoaded()
        try? store.clear()
        state = HealthHistorySyncState(accountUid: nil)
        save()
    }

    private func cancelActiveSync() async {
        if let task = activeSyncTask {
            task.cancel()
            await task.value
            activeSyncTask = nil
        }
    }

    private func runSerialized(_ operation: @escaping @Sendable () async -> Void) async {
        if let active = activeSyncTask {
            await active.value
            return
        }
        let task = Task { [weak self] in
            await operation()
            await self?.clearActiveTask()
        }
        activeSyncTask = task
        await task.value
    }

    private func clearActiveTask() {
        activeSyncTask = nil
    }

    private func hasValidAccount() -> Bool {
        guard let accountUid else { return false }
        return state.accountUid == accountUid && !accountUid.isEmpty
    }

    // MARK: Authorization, preview, enrollment

    public func requestHistoryAuthorization() async throws -> HealthHistoryAuthorizationResult {
        try await dataSource.requestHistoryAuthorization()
    }

    /// Reads a 30-day local preview without uploading anything.
    public func preparePreview() async throws -> HealthHistoryPreview {
        ensureLoaded()
        guard hasValidAccount() else { throw HealthHistoryCoordinatorError.accountRequired }
        let preview = try await dataSource.preview(
            windowDays: Self.previewWindowDays,
            timeZone: currentTimeZone(),
            now: nowProvider()
        )
        state.lastPreview = preview
        save()
        return preview
    }

    /// Pin the reporting time zone and enroll as the active writer, then start
    /// the preview-window backfill.
    public func enableCloudSync(previewConfirmed: Bool) async throws -> HealthHistorySyncStatus {
        ensureLoaded()
        guard hasValidAccount() else { throw HealthHistoryCoordinatorError.accountRequired }
        guard previewConfirmed else { throw HealthHistoryCoordinatorError.previewRequired }
        let now = nowProvider()
        let pinnedZone = state.reportingTimeZone ?? timeZone.identifier
        if state.reportingTimeZone == nil {
            state.reportingTimeZone = pinnedZone
        }
        if state.enableDay == nil {
            state.enableDay = HealthHistoryDates.dayString(from: now, timeZone: currentTimeZone())
        }
        if state.previewStartDay == nil {
            let start = HealthHistoryDates.addingDays(
                -(Self.previewWindowDays - 1),
                to: now,
                timeZone: currentTimeZone()
            )
            state.previewStartDay = HealthHistoryDates.dayString(from: start, timeZone: currentTimeZone())
        }
        save()

        if !state.enrolled || !state.enabled || state.generation <= 0 || state.requiresReenrollment {
            try await enrollAsActiveWriter(reportingTimeZone: pinnedZone)
        }
        guard await establishInitialAnchorsIfNeeded() else { return serverLikeStatus() }
        await runBackfillInternal()
        await runIncrementalInternal(background: false)
        await reconcileRecentWindowInternal()
        return serverLikeStatus()
    }

    /// Explicit writer re-enrollment (second iPhone/reinstall/recovery).
    public func reenrollAsWriter() async throws -> HealthHistorySyncStatus {
        ensureLoaded()
        guard hasValidAccount() else { throw HealthHistoryCoordinatorError.accountRequired }
        let pinnedZone = state.reportingTimeZone ?? timeZone.identifier
        state.reportingTimeZone = pinnedZone
        if state.enableDay == nil {
            let now = nowProvider()
            state.enableDay = HealthHistoryDates.dayString(from: now, timeZone: currentTimeZone())
            state.previewStartDay = HealthHistoryDates.dayString(
                from: HealthHistoryDates.addingDays(-(Self.previewWindowDays - 1), to: now, timeZone: currentTimeZone()),
                timeZone: currentTimeZone()
            )
        }
        try await enrollAsActiveWriter(reportingTimeZone: pinnedZone)
        guard await establishInitialAnchorsIfNeeded() else { return serverLikeStatus() }
        await runBackfillInternal()
        await runIncrementalInternal(background: false)
        await reconcileRecentWindowInternal()
        return serverLikeStatus()
    }

    private func enrollAsActiveWriter(reportingTimeZone: String) async throws {
        await cancelActiveSync()
        let enrollment = try await transport.enroll(reportingTimeZone: reportingTimeZone)
        state.generation = enrollment.generation
        state.enrolled = true
        state.enabled = true
        state.requiresReenrollment = false
        state.deletionPending = false
        state.pendingBatches = [:]
        state.pendingIncremental = nil
        state.pendingIncrementalRebuilt = nil
        state.pendingIncrementalSequences = nil
        state.nextSequence = 1
        state.lastAcknowledgedSequence = 0
        state.anchors = [:]
        state.sampleBuckets = [:]
        state.checkpoints = [:]
        state.pendingWork = false
        state.uncertainGroups = []
        state.lastError = nil
        guard save() else { throw HealthHistoryCoordinatorError.persistenceFailed }
    }

    private func establishInitialAnchorsIfNeeded() async -> Bool {
        guard canWrite() else { return false }
        if !state.anchors.isEmpty { return true }
        do {
            let anchors = try await dataSource.establishInitialAnchors(
                timeZone: currentTimeZone(),
                now: nowProvider()
            )
            guard !anchors.isEmpty else { return true }
            var candidate = state
            candidate.anchors = anchors
            return persistCandidate(candidate)
        } catch {
            state.pendingWork = true
            state.lastError = error.localizedDescription
            _ = save()
            return false
        }
    }

    private func serverLikeStatus() -> HealthHistorySyncStatus {
        let groups = Dictionary(uniqueKeysWithValues: HealthHistoryGroup.allCases.map { group in
            let checkpoint = state.checkpoints[group.rawValue]
            return (
                group.rawValue,
                SyncGroupState(
                    group: group,
                    availability: checkpoint?.availability ?? .none,
                    coverageStart: checkpoint?.coverageStart,
                    coverageEnd: checkpoint?.coverageEnd,
                    lastSuccessfulCommitAt: lastCommitString(for: group),
                    reducerVersion: HealthHistoryReducerVersion.current,
                    progress: checkpoint.flatMap { progressDescription($0) }
                )
            )
        })
        return HealthHistorySyncStatus(
            schemaVersion: 1,
            configured: true,
            enrolled: state.enrolled,
            enabled: state.enabled,
            generation: state.generation,
            reportingTimeZone: state.reportingTimeZone,
            lastSuccessfulCommitAt: lastIncrementalString(),
            deletionPending: state.deletionPending,
            disconnectedAt: nil,
            groups: groups
        )
    }

    private func lastCommitString(for group: HealthHistoryGroup) -> String? {
        guard let checkpoint = state.checkpoints[group.rawValue],
              !checkpoint.completedWindowKeys.isEmpty || state.lastSuccessfulIncrementalAt != nil else {
            return nil
        }
        if let last = state.lastSuccessfulIncrementalAt, checkpoint.completedWindowKeys.isEmpty {
            return HealthHistoryDates.instantString(from: last)
        }
        return state.lastSuccessfulIncrementalAt.map(HealthHistoryDates.instantString)
            ?? state.checkpoints[group.rawValue].flatMap { _ in nil }
    }

    private func lastIncrementalString() -> String? {
        state.lastSuccessfulIncrementalAt.map(HealthHistoryDates.instantString)
    }

    private func progressDescription(_ checkpoint: HealthHistoryGroupCheckpoint) -> String? {
        let complete = checkpoint.completedWindowKeys.count
        return complete == 0 ? nil : "\(complete) windows"
    }

    // MARK: Public sync entry points

    public func syncNow() async {
        ensureLoaded()
        guard state.enabled, state.enrolled, state.generation > 0, !state.requiresReenrollment else {
            return
        }
        await runSerialized { [weak self] in
            guard let self else { return }
            await self.runSyncPipeline()
        }
    }

    public func resumeIfNeeded() async {
        ensureLoaded()
        guard state.enabled, state.enrolled, state.generation > 0 else { return }
        if state.pendingWork || !state.pendingBatches.isEmpty || state.pendingIncremental != nil
            || state.hasPendingWristTemperatureRepair {
            await syncNow()
        }
    }

    /// Bounded opportunistic catch-up suitable for an observer/background wake.
    public func handleBackgroundWake() async {
        ensureLoaded()
        guard state.enabled, state.enrolled, state.generation > 0, !state.requiresReenrollment else {
            return
        }
        await runSerialized { [weak self] in
            guard let self else { return }
            await self.drainAllPendingBatches()
            await self.runIncrementalInternal(background: true)
        }
    }

    public func runBackfillNow() async {
        ensureLoaded()
        guard state.enabled, state.enrolled, state.generation > 0, !state.requiresReenrollment else {
            return
        }
        await runSerialized { [weak self] in
            guard let self else { return }
            await self.runBackfillInternal()
        }
    }

    public func runIncrementalNow() async {
        ensureLoaded()
        guard state.enabled, state.enrolled, state.generation > 0, !state.requiresReenrollment else {
            return
        }
        await runSerialized { [weak self] in
            guard let self else { return }
            await self.runIncrementalInternal(background: false)
        }
    }

    private func runSyncPipeline() async {
        if Task.isCancelled { return }
        await drainAllPendingBatches()
        if state.pendingIncremental != nil {
            await runIncrementalInternal(background: false)
        }
        guard state.pendingIncremental == nil else { return }
        if Task.isCancelled { return }
        await runBackfillInternal()
        if Task.isCancelled { return }
        await runIncrementalInternal(background: false)
        if Task.isCancelled { return }
        await drainAllPendingBatches()
        if Task.isCancelled { return }
        await reconcileRecentWindowInternal()
    }

    private func canWrite() -> Bool {
        guard hasValidAccount(), state.enabled, state.enrolled, state.generation > 0,
              !state.requiresReenrollment, !state.deletionPending else {
            return false
        }
        return true
    }

    // MARK: Backfill

    private func runBackfillInternal() async {
        for group in HealthHistoryGroup.allCases {
            guard canWrite(), !Task.isCancelled else { return }
            await processGroupBackfill(group)
        }
    }

    private func processGroupBackfill(_ group: HealthHistoryGroup) async {
        guard canWrite() else { return }
        let drained = await drainPendingBatches(group: group)
        guard drained, canWrite() else { return }

        var checkpoint = state.checkpoints[group.rawValue] ?? HealthHistoryGroupCheckpoint()
        if group == .overnightVitals, checkpoint.wristTemperatureRepairWindows == nil {
            checkpoint.wristTemperatureRepairWindows = checkpoint.completedWindowKeys
        }
        let tz = currentTimeZone()
        let now = nowProvider()
        let today = HealthHistoryDates.dayString(from: now, timeZone: tz)

        if checkpoint.earliestReadableDay == nil {
            if let earliest = await dataSource.earliestReadableDay(for: group, timeZone: tz) {
                checkpoint.earliestReadableDay = earliest
            }
        }
        var checkpointCandidate = state
        checkpointCandidate.checkpoints[group.rawValue] = checkpoint
        guard persistCandidate(checkpointCandidate) else { return }

        guard let earliestDay = checkpoint.earliestReadableDay else {
            let previewAvailability = state.lastPreview?.groups
                .first(where: { $0.group == group })?.availability
                ?? .none
            if previewAvailability == .unsupported || previewAvailability == .none {
                checkpoint.availability = previewAvailability
                checkpoint.reopenedWindowKeys = []
                var next = state
                next.checkpoints[group.rawValue] = checkpoint
                guard persistCandidate(next) else { return }
                await commitProgressOnly(
                    group: group,
                    availability: previewAvailability,
                    earliestReadableDay: nil,
                    windowKey: "no-readable-samples",
                    coverageStart: checkpoint.coverageStart,
                    coverageEnd: checkpoint.coverageEnd,
                    sampleBuckets: [:]
                )
            }
            return
        }

        let windows = buildWindows(earliestDay: earliestDay, state: state, timeZone: tz, today: today)
        let pendingWindows = windows.filter { window in
            !checkpoint.completedWindowKeys.contains(window.key)
                || checkpoint.reopenedWindowKeys.contains(window.key)
                || checkpoint.wristTemperatureRepairWindows?.contains(window.key) == true
        }
        let ordered = pendingWindows.sorted { lhs, rhs in
            let lhsReopened = checkpoint.reopenedWindowKeys.contains(lhs.key)
            let rhsReopened = checkpoint.reopenedWindowKeys.contains(rhs.key)
            if lhsReopened != rhsReopened { return lhsReopened }
            return lhs.startDay > rhs.startDay
        }

        for window in ordered {
            guard canWrite(), !Task.isCancelled else { return }
            await processWindow(group, window: window, checkpoint: &checkpoint)
            if state.lastError != nil { return }
        }
    }

    private func processWindow(
        _ group: HealthHistoryGroup,
        window: DayWindow,
        checkpoint: inout HealthHistoryGroupCheckpoint
    ) async {
        let tz = currentTimeZone()
        let now = nowProvider()
        let repairsWristTemperature = checkpoint.wristTemperatureRepairWindows?.contains(window.key) == true
        let data: HealthHistoryGroupData
        do {
            let fetched = try await dataSource.fetchWindow(
                group: group,
                startDay: window.startDay,
                endDay: window.endDay,
                timeZone: tz,
                now: now
            )
            data = repairsWristTemperature
                ? try await wristTemperatureRepairData(fetched, window: window, availability: checkpoint.availability)
                : fetched
        } catch {
            state.lastError = error.localizedDescription
            state.pendingWork = true
            save()
            return
        }

        if repairsWristTemperature, data.overnightVitals.isEmpty {
            finishEmptyWristRepair(window: window, checkpoint: &checkpoint)
            return
        }

        let coverageStart = min(checkpoint.coverageStart ?? window.startDay, window.startDay)
        let coverageEnd = max(checkpoint.coverageEnd ?? window.endDay, window.endDay)
        let availability = data.availability
        let sampleBuckets = data.sampleBuckets

        let baseBatches = makeWindowRequests(
            group: group,
            data: data,
            window: window,
            earliestReadableDay: checkpoint.earliestReadableDay,
            availability: availability,
            coverageStart: coverageStart,
            coverageEnd: coverageEnd
        )
        guard !baseBatches.isEmpty else { return }
        var candidate = state
        let batches = baseBatches.map { batch in
            batch.withSequence(allocateSequence(in: &candidate))
        }
        let pending = batches.map { request in
            HealthHistoryPendingBatch(
                request: request,
                kind: .window(
                    group: group,
                    windowKey: window.key,
                    earliestReadableDay: checkpoint.earliestReadableDay,
                    availability: availability,
                    coverageStart: coverageStart,
                    coverageEnd: coverageEnd,
                    sampleBuckets: sampleBuckets
                )
            )
        }
        candidate.pendingBatches[group.rawValue, default: []].append(contentsOf: pending)
        guard persistCandidate(candidate) else { return }

        let drained = await drainPendingBatches(group: group)
        if drained {
            checkpoint = state.checkpoints[group.rawValue] ?? checkpoint
        }
    }

    private func finishEmptyWristRepair(window: DayWindow, checkpoint: inout HealthHistoryGroupCheckpoint) {
        var updated = checkpoint
        updated.wristTemperatureRepairWindows?.removeAll { $0 == window.key }
        var candidate = state
        candidate.checkpoints[HealthHistoryGroup.overnightVitals.rawValue] = updated
        candidate.lastError = nil
        if persistCandidate(candidate) { checkpoint = updated }
    }

    private func wristTemperatureRepairData(
        _ fetched: HealthHistoryGroupData,
        window: DayWindow,
        availability: HealthHistoryAvailability
    ) async throws -> HealthHistoryGroupData {
        if fetched.wristTemperatureReadFailed == true {
            throw HealthHistoryTransportError.network("Could not read Apple Health wrist temperature for backfill.")
        }
        let observations = fetched.overnightVitals.filter { $0.wristTemperatureCelsius != nil }
        guard !observations.isEmpty else { return .empty() }
        let existing = try await transport.storedOvernightVitals(startDay: window.startDay, endDay: window.endDay)
        let byDay = Dictionary(existing.map { ($0.wakeDate, $0) }, uniquingKeysWith: { first, _ in first })
        var repair = fetched
        repair.availability = availability
        repair.overnightVitals = observations.map { $0.preservingSleepAndRespiratory(from: byDay[$0.wakeDate]) }
        return repair
    }

    private func makeWindowRequests(
        group: HealthHistoryGroup,
        data: HealthHistoryGroupData,
        window: DayWindow,
        earliestReadableDay: String?,
        availability: HealthHistoryAvailability,
        coverageStart: String,
        coverageEnd: String
    ) -> [HealthHistoryBatchRequest] {
        let records = recordsForGroup(group, data: data)
        let chunkSize = Self.maxBatchOperations
        let chunks: [HealthHistoryGroupData]
        if records.isEmpty {
            chunks = [HealthHistoryGroupData.empty()]
        } else {
            chunks = stride(from: 0, to: records.count, by: chunkSize).map { start in
                let end = min(start + chunkSize, records.count)
                return dataSlice(group, data: data, range: start..<end)
            }
        }
        let tzName = state.reportingTimeZone ?? timeZone.identifier
        return chunks.enumerated().map { index, chunk in
            let isLast = index == chunks.count - 1
            let progress = isLast
                ? HealthHistoryProgress(
                    group: group,
                    availability: availability,
                    coverageStart: coverageStart,
                    coverageEnd: coverageEnd,
                    reducerVersion: HealthHistoryReducerVersion.current,
                    progress: window.key
                )
                : nil
            let requestId = healthHistoryStableUUID(
                "window|\(accountUid ?? "")|\(state.generation)|\(group.rawValue)|\(window.key)|\(index)"
            )
            return HealthHistoryBatchRequest(
                generation: state.generation,
                requestId: requestId,
                sequence: 0,
                reportingTimeZone: tzName,
                progress: progress,
                writes: writesForGroup(group, data: chunk),
                deletes: nil
            )
        }
    }

    private func commitProgressOnly(
        group: HealthHistoryGroup,
        availability: HealthHistoryAvailability,
        earliestReadableDay: String?,
        windowKey: String,
        coverageStart: String?,
        coverageEnd: String?,
        sampleBuckets: [String: [HealthHistoryBucketRef]]
    ) async {
        guard canWrite() else { return }
        let tzName = state.reportingTimeZone ?? timeZone.identifier
        var candidate = state
        let baseRequest = HealthHistoryBatchRequest(
            generation: state.generation,
            requestId: healthHistoryStableUUID(
                "progress|\(accountUid ?? "")|\(state.generation)|\(group.rawValue)|\(windowKey)"
            ),
            sequence: 0,
            reportingTimeZone: tzName,
            progress: HealthHistoryProgress(
                group: group,
                availability: availability,
                coverageStart: coverageStart,
                coverageEnd: coverageEnd,
                reducerVersion: HealthHistoryReducerVersion.current,
                progress: windowKey
            ),
            writes: nil,
            deletes: nil
        )
        let request = baseRequest.withSequence(allocateSequence(in: &candidate))
        let kind: HealthHistoryPendingBatchKind = .window(
            group: group,
            windowKey: windowKey,
            earliestReadableDay: earliestReadableDay,
            availability: availability,
            coverageStart: coverageStart ?? "",
            coverageEnd: coverageEnd ?? "",
            sampleBuckets: sampleBuckets
        )
        candidate.pendingBatches[group.rawValue, default: []].append(
            HealthHistoryPendingBatch(request: request, kind: kind)
        )
        guard persistCandidate(candidate) else { return }
        _ = await drainPendingBatches(group: group)
    }

    private func drainAllPendingBatches() async {
        for _ in 0..<8 {
            guard canWrite(), !Task.isCancelled else { return }
            var progressed = false
            for group in HealthHistoryGroup.allCases {
                guard canWrite(), !Task.isCancelled else { return }
                let groupHasPending = !(state.pendingBatches[group.rawValue]?.isEmpty ?? true)
                guard groupHasPending else { continue }
                let before = state.pendingBatches[group.rawValue]?.count ?? 0
                _ = await drainPendingBatches(group: group)
                let after = state.pendingBatches[group.rawValue]?.count ?? 0
                if after < before { progressed = true }
            }
            if !progressed { return }
        }
    }

    @discardableResult
    private func drainPendingBatches(group: HealthHistoryGroup) async -> Bool {
        guard canWrite() else { return false }
        while let pending = state.pendingBatches[group.rawValue]?.first {
            guard canWrite(), !Task.isCancelled else { return false }
            // Uploads must stay in continuous sequence order across groups.
            guard isNextUpload(pending.request) else { return false }
            // The pending page must be durable before any upload starts.
            guard save() else { return false }
            do {
                _ = try await transport.commit(pending.request)
            } catch {
                await handleTransportError(error)
                return false
            }
            var next = state
            markAcknowledged(&next, sequence: pending.request.sequence)
            next.pendingBatches[group.rawValue]?.removeFirst()
            if next.pendingBatches[group.rawValue]?.isEmpty == true {
                next.pendingBatches.removeValue(forKey: group.rawValue)
            }
            if case .window(
                let group,
                let windowKey,
                let earliestReadableDay,
                let availability,
                let coverageStart,
                let coverageEnd,
                let sampleBuckets
            ) = pending.kind,
               pending.request.progress != nil {
                var checkpoint = next.checkpoints[group.rawValue] ?? HealthHistoryGroupCheckpoint()
                if !windowKey.hasPrefix("no-readable-samples") {
                    if !checkpoint.completedWindowKeys.contains(windowKey) {
                        checkpoint.completedWindowKeys.append(windowKey)
                    }
                    if checkpoint.wristTemperatureRepairWindows?.contains(windowKey) == true {
                        checkpoint.wristTemperatureRepairWindows?.removeAll { $0 == windowKey }
                    } else {
                        checkpoint.reopenedWindowKeys.removeAll { $0 == windowKey }
                    }
                    if !coverageStart.isEmpty {
                        checkpoint.coverageStart = checkpoint.coverageStart.map { min($0, coverageStart) } ?? coverageStart
                    }
                    if !coverageEnd.isEmpty {
                        checkpoint.coverageEnd = checkpoint.coverageEnd.map { max($0, coverageEnd) } ?? coverageEnd
                    }
                }
                checkpoint.availability = availability
                if let earliestReadableDay {
                    checkpoint.earliestReadableDay = checkpoint.earliestReadableDay.map {
                        min($0, earliestReadableDay)
                    } ?? earliestReadableDay
                }
                next.checkpoints[group.rawValue] = checkpoint
                for (sampleId, refs) in sampleBuckets {
                    next.sampleBuckets[sampleId] = refs
                }
            }
            next.lastError = nil
            guard persistCandidate(next) else { return false }
        }
        return true
    }

    private func handleTransportError(_ error: Error) async {
        if let transportError = error as? HealthHistoryTransportError {
            switch transportError {
            case .staleGeneration, .notEnrolled:
                state.requiresReenrollment = true
                state.pendingBatches = [:]
                state.pendingIncremental = nil
                state.pendingIncrementalRebuilt = nil
                state.pendingIncrementalSequences = nil
                state.pendingWork = false
                state.lastError = transportError.localizedDescription
                _ = save()
                return
            case .deletionPending:
                state.deletionPending = true
                state.enabled = false
                state.pendingBatches = [:]
                state.pendingIncremental = nil
                state.pendingIncrementalRebuilt = nil
                state.pendingIncrementalSequences = nil
                state.lastError = transportError.localizedDescription
                _ = save()
                return
            default:
                break
            }
        }
        state.pendingWork = true
        state.lastError = error.localizedDescription
        save()
    }

    // MARK: Incremental catch-up & bucket rebuilds

    private func resolvedGroups(in snapshot: HealthHistoryIncrementalSnapshot) -> Set<HealthHistoryGroup> {
        Set(snapshot.anchors.keys.compactMap { HealthHistoryGroup(rawValue: $0) })
    }

    private func runIncrementalInternal(background: Bool) async {
        guard canWrite(), !Task.isCancelled else { return }
        let tz = currentTimeZone()
        let now = nowProvider()

        if state.pendingIncremental == nil {
            let snapshot: HealthHistoryIncrementalSnapshot
            do {
                snapshot = try await dataSource.fetchIncremental(
                    anchors: state.anchors,
                    timeZone: tz,
                    now: now
                )
            } catch {
                state.pendingWork = true
                state.lastError = error.localizedDescription
                _ = save()
                return
            }
            if snapshot.permissionLost {
                let groups = Set(snapshot.uncertaintyGroups).union(HealthHistoryGroup.allCases)
                var candidate = state
                candidate.uncertainGroups = Array(Set(candidate.uncertainGroups).union(groups))
                candidate.pendingWork = true
                candidate.lastError = "Health access is limited or unavailable; saved history was preserved."
                _ = persistCandidate(candidate)
                return
            }
            var candidate = state
            candidate.pendingIncremental = snapshot
            candidate.pendingIncrementalRebuilt = nil
            candidate.pendingIncrementalSequences = nil
            candidate.pendingWork = true
            guard persistCandidate(candidate) else { return }
        }

        guard let snapshot = state.pendingIncremental else { return }
        if snapshot.permissionLost {
            let groups = Set(snapshot.uncertaintyGroups).union(HealthHistoryGroup.allCases)
            var candidate = state
            candidate.uncertainGroups = Array(Set(candidate.uncertainGroups).union(groups))
            candidate.pendingWork = true
            candidate.lastError = "Health access is limited or unavailable; saved history was preserved."
            _ = persistCandidate(candidate)
            return
        }

        let resolved = resolvedGroups(in: snapshot)
        let uncertain = Set(snapshot.uncertaintyGroups).union(
            state.uncertainGroups.filter { !resolved.contains($0) }
        )
        if let rebuilt = state.pendingIncrementalRebuilt {
            // Use the already persisted rebuild when resuming after interruption.
            await applyIncremental(
                snapshot: snapshot,
                rebuilt: rebuilt,
                uncertain: uncertain,
                background: background,
                now: now
            )
            return
        }

        let deletionRefs = snapshot.deletedSampleIds.flatMap { state.sampleBuckets[$0] ?? [] }
        let rebuildRefs = Array(Set(snapshot.affectedBucketRefs + deletionRefs))
            .filter { !uncertain.contains($0.group) }
        let rebuilt: HealthHistoryRebuiltBuckets
        if rebuildRefs.isEmpty {
            rebuilt = HealthHistoryRebuiltBuckets()
        } else {
            do {
                rebuilt = try await dataSource.rebuildBuckets(
                    refs: rebuildRefs,
                    timeZone: tz,
                    now: now
                )
            } catch {
                state.pendingWork = true
                state.lastError = error.localizedDescription
                _ = save()
                return
            }
        }
        var candidate = state
        candidate.pendingIncrementalRebuilt = rebuilt
        guard persistCandidate(candidate) else { return }
        await applyIncremental(
            snapshot: snapshot,
            rebuilt: rebuilt,
            uncertain: uncertain,
            background: background,
            now: now
        )
    }

    private func applyIncremental(
        snapshot: HealthHistoryIncrementalSnapshot,
        rebuilt: HealthHistoryRebuiltBuckets,
        uncertain: Set<HealthHistoryGroup>,
        background: Bool,
        now: Date
    ) async {
        let deletionRefs = snapshot.deletedSampleIds.flatMap { state.sampleBuckets[$0] ?? [] }
        let explicitMeasurementIds = Set(snapshot.explicitMeasurementDeletions.map(\.sampleId))
        let explicitWorkoutIds = Set(snapshot.explicitWorkoutDeletions)
        var effectiveUncertain = uncertain
        for deletedId in snapshot.deletedSampleIds
        where state.sampleBuckets[deletedId] == nil && !explicitMeasurementIds.contains(deletedId) {
            if explicitWorkoutIds.contains(deletedId) {
                effectiveUncertain.insert(.dailyMovement)
            } else {
                effectiveUncertain.insert(.dailyMovement)
                effectiveUncertain.insert(.overnightVitals)
            }
        }
        let baseRequests = buildIncrementalRequests(
            snapshot: snapshot,
            rebuilt: rebuilt,
            uncertain: effectiveUncertain,
            deletionRefs: Set(deletionRefs)
        )
        var requests: [HealthHistoryBatchRequest] = []
        if !baseRequests.isEmpty {
            var candidate = state
            let sequences: [Int]
            if let existing = state.pendingIncrementalSequences,
               existing.count == baseRequests.count {
                sequences = existing
            } else {
                var nextSequence = candidate.nextSequence ?? 1
                sequences = baseRequests.map { _ in
                    let value = nextSequence
                    nextSequence += 1
                    return value
                }
                candidate.nextSequence = nextSequence
            }
            candidate.pendingIncrementalSequences = sequences
            // Persist allocated sequences and pending work before any upload.
            guard persistCandidate(candidate) else { return }
            requests = zip(baseRequests, sequences).map { request, sequence in
                request.withSequence(sequence)
            }
        }

        for request in requests {
            guard canWrite(), !Task.isCancelled, isNextUpload(request) else { return }
            do {
                _ = try await transport.commit(request)
            } catch {
                await handleTransportError(error)
                return
            }
            var acknowledged = state
            markAcknowledged(&acknowledged, sequence: request.sequence)
            guard persistCandidate(acknowledged) else { return }
        }

        var next = state
        let uncertainKeys = Set(effectiveUncertain.map(\.rawValue))
        for (key, value) in snapshot.anchors where !uncertainKeys.contains(key) {
            next.anchors[key] = value
        }
        for sampleId in snapshot.deletedSampleIds {
            next.sampleBuckets.removeValue(forKey: sampleId)
        }
        for (sampleId, refs) in snapshot.changedSampleAssociations {
            next.sampleBuckets[sampleId] = refs
        }
        applyWindowReopens(
            snapshot: snapshot,
            deletionRefs: deletionRefs,
            uncertain: effectiveUncertain,
            candidate: &next
        )
        let resolved = resolvedGroups(in: snapshot)
        var uncertainty = Set(next.uncertainGroups)
            .union(snapshot.uncertaintyGroups)
            .union(effectiveUncertain)
        uncertainty.subtract(
            resolved
                .subtracting(effectiveUncertain)
                .subtracting(Set(snapshot.uncertaintyGroups))
        )
        next.uncertainGroups = Array(uncertainty)
        next.pendingIncremental = nil
        next.pendingIncrementalRebuilt = nil
        next.pendingIncrementalSequences = nil
        next.pendingWork = !next.pendingBatches.isEmpty || snapshot.hasMoreChanges == true
        next.lastSuccessfulIncrementalAt = now
        next.lastError = nil
        guard persistCandidate(next) else { return }
    }

    private func buildIncrementalRequests(
        snapshot: HealthHistoryIncrementalSnapshot,
        rebuilt: HealthHistoryRebuiltBuckets,
        uncertain: Set<HealthHistoryGroup>,
        deletionRefs: Set<HealthHistoryBucketRef>
    ) -> [HealthHistoryBatchRequest] {
        var merged = HealthHistoryGroupData()
        for group in HealthHistoryGroup.allCases where !uncertain.contains(group) {
            let additionSlice = slice(recordsForGroup(group, data: snapshot.additions), group: group, data: snapshot.additions)
            let rebuiltSlice = slice(recordsForGroup(group, data: rebuilt.records), group: group, data: rebuilt.records)
            append(group: group, data: additionSlice, into: &merged)
            append(group: group, data: rebuiltSlice, into: &merged)
        }
        let deletes = makeIncrementalDeletes(
            snapshot: snapshot,
            rebuilt: rebuilt,
            uncertain: uncertain,
            deletionRefs: deletionRefs
        )
        let tzName = state.reportingTimeZone ?? timeZone.identifier

        let writeRecords = totalRecords(merged)
        let deleteCount = totalDeletes(deletes)
        guard writeRecords + deleteCount > 0 else { return [] }

        let oldAnchorsSignature = state.anchors.keys.sorted().map { "\($0)=\(state.anchors[$0] ?? "")" }.joined(separator: ";")
        let newAnchorsSignature = snapshot.anchors.keys.sorted().map { "\($0)=\(snapshot.anchors[$0] ?? "")" }.joined(separator: ";")
        let fingerprint = "\(writeRecords)|\(deleteCount)|\(snapshot.deletedSampleIds.count)|\(oldAnchorsSignature)|\(newAnchorsSignature)"

        var requests: [HealthHistoryBatchRequest] = []
        var batchIndex = 0
        var groupCursor = 0
        let groups = HealthHistoryGroup.allCases
        var remainingData = merged
        var remainingDeletes = deletes

        while totalRecords(remainingData) + totalDeletes(remainingDeletes) > 0 {
            var batchData = HealthHistoryGroupData()
            var batchDeletes = HealthHistoryBatchDeletes()
            var operations = 0

            // Deletes first.
            operations += takeDeletes(from: &remainingDeletes, limit: Self.maxBatchOperations - operations, into: &batchDeletes)
            // Then writes across groups in stable order.
            while groupCursor < groups.count && operations < Self.maxBatchOperations {
                let group = groups[groupCursor]
                let available = Self.maxBatchOperations - operations
                let taken = takeRecords(
                    group: group,
                    from: &remainingData,
                    limit: available,
                    into: &batchData
                )
                operations += taken
                if taken == 0 || recordsForGroup(group, data: remainingData).isEmpty {
                    groupCursor += 1
                }
            }

            let progress: HealthHistoryProgress?
            if groupCursor >= groups.count && totalRecords(remainingData) == 0
                && totalDeletes(remainingDeletes) == 0 {
                progress = incrementalProgress(from: snapshot)
            } else {
                progress = nil
            }
            requests.append(
                HealthHistoryBatchRequest(
                    generation: state.generation,
                    requestId: healthHistoryStableUUID(
                        "incremental|\(accountUid ?? "")|\(state.generation)|\(fingerprint)|\(batchIndex)"
                    ),
                    sequence: 0,
                    reportingTimeZone: tzName,
                    progress: progress,
                    writes: batchWrites(from: batchData),
                    deletes: hasAnyDeletes(batchDeletes) ? batchDeletes : nil
                )
            )
            batchIndex += 1
            if operations == 0 { break }
        }
        return requests
    }

    private func incrementalProgress(from snapshot: HealthHistoryIncrementalSnapshot) -> HealthHistoryProgress? {
        let groupsWithChanges = HealthHistoryGroup.allCases.filter { group in
            !snapshot.additions.isEmpty(for: group)
                || snapshot.changedSampleAssociations.values.contains { refs in
                    refs.contains { $0.group == group }
                }
        }
        guard let group = groupsWithChanges.first else { return nil }
        let checkpoint = state.checkpoints[group.rawValue] ?? HealthHistoryGroupCheckpoint()
        return HealthHistoryProgress(
            group: group,
            availability: checkpoint.availability,
            coverageStart: checkpoint.coverageStart,
            coverageEnd: checkpoint.coverageEnd,
            reducerVersion: HealthHistoryReducerVersion.current,
            progress: "incremental"
        )
    }

    private func makeIncrementalDeletes(
        snapshot: HealthHistoryIncrementalSnapshot,
        rebuilt: HealthHistoryRebuiltBuckets,
        uncertain: Set<HealthHistoryGroup>,
        deletionRefs: Set<HealthHistoryBucketRef>
    ) -> HealthHistoryBatchDeletes {
        var deletes = HealthHistoryBatchDeletes()
        if !snapshot.explicitWorkoutDeletions.isEmpty {
            deletes.workouts = snapshot.explicitWorkoutDeletions
        }
        if !snapshot.explicitMeasurementDeletions.isEmpty {
            deletes.measurements = snapshot.explicitMeasurementDeletions
        }
        var daily: [String] = []
        var nights: [String] = []
        for ref in rebuilt.deletedRefs where !uncertain.contains(ref.group)
            && deletionRefs.contains(ref) {
            switch ref.group {
            case .dailyMovement: daily.append(ref.key)
            case .overnightVitals: nights.append(ref.key)
            default: break
            }
        }
        if !daily.isEmpty { deletes.dailyMovement = Array(Set(daily)).sorted() }
        if !nights.isEmpty { deletes.overnightVitals = Array(Set(nights)).sorted() }
        return deletes
    }

    private func applyWindowReopens(
        snapshot: HealthHistoryIncrementalSnapshot,
        deletionRefs: [HealthHistoryBucketRef],
        uncertain: Set<HealthHistoryGroup>,
        candidate: inout HealthHistorySyncState
    ) {
        let tz = currentTimeZone()
        let today = HealthHistoryDates.dayString(from: nowProvider(), timeZone: tz)
        var daysByGroup = snapshot.changedSampleDaysByGroup
        for ref in deletionRefs {
            daysByGroup[ref.group.rawValue, default: []].append(ref.key)
        }
        for (groupKey, days) in daysByGroup {
            guard let group = HealthHistoryGroup(rawValue: groupKey),
                  !uncertain.contains(group) else { continue }
            var checkpoint = candidate.checkpoints[group.rawValue] ?? HealthHistoryGroupCheckpoint()
            for day in Set(days) {
                if let earliest = checkpoint.earliestReadableDay, day < earliest {
                    checkpoint.earliestReadableDay = day
                } else if checkpoint.earliestReadableDay == nil {
                    checkpoint.earliestReadableDay = day
                }
                guard let earliest = checkpoint.earliestReadableDay else { continue }
                let windows = buildWindows(
                    earliestDay: earliest,
                    state: candidate,
                    timeZone: tz,
                    today: today
                )
                if let window = windows.first(where: { $0.startDay <= day && day <= $0.endDay }) {
                    checkpoint.completedWindowKeys.removeAll { $0 == window.key }
                    if !checkpoint.reopenedWindowKeys.contains(window.key) {
                        checkpoint.reopenedWindowKeys.append(window.key)
                    }
                }
            }
            candidate.checkpoints[group.rawValue] = checkpoint
        }
    }

    private func reconcileRecentWindowInternal() async {
        guard canWrite(), !Task.isCancelled else { return }
        guard state.pendingBatches.isEmpty, state.pendingIncremental == nil else { return }
        let tz = currentTimeZone()
        let now = nowProvider()
        let today = HealthHistoryDates.dayString(from: now, timeZone: tz)
        let start = HealthHistoryDates.dayString(
            from: HealthHistoryDates.addingDays(-6, to: now, timeZone: tz),
            timeZone: tz
        )
        for group in HealthHistoryGroup.allCases {
            guard canWrite(), !Task.isCancelled else { return }
            if state.uncertainGroups.contains(group) { continue }
            let data: HealthHistoryGroupData
            do {
                data = try await dataSource.fetchWindow(
                    group: group,
                    startDay: start,
                    endDay: today,
                    timeZone: tz,
                    now: now
                )
            } catch {
                state.pendingWork = true
                state.lastError = error.localizedDescription
                save()
                continue
            }
            let records = recordsForGroup(group, data: data)
            guard !records.isEmpty else { continue }
            let chunks = stride(from: 0, to: records.count, by: Self.maxBatchOperations).map { startIndex in
                let end = min(startIndex + Self.maxBatchOperations, records.count)
                return dataSlice(group, data: data, range: startIndex..<end)
            }
            let baseRequests = chunks.enumerated().map { index, chunk in
                HealthHistoryBatchRequest(
                    generation: state.generation,
                    requestId: healthHistoryStableUUID(
                        "recent|\(accountUid ?? "")|\(state.generation)|\(group.rawValue)|\(start)|\(today)|\(index)"
                    ),
                    sequence: 0,
                    reportingTimeZone: state.reportingTimeZone ?? timeZone.identifier,
                    progress: nil,
                    writes: writesForGroup(group, data: chunk),
                    deletes: nil
                )
            }
            var candidate = state
            let requests = baseRequests.map { request in
                request.withSequence(allocateSequence(in: &candidate))
            }
            let pending = requests.map {
                HealthHistoryPendingBatch(request: $0, kind: .recent(group: group))
            }
            candidate.pendingBatches[group.rawValue, default: []].append(contentsOf: pending)
            guard persistCandidate(candidate) else { return }
            _ = await drainPendingBatches(group: group)
        }
    }

    // MARK: Disconnect / delete / retry

    public func disconnect() async throws -> HealthHistorySyncStatus {
        await cancelActiveSync()
        ensureLoaded()
        guard hasValidAccount() else { throw HealthHistoryCoordinatorError.accountRequired }
        var candidate = state
        candidate.pendingBatches = [:]
        candidate.pendingIncremental = nil
        candidate.pendingIncrementalRebuilt = nil
        candidate.pendingIncrementalSequences = nil
        candidate.pendingWork = false
        guard persistCandidate(candidate) else {
            throw HealthHistoryCoordinatorError.persistenceFailed
        }
        do {
            let status = try await transport.disconnect(generation: state.generation)
            var next = state
            next.generation = status.generation
            next.enrolled = status.enrolled
            next.enabled = false
            next.requiresReenrollment = false
            next.anchors = [:]
            next.sampleBuckets = [:]
            next.checkpoints = [:]
            next.nextSequence = 1
            next.lastAcknowledgedSequence = 0
            next.pendingIncrementalSequences = nil
            next.lastError = nil
            guard persistCandidate(next) else {
                throw HealthHistoryCoordinatorError.persistenceFailed
            }
            return status
        } catch let error as HealthHistoryCoordinatorError {
            throw error
        } catch {
            await handleTransportError(error)
            throw error
        }
    }

    public func deleteImportedData() async throws -> HealthHistoryDeleteResult {
        await cancelActiveSync()
        ensureLoaded()
        guard hasValidAccount() else { throw HealthHistoryCoordinatorError.accountRequired }
        var candidate = state
        candidate.pendingBatches = [:]
        candidate.pendingIncremental = nil
        candidate.pendingIncrementalRebuilt = nil
        candidate.pendingIncrementalSequences = nil
        candidate.pendingWork = false
        candidate.enabled = false
        guard persistCandidate(candidate) else {
            throw HealthHistoryCoordinatorError.persistenceFailed
        }
        return try await performDelete()
    }

    public func retryDeletion() async throws -> HealthHistoryDeleteResult {
        ensureLoaded()
        guard state.deletionPending else {
            return HealthHistoryDeleteResult(
                deleted: 0,
                deletionPending: false,
                status: serverLikeStatus()
            )
        }
        return try await performDelete()
    }

    private func performDelete() async throws -> HealthHistoryDeleteResult {
        do {
            let result = try await transport.deleteData(generation: state.generation)
            var next = state
            next.generation = result.status.generation
            next.enabled = false
            next.enrolled = result.status.enrolled
            next.deletionPending = result.deletionPending
            next.requiresReenrollment = false
            next.anchors = [:]
            next.sampleBuckets = [:]
            next.checkpoints = [:]
            next.pendingBatches = [:]
            next.pendingIncremental = nil
            next.pendingIncrementalRebuilt = nil
            next.pendingIncrementalSequences = nil
            next.nextSequence = 1
            next.lastAcknowledgedSequence = 0
            next.lastError = nil
            guard persistCandidate(next) else {
                throw HealthHistoryCoordinatorError.persistenceFailed
            }
            return result
        } catch let error as HealthHistoryCoordinatorError {
            throw error
        } catch {
            if let transportError = error as? HealthHistoryTransportError,
               transportError == .deletionPending {
                state.deletionPending = true
            }
            await handleTransportError(error)
            throw error
        }
    }

    // MARK: Window helpers

    private func buildWindows(
        earliestDay: String,
        state: HealthHistorySyncState,
        timeZone: TimeZone,
        today: String
    ) -> [DayWindow] {
        let calendar = HealthHistoryDates.calendar(timeZone: timeZone)
        let enableDay = state.enableDay ?? today
        let previewStart = state.previewStartDay
            ?? HealthHistoryDates.dayString(
                from: HealthHistoryDates.addingDays(-(Self.previewWindowDays - 1), to: nowProvider(), timeZone: timeZone),
                timeZone: timeZone
            )
        var windows: [DayWindow] = []
        let previewEnd = max(previewStart, enableDay)
        windows.append(DayWindow(startDay: previewStart, endDay: previewEnd))
        let previewStartDate = HealthHistoryDates.parseDay(previewStart, timeZone: timeZone)
            ?? HealthHistoryDates.startOfDay(for: nowProvider(), timeZone: timeZone)
        let dayBeforePreview = HealthHistoryDates.addingDays(-1, to: previewStartDate, timeZone: timeZone)
        guard let earliestDate = HealthHistoryDates.parseDay(earliestDay, timeZone: timeZone) else {
            return windows
        }
        var cursor = dayBeforePreview
        while cursor >= earliestDate {
            let components = calendar.dateComponents([.year, .month], from: cursor)
            let monthStart = calendar.date(from: components) ?? cursor
            let nextMonth = calendar.date(byAdding: .month, value: 1, to: monthStart)
                ?? monthStart.addingTimeInterval(30 * 86_400)
            let monthEnd = HealthHistoryDates.addingDays(-1, to: nextMonth, timeZone: timeZone)
            let start = max(monthStart, earliestDate)
            let end = min(monthEnd, dayBeforePreview)
            if start <= end {
                let startDay = HealthHistoryDates.dayString(from: start, timeZone: timeZone)
                let endDay = HealthHistoryDates.dayString(from: end, timeZone: timeZone)
                windows.append(DayWindow(startDay: startDay, endDay: endDay))
            }
            cursor = HealthHistoryDates.addingDays(-1, to: monthStart, timeZone: timeZone)
            if monthStart <= earliestDate { break }
        }
        return windows
    }

    // MARK: Record slicing helpers

    private func recordsForGroup(
        _ group: HealthHistoryGroup,
        data: HealthHistoryGroupData
    ) -> [AnyHashable] {
        switch group {
        case .dailyMovement: return data.dailyMovement.map { AnyHashable($0) }
        case .workouts: return data.workouts.map { AnyHashable($0) }
        case .measurements: return data.measurements.map { AnyHashable($0) }
        case .overnightVitals: return data.overnightVitals.map { AnyHashable($0) }
        }
    }

    private func slice(
        _ records: [AnyHashable],
        group: HealthHistoryGroup,
        data: HealthHistoryGroupData
    ) -> HealthHistoryGroupData {
        dataSlice(group, data: data, range: 0..<records.count)
    }

    private func dataSlice(
        _ group: HealthHistoryGroup,
        data: HealthHistoryGroupData,
        range: Range<Int>
    ) -> HealthHistoryGroupData {
        var slice = HealthHistoryGroupData.empty()
        switch group {
        case .dailyMovement: slice.dailyMovement = Array(data.dailyMovement[range])
        case .workouts: slice.workouts = Array(data.workouts[range])
        case .measurements: slice.measurements = Array(data.measurements[range])
        case .overnightVitals: slice.overnightVitals = Array(data.overnightVitals[range])
        }
        return slice
    }

    private func writesForGroup(
        _ group: HealthHistoryGroup,
        data: HealthHistoryGroupData
    ) -> HealthHistoryBatchWrites? {
        switch group {
        case .dailyMovement:
            return data.dailyMovement.isEmpty ? nil : HealthHistoryBatchWrites(dailyMovement: data.dailyMovement)
        case .workouts:
            return data.workouts.isEmpty ? nil : HealthHistoryBatchWrites(workouts: data.workouts)
        case .measurements:
            return data.measurements.isEmpty ? nil : HealthHistoryBatchWrites(measurements: data.measurements)
        case .overnightVitals:
            return data.overnightVitals.isEmpty ? nil : HealthHistoryBatchWrites(overnightVitals: data.overnightVitals)
        }
    }

    private func append(
        group: HealthHistoryGroup,
        data: HealthHistoryGroupData,
        into target: inout HealthHistoryGroupData
    ) {
        switch group {
        case .dailyMovement: target.dailyMovement.append(contentsOf: data.dailyMovement)
        case .workouts: target.workouts.append(contentsOf: data.workouts)
        case .measurements: target.measurements.append(contentsOf: data.measurements)
        case .overnightVitals: target.overnightVitals.append(contentsOf: data.overnightVitals)
        }
    }

    private func totalRecords(_ data: HealthHistoryGroupData) -> Int {
        data.dailyMovement.count + data.workouts.count + data.measurements.count + data.overnightVitals.count
    }

    private func hasAnyWrites(_ data: HealthHistoryGroupData) -> Bool {
        totalRecords(data) > 0
    }

    private func batchWrites(from data: HealthHistoryGroupData) -> HealthHistoryBatchWrites? {
        var writes = HealthHistoryBatchWrites()
        if !data.dailyMovement.isEmpty { writes.dailyMovement = data.dailyMovement }
        if !data.workouts.isEmpty { writes.workouts = data.workouts }
        if !data.measurements.isEmpty { writes.measurements = data.measurements }
        if !data.overnightVitals.isEmpty { writes.overnightVitals = data.overnightVitals }
        return hasAnyWrites(data) ? writes : nil
    }

    private func takeRecords(
        group: HealthHistoryGroup,
        from data: inout HealthHistoryGroupData,
        limit: Int,
        into batch: inout HealthHistoryGroupData
    ) -> Int {
        guard limit > 0 else { return 0 }
        switch group {
        case .dailyMovement:
            let count = min(limit, data.dailyMovement.count)
            guard count > 0 else { return 0 }
            batch.dailyMovement.append(contentsOf: data.dailyMovement.prefix(count))
            data.dailyMovement.removeFirst(count)
            return count
        case .workouts:
            let count = min(limit, data.workouts.count)
            guard count > 0 else { return 0 }
            batch.workouts.append(contentsOf: data.workouts.prefix(count))
            data.workouts.removeFirst(count)
            return count
        case .measurements:
            let count = min(limit, data.measurements.count)
            guard count > 0 else { return 0 }
            batch.measurements.append(contentsOf: data.measurements.prefix(count))
            data.measurements.removeFirst(count)
            return count
        case .overnightVitals:
            let count = min(limit, data.overnightVitals.count)
            guard count > 0 else { return 0 }
            batch.overnightVitals.append(contentsOf: data.overnightVitals.prefix(count))
            data.overnightVitals.removeFirst(count)
            return count
        }
    }

    private func totalDeletes(_ deletes: HealthHistoryBatchDeletes) -> Int {
        (deletes.dailyMovement?.count ?? 0)
            + (deletes.workouts?.count ?? 0)
            + (deletes.measurements?.count ?? 0)
            + (deletes.overnightVitals?.count ?? 0)
    }

    private func hasAnyDeletes(_ deletes: HealthHistoryBatchDeletes) -> Bool {
        totalDeletes(deletes) > 0
    }

    private func takeDeletes(
        from deletes: inout HealthHistoryBatchDeletes,
        limit: Int,
        into batch: inout HealthHistoryBatchDeletes
    ) -> Int {
        var remaining = limit
        var taken = 0
        if remaining > 0, var daily = deletes.dailyMovement, !daily.isEmpty {
            let count = min(remaining, daily.count)
            let chunk = Array(daily.prefix(count))
            batch.dailyMovement = (batch.dailyMovement ?? []) + chunk
            daily.removeFirst(count)
            deletes.dailyMovement = daily.isEmpty ? nil : daily
            remaining -= count
            taken += count
        }
        if remaining > 0, var workouts = deletes.workouts, !workouts.isEmpty {
            let count = min(remaining, workouts.count)
            let chunk = Array(workouts.prefix(count))
            batch.workouts = (batch.workouts ?? []) + chunk
            workouts.removeFirst(count)
            deletes.workouts = workouts.isEmpty ? nil : workouts
            remaining -= count
            taken += count
        }
        if remaining > 0, var measurements = deletes.measurements, !measurements.isEmpty {
            let count = min(remaining, measurements.count)
            let chunk = Array(measurements.prefix(count))
            batch.measurements = (batch.measurements ?? []) + chunk
            measurements.removeFirst(count)
            deletes.measurements = measurements.isEmpty ? nil : measurements
            remaining -= count
            taken += count
        }
        if remaining > 0, var nights = deletes.overnightVitals, !nights.isEmpty {
            let count = min(remaining, nights.count)
            let chunk = Array(nights.prefix(count))
            batch.overnightVitals = (batch.overnightVitals ?? []) + chunk
            nights.removeFirst(count)
            deletes.overnightVitals = nights.isEmpty ? nil : nights
            remaining -= count
            taken += count
        }
        return taken
    }
}

private extension HealthHistoryGroupData {
    static func empty() -> HealthHistoryGroupData {
        HealthHistoryGroupData()
    }
}
