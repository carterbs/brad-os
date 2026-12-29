import SwiftUI
import WidgetKit

struct BradOSWatchWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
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
        .widgetURL(isPrivacyRedacted ? nil : entry.content.destinationURL)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(isPrivacyRedacted ? "Open BradOS" : entry.content.accessibilityLabel))
    }

    @ViewBuilder
    private var familyContent: some View {
        switch family {
        case .accessoryCircular:
            circularContent
        default:
            rectangularContent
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
