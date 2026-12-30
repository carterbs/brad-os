import Foundation
import UserNotifications
import WatchConnectivity

@MainActor
final class WatchMorningCheckIn: NSObject, ObservableObject {
    static let shared = WatchMorningCheckIn()
    private let defaults: UserDefaults
    private let answeredKey = "morningAnswered.v1"
    private let notifiedKey = MorningPrompt.key + ".notified"
    private let requestID = "brados.morning"
    private var scheduling = false
    private var presentedDate: String?
    @Published var presented = false
    @Published private(set) var answered: String?
    @Published private(set) var pending: [MorningRating] {
        didSet { defaults.set(try? JSONEncoder().encode(pending), forKey: MorningRating.key) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        answered = defaults.string(forKey: answeredKey)
        pending = defaults.data(forKey: MorningRating.key).flatMap {
            try? JSONDecoder().decode([MorningRating].self, from: $0)
        } ?? []
        super.init()
    }

    // WCSession dispatches user info asynchronously on a background launch.
    func waitForDelivery() async {
        let session = WCSession.default
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !Task.isCancelled && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
            if session.activationState == .activated && !session.hasContentPending && !scheduling { return }
        }
    }

    static var isPreviewingSurvey: Bool {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.arguments.contains("-MorningCheckIn")
        #else
        false
        #endif
    }

    func activate() async {
        if Self.isPreviewingSurvey {
            open()
            return
        }
        let center = UNUserNotificationCenter.current()
        if await center.notificationSettings().authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
        if let data = defaults.data(forKey: MorningPrompt.key) {
            await receive(data)
        }
        flush(session: WCSession.default)
    }

    func receive(
        _ data: Data, at now: Date = Date(),
        schedule: ((UNNotificationRequest) async throws -> Void)? = nil
    ) async {
        guard let prompt = try? JSONDecoder().decode(MorningPrompt.self, from: data),
              prompt.isCurrent(at: now), prompt.date != answered,
              defaults.string(forKey: notifiedKey) != prompt.date, !scheduling else { return }
        defaults.set(data, forKey: MorningPrompt.key)
        scheduling = true
        defer { scheduling = false }
        let content = UNMutableNotificationContent()
        content.title = "How do you feel?"
        content.body = "Tap to rate your recovery this morning."
        content.sound = .default
        content.userInfo = [MorningPrompt.key: prompt.date]
        let delay = max(1, prompt.wake.addingTimeInterval(600).timeIntervalSince(now))
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
        let request = UNNotificationRequest(identifier: requestID, content: content, trigger: trigger)
        do {
            if let schedule {
                try await schedule(request)
            } else {
                let center = UNUserNotificationCenter.current()
                guard await center.notificationSettings().authorizationStatus == .authorized else { return }
                try await center.add(request)
            }
            defaults.set(prompt.date, forKey: notifiedKey)
        } catch {
            // Retry on foreground if the system could not enqueue the alert.
            return
        }
    }

    func open(at now: Date = Date()) {
        let day = MorningPrompt.day(now)
        guard day != answered else { return }
        presentedDate = day
        presented = true
    }

    func answer(_ level: MorningRating.Level, at now: Date = Date(), session: WCSession?) {
        defer { presented = false }
        let date = MorningPrompt.day(now)
        guard presentedDate == date, date != answered else { return }
        let prompt = defaults.data(forKey: MorningPrompt.key).flatMap {
            try? JSONDecoder().decode(MorningPrompt.self, from: $0)
        }
        let answer = MorningRating(date: date, rating: level, answeredAt: ISO8601DateFormatter().string(from: now),
                                   morningScore: prompt?.date == date ? prompt?.score : nil)
        pending.append(answer)
        answered = date
        defaults.set(date, forKey: answeredKey)
        defaults.removeObject(forKey: MorningPrompt.key)
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [requestID])
        center.removeDeliveredNotifications(withIdentifiers: [requestID])
        flush(session: session)
    }

    func flush(session: WCSession?) {
        guard let session, session.activationState == .activated else { return }
        let queued = session.outstandingUserInfoTransfers.compactMap { $0.userInfo[MorningRating.key] as? Data }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for answer in pending {
            guard let data = try? encoder.encode(answer), !queued.contains(data) else { continue }
            let span = Telemetry.startSpan(TelemetrySpanDescriptor(
                name: .watchConnectivity, kind: .internal,
                attributes: TelemetryAttributes(operation: .enqueue, target: .iphone, source: .watch)
            ))
            session.transferUserInfo([MorningRating.key: data])
            span.setOutcome(.queued)
            span.end()
        }
    }

    func delivered(_ data: Data) {
        guard let answer = try? JSONDecoder().decode(MorningRating.self, from: data) else { return }
        pending.removeAll { $0 == answer }
    }
}

extension WatchMorningCheckIn: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard let date = response.notification.request.content.userInfo[MorningPrompt.key] as? String,
              date == MorningPrompt.day(Date()) else { return }
        await open()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
