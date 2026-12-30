#if DEBUG && targetEnvironment(simulator)
import SwiftUI
import BradOSCore

enum TabUXScenario {
    static let isEnabled = SyntheticQAConfiguration.isEnabled
        && ProcessInfo.processInfo.arguments.contains("-reportTabUX")

    static func healthFixture(for path: String) -> (any Encodable)? {
        switch path {
        case "/health-sync/recovery": return recovery()
        case "/health-sync/baseline":
            return HealthRecoveryBaseline(hrvMedian: 35, hrvStdDev: 4, rhrMedian: 57, sampleCount: 30)
        case "/health-sync/rhr": return RHRHistoryEntry.mockEntries
        case "/health-sync/hrv": return HRVHistoryEntry.mockEntries
        case "/health-sync/sleep": return SleepHistoryEntry.mockEntries
        case "/training/consistency": return training.summary
        case "/training/calendar": return training
        case "/cycling/vo2max":
            let record = HealthCyclingVO2MaxRecord(id: "synthetic-vo2", date: training.summary.today, value: 46)
            return ["history": [record]]
        default: return nil
        }
    }

    // The ordinary synthetic calendar uses legacy entries without Health's required adherence field.
    private static let training: HealthTrainingCalendar = {
        let today = Date()
        let zone = TimeZone.current
        let summary = HealthTrainingSummary(
            today: HealthHistoryDates.dayString(from: today, timeZone: zone),
            timeZone: zone.identifier, current: 8, best: 14, completed: 8, resolved: 8,
            pending: 0, percent: 100, todayCredit: 1
        )
        let entries = (0..<8).map { offset -> HealthTrainingEntry in
            let date = Calendar.current.date(byAdding: .day, value: -offset * 2, to: today) ?? today
            let day = HealthHistoryDates.dayString(from: date, timeZone: zone)
            let lift = offset.isMultiple(of: 2)
            return HealthTrainingEntry(
                id: "synthetic-training-\(offset)", date: day, time: date, minutes: 45,
                name: lift ? "Full body" : "Tempo ride", kind: lift ? .lift : .ride,
                status: .completed, reason: "Completed", credit: 1, scheduledDate: day, adherence: .completed
            )
        }
        return HealthTrainingCalendar(summary: summary, entries: entries)
    }()

    private static func recovery() -> RecoverySyncData {
        RecoverySyncData(
            date: HealthHistoryDates.dayString(from: Date(), timeZone: .current),
            hrvMs: 45, hrvVsBaseline: 5, rhrBpm: 55, rhrVsBaseline: -1,
            sleepHours: 8, sleepEfficiency: 95, deepSleepPercent: 20,
            score: 85, state: "ready", source: "healthkit"
        )
    }
}

struct TabUXRecoveryLayout: Equatable, Encodable {
    let width: CGFloat
    let height: CGFloat
    let isLoaded: Bool
}

/// Synthetic fixture counters and timing only. Nothing is sent to the telemetry backend.
@MainActor
@Observable
final class TabUXRecorder {
    static let shared = TabUXRecorder()

    private struct Sample: Encodable {
        let tab: String
        let milliseconds: Double
        let activationMilliseconds: Double
    }

    private struct Report: Encodable {
        var samples: [Sample] = []
        var didShowLoadingMeals = false
        var emptyMealsAppearances = 0
        var gaps: [String] = []
        var reads: [String: Int] = [:]
        var recoveryLayouts: [TabUXRecoveryLayout] = []
    }

    private var report = Report()
    private var pending: (tab: String, start: ContinuousClock.Instant)?
    private var activation: ContinuousClock.Instant?
    private var displayLink: CADisplayLink?
    @ObservationIgnored private var lastTick: ContinuousClock.Instant?

    var diagnosticValue: String {
        guard let data = try? JSONEncoder().encode(report) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    func begin(_ tab: String) {
        guard TabUXScenario.isEnabled else { return }
        pending = (tab, .now)
        activation = nil
        guard displayLink == nil else { return }
        // Stay active between taps to catch stalls before the next action can run.
        lastTick = .now
        let link = CADisplayLink(target: self, selector: #selector(displayTick))
        displayLink = link
        link.add(to: .main, forMode: .common)
    }

    func activated(_ tab: String) {
        if pending?.tab == tab, activation == nil { activation = .now }
    }

    @objc private func displayTick() {
        let now = ContinuousClock.now
        if let lastTick, lastTick.duration(to: now) > .milliseconds(250) {
            let destination = pending?.tab ?? report.samples.last?.tab ?? "unknown"
            let phase = pending == nil ? "after switch" : (activation == nil ? "before activation" : "before display")
            let gap = Self.milliseconds(lastTick.duration(to: now))
            report.gaps.append("\(destination) \(phase) \(gap) ms")
        }
        lastTick = now
        guard let activatedAt = activation, let pending else { return }
        self.pending = nil
        activation = nil
        report.samples.append(Sample(
            tab: pending.tab,
            milliseconds: Self.milliseconds(pending.start.duration(to: now)),
            activationMilliseconds: Self.milliseconds(pending.start.duration(to: activatedAt))
        ))
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let elapsed = duration.components
        return Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
    }

    func didShowLoadingMeals() {
        guard TabUXScenario.isEnabled else { return }
        report.didShowLoadingMeals = true
    }

    func didShowEmptyMeals() {
        guard TabUXScenario.isEnabled else { return }
        report.emptyMealsAppearances += 1
    }

    func observeRecoveryLayout(_ layout: TabUXRecoveryLayout) {
        guard layout.width > 0, layout.height > 0, report.recoveryLayouts.last != layout else { return }
        report.recoveryLayouts.append(layout)
    }

    func recordRead(path: String) {
        report.reads[path, default: 0] += 1
    }
}

struct TabUXDiagnosticView: ViewModifier {
    func body(content: Content) -> some View {
        if TabUXScenario.isEnabled {
            content.accessibilityValue(TabUXRecorder.shared.diagnosticValue)
        } else {
            content
        }
    }
}

struct TabUXDestinationView: ViewModifier {
    @Environment(\.isTabActive) private var isTabActive
    let tab: String

    func body(content: Content) -> some View {
        if TabUXScenario.isEnabled {
            content
                .onAppear {
                    if isTabActive { TabUXRecorder.shared.activated(tab) }
                }
                .onChange(of: isTabActive) { _, active in
                    if active { TabUXRecorder.shared.activated(tab) }
                }
        } else {
            content
        }
    }
}

struct RecoveryUXLayoutProbe: ViewModifier {
    let isLoaded: Bool

    func body(content: Content) -> some View {
        if TabUXScenario.isEnabled {
            content.onGeometryChange(for: TabUXRecoveryLayout.self) { proxy in
                TabUXRecoveryLayout(width: proxy.size.width, height: proxy.size.height, isLoaded: isLoaded)
            } action: { measurement in
                TabUXRecorder.shared.observeRecoveryLayout(measurement)
            }
        } else {
            content
        }
    }
}
#endif
