import SwiftUI

struct WatchLiftPreviewView: View {
    let content: WatchPreviewViewContent
    let notice: String?

    var body: some View {
        WatchPreviewLayout(content: content, notice: notice)
            .accessibilityIdentifier("watch-lift-preview")
    }
}

struct WatchRidePreviewView: View {
    let content: WatchPreviewViewContent
    let notice: String?

    var body: some View {
        WatchPreviewLayout(content: content, notice: notice)
            .accessibilityIdentifier("watch-ride-preview")
    }
}

private struct WatchPreviewLayout: View {
    let content: WatchPreviewViewContent
    let notice: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                WatchRouteNoticeView(notice: notice)
                HStack(spacing: 4) {
                    Image(systemName: content.symbolName)
                        .font(.caption.weight(.semibold))
                    Text(content.dateLabel)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .foregroundStyle(.secondary)

                Text(content.title)
                    .font(.headline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)

                if !content.detailLines.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(content.detailLines.indices, id: \.self) { index in
                            Text(content.detailLines[index])
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if content.isReadOnly {
                    Label("Read-only on Watch", systemImage: "lock")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                Text(content.guidance)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
