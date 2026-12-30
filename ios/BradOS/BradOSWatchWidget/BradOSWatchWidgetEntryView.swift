import SwiftUI
import WidgetKit

struct BradOSWatchWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.redactionReasons) private var redactionReasons
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    let entry: WatchComplicationEntry

    private var isPrivacyRedacted: Bool {
        redactionReasons.contains(.privacy)
    }

    var body: some View {
        Group {
            if isPrivacyRedacted {
                lockedContent
            } else {
                familyContent
                    .privacySensitive()
            }
        }
        .widgetURL(entry.destinationURL(for: family, isPrivacyRedacted: isPrivacyRedacted))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(entry.accessibilityLabel(for: family, isPrivacyRedacted: isPrivacyRedacted)))
    }

    @ViewBuilder
    private var familyContent: some View {
        switch family {
        case .accessoryCircular:
            circularContent
        default:
            if let stepsContent = entry.stepsContent {
                stepsRectangularContent(stepsContent)
            } else {
                rectangularContent
            }
        }
    }

    private func stepsRectangularContent(_ steps: WatchStepsComplicationContent) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: "figure.walk")
                    .font(.system(size: 16, weight: .semibold))
                    .widgetAccentable()
                Text(steps.formattedSteps ?? "—")
                    .font(.system(size: 21, weight: .bold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text("steps")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            if steps.steps != nil { stepsBar(steps) }
            if steps.steps == nil {
                Text("Open to check access")
                    .font(.caption2)
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
            } else {
                stepsBottomRow(steps)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func stepsBar(_ steps: WatchStepsComplicationContent) -> some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 0)
            let trackHeight: CGFloat = 6
            let fillWidth = width * CGFloat(steps.fillFraction)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.24))
                    .frame(width: width, height: trackHeight)
                if fillWidth > 0 {
                    Capsule()
                        .fill(Color.primary)
                        .frame(width: fillWidth, height: trackHeight)
                        .widgetAccentable()
                }
                if let usualFraction = steps.usualFraction {
                    usualTick
                        .offset(x: tickOffset(fraction: usualFraction, width: width))
                }
            }
            .frame(width: width, height: 12, alignment: .leading)
            .compositingGroup()
        }
        .frame(height: 12)
    }

    private var usualTick: some View {
        ZStack {
            Capsule()
                .fill(Color.black)
                .frame(width: 5, height: 12)
                .blendMode(renderingMode == .fullColor ? .normal : .destinationOut)
            Capsule()
                .fill(Color.white)
                .frame(width: 2.5, height: 10)
        }
        .accessibilityHidden(true)
    }

    private func tickOffset(fraction: Double, width: CGFloat) -> CGFloat {
        let tickWidth: CGFloat = 5
        let raw = width * CGFloat(fraction) - tickWidth / 2
        return max(0, min(max(0, width - tickWidth), raw))
    }

    @ViewBuilder
    private func stepsBottomRow(_ steps: WatchStepsComplicationContent) -> some View {
        switch steps.phase {
        case .morning:
            morningRow(steps)
        case .afternoon:
            afternoonRow(steps)
        case .evening:
            eveningRow(steps)
        }
    }

    @ViewBuilder
    private func morningRow(_ steps: WatchStepsComplicationContent) -> some View {
        if steps.recoveryText != nil || steps.sleepText != nil {
            HStack(spacing: 13) {
                if let recovery = steps.recoveryText {
                    HStack(spacing: 2) {
                        Image(systemName: "heart.fill")
                            .font(.system(size: 12))
                            .widgetAccentable()
                        Text(recovery)
                    }
                }
                if let sleep = steps.sleepText {
                    HStack(spacing: 2) {
                        Image(systemName: "bed.double.fill")
                            .font(.system(size: 12))
                        Text(sleep)
                    }
                }
            }
            .font(.system(size: 13, weight: .semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
        }
    }

    private func afternoonRow(_ steps: WatchStepsComplicationContent) -> some View {
        HStack(spacing: 13) {
            completionItem(title: "Lift", state: steps.liftCompletion)
            completionItem(title: "Stretch", state: steps.stretchCompletion)
        }
        .font(.system(size: 13, weight: .semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }

    private func completionItem(title: String, state: WatchCompletionState) -> some View {
        HStack(spacing: 2) {
            Image(systemName: state == .completed ? "checkmark.circle.fill" : state == .unavailable ? "questionmark.circle" : "circle")
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .widgetAccentable(state == .completed)
            Text(title)
                .foregroundStyle(.primary)
        }
    }

    @ViewBuilder
    private func eveningRow(_ steps: WatchStepsComplicationContent) -> some View {
        if let goalText = steps.goalText {
            HStack(spacing: 3) {
                Image(systemName: "flag.fill")
                    .font(.system(size: 12))
                    .widgetAccentable(steps.isGoalReached)
                Text(goalText)
            }
            .font(.system(size: 13, weight: .semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
        }
    }

    private var rectangularContent: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 3) {
                Image(systemName: entry.content.symbolName)
                    .font(.caption2.weight(.semibold))
                    .widgetAccentable()
                statusLine
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)

            Text(entry.content.title)
                .font(.headline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            if let detailLine = entry.content.detailLine, !detailLine.isEmpty {
                Text(detailLine)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var statusLine: some View {
        if let restDeadline = entry.content.restDeadline,
           restDeadline > entry.date,
           !isLuminanceReduced {
            HStack(spacing: 2) {
                Text(entry.content.statusLine)
                Text("·")
                Text(timerInterval: entry.date...restDeadline, countsDown: true)
                    .monospacedDigit()
            }
        } else {
            Text(entry.content.statusLine)
        }
    }

    private var circularContent: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 0) {
                Image(systemName: entry.content.symbolName)
                    .font(.title3.weight(.semibold))
                    .widgetAccentable()
                if let circularLabel = entry.content.circularLabel, !circularLabel.isEmpty {
                    Text(circularLabel)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                }
            }
            .padding(.horizontal, 2)
        }
    }

    @ViewBuilder
    private var lockedContent: some View {
        switch family {
        case .accessoryCircular:
            Image(systemName: "dumbbell.fill")
                .font(.title3.weight(.semibold))
                .widgetAccentable()
        default:
            VStack(alignment: .leading, spacing: 2) {
                Image(systemName: "dumbbell.fill")
                    .font(.caption.weight(.semibold))
                    .widgetAccentable()
                Text("Open BradOS")
                    .font(.headline.weight(.semibold))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }
}
