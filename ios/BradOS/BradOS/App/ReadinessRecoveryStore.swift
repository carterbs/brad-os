import BradOSCore
import Combine
import Foundation

struct ReadinessRecoveryLoadResult: Equatable {
    let recovery: RecoveryData?
    let status: HealthDataLoadStatus

    var needsPlaceholder: Bool {
        recovery == nil && (status == .idle || status == .loading)
    }
}

@MainActor
enum ReadinessRecoveryLoader {
    static func load(
        previousRecovery: RecoveryData?,
        synchronize: @MainActor () async -> Void,
        fetch: @MainActor () async throws -> RecoveryData?
    ) async -> ReadinessRecoveryLoadResult {
        await synchronize()

        do {
            try Task.checkCancellation()
            let recovery = try await fetch()
            return ReadinessRecoveryLoadResult(
                recovery: recovery,
                status: recovery == nil ? .empty : .loaded
            )
        } catch let error as APIError where error.isNotFoundError {
            return ReadinessRecoveryLoadResult(recovery: nil, status: .empty)
        } catch {
            if !Task.isCancelled {
                DebugLogger.error("Failed to load recovery from API", attributes: ["source": "ReadinessCard"])
            }
            return ReadinessRecoveryLoadResult(recovery: previousRecovery, status: .failed)
        }
    }
}

/// The Today panel and Watch glance share one scoped, in-memory read of today's snapshot.
/// HealthKit writes run separately. A successful upload invalidates even a cached empty read.
@MainActor
final class ReadinessRecoveryStore: ObservableObject {
    static let shared: ReadinessRecoveryStore = {
        let store = ReadinessRecoveryStore {
            try await DefaultAPIClient.concrete.getLatestRecovery()?.toRecoveryData()
        }
        store.observeChanges()
        return store
    }()

    @Published private(set) var result = ReadinessRecoveryLoadResult(recovery: nil, status: .idle)
    @Published private(set) var revision = 0

    private let now: () -> Date
    private let fetch: @MainActor () async throws -> RecoveryData?
    private var readAt: Date?
    private var flight: Task<ReadinessRecoveryLoadResult, Never>?
    private var observers: Set<AnyCancellable> = []

    init(
        now: @escaping () -> Date = Date.init,
        fetch: @escaping @MainActor () async throws -> RecoveryData?
    ) {
        self.now = now
        self.fetch = fetch
    }

    private func observeChanges() {
        let notifications = NotificationCenter.default
        notifications.publisher(for: .healthRecoveryDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.invalidate() }
            .store(in: &observers)
        notifications.publisher(for: MealPlanCacheService.scopeDidChangeNotification)
            .merge(with: notifications.publisher(for: .NSCalendarDayChanged))
            .merge(with: notifications.publisher(for: .NSSystemTimeZoneDidChange))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.invalidate(clear: true) }
            .store(in: &observers)
    }

    func invalidate(clear: Bool = false) {
        flight?.cancel()
        flight = nil
        readAt = nil
        if clear || result.recovery == nil {
            result = ReadinessRecoveryLoadResult(recovery: nil, status: .idle)
        }
        revision &+= 1
    }

    @discardableResult
    func latest(synchronize: @escaping @MainActor () async -> Void = {}) async -> RecoveryData? {
        let date = now()
        if let readAt, Calendar.current.isDate(date, inSameDayAs: readAt),
           (0..<CacheTTL.medium).contains(date.timeIntervalSince(readAt)) {
            return result.recovery
        }
        let generation = revision
        if let flight {
            let value = await flight.value
            return generation == revision ? value.recovery : nil
        }

        let previous = result.recovery.flatMap { Calendar.current.isDate($0.date, inSameDayAs: date) ? $0 : nil }
        result = ReadinessRecoveryLoadResult(recovery: previous, status: .loading)
        let task = Task { [fetch, now] in
            await ReadinessRecoveryLoader.load(previousRecovery: previous, synchronize: synchronize) {
                guard let recovery = try await fetch(),
                      Calendar.current.isDate(recovery.date, inSameDayAs: now()) else { return nil }
                return recovery
            }
        }
        flight = task
        let value = await task.value
        guard generation == revision else { return nil }
        flight = nil
        result = value
        readAt = value.status == .failed ? nil : date
        return value.recovery
    }
}
