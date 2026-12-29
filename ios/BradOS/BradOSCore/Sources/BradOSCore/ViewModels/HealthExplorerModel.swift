import Foundation

@MainActor
@Observable
public final class HealthExplorerModel {
    public var selectedCategory: HealthCategory = .overview {
        didSet {
            guard oldValue != selectedCategory else { return }
            errorMessage = nil
        }
    }

    public var selectedRange: HealthTimeRange = .oneMonth {
        didSet {
            guard oldValue != selectedRange else { return }
            window = HealthRangeCalendar.window(
                for: selectedRange,
                endingOn: nowProvider(),
                timeZone: reportingTimeZone
            )
            clearDisplayedData()
            state = .idle
            errorMessage = nil
        }
    }

    public let pinStore: HealthPinStore

    public var pins: [HealthMetricID] {
        get { pinStore.pins }
        set {
            pinStore.setPins(newValue)
            pinPreferencesDidChange()
        }
    }

    public internal(set) var state: HealthExplorerLoadState = .idle
    public internal(set) var isLoading = false
    public internal(set) var isRefreshing = false
    public internal(set) var errorMessage: String?
    public internal(set) var historyAccessState: HealthHistoryAccessState = .unknown
    public internal(set) var historyStatus: HealthHistorySyncStatus?
    public internal(set) var reportingTimeZone: TimeZone
    public internal(set) var window: HealthRangeWindow
    public internal(set) var freshness: HealthFreshness?
    public internal(set) var overviewData: HealthOverviewData?
    public internal(set) var trainingData: HealthTrainingData?
    public internal(set) var recoveryData: HealthRecoveryData?
    public internal(set) var bodyData: HealthBodyData?
    public internal(set) var cardioData: HealthCardioData?
    public internal(set) var metricDetails: [HealthMetricID: HealthMetricDetail] = [:]
    public internal(set) var loadedCategories: Set<HealthCategory> = []

    public var availableMetrics: [HealthMetricID] {
        HealthMetricID.allCases.filter(\.isPinnable)
    }

    let scope: HealthExplorerScope
    let loader: HealthExplorerDataLoader
    let nowProvider: @Sendable () -> Date
    var dataGeneration = 0
    var loadRequestID = 0
    var activeLoadTask: Task<Void, Never>?
    var hasLoadedOnce = false
    var lastSnapshot: HealthExplorerSnapshot?

    public init(
        apiClient: any APIClientProtocol,
        scope: HealthExplorerScope? = nil,
        userDefaults: any UserDefaultsProtocol = UserDefaults.standard,
        timeZone: TimeZone? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        let resolvedScope = scope ?? HealthExplorerScope.current(userDefaults: userDefaults)
        let resolvedZone = timeZone ?? .current
        self.scope = resolvedScope
        self.pinStore = HealthPinStore(
            scope: resolvedScope,
            userDefaults: userDefaults
        )
        self.loader = HealthExplorerDataLoader(apiClient: apiClient)
        self.reportingTimeZone = resolvedZone
        self.nowProvider = now
        self.window = HealthRangeCalendar.window(
            for: .oneMonth,
            endingOn: now(),
            timeZone: resolvedZone
        )
    }

    public func load() async {
        await runLoad(isRefresh: false, metrics: nil)
    }

    public func refresh() async {
        dataGeneration &+= 1
        loader.clearCache()
        await runLoad(isRefresh: true, metrics: nil)
    }

    public func loadMetricDetail(for metric: HealthMetricID) async {
        if metricDetails[metric] != nil { return }
        await runLoad(isRefresh: false, metrics: [metric])
    }

    public func detail(for metric: HealthMetricID) -> HealthMetricDetail? {
        metricDetails[metric]
    }

    public func setPins(_ pins: [HealthMetricID]) {
        pinStore.setPins(pins)
        pinPreferencesDidChange()
    }

    public func addPin(_ metric: HealthMetricID) {
        pinStore.addPin(metric)
        pinPreferencesDidChange()
    }

    public func removePin(_ metric: HealthMetricID) {
        pinStore.removePin(metric)
        pinPreferencesDidChange()
    }

    public func togglePin(_ metric: HealthMetricID) {
        pinStore.togglePin(metric)
        pinPreferencesDidChange()
    }

    public func movePin(_ metric: HealthMetricID, to index: Int) {
        pinStore.movePin(metric, to: index)
        pinPreferencesDidChange()
    }

    public func movePin(fromOffsets: IndexSet, toOffset: Int) {
        pinStore.movePin(fromOffsets: fromOffsets, toOffset: toOffset)
        pinPreferencesDidChange()
    }

    public func resetPinsToDefaults() {
        pinStore.resetToDefaults()
        pinPreferencesDidChange()
    }

    public func resetPins() {
        resetPinsToDefaults()
    }

    func runLoad(
        isRefresh: Bool,
        metrics: Set<HealthMetricID>?
    ) async {
        loadRequestID &+= 1
        let requestID = loadRequestID
        activeLoadTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performLoad(
                requestID: requestID,
                isRefresh: isRefresh,
                metrics: metrics
            )
        }
        activeLoadTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if loadRequestID == requestID {
            activeLoadTask = nil
        }
    }

    private func performLoad(
        requestID: Int,
        isRefresh: Bool,
        metrics: Set<HealthMetricID>?
    ) async {
        let category = selectedCategory
        let range = selectedRange
        let previousState = state
        if requestID == loadRequestID {
            isLoading = true
            isRefreshing = isRefresh && hasLoadedOnce
            state = .loading
        }
        defer {
            if requestID == loadRequestID {
                isLoading = false
                isRefreshing = false
            }
        }
        do {
            let context = try await fetchContext(requestID: requestID)
            try Task.checkCancellation()
            let needs = metrics.map(HealthDataNeeds.forMetrics)
                ?? HealthDataNeeds.forCategory(category, pins: pinStore.pins)
            let snapshot = try await fetchSnapshot(needs: needs, context: context)
            try Task.checkCancellation()
            guard requestID == loadRequestID, selectedRange == range else { return }
            if hasLoadedOnce, Self.isTotalFailure(snapshot) {
                applyOutcome(snapshot: snapshot)
                return
            }
            applyContext(context)
            if let metrics {
                publish(metrics: metrics, snapshot: snapshot)
            } else if selectedCategory == category {
                lastSnapshot = snapshot
                publish(category: category, snapshot: snapshot)
            }
            hasLoadedOnce = true
            applyOutcome(snapshot: snapshot)
        } catch is CancellationError {
            if requestID == loadRequestID {
                state = previousState
            }
            return
        } catch {
            guard requestID == loadRequestID else { return }
            let message = (error as? APIError).map(Self.message(for:))
                ?? error.localizedDescription
            errorMessage = message
            state = .failed(message)
        }
    }

    private func applyContext(_ context: HealthExplorerLoadContext) {
        if context.window != window {
            clearDisplayedData()
            window = context.window
        }
        reportingTimeZone = context.window.timeZone
        historyStatus = context.status
        historyAccessState = context.accessState
        freshness = context.freshness
    }

    private func applyOutcome(snapshot: HealthExplorerSnapshot) {
        let states = Array(snapshot.sourceStates.values)
        let failureMessages = states.compactMap { state -> String? in
            if case .failed(let message) = state { return message }
            return nil
        }
        let hasContent = states.contains { state in
            switch state {
            case .available, .empty, .partial: return true
            default: return false
            }
        }
        if let firstFailure = failureMessages.first {
            errorMessage = firstFailure
            state = hasContent ? .loaded : .failed(firstFailure)
            if !hasContent {
                markOverviewFailed(firstFailure, window: snapshot.window)
            }
            return
        }
        if !states.isEmpty && states.allSatisfy({ $0 == .unavailable }) {
            errorMessage = "Health data is unavailable."
            state = .failed("Health data is unavailable.")
            markOverviewFailed("Health data is unavailable.", window: snapshot.window)
            return
        }
        errorMessage = nil
        state = .loaded
    }

    private func markOverviewFailed(_ message: String, window: HealthRangeWindow) {
        guard selectedCategory == .overview,
              let overview = overviewData,
              overview.window == window else {
            return
        }
        overviewData = HealthOverviewData(
            window: overview.window,
            pinnedMetrics: overview.pinnedMetrics,
            trainingSummary: overview.trainingSummary,
            latestActivity: overview.latestActivity,
            freshness: overview.freshness,
            coverage: overview.coverage,
            state: .failed(message),
            notes: Array(Set(overview.notes + [message])).sorted()
        )
    }

    private static func isTotalFailure(_ snapshot: HealthExplorerSnapshot) -> Bool {
        let states = Array(snapshot.sourceStates.values)
        guard !states.isEmpty else { return false }
        return states.allSatisfy { state in
            switch state {
            case .failed, .unavailable, .notEnrolled: return true
            default: return false
            }
        }
    }

    func clearDisplayedData() {
        overviewData = nil
        trainingData = nil
        recoveryData = nil
        bodyData = nil
        cardioData = nil
        metricDetails = [:]
        loadedCategories = []
        freshness = nil
        lastSnapshot = nil
    }

    func pinPreferencesDidChange() {
        guard selectedCategory == .overview, let snapshot = lastSnapshot else { return }
        let reduction = HealthExplorerMetricsReducer.reduce(
            metrics: Set(pinStore.pins),
            snapshot: snapshot
        )
        for pin in pinStore.pins where metricDetails[pin] != nil {
            if let detail = reduction.details[pin] {
                metricDetails[pin] = detail
            }
        }
        overviewData = HealthExplorerOverviewReducer.reduce(
            snapshot: snapshot,
            pins: pinStore.pins
        )
    }
}
