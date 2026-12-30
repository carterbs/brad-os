import SwiftUI

/// Re-read HealthKit on open. No health data is embedded in the complication URL.
struct WatchPaceDetailView: View {
    @Environment(\.scenePhase) private var phase
    @State private var reading: WatchStepsReadingResult?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Label("Steps today", systemImage: "figure.walk")
                    .font(.headline)
                    .foregroundStyle(.mint)
                if let reading {
                    if let steps = reading.todaySteps {
                        progress(steps: steps, usual: reading.usualStepsAtTime)
                    } else {
                        Text("No steps available yet. Check Steps access for Brad OS in Health.")
                            .font(.footnote)
                    }
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .privacySensitive()
        }
        .task(id: phase) {
            guard phase == .active else { return }
            let current = await WatchHealthKitStepsReader().read(at: Date(), calendar: .autoupdatingCurrent)
            guard !Task.isCancelled else { return }
            reading = current
        }
    }

    @ViewBuilder
    private func progress(steps: Int, usual: Int?) -> some View {
        let goal = WatchStepsComplicationPolicy.dailyStepGoal
        Text(steps.formatted())
            .font(.largeTitle.bold())
        ProgressView(value: Double(min(steps, goal)), total: Double(goal)).tint(.mint)
        Text(steps >= goal ? "Goal reached" : "\((goal - steps).formatted()) to goal")
            .font(.footnote)
        Divider()
        if let usual {
            Text("Usually \(usual.formatted()) by now")
                .font(.footnote)
            let difference = steps - usual
            Text(difference == 0 ? "Right on pace" : "\(abs(difference).formatted()) \(difference > 0 ? "ahead" : "behind")")
                .font(.headline)
        } else {
            Text("No recent history for this time of day.")
                .font(.footnote)
        }
    }
}
