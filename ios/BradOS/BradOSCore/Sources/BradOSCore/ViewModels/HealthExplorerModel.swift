import Foundation
import Combine

public extension Notification.Name {
    static let healthHistoryAccessDidChange = Notification.Name("BradOS.healthHistoryAccessDidChange")
    static let healthExplorerDataDidChange = Notification.Name("BradOS.healthExplorerDataDidChange")
}

@MainActor
@Observable
public final class HealthExplorerModel {
    public var selectedCategory: HealthCategory = .overview {
        didSet {
            guard oldValue != selectedCategory else { return }
            cancelLoad()
            state = loadedCategories.contains(selectedCategory) ? .loaded : .idle
            errorMessage = nil
        }
    }

    public var selectedRange: HealthTimeRange = .oneMonth {
        didSet {
            guard oldValue != selectedRange else { return }
            cancelLoad()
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
    let fallbackTimeZone: TimeZone?
    let nowProvider: @Sendable () -> Date
    var dataGeneration = 0
    var loadRequestID = 0
    var activeLoadTask: Task<Void, Never>?
    var hasLoadedOnce = false
    var loadedMetrics: Set<HealthMetricID> = []
    private var resumeAfterWrite: ContinuousClock.Instant?
    private var cacheStartedAt: Date?
    private static let cacheLifetime: TimeInterval = 300
    private var stateBeforeLoad: HealthExplorerLoadState = .idle
    public private(set) var sourceRevision = 0
    @ObservationIgnored private var sourceChanges: AnyCancellable?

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
        self.fallbackTimeZone = timeZone
        self.reportingTimeZone = resolvedZone
        self.nowProvider = now
        self.window = HealthRangeCalendar.window(
            for: .oneMonth,
            endingOn: now(),
            timeZone: resolvedZone
        )
        let center = NotificationCenter.default
        sourceChanges = center.publisher(for: .healthExplorerDataDidChange)
            .merge(with: center.publisher(for: .healthHistoryAccessDidChange))
            .receive(on: DispatchQueue.main)
            .filter { ($0.object as AnyObject?) === (apiClient as AnyObject) }
            .sink { [weak self] note in
                guard let self else { return }
                let accessChanged = note.name == .healthHistoryAccessDidChange
                // One HealthKit sync may commit many pages in quick succession.
                self.resumeAfterWrite = accessChanged ? nil : .now.advanced(by: .milliseconds(250))
                self.invalidateSources(accessChanged: accessChanged)
            }
    }

    public func load() async {
        guard !Task.isCancelled else { return }
        checkCacheWindow()
        if loadedCategories.contains(selectedCategory) {
            state = .loaded
            errorMessage = nil
            return
        }
        await runLoad(isRefresh: hasLoadedOnce, metrics: nil)
    }

    public func refresh() async {
        guard !Task.isCancelled else { return }
        resumeAfterWrite = nil
        clearSourceCache(includingResponses: true)
        checkCacheWindow()
        await runLoad(isRefresh: true, metrics: nil)
    }

    public func loadMetricDetail(for metric: HealthMetricID) async {
        guard !Task.isCancelled else { return }
        checkCacheWindow()
        if loadedMetrics.contains(metric) { return }
        if let activeLoadTask, !activeLoadTask.isCancelled {
            let requestID = loadRequestID
            await activeLoadTask.value
            guard !Task.isCancelled, requestID == loadRequestID, !loadedMetrics.contains(metric) else { return }
        }
        await runLoad(isRefresh: false, metrics: [metric])
    }

    /// Stop waiting immediately. Some providers only notice cancellation after returning.
    public func cancelLoad() {
        guard let activeLoadTask else { return }
        loadRequestID &+= 1
        activeLoadTask.cancel()
        self.activeLoadTask = nil
        if isLoading { state = stateBeforeLoad }
        isLoading = false
        isRefreshing = false
    }

    /// A successful write makes the next visit refresh. Remove data immediately on access changes.
    public func invalidateSources(accessChanged: Bool) {
        cancelLoad()
        clearSourceCache()
        if accessChanged {
            clearDisplayedData()
            historyStatus = nil
            historyAccessState = .unknown
            errorMessage = nil
            state = .idle
        }
        sourceRevision &+= 1
    }

    private func clearSourceCache(includingResponses: Bool = false) {
        dataGeneration &+= 1
        loader.clearCache(includingResponses: includingResponses)
        loadedCategories = []
        loadedMetrics = []
        cacheStartedAt = nil
    }

    private func checkCacheWindow() {
        let now = nowProvider()
        let localZone = fallbackTimeZone ?? .current
        let changedZone = historyStatus?.reportingTimeZone == nil && localZone.identifier != reportingTimeZone.identifier
        if changedZone { reportingTimeZone = localZone }
        let calendar = HealthHistoryDates.calendar(timeZone: reportingTimeZone)
        if changedZone || !calendar.isDate(now, inSameDayAs: window.reportingDate) {
            clearSourceCache(includingResponses: true)
            clearDisplayedData()
            window = HealthRangeCalendar.window(for: selectedRange, endingOn: now, timeZone: reportingTimeZone)
            state = .idle
            errorMessage = nil
        }
        if let cacheStartedAt, !(0..<Self.cacheLifetime).contains(now.timeIntervalSince(cacheStartedAt)) {
            clearSourceCache(includingResponses: true)
        }
        if cacheStartedAt == nil { cacheStartedAt = now }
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
        cancelLoad()
        loadRequestID &+= 1
        let requestID = loadRequestID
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
        } onCancel: { [weak self] in
            task.cancel()
            Task { @MainActor in
                guard let self, self.loadRequestID == requestID else { return }
                self.cancelLoad()
            }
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
        guard requestID == loadRequestID, !Task.isCancelled else { return }
        stateBeforeLoad = state
        isLoading = true
        isRefreshing = isRefresh && hasLoadedOnce
        state = .loading
        defer {
            if requestID == loadRequestID {
                isLoading = false
                isRefreshing = false
            }
        }
        do {
            try await prepareAndPublish(requestID: requestID, metrics: metrics)
        } catch is CancellationError {
            if requestID == loadRequestID {
                state = stateBeforeLoad
            }
            return
        } catch {
            guard requestID == loadRequestID else { return }
            if Task.isCancelled {
                state = stateBeforeLoad
                return
            }
            let message = (error as? APIError).map(Self.message(for:))
                ?? error.localizedDescription
            errorMessage = message
            state = .failed(message)
        }
    }

    private func prepareAndPublish(requestID: Int, metrics: Set<HealthMetricID>?) async throws {
        let category = selectedCategory
        let range = selectedRange
        let pins = pinStore.pins
        if let resumeAfterWrite, resumeAfterWrite > .now {
            try await Task.sleep(until: resumeAfterWrite, clock: .continuous)
        }
        try Task.checkCancellation()
        let context = try await fetchContext(requestID: requestID)
        try Task.checkCancellation()
        discardIncompatibleData(for: context)
        let needs = metrics.map(HealthDataNeeds.forMetrics)
            ?? HealthDataNeeds.forCategory(category, pins: pins)
        let snapshot = try await fetchSnapshot(needs: needs, context: context)
        try Task.checkCancellation()
        guard requestID == loadRequestID, selectedRange == range else { return }
        if hasLoadedOnce, Self.isTotalFailure(snapshot) {
            applyOutcome(snapshot: snapshot)
            return
        }
        let result = try await HealthExplorerPresentation.prepare(
            category: category, pins: pins, metrics: metrics, snapshot: snapshot
        )
        try Task.checkCancellation()
        guard requestID == loadRequestID, selectedRange == range, selectedCategory == category else { return }
        applyContext(context)
        publish(result, snapshot: snapshot)
        hasLoadedOnce = true
        applyOutcome(snapshot: snapshot)
        guard state == .loaded, errorMessage == nil, snapshot.notes.isEmpty else { return }
        if case .failed = snapshot.trainingCalendarState { return }
        if let metrics {
            loadedMetrics.formUnion(metrics)
        } else {
            loadedCategories.insert(category)
            loadedMetrics.formUnion(category == .overview ? pins : category.metrics)
        }
    }

    private func discardIncompatibleData(for context: HealthExplorerLoadContext) {
        let changedWindow = context.window.current != window.current
            || context.window.timeZoneIdentifier != window.timeZoneIdentifier
        let changedAccess: Bool
        switch context.accessState {
        case .unknown, .failed:
            changedAccess = false
        default:
            changedAccess = historyAccessState != context.accessState
                || historyStatus?.generation != context.status?.generation
        }
        guard changedWindow || (hasLoadedOnce && changedAccess) else { return }
        clearDisplayedData()
        isRefreshing = false
        stateBeforeLoad = .idle
        errorMessage = nil
        applyContext(context)
    }

    private func applyContext(_ context: HealthExplorerLoadContext) {
        window = context.window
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
              overview.window.current == window.current,
              overview.window.timeZoneIdentifier == window.timeZoneIdentifier else {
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
        loadedMetrics = []
        loadedCategories = []
        freshness = nil
        hasLoadedOnce = false
    }

    func pinPreferencesDidChange() {
        loadedCategories.remove(.overview)
        if selectedCategory == .overview { cancelLoad() }
    }
}
