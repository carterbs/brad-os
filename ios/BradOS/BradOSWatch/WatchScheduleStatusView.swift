import SwiftUI

struct WatchScheduleStatusView: View {
    let content: WatchScheduleStatusViewContent
    let notice: String?
    let onPrimaryAction: ((WatchAppDestination) -> Void)?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                WatchRouteNoticeView(notice: notice)
                HStack(spacing: 4) {
                    Image(systemName: content.symbolName)
                        .font(.caption.weight(.semibold))
                    Text(content.statusLine)
                        .font(.caption.weight(.semibold))
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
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

                if let lastSyncedLabel = content.lastSyncedLabel {
                    statusRow(title: "Last sync", value: lastSyncedLabel)
                }

                if let coverageLabel = content.coverageLabel {
                    statusRow(title: "Coverage", value: coverageLabel)
                }

                if !content.sourceLines.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(content.sourceLines.indices, id: \.self) { index in
                            Text(content.sourceLines[index])
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if let actionTitle = content.primaryActionTitle,
                   let destination = content.primaryDestination,
                   let onPrimaryAction {
                    Button {
                        onPrimaryAction(destination)
                    } label: {
                        HStack(spacing: 6) {
                            Text(actionTitle)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("watch-status-primary-action")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Status")
        .accessibilityIdentifier("watch-schedule-status")
    }

    private func statusRow(title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(value)
                .font(.caption2.weight(.semibold))
                .multilineTextAlignment(.trailing)
        }
    }
}
