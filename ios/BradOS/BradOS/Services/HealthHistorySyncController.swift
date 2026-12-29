import Combine
import Foundation
import BradOSCore

/// Owns the resumable Apple Health history coordinator for the fixed
/// single-owner BradOS namespace. Network access uses the app's App Check
/// credential; each device still opts in through preview and cloud sync consent.
@MainActor
final class HealthHistorySyncController: ObservableObject {
    /// Stable internal coordinator key so reinstall/lifecycle changes do not
    /// churn the persisted single-owner namespace.
    static let coordinatorOwnerKey = "default-user"

    @Published private(set) var localState: HealthHistorySyncState
    @Published private(set) var serverStatus: HealthHistorySyncStatus?
    @Published private(set) var preview: HealthHistoryPreview?
    @Published private(set) var isSyncing = false
    @Published private(set) var isRefreshing = false
    @Published var error: String?
    @Published var serverIssue: String?
    @Published private(set) var isSyntheticQA = false

    private let healthKitManager: HealthKitManager
    private let apiClient: any HealthHistoryAPIProviding
    private let store: HealthHistoryStateStoring
    private var coordinator: HealthHistorySyncCoordinator?
    private var syncTask: Task<Void, Never>?

    init(
        healthKitManager: HealthKitManager,
        apiClient: any HealthHistoryAPIProviding = APIClient.shared,
        store: HealthHistoryStateStoring? = nil
    ) {
        self.healthKitManager = healthKitManager
        self.apiClient = apiClient
        self.store = store ?? (SyntheticQAConfiguration.isEnabled
            ? InMemoryHealthHistoryStateStoreForQA()
            : HealthHistoryFileStateStore())
        self.localState = HealthHistorySyncState(accountUid: Self.coordinatorOwnerKey)
        self.isSyntheticQA = SyntheticQAConfiguration.isEnabled
    }

    var reportingTimeZoneLabel: String {
        localState.reportingTimeZone
            ?? serverStatus?.reportingTimeZone
            ?? TimeZone.current.identifier
    }

    var syncMode: HealthHistorySyncMode {
        HealthHistoryPresentation.mode(local: localState, server: serverStatus)
    }

    var isEnabled: Bool {
        syncMode == .activeWriter
    }

    var isFreshDeviceTakeover: Bool {
        syncMode == .freshDeviceTakeover
    }

    var canLeaveScreen: Bool {
        localState.enabled
            && localState.pendingBatches.isEmpty
            && localState.pendingIncremental == nil
            && !localState.pendingWork
            && !localState.hasPendingWristTemperatureRepair
    }

    var lastError: String? {
        error ?? localState.lastError ?? serverIssue
    }

    func start() async {
        if isSyntheticQA {
            coordinator = nil
            if localState.accountUid != Self.coordinatorOwnerKey {
                localState = HealthHistorySyncState(accountUid: Self.coordinatorOwnerKey)
            }
            await refreshAll()
            return
        }
        if coordinator != nil {
            await refreshAll()
            return
        }
        preview = nil
        error = nil
        let created = HealthHistorySyncCoordinator(
            accountUid: Self.coordinatorOwnerKey,
            dataSource: healthKitManager.makeHistoryReader(),
            transport: HealthHistoryAPITransport(client: apiClient),
            store: store
        )
        coordinator = created
        localState = await created.stateSnapshot()
        await refreshAll()
        if localState.enabled {
            healthKitManager.registerHistoryObservers { [weak self] in
                await self?.handleBackgroundWake()
            }
            await healthKitManager.prepareHistoryBackgroundDelivery()
        }
    }

    func refreshAll() async {
        await refreshLocalState()
        await refreshServerStatus()
    }

    func refreshLocalState() async {
        if let coordinator {
            localState = await coordinator.stateSnapshot()
        }
    }

    func refreshServerStatus() async {
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let status = try await apiClient.getHealthHistoryStatus()
            serverStatus = status
            serverIssue = status.configured ? nil : "Apple Health history is not configured on this server. Legacy sync remains available."
            if let coordinator {
                await coordinator.noteServerGeneration(status.generation)
                await refreshLocalState()
            }
        } catch let apiError as APIError {
            switch apiError.code {
            case .healthSyncNotConfigured:
                serverStatus = nil
                serverIssue = "Apple Health history is not configured on this server. Legacy sync remains available."
            case .forbidden:
                serverIssue = "Apple Health history request was not authorized by App Check."
            default:
                if serverStatus == nil {
                    serverIssue = apiError.localizedDescription
                }
            }
        } catch {
            if serverStatus == nil {
                serverIssue = error.localizedDescription
            }
        }
    }

    func requestAuthorizationAndPreview() async {
        error = nil
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            if isSyntheticQA {
                preview = Self.syntheticPreview()
                return
            }
            _ = try await healthKitManager.requestHistoryAuthorization()
            guard let coordinator else {
                error = "Apple Health history sync is not ready on this device."
                return
            }
            preview = try await coordinator.preparePreview()
            await refreshLocalState()
        } catch let apiError as APIError {
            error = apiError.localizedDescription
        } catch let transportError as HealthHistoryTransportError {
            error = transportError.localizedDescription
        } catch {
            self.error = error.localizedDescription
        }
    }

    func enableAndImport() async {
        guard preview != nil else {
            error = "Review the preview before enabling Apple Health import"
            return
        }
        if isSyntheticQA {
            error = nil
            var state = localState
            state.enrolled = true
            state.enabled = true
            state.generation = max(
                state.generation,
                (serverStatus?.generation ?? 0) + 1
            )
            state.reportingTimeZone = serverStatus?.reportingTimeZone
            localState = state
            return
        }
        guard let coordinator else {
            error = "Apple Health history sync is not ready on this device."
            return
        }
        let span = Telemetry.startSpan(TelemetrySpanDescriptor(
            name: .iosHealthSync,
            kind: .internal,
            attributes: TelemetryAttributes(operation: .sync, target: .api, source: .healthkit)
        ))
        isSyncing = true
        error = nil
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await coordinator.enableCloudSync(previewConfirmed: true)
                await self.healthKitManager.prepareHistoryBackgroundDelivery()
                self.healthKitManager.registerHistoryObservers { [weak self] in
                    await self?.handleBackgroundWake()
                }
            } catch let transportError as HealthHistoryTransportError {
                self.error = transportError.localizedDescription
            } catch {
                self.error = error.localizedDescription
            }
            await self.refreshAll()
            self.isSyncing = false
        }
        syncTask = task
        await task.value
        finishHistorySyncTelemetry(span: span)
    }

    func reenroll() async {
        guard let coordinator else { return }
        isSyncing = true
        error = nil
        do {
            _ = try await coordinator.reenrollAsWriter()
            await refreshAll()
        } catch {
            self.error = error.localizedDescription
        }
        isSyncing = false
    }

    func syncNow() async {
        guard let coordinator else { return }
        let span = Telemetry.startSpan(TelemetrySpanDescriptor(
            name: .iosHealthSync,
            kind: .internal,
            attributes: TelemetryAttributes(operation: .sync, target: .api, source: .healthkit)
        ))
        isSyncing = true
        error = nil
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await coordinator.syncNow()
            await self.refreshAll()
            self.isSyncing = false
        }
        syncTask = task
        await task.value
        finishHistorySyncTelemetry(span: span)
    }

    func handleBackgroundWake() async {
        guard let coordinator else { return }
        let span = Telemetry.startSpan(TelemetrySpanDescriptor(
            name: .iosHealthSync,
            kind: .internal,
            attributes: TelemetryAttributes(operation: .sync, target: .api, source: .healthkit)
        ))
        await coordinator.handleBackgroundWake()
        await refreshAll()
        finishHistorySyncTelemetry(span: span)
    }

    private func finishHistorySyncTelemetry(span: TelemetrySpanHandle) {
        let hasError = error != nil || localState.lastError != nil
        let outcome: TelemetryOutcome = hasError ? .error : .success
        let errorType: TelemetryErrorCategory? = hasError ? .network : nil
        let attributes = TelemetryAttributes(
            operation: .sync,
            outcome: outcome,
            errorType: errorType,
            target: .api,
            source: .healthkit
        )
        Telemetry.recordEvent(.iosHealthSyncCompleted, attributes: attributes, traceContext: span.traceContext)
        Telemetry.count(.bradIosHealthSync, attributes: attributes)
        span.setAttributes(TelemetryAttributes(outcome: outcome, errorType: errorType))
        span.setOutcome(outcome, errorCategory: errorType)
        span.end()
    }

    func resumeIfNeeded() async {
        guard let coordinator else {
            if isSyntheticQA { await refreshServerStatus() }
            return
        }
        await coordinator.resumeIfNeeded()
        await refreshAll()
    }

    func disconnect(keepImportedData: Bool) async {
        guard let coordinator else { return }
        isSyncing = true
        error = nil
        do {
            if keepImportedData {
                let status = try await coordinator.disconnect()
                serverStatus = status
            } else {
                let result = try await coordinator.deleteImportedData()
                serverStatus = result.status
                if result.deletionPending {
                    error = "Removal is pending. Retry removal to finish."
                }
            }
            await refreshAll()
        } catch {
            self.error = error.localizedDescription
            await refreshLocalState()
        }
        isSyncing = false
    }

    func retryDeletion() async {
        guard let coordinator else { return }
        isSyncing = true
        error = nil
        do {
            let result = try await coordinator.retryDeletion()
            serverStatus = result.status
            if result.deletionPending {
                error = "Removal is still pending. Try again later."
            }
            await refreshAll()
        } catch {
            self.error = error.localizedDescription
        }
        isSyncing = false
    }

    private static func syntheticPreview() -> HealthHistoryPreview {
        let calendar = Calendar.current
        let today = Date()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let end = formatter.string(from: today)
        let startDate = calendar.date(byAdding: .day, value: -29, to: today) ?? today
        let start = formatter.string(from: startDate)
        return HealthHistoryPreview(
            generatedAt: HealthHistoryDates.instantString(from: today),
            reportingTimeZone: TimeZone.current.identifier,
            windowDays: 30,
            groups: [
                .init(group: .dailyMovement, availability: .full, sampleCount: 30, bucketCount: 30, dateStart: start, dateEnd: end),
                .init(group: .workouts, availability: .full, sampleCount: 4, bucketCount: 4, dateStart: start, dateEnd: end),
                .init(group: .measurements, availability: .partial, sampleCount: 4, bucketCount: 4, dateStart: start, dateEnd: end),
                .init(group: .overnightVitals, availability: .partial, sampleCount: 26, bucketCount: 14, dateStart: start, dateEnd: end),
            ]
        )
    }
}
