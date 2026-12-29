import SwiftUI

/// Expanded Stereo rest timer with an elapsed-position tuner.
struct RestTimerOverlay: View {
    let elapsedSeconds: Int
    let targetSeconds: Int
    let isComplete: Bool
    let onDismiss: () -> Void

    var body: some View {
        ZStack {
            Theme.scrimStandard
                .ignoresSafeArea()

            GeometryReader { geometry in
                ScrollView {
                    timerPanel
                        .padding(.horizontal, Theme.Dimensions.pageInset)
                        .padding(.vertical, Theme.Spacing.space5)
                        .frame(
                            maxWidth: .infinity,
                            minHeight: geometry.size.height,
                            alignment: .center
                        )
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .transition(.opacity)
    }

    private var timerPanel: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space4) {
            Text(timeString)
                .font(Theme.Font.timer)
                .foregroundColor(timeColor)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .accessibilityLabel(accessibilityTime)

            RestTimerScale(progress: progress, isCompact: false)
                .animation(.easeInOut(duration: 0.3), value: progress)

            Text(statusText)
                .font(Theme.Font.detail)
                .foregroundColor(isComplete ? Theme.success : (isWarning ? Theme.warning : Theme.onPanel))

            if isComplete {
                HStack(spacing: Theme.Spacing.space2) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(.body))
                    Text("Ready for Next Set")
                        .font(Theme.Font.headline)
                }
                .foregroundColor(Theme.success)
            }

            Button(action: onDismiss) {
                HStack(spacing: Theme.Spacing.space2) {
                    Image(systemName: "xmark")
                    Text("Dismiss")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(SecondaryButtonStyle())
        }
        .padding(Theme.Spacing.space6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Background.panel)
        .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.lg, style: .continuous))
    }

    private var progress: Double {
        presentation.progress
    }

    private var timeString: String {
        presentation.timeString
    }

    private var accessibilityTime: String {
        presentation.accessibilityTime
    }

    private var statusText: String {
        presentation.statusText
    }

    private var isWarning: Bool {
        presentation.isWarning
    }

    private var timeColor: Color {
        if isComplete {
            return Theme.success
        }
        return isWarning ? Theme.warning : Theme.textPrimary
    }

    private var presentation: RestTimerPresentation {
        RestTimerPresentation(
            elapsedSeconds: elapsedSeconds,
            targetSeconds: targetSeconds,
            isComplete: isComplete
        )
    }
}

/// Compact Stereo rest bar pinned above workout controls.
struct RestTimerBar: View {
    let elapsedSeconds: Int
    let targetSeconds: Int
    let isComplete: Bool
    let onTap: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
                HStack(alignment: .center, spacing: Theme.Spacing.space3) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Rest Timer")
                            .font(Theme.Font.caption)
                            .foregroundColor(Theme.textSecondary)

                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.space2) {
                                timerText
                                if isComplete {
                                    readyLabel
                                }
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                timerText
                                if isComplete {
                                    readyLabel
                                }
                            }
                        }
                    }

                    Spacer(minLength: 0)

                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(.subheadline))
                            .foregroundColor(Theme.textSecondary)
                            .frame(minWidth: Theme.Dimensions.tapMin, minHeight: Theme.Dimensions.tapMin)
                    }
                    .accessibilityLabel("Dismiss rest timer")
                }

                RestTimerScale(progress: progress, isCompact: true)
            }
            .padding(Theme.Spacing.space4)
            .background(Theme.Background.surface)
            .clipShape(RoundedRectangle(cornerRadius: Theme.CornerRadius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.CornerRadius.md, style: .continuous)
                    .stroke(Theme.controlEdge, lineWidth: 1)
            )
        }
        .buttonStyle(PlainButtonStyle())
        .padding(.horizontal, Theme.Dimensions.pageInset)
    }

    private var timerText: some View {
        Text(timeString)
            .font(Theme.Font.timerCompact)
            .foregroundColor(timeColor)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .accessibilityLabel(accessibilityTime)
    }

    private var readyLabel: some View {
        Text("Ready!")
            .font(Theme.Font.detail)
            .foregroundColor(Theme.success)
    }

    private var progress: Double {
        presentation.progress
    }

    private var timeString: String {
        presentation.timeString
    }

    private var accessibilityTime: String {
        presentation.accessibilityTime
    }

    private var timeColor: Color {
        if isComplete {
            return Theme.success
        }
        return presentation.isWarning ? Theme.warning : Theme.textPrimary
    }

    private var presentation: RestTimerPresentation {
        RestTimerPresentation(
            elapsedSeconds: elapsedSeconds,
            targetSeconds: targetSeconds,
            isComplete: isComplete
        )
    }
}

struct RestTimerPresentation: Equatable {
    let elapsedSeconds: Int
    let targetSeconds: Int
    let isComplete: Bool

    var progress: Double {
        guard targetSeconds > 0 else { return 0 }
        if isComplete {
            return 1
        }
        return min(1, max(0, Double(elapsedSeconds) / Double(targetSeconds)))
    }

    var isWarning: Bool {
        !isComplete && progress > 0.75
    }

    var timeString: String {
        let displaySeconds: Int
        let prefix: String

        if isComplete {
            displaySeconds = max(0, elapsedSeconds - targetSeconds)
            prefix = "+"
        } else {
            displaySeconds = max(0, targetSeconds - elapsedSeconds)
            prefix = ""
        }

        let minutes = displaySeconds / 60
        let seconds = displaySeconds % 60
        return "\(prefix)\(minutes):\(String(format: "%02d", seconds))"
    }

    var accessibilityTime: String {
        isComplete ? "\(timeString) overtime" : "\(timeString) remaining"
    }

    var statusText: String {
        isComplete ? "Rest Complete!" : "Resting..."
    }
}

private struct RestTimerScale: View {
    let progress: Double
    let isCompact: Bool

    var body: some View {
        Canvas { context, size in
            drawTicks(context: &context, size: size)
            drawMarker(context: &context, size: size)
        }
        .frame(height: isCompact ? Theme.Tuner.compactHeight : Theme.Tuner.height)
        .accessibilityHidden(true)
    }

    private func drawTicks(context: inout GraphicsContext, size: CGSize) {
        let intervalCount = isCompact ? Theme.Tuner.compactIntervals : Theme.Tuner.intervals
        let usableWidth = max(0, size.width - 4)
        let majorHeight = isCompact ? Theme.Tuner.compactMajorHeight : Theme.Tuner.majorHeight
        let minorHeight = isCompact ? Theme.Tuner.compactMinorHeight : Theme.Tuner.minorHeight

        for index in 0...intervalCount {
            let x = 2 + usableWidth * CGFloat(index) / CGFloat(intervalCount)
            let isMajor = index % Theme.Tuner.majorEvery == 0
            var tick = Path()
            tick.move(to: CGPoint(x: x, y: 0))
            tick.addLine(to: CGPoint(x: x, y: isMajor ? majorHeight : minorHeight))
            context.stroke(
                tick,
                with: .color(isMajor ? Theme.interactivePrimary : Theme.interactivePrimary.opacity(0.72)),
                lineWidth: Theme.Tuner.stroke
            )
        }
    }

    private func drawMarker(context: inout GraphicsContext, size: CGSize) {
        let usableWidth = max(0, size.width - 4)
        let markerWidth = isCompact ? Theme.Tuner.compactMarkerWidth : Theme.Tuner.markerWidth
        let markerHeight = isCompact ? Theme.Tuner.compactMarkerHeight : Theme.Tuner.markerHeight - 1
        let clampedProgress = min(1, max(0, progress))
        let centerX = 2 + usableWidth * CGFloat(clampedProgress)
        let markerX = min(max(centerX - markerWidth / 2, 0), max(0, size.width - markerWidth))
        let markerRect = CGRect(x: markerX, y: 0.5, width: markerWidth, height: markerHeight)
        let marker = Path(roundedRect: markerRect, cornerRadius: 1.5)

        context.fill(marker, with: .color(Theme.marker))
        context.stroke(marker, with: .color(Theme.markerEdge), lineWidth: 1)
    }
}

#Preview("Overlay - Counting") {
    RestTimerOverlay(
        elapsedSeconds: 45,
        targetSeconds: 90,
        isComplete: false,
        onDismiss: {}
    )
    .preferredColorScheme(.light)
}

#Preview("Overlay - Complete") {
    RestTimerOverlay(
        elapsedSeconds: 100,
        targetSeconds: 90,
        isComplete: true,
        onDismiss: {}
    )
    .preferredColorScheme(.light)
}

#Preview("Bar - Counting") {
    VStack {
        Spacer()
        RestTimerBar(
            elapsedSeconds: 45,
            targetSeconds: 90,
            isComplete: false,
            onTap: {},
            onDismiss: {}
        )
    }
    .background(AppBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}

#Preview("Bar - Complete") {
    VStack {
        Spacer()
        RestTimerBar(
            elapsedSeconds: 100,
            targetSeconds: 90,
            isComplete: true,
            onTap: {},
            onDismiss: {}
        )
    }
    .background(AppBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}
