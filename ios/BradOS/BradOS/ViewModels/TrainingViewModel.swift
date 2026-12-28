import Foundation
import Combine

@MainActor
final class TrainingViewModel: ObservableObject {
    @Published private(set) var summary: TrainingSummary?
    @Published private(set) var history: TrainingCalendar?
    @Published private(set) var failed = false
    @Published private(set) var loading = false
    private let dates = TrainingDates()
    private var request = UUID()

    func refreshSummary() async {
        let token = begin()
        defer { if token == request { loading = false } }
        do {
            let latest = try await APIClient.shared.trainingSummary()
            if token == request && !Task.isCancelled { summary = latest }
        } catch {
            if token == request && !Task.isCancelled { failed = true }
        }
    }

    func load(range: TrainingRange, anchor: Date?) async {
        let token = begin()
        defer { if token == request { loading = false } }
        do {
            let center: Date
            if let anchor {
                center = anchor
            } else {
                let latest = try await APIClient.shared.trainingSummary()
                try Task.checkCancellation()
                guard token == request else { return }
                summary = latest
                center = dates.parse(latest.today) ?? Date()
            }
            let result = try await APIClient.shared.trainingCalendar(
                from: dates.key(dates.start(center, range)),
                to: dates.key(dates.end(center, range))
            )
            guard token == request && !Task.isCancelled else { return }
            history = result
            summary = result.summary
        } catch {
            if token == request && !Task.isCancelled { failed = true }
        }
    }

    private func begin() -> UUID {
        request = UUID()
        loading = true
        failed = false
        return request
    }
}
