import SwiftUI

struct WatchPlanOverviewView: View {
    let content: WatchPlanOverviewViewContent
    let notice: String?
    let onPrimaryAction: (WatchAppDestination) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                WatchRouteNoticeView(notice: notice)

                statusHeader
                titleBlock

                if let connectionDetail = content.connectionDetail, !connectionDetail.isEmpty {
                    Text(connectionDetail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if content.isPartial, content.connectionDetail != nil, content.detailLine == nil {
                    Label("Schedule may be incomplete", systemImage: "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if let actionTitle = content.primaryActionTitle,
                   let destination = content.primaryDestination {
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
                    .accessibilityIdentifier("watch-plan-primary-action")
                }
                WatchMorningRatingButton()
                NavigationLink {
                    WatchOfflineScheduleView()
                } label: {
                    Label("Saved lifts", systemImage: "arrow.down.circle")
                }
                .accessibilityIdentifier("watch-saved-lifts")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("watch-plan-overview")
    }

    private var statusHeader: some View {
        HStack(spacing: 4) {
            Image(systemName: content.symbolName)
                .font(.caption.weight(.semibold))
            Text(content.statusLine)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .foregroundStyle(.secondary)
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(content.title)
                .font(.headline.weight(.semibold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            if let detailLine = content.detailLine, !detailLine.isEmpty {
                Text(detailLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
