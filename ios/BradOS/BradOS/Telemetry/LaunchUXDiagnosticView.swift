#if DEBUG && targetEnvironment(simulator)
import SwiftUI

/// Makes the same samples sent to OTLP available to the synthetic UI test.
struct LaunchUXDiagnosticView: ViewModifier {
    @Environment(\.launchUXRecorder) private var recorder

    func body(content: Content) -> some View {
        if SyntheticQAConfiguration.isEnabled,
           ProcessInfo.processInfo.arguments.contains("-reportLaunchUX"),
           let samples = recorder?.samples,
           let data = try? JSONEncoder().encode(samples),
           let value = String(data: data, encoding: .utf8) {
            content
                .accessibilityIdentifier("today.uxLaunchSamples")
                .accessibilityValue(value)
        } else {
            content
        }
    }
}
#endif
