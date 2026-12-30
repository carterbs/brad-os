import SwiftUI

enum TodayUXContent: Hashable {
    case recovery, workout, plannedRide, completedActivity, training, meals, vacation
}

struct LaunchUXSample: Encodable {
    let metric: TelemetryMetricName
    let milliseconds: Double
    let outcome: TelemetryOutcome
}

@MainActor
@Observable
final class LaunchUXRecorder {
    private(set) var samples: [LaunchUXSample] = []
    private let start: ContinuousClock.Instant
    private let publish: (LaunchUXSample) -> Void
    private var seenContent: Set<TodayUXContent> = []
    private var lastDataTime: ContinuousClock.Instant?
    private var didMarkUsable = false
    private var didSettleToday = false

    var isMeasuringToday: Bool { !didSettleToday }

    init(
        start: ContinuousClock.Instant,
        publish: @escaping (LaunchUXSample) -> Void = { sample in
            Telemetry.recordDuration(
                sample.metric,
                durationMs: sample.milliseconds,
                attributes: TelemetryAttributes(
                    operation: .launch, outcome: sample.outcome, target: .iphone, source: .ios
                )
            )
        }
    ) {
        self.start = start
        self.publish = publish
    }

    func markUsable(hasMainTabs: Bool = true, at now: ContinuousClock.Instant = .now) {
        guard !didMarkUsable else { return }
        didMarkUsable = true
        if hasMainTabs { record(.bradIosLaunchUsable, at: now) }
    }

    func updateToday(
        content: Set<TodayUXContent>,
        outcome: TelemetryOutcome? = nil,
        at now: ContinuousClock.Instant = .now
    ) {
        guard !didSettleToday else { return }

        if !content.isSubset(of: seenContent) {
            if seenContent.isEmpty { record(.bradIosTodayFirstData, at: now) }
            seenContent.formUnion(content)
            lastDataTime = now
        }

        guard let outcome else { return }
        if let lastDataTime {
            record(.bradIosTodayLastData, at: lastDataTime, outcome: outcome)
        }
        finishToday(at: now, outcome: outcome)
    }

    func abandonToday(at now: ContinuousClock.Instant = .now) {
        guard !didSettleToday else { return }
        finishToday(at: now, outcome: .cancelled)
    }

    func skipToday() {
        didSettleToday = true
    }

    func didEnterBackground() {
        // SwiftUI can report an initial background phase before mounting the window.
        if didMarkUsable { abandonToday() }
    }

    private func finishToday(at now: ContinuousClock.Instant, outcome: TelemetryOutcome) {
        didSettleToday = true
        record(.bradIosTodaySettled, at: now, outcome: outcome)
    }

    private func record(
        _ metric: TelemetryMetricName,
        at instant: ContinuousClock.Instant,
        outcome: TelemetryOutcome = .success
    ) {
        let elapsed = start.duration(to: instant).components
        let sample = LaunchUXSample(
            metric: metric,
            milliseconds: Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15,
            outcome: outcome
        )
        samples.append(sample)
        publish(sample)
    }
}

private struct LaunchUXRecorderKey: EnvironmentKey {
    static let defaultValue: LaunchUXRecorder? = nil
}

extension EnvironmentValues {
    var launchUXRecorder: LaunchUXRecorder? {
        get { self[LaunchUXRecorderKey.self] }
        set { self[LaunchUXRecorderKey.self] = newValue }
    }
}
