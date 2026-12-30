import BradOSCore
import Foundation
import WatchConnectivity

/// The Watch hands answers to the phone even when the API is unreachable.
@MainActor
final class MorningRatingRelay {
    private let defaults: UserDefaults
    private var flushing = false
    private let sentKey = MorningPrompt.key + ".sent"

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func send(_ prompt: MorningPrompt, via session: (any WatchWorkoutSession)?) {
        guard prompt.date != defaults.string(forKey: sentKey),
              let data = try? JSONEncoder().encode(prompt) else { return }
        defaults.set(data, forKey: MorningPrompt.key)
        sendPending(via: session)
    }

    func sendPending(via session: (any WatchWorkoutSession)?, now: Date = Date()) {
        guard let session, session.activationState == .activated, session.isPaired, session.isWatchAppInstalled,
              let data = defaults.data(forKey: MorningPrompt.key),
              let prompt = try? JSONDecoder().decode(MorningPrompt.self, from: data),
              prompt.isCurrent(at: now), prompt.date != defaults.string(forKey: sentKey) else { return }
        session.queueWorkoutCommand([MorningPrompt.key: data])
        defaults.set(prompt.date, forKey: sentKey)
    }

    func transferFinished(_ data: Data, failed: Bool) {
        guard data == defaults.data(forKey: MorningPrompt.key) else { return }
        if failed {
            defaults.removeObject(forKey: sentKey)
        } else {
            defaults.removeObject(forKey: MorningPrompt.key)
        }
    }

    private var pending: [String: Data] {
        get { defaults.dictionary(forKey: MorningRating.key) as? [String: Data] ?? [:] }
        set { defaults.set(newValue, forKey: MorningRating.key) }
    }

    func accept(_ data: Data) {
        guard let answer = try? JSONDecoder().decode(MorningRating.self, from: data) else { return }
        pending[answer.date] = data
    }

    func flush(upload: (MorningRating) async throws -> Void = { answer in
        try await APIClient.shared.saveMorningRating(answer)
    }) async {
        guard !flushing else { return }
        flushing = true
        defer { flushing = false }
        var attempted = Set<String>()
        while let (date, data) = pending.first(where: { !attempted.contains($0.key) }) {
            attempted.insert(date)
            guard let answer = try? JSONDecoder().decode(MorningRating.self, from: data) else { continue }
            do {
                try await upload(answer)
                if pending[date] == data { pending.removeValue(forKey: date) }
            } catch {
                // Retain offline answers for the next foreground or HealthKit wake.
                continue
            }
        }
    }
}

extension APIClient {
    func saveMorningRating(_ answer: MorningRating) async throws {
        struct Receipt: Decodable { let synced: Bool }
        let result: Receipt = try await post("/health-sync/recovery/ratings", body: answer)
        guard result.synced else { throw URLError(.badServerResponse) }
    }
}

extension WatchWorkoutController {
    nonisolated func session(
        _ session: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer, error: Error?
    ) {
        guard let data = userInfoTransfer.userInfo[MorningPrompt.key] as? Data else { return }
        Task { @MainActor in
            morningRatings.transferFinished(data, failed: error != nil)
        }
    }
}
