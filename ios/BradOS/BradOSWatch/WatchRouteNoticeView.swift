import SwiftUI

struct WatchRouteNoticeView: View {
    let notice: String?

    var body: some View {
        if let notice, !notice.isEmpty {
            Label(notice, systemImage: "info.circle")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("watch-route-notice")
        }
    }
}
