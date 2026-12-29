import SwiftUI

struct WatchDayChooserView: View {
    let content: WatchDayChooserViewContent
    let notice: String?
    let onSelect: (WatchPlanItemViewContent) -> Void

    var body: some View {
        List {
            if let notice, !notice.isEmpty {
                Section {
                    WatchRouteNoticeView(notice: notice)
                }
            }
            ForEach(content.items) { item in
                Button {
                    onSelect(item)
                } label: {
                    WatchPlanItemRow(item: item)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("watch-day-item-\(item.id)")
            }
        }
        .navigationTitle(content.dateLabel)
        .accessibilityIdentifier("watch-day-chooser")
    }
}

struct WatchPlanItemRow: View {
    let item: WatchPlanItemViewContent

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbolName)
                .font(.body.weight(.semibold))

            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.headline.weight(.semibold))
                    .lineLimit(2)
                if let detailLine = item.detailLine, !detailLine.isEmpty {
                    Text(detailLine)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if let connectionDetail = item.connectionDetail, !connectionDetail.isEmpty {
                    Text(connectionDetail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var symbolName: String {
        switch item.kind {
        case .lift:
            return "dumbbell.fill"
        case .ride:
            return "bicycle"
        }
    }
}
