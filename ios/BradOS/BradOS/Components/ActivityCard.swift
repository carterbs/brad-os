import SwiftUI
import BradOSCore

/// A card displaying an activity type for the Activities grid
struct ActivityCard: View {
    let activityType: ActivityType
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.space3) {
                Image(systemName: activityType.iconName)
                    .font(.system(size: Theme.Typography.iconSM, weight: .medium))
                    .foregroundColor(activityType.color)
                    .frame(width: 36, height: 36)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: Theme.Spacing.space1) {
                    Text(activityType.displayName)
                        .font(Theme.Font.headline)
                        .foregroundColor(Theme.textPrimary)

                    Text(activityType.activitySubtitle)
                        .font(Theme.Font.subheadline)
                        .foregroundColor(Theme.textSecondary)
                }
                .fixedSize(horizontal: false, vertical: true)

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Theme.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(Theme.Spacing.space4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: Theme.Dimensions.listRowMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .accessibilityLabel("\(activityType.displayName), \(activityType.activitySubtitle)")
        .accessibilityHint("Opens \(activityType.displayName.lowercased()) activities")
    }
}

private extension ActivityType {
    var activitySubtitle: String {
        switch self {
        case .workout:
            return "Strength and training plans"
        case .stretch:
            return "Guided mobility sessions"
        case .meditation:
            return "Guided mindfulness"
        case .cycling:
            return "Ride history and coaching"
        }
    }
}

#Preview {
    VStack(spacing: Theme.Spacing.space4) {
        ActivityCard(activityType: .workout) {}
        ActivityCard(activityType: .stretch) {}
    }
    .padding(Theme.Spacing.space5)
    .background(AppBackground().ignoresSafeArea())
    .preferredColorScheme(.light)
}
