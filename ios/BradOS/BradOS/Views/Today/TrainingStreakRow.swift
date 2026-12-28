import SwiftUI

struct TrainingStreakRow: View {
    let summary: TrainingSummary?
    let failed: Bool

    var body: some View {
        NavigationLink {
            TrainingConsistencyView(initialSummary: summary)
        } label: {
            HStack(spacing: Theme.Spacing.space3) {
                Image(systemName: "calendar.badge.checkmark")
                    .font(.body)
                    .foregroundStyle(Theme.interactivePrimary)
                    .frame(width: Theme.Dimensions.iconFrameSM)
                Text(summary?.label ?? "Training streak")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                Spacer(minLength: 0)
                Text(failed ? "Unavailable" : summary?.note ?? "…")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.textSecondary)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.interactivePrimary)
            }
            .padding(.horizontal, Theme.Spacing.space5)
            .padding(.vertical, Theme.Spacing.space3)
            .frame(minHeight: 50)
            .contentShape(Rectangle())
            .overlay(alignment: .top) { Divider().overlay(Theme.divider) }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("today.trainingConsistency")
    }
}
