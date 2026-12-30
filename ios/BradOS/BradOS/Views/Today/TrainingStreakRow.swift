import SwiftUI

struct TrainingStreakRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let summary: TrainingSummary?
    let failed: Bool

    private var usesAccessibilityLayout: Bool {
        dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        NavigationLink {
            TrainingConsistencyView(initialSummary: summary)
        } label: {
            Group {
                if usesAccessibilityLayout {
                    accessibilityLayout
                } else {
                    standardLayout
                }
            }
            .padding(.horizontal, Theme.Spacing.space5)
            .padding(.vertical, Theme.Spacing.space3)
            .frame(minHeight: 50)
            .contentShape(Rectangle())
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(Theme.divider)
                    .frame(maxWidth: .infinity)
                    .frame(height: 1)
            }
        }
        .buttonStyle(.plain)
        .modifier(TodayCardReveal(loading: isLoading))
        .accessibilityIdentifier("today.trainingConsistency")
    }

    private var standardLayout: some View {
        HStack(spacing: Theme.Spacing.space3) {
            icon
            title
            Spacer(minLength: 0)
            note
            chevron
        }
    }

    private var accessibilityLayout: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.space2) {
            HStack(alignment: .top, spacing: Theme.Spacing.space3) {
                icon
                title
                Spacer(minLength: 0)
                chevron
            }
            note
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var icon: some View {
        Image(systemName: "calendar.badge.checkmark")
            .font(.system(.body))
            .foregroundStyle(Theme.interactivePrimary)
            .frame(width: Theme.Dimensions.iconFrameSM)
    }

    private var title: some View {
        Text(summary?.label ?? "Training streak")
            .redacted(reason: isLoading ? .placeholder : [])
            .accessibilityLabel(isLoading ? "Loading training streak" : summary?.label ?? "Training streak")
            .font(Theme.Font.headline)
            .foregroundStyle(Theme.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var note: some View {
        Text(isLoading ? "0 sessions" : noteText)
            .redacted(reason: isLoading ? .placeholder : [])
            .accessibilityHidden(isLoading)
            .font(Theme.Font.tab)
            .foregroundStyle(Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var isLoading: Bool { summary == nil && !failed }

    private var noteText: String {
        if failed { return summary == nil ? "Unavailable" : "Saved streak" }
        guard let summary else { return "…" }
        if !summary.note.isEmpty { return summary.note }
        if let paused = summary.paused, paused > 0 { return "\(paused) paused" }
        return summary.note
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(.caption2).weight(.semibold))
            .foregroundStyle(Theme.interactivePrimary)
    }
}
